import 'dart:async';
import 'dart:math' as math;

import 'package:dio/dio.dart';
import 'package:queue/queue.dart';
import 'package:synquill/src/core/exceptions.dart';
import 'package:synquill/src/core/repository_mixins/repository_types.dart';

/// The terminal action chosen for a failed sync/retry operation.
enum RetryDecisionAction {
  /// Retry the operation with normal retry scheduling.
  retry,

  /// Keep the task for diagnostics, but stop retrying it.
  markDead,

  /// Remove the task because the desired state has already been reached.
  discard,
}

/// Result of classifying a failed operation.
class RetryDecision {
  /// The action that should be applied to the failed task.
  final RetryDecisionAction action;

  /// Short diagnostic reason for logs and tests.
  final String reason;

  /// Creates a retry decision.
  const RetryDecision(this.action, this.reason);

  /// Creates a retry decision.
  const RetryDecision.retry(String reason)
      : this(RetryDecisionAction.retry, reason);

  /// Creates a terminal dead-letter decision.
  const RetryDecision.markDead(String reason)
      : this(RetryDecisionAction.markDead, reason);

  /// Creates a discard decision.
  const RetryDecision.discard(String reason)
      : this(RetryDecisionAction.discard, reason);
}

/// Shared retry classifier for sync queue, ID negotiation, and realtime retry.
///
/// The policy is intentionally deny-by-default. Only clearly transient
/// failures are retried.
class RetryPolicy {
  static const Set<int> _retryableHttpStatusCodes = {408, 425, 429};

  /// Classifies [error] in the context of [operation].
  static RetryDecision evaluate(
    Object error, {
    SyncOperation? operation,
  }) {
    if (error is ModelNoLongerExistsException) {
      return const RetryDecision.discard('model no longer exists locally');
    }

    if (operation == SyncOperation.delete && _isRemoteAlreadyGone(error)) {
      return const RetryDecision.discard('remote resource already gone');
    }

    if (error is TimeoutException) {
      return const RetryDecision.retry('timeout');
    }

    if (error is OfflineException) {
      return const RetryDecision.retry('offline');
    }

    if (error is QueueCancelledException) {
      return const RetryDecision.retry('queue cancelled');
    }

    if (error is QueueCapacityExceededException ||
        error is DuplicateSyncTaskException) {
      return const RetryDecision.retry('transient local queue failure');
    }

    if (error is BadCertificateException) {
      return const RetryDecision.markDead('bad certificate');
    }

    if (error is NetworkException) {
      if (_isBadCertificateMessage(error.message)) {
        return const RetryDecision.markDead('bad certificate');
      }
      return const RetryDecision.retry('network failure');
    }

    if (error is ServerException) {
      return const RetryDecision.retry('server failure');
    }

    if (error is ApiExceptionNotFound || error is ApiExceptionGone) {
      return const RetryDecision.markDead('resource not found');
    }

    if (error is ApiException) {
      return _isRetryableHttpStatus(error.statusCode)
          ? const RetryDecision.retry('retryable HTTP status')
          : const RetryDecision.markDead('non-retryable HTTP status');
    }

    if (error is DioException) {
      return _isRetryableDioException(error)
          ? const RetryDecision.retry('retryable Dio error')
          : const RetryDecision.markDead('non-retryable Dio error');
    }

    if (error is InvalidSyncQueueTaskException ||
        error is SyncQueueConfigurationException ||
        error is DoubleFallbackException ||
        error is IdConflictException ||
        error is ValidationException ||
        error is AuthenticationException ||
        error is AuthorizationException ||
        error is ConflictException ||
        error is ArgumentError ||
        error is StateError ||
        error is FormatException ||
        error is TypeError ||
        error is SynquillStorageException) {
      return const RetryDecision.markDead('terminal failure');
    }

    return const RetryDecision.markDead('unknown failure');
  }

  /// Returns `true` when [error] represents an HTTP 401 authentication failure.
  static bool isAuthenticationFailure(Object error) {
    if (error is AuthenticationException) return true;
    if (error is ApiException && error.statusCode == 401) return true;
    if (error is DioException && error.response?.statusCode == 401) {
      return true;
    }
    return false;
  }

  /// Calculates an exponential backoff delay with clamped exponent and bounded
  /// jitter.
  static Duration calculateBackoffDelay({
    required int attempt,
    Duration initialDelay = const Duration(seconds: 2),
    Duration maxDelay = const Duration(minutes: 30),
    Duration minDelay = const Duration(seconds: 1),
    double backoffMultiplier = 2.0,
    double jitterPercent = 0.2,
    math.Random? random,
  }) {
    final minMs = minDelay.inMilliseconds < 0 ? 0 : minDelay.inMilliseconds;
    final maxMs =
        maxDelay.inMilliseconds < minMs ? minMs : maxDelay.inMilliseconds;
    final baseMs =
        initialDelay.inMilliseconds < 0 ? 0 : initialDelay.inMilliseconds;
    final safeAttempt = attempt.clamp(0, 30);
    final safeMultiplier = backoffMultiplier < 1.0 ? 1.0 : backoffMultiplier;

    final rawMs = baseMs * math.pow(safeMultiplier, safeAttempt);
    final double cappedMs;
    if (rawMs.isNaN || rawMs.isInfinite || rawMs > maxMs) {
      cappedMs = maxMs.toDouble();
    } else if (rawMs < minMs) {
      cappedMs = minMs.toDouble();
    } else {
      cappedMs = rawMs.toDouble();
    }

    final safeJitter = jitterPercent.clamp(0.0, 1.0);
    if (safeJitter == 0.0) {
      return Duration(milliseconds: cappedMs.round().clamp(minMs, maxMs));
    }

    final rng = random ?? math.Random();
    final jitterFactor = 1.0 + (rng.nextDouble() * 2.0 - 1.0) * safeJitter;
    final jitteredMs = (cappedMs * jitterFactor).round().clamp(minMs, maxMs);
    return Duration(milliseconds: jitteredMs);
  }

  static bool _isRemoteAlreadyGone(Object error) {
    if (error is ApiExceptionNotFound || error is ApiExceptionGone) {
      return true;
    }
    if (error is ApiException) {
      return error.statusCode == 404 || error.statusCode == 410;
    }
    if (error is DioException) {
      final statusCode = error.response?.statusCode;
      return statusCode == 404 || statusCode == 410;
    }
    return false;
  }

  static bool _isRetryableDioException(DioException error) {
    switch (error.type) {
      case DioExceptionType.connectionTimeout:
      case DioExceptionType.sendTimeout:
      case DioExceptionType.receiveTimeout:
      case DioExceptionType.transformTimeout:
      case DioExceptionType.connectionError:
        return true;
      case DioExceptionType.badResponse:
        return _isRetryableHttpStatus(error.response?.statusCode);
      case DioExceptionType.badCertificate:
      case DioExceptionType.cancel:
      case DioExceptionType.unknown:
        return false;
    }
  }

  static bool _isRetryableHttpStatus(int? statusCode) {
    if (statusCode == null) return false;
    return _retryableHttpStatusCodes.contains(statusCode) || statusCode >= 500;
  }

  static bool _isBadCertificateMessage(String message) {
    return message.toLowerCase().contains('bad certificate');
  }
}
