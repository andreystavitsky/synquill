import 'dart:async';
import 'package:logging/logging.dart';
import 'package:synquill/src/core/synquill_storage.dart';
import 'package:synquill/src/runtime/retry_executor.dart';

/// Runtime helper for processing queued sync work from app lifecycle events
/// or externally scheduled background callbacks.
///
/// This class does not register or own platform scheduler jobs. Apps that need
/// OS-scheduled execution should configure Workmanager, BGTaskScheduler, or
/// another scheduler in app code, then call [processBackgroundSyncTasks] or
/// `SynquillStorage.processBackgroundSync()` from that callback.
///
/// The manager coordinates retry executor mode changes, manual queue
/// processing, readiness checks, and shutdown of Synquill runtime work.
class BackgroundSyncManager {
  static BackgroundSyncManager? _instance;
  static Logger? _logger;
  static RetryExecutor? _retryExecutor;
  static bool _isInitialized = false;

  int _modeGeneration = 0;

  /// Private constructor
  BackgroundSyncManager._();

  /// Gets the singleton instance
  static BackgroundSyncManager get instance {
    _instance ??= BackgroundSyncManager._();
    return _instance!;
  }

  /// Initializes the background sync runtime helper.
  ///
  /// This method prepares Synquill's runtime helper state. It does not
  /// register platform background task handlers or configure OS scheduler
  /// settings.
  static Future<void> initialize({
    RetryExecutor? retryExecutor,
    Logger? logger,
  }) async {
    _logger = logger ?? Logger('BackgroundSyncManager');
    if (retryExecutor != null) {
      _retryExecutor = retryExecutor;
    }

    if (_isInitialized) {
      _logger?.info('BackgroundSyncManager already initialized');
      return;
    }

    _logger?.info('Initializing BackgroundSyncManager');

    _isInitialized = true;
    _logger?.info('BackgroundSyncManager initialization complete');
  }

  RetryExecutor get _effectiveRetryExecutor =>
      _retryExecutor ?? SynquillStorage.retryExecutor;

  /// Processes queued sync tasks using the retry executor.
  ///
  /// This method is suitable for app lifecycle hooks, manual triggers, and
  /// callbacks invoked by an external platform scheduler configured by the app.
  ///
  /// Processing is terminated after 20 seconds (or [deadline] if provided) to
  /// prevent excessive resource usage and battery drain.
  Future<void> processBackgroundSyncTasks({
    bool forceSync = false,
    DateTime? deadline,
  }) async {
    final logger = _logger ?? Logger('BackgroundSync');

    try {
      logger.info(
        'Starting background sync task processing, forceSync: $forceSync',
      );

      final retryExecutor = _effectiveRetryExecutor;

      final timeoutDuration = deadline != null
          ? deadline.difference(DateTime.now())
          : const Duration(seconds: 20);
      final effectiveTimeout = timeoutDuration.isNegative
          ? Duration.zero
          : timeoutDuration;

      await retryExecutor
          .processDueTasksNow(forceSync: forceSync, deadline: deadline)
          .timeout(
            effectiveTimeout,
            onTimeout: () {
              logger.warning(
                'Background sync processing timed out after '
                '${effectiveTimeout.inSeconds} seconds',
              );
              throw TimeoutException(
                'Background sync processing exceeded timeout',
                effectiveTimeout,
              );
            },
          );

      logger.info('Background sync processing completed successfully');
    } on TimeoutException catch (e, stackTrace) {
      logger.severe(
        'Background sync processing timed out: ${e.message}',
        e,
        stackTrace,
      );
      rethrow;
    } catch (e, stackTrace) {
      logger.severe('Background sync processing failed: $e', e, stackTrace);
      rethrow;
    }
  }

  /// Stops Synquill retry polling for background sync work.
  ///
  /// This does not unregister Workmanager, BGTaskScheduler, or other platform
  /// scheduler jobs configured by the app. Cancel those jobs with the scheduler
  /// package or platform API that registered them.
  Future<void> cancelBackgroundSync() async {
    if (!_isInitialized) return;

    try {
      // Stop the retry executor to prevent further background work
      await _effectiveRetryExecutor.stop();
      _logger?.info('Background sync cancelled successfully');
    } catch (e, stackTrace) {
      _logger?.warning('Failed to cancel background sync: $e', e, stackTrace);
    }
  }

  /// Resets the background sync manager.
  static Future<void> reset() async {
    if (_instance != null) {
      await _instance!.cancelBackgroundSync();
    }
    _instance = null;
    _logger = null;
    _retryExecutor = null;
    _isInitialized = false;
  }

  /// Switches the retry executor to background mode for battery optimization.
  ///
  /// This method should be called when the app enters background mode
  /// to reduce polling frequency and conserve battery.
  void enableBackgroundMode() {
    _modeGeneration++;
    try {
      final retryExecutor = _effectiveRetryExecutor;
      retryExecutor.setBackgroundMode(true);
      _logger?.info('Background mode enabled for sync operations');
    } catch (e) {
      _logger?.warning('Failed to enable background mode: $e');
    }
  }

  /// Switches the retry executor to foreground mode for active use.
  ///
  /// This method should be called when the app returns to foreground
  /// to increase polling frequency for better responsiveness.
  void enableForegroundMode({bool forceSync = false}) {
    final generation = ++_modeGeneration;
    try {
      final retryExecutor = _effectiveRetryExecutor;
      if (forceSync) {
        processBackgroundSyncTasks(forceSync: true).then((_) {
          _logger?.info('Forced sync completed successfully');
          if (_modeGeneration == generation) {
            retryExecutor.setBackgroundMode(false);
          }
        }).catchError((error) {
          _logger?.warning('Error during forced sync: $error');
          if (_modeGeneration == generation) {
            retryExecutor.setBackgroundMode(false);
          }
        });
      } else {
        retryExecutor.setBackgroundMode(false);
      }
      _logger?.info('Foreground mode enabled for sync operations');
    } catch (e) {
      _logger?.warning('Failed to enable foreground mode: $e');
    }
  }

  /// Checks if SynquillStorage is properly initialized
  /// for background operations.
  ///
  /// This is useful for ensuring that background isolates have access
  /// to the necessary components before attempting sync operations.
  bool get isReadyForBackgroundSync {
    try {
      // Try to access key components - this will throw if not initialized
      _effectiveRetryExecutor;
      SynquillStorage.database;
      return true;
    } catch (e) {
      _logger?.warning('SynquillStorage not ready for background sync: $e');
      return false;
    }
  }
}
