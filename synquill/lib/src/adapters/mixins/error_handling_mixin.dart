import 'package:dio/dio.dart';
import 'package:logging/logging.dart';
import 'package:meta/meta.dart';
import 'package:synquill/src/adapters/api_adapter.dart';
import 'package:synquill/src/core/exceptions.dart';
import 'package:synquill/src/core/synquill_data_model.dart';

/// Shared pure function that maps a [DioException] to the corresponding
/// [SynquillStorageException] without requiring `on ErrorHandlingMixin` (H13).
SynquillStorageException mapDioExceptionToSynquillStorageException(
  DioException error, {
  Logger? logger,
}) {
  logger?.warning(
    'Mapping DioError: ${error.type}',
    error.error,
    error.stackTrace,
  );
  switch (error.type) {
    case DioExceptionType.connectionTimeout:
    case DioExceptionType.sendTimeout:
    case DioExceptionType.receiveTimeout:
    case DioExceptionType.transformTimeout:
      return NetworkException(
        'Connection timeout: ${error.message ?? "Unknown error"}',
        error.stackTrace,
      );
    case DioExceptionType.badResponse:
      final statusCode = error.response?.statusCode;
      final responseData = error.response?.data;
      final validationErrors = extractHttpValidationErrors(responseData);

      switch (statusCode) {
        case 400:
          if (validationErrors != null) {
            return ValidationException(
              'Validation failed',
              validationErrors,
              error.stackTrace,
            );
          }
          break;
        case 401:
          return AuthenticationException(
            'Authentication failed: '
            '${error.message ?? "Invalid credentials"}',
            error.stackTrace,
          );
        case 403:
          return AuthorizationException(
            'Authorization failed: '
            '${error.message ?? "Permission denied"}',
            error.stackTrace,
          );
        case 404:
          return ApiExceptionNotFound(
            error.requestOptions.path,
            stackTrace: error.stackTrace,
          );
        case 409:
          return ConflictException(
            'Conflict: ${error.message ?? "Resource conflict"}',
            error.stackTrace,
          );
        case 410:
          return ApiExceptionGone(
            error.requestOptions.path,
            stackTrace: error.stackTrace,
          );
        case 422:
          return ValidationException(
            'Unprocessable entity: ${error.message ?? "Validation failed"}',
            validationErrors,
            error.stackTrace,
          );
        default:
          if (statusCode != null && statusCode >= 500) {
            return ServerException(
              'Server error: ${error.message ?? "Internal server error"}',
              error.stackTrace,
            );
          }
      }
      return ApiException(
        'API error: ${error.message ?? "Unknown API error"}',
        statusCode: statusCode,
        stackTrace: error.stackTrace,
      );
    case DioExceptionType.connectionError:
      return NetworkException(
        'Connection error: '
        '${error.message ?? "Failed to connect to the server"}',
        error.stackTrace,
      );
    case DioExceptionType.badCertificate:
      return BadCertificateException(
        'Bad certificate: ${error.message ?? "Invalid SSL certificate"}',
        error.stackTrace,
      );
    case DioExceptionType.cancel:
      return ApiException(
        'Request cancelled: ${error.message ?? "Request was cancelled"}',
        stackTrace: error.stackTrace,
      );
    case DioExceptionType.unknown:
      return ApiException(
        'Unknown API error: '
        '${error.message ?? "An unexpected error occurred"}',
        stackTrace: error.stackTrace,
      );
  }
}

/// Safely extracts field validation errors from an HTTP error payload,
/// converting non-string list elements via `toString()`.
Map<String, List<String>>? extractHttpValidationErrors(dynamic responseData) {
  if (responseData is Map<String, dynamic>) {
    for (final key in ['errors', 'validation_errors']) {
      if (responseData.containsKey(key) && responseData[key] is Map) {
        final errorsMap = responseData[key] as Map;
        return errorsMap.map((k, value) {
          if (value is List) {
            return MapEntry(
              k.toString(),
              value.map((e) => e.toString()).toList(),
            );
          } else if (value is String) {
            return MapEntry(k.toString(), [value]);
          }
          return MapEntry(k.toString(), [value.toString()]);
        });
      }
    }
  }
  return null;
}

/// {@template error_handling_mixin}
/// Mixin that provides error handling functionality for API adapters.
/// {@endtemplate}
mixin ErrorHandlingMixin<TModel extends SynquillDataModel<TModel>>
    on ApiAdapterBase<TModel> {
  /// Logger instance for error handling.
  Logger get logger;

  /// Maps a DioException to the appropriate SynquillStorageException.
  @protected
  SynquillStorageException mapDioErrorToSynquillStorageException(
    DioException error,
  ) =>
      mapDioExceptionToSynquillStorageException(error, logger: logger);
}
