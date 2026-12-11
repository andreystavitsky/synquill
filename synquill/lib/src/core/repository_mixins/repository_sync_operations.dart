import 'dart:async';
import 'dart:convert' as convert;
import 'package:cuid2/cuid2.dart';
import 'package:drift/drift.dart';
import 'package:logging/logging.dart';
import 'package:synquill/src/adapters/api_adapter.dart';
import 'package:synquill/src/core/database_provider.dart';
import 'package:synquill/src/core/exceptions.dart';
import 'package:synquill/src/core/repository_mixins/repository_types.dart';
import 'package:synquill/src/core/sensitive_headers.dart';
import 'package:synquill/src/core/sync_status.dart';
import 'package:synquill/src/core/synquill_data_model.dart';
import 'package:synquill/src/core/synquill_storage.dart';
import 'package:synquill/src/drift/sync_queue_dao.dart';
import 'package:synquill/src/runtime/network_task.dart';
import 'package:synquill/src/runtime/request_queue.dart';

class _SaveSyncQueueEntry {
  final int syncQueueId;
  final SyncOperation operation;

  const _SaveSyncQueueEntry({
    required this.syncQueueId,
    required this.operation,
  });
}

/// Mixin providing sync operations and queue management for repositories.
///
/// This mixin contains background sync functionality including:
/// - Sync queue operations and task management
/// - Background processing coordination
/// - Network task execution and retry handling
/// - Queue state management for different save policies
mixin RepositorySyncOperations<T extends SynquillDataModel<T>> {
  /// The database connection used for atomic local+outbox transactions.
  GeneratedDatabase get db => DatabaseProvider.instance;

  /// The logger instance for this repository.
  ///
  /// Used for logging all repository operations, errors, and debug
  /// information. This logger should be used for all actions, errors,
  /// and debug output related to repository lifecycle and sync.
  Logger get log;

  /// The API adapter used for remote operations.
  ///
  /// Handles communication with the remote REST API for CRUD operations
  /// on the model type [T]. This adapter abstracts network calls and
  /// error handling for remote data sync.
  ApiAdapterBase<T> get apiAdapter;

  /// The request queue manager for handling queued operations.
  ///
  /// Manages the local queue of pending operations (such as sync tasks)
  /// to be synchronized with the remote API when online. Ensures
  /// reliable sync and conflict resolution in offline/online scenarios.
  RequestQueueManager get queueManager;

  /// The stream controller for repository change events.
  StreamController<RepositoryChange<T>> get changeController;

  /// Emits a created or updated change event for a saved item.
  void emitSavedChange(T item, {required bool isExisting}) {
    emitChange(
      isExisting
          ? RepositoryChange.updated(item)
          : RepositoryChange.created(item),
    );
  }

  /// Emits an updated change event.
  void emitUpdatedChange(T item) {
    emitChange(RepositoryChange.updated(item));
  }

  /// Emits a deleted change event.
  void emitDeletedChange(String id, [T? item]) {
    emitChange(RepositoryChange.deleted(id, item));
  }

  /// Emits an error change event.
  void emitErrorChange(Object error, StackTrace stackTrace) {
    emitChange(RepositoryChange.error(error, stackTrace));
  }

  /// Creates and runs a remote task on the foreground queue.
  Future<R> enqueueForegroundRemoteTask<R>({
    required Future<R> Function() execute,
    required SyncOperation operation,
    required String modelId,
    required String idempotencyKey,
    required String taskName,
  }) async {
    final task = NetworkTask<R>(
      exec: execute,
      idempotencyKey: idempotencyKey,
      operation: operation,
      modelType: T.toString(),
      modelId: modelId,
      taskName: taskName,
    );

    return await queueManager.enqueueTask(
      task,
      queueType: QueueType.foreground,
    );
  }

  /// Runs a remoteFirst write task with shared error mapping and events.
  Future<R> runRemoteFirstWriteTask<R>({
    required Future<R> Function() execute,
    required SyncOperation operation,
    required String modelId,
    required String idempotencyKey,
    required String taskName,
    required String failureDescription,
    FutureOr<R> Function(ApiExceptionGone error, StackTrace stackTrace)? onGone,
    FutureOr<R> Function(ApiExceptionNotFound error, StackTrace stackTrace)?
        onNotFound,
  }) async {
    try {
      return await enqueueForegroundRemoteTask<R>(
        execute: execute,
        operation: operation,
        modelId: modelId,
        idempotencyKey: idempotencyKey,
        taskName: taskName,
      );
    } on OfflineException catch (error, stackTrace) {
      log.warning(
        'OfflineException during remoteFirst $failureDescription. '
        'Operation failed as per policy.',
        error,
        stackTrace,
      );
      emitErrorChange(error, stackTrace);
      rethrow;
    } on ApiExceptionGone catch (error, stackTrace) {
      if (onGone != null) {
        return await onGone(error, stackTrace);
      }
      _throwRemoteFirstApiFailure<R>(
        failureDescription,
        error,
        stackTrace,
      );
    } on ApiExceptionNotFound catch (error, stackTrace) {
      if (onNotFound != null) {
        return await onNotFound(error, stackTrace);
      }
      _throwRemoteFirstApiFailure<R>(
        failureDescription,
        error,
        stackTrace,
      );
    } on ApiException catch (error, stackTrace) {
      _throwRemoteFirstApiFailure<R>(
        failureDescription,
        error,
        stackTrace,
      );
    } catch (error, stackTrace) {
      log.severe(
        'Unexpected error during remoteFirst $failureDescription.',
        error,
        stackTrace,
      );
      emitErrorChange(error, stackTrace);
      throw SynquillStorageException(
        'Failed to $failureDescription with remoteFirst policy: $error',
        stackTrace,
      );
    }
  }

  Never _throwRemoteFirstApiFailure<R>(
    String failureDescription,
    ApiException error,
    StackTrace stackTrace,
  ) {
    log.severe(
      'ApiException during remoteFirst $failureDescription.',
      error,
      stackTrace,
    );
    emitErrorChange(error, stackTrace);
    throw SynquillStorageException(
      'Failed to $failureDescription with remoteFirst policy due to '
      'API error: $error',
      stackTrace,
    );
  }

  /// Executes a sync operation for background queue processing.
  ///
  /// This method is called by NetworkTask to perform the actual API operation
  /// for background sync operations.
  ///
  /// [operation] The type of sync operation to execute
  /// (create, update, delete).
  /// [item] The model instance to sync.
  /// [headers] Optional headers to include in the API request.
  /// [extra] Optional extra data to include in the API request.
  Future<void> executeSyncOperation(
    SyncOperation operation,
    T item,
    Map<String, String>? headers,
    Map<String, dynamic>? extra,
  ) async {
    log.fine('Executing sync operation: ${operation.name} for ${item.id}');

    try {
      switch (operation) {
        case SyncOperation.create:
          await apiAdapter.createOne(item, extra: extra, headers: headers);
          break;
        case SyncOperation.update:
          await apiAdapter.updateOne(item, extra: extra, headers: headers);
          break;
        case SyncOperation.delete:
          await apiAdapter.deleteOne(item.id, extra: extra, headers: headers);
          break;
        // Read operations are intentionally not processed as sync operations.
        // Reads do not modify data, do not require offline persistence, and
        // should be handled directly via API or load queue. This avoids
        // unnecessary complexity and ensures only mutating operations are
        // tracked for sync/retry.
        case SyncOperation.read:
          throw StateError(
            'Read operations should not be processed as sync operations',
          );
      }
      log.info('Sync operation ${operation.name} successful for ${item.id}');
    } catch (e, stackTrace) {
      log.warning(
        'Sync operation ${operation.name} failed for ${item.id}',
        e,
        stackTrace,
      );
      rethrow;
    }
  }

  /// Strips sensitive auth headers before persisting per-call headers to the
  /// SQLite outbox (D4), logging a warning if any were present.
  Map<String, String>? sanitizeHeadersForQueue(Map<String, String>? headers) {
    if (headers == null) return null;
    final hasSensitive = headers.keys
        .any((k) => sensitiveHeaderNames.contains(k.toLowerCase()));
    if (hasSensitive) {
      log.warning(
        'Sensitive authentication headers were passed in per-call headers '
        'for $T and have been stripped before persisting to the SQLite sync '
        'queue. Provide auth headers dynamically via '
        'ApiAdapterBase.baseHeaders or an HTTP interceptor.',
      );
    }
    final sanitized = stripSensitiveHeaders(headers);
    return (sanitized == null || sanitized.isEmpty) ? null : sanitized;
  }

  /// Safely emits a [RepositoryChange] event if [changeController] is still
  /// open.
  void emitChange(RepositoryChange<T> change) {
    if (!changeController.isClosed) {
      changeController.add(change);
    }
  }

  /// Emits a typed [RepositoryChange.idChanged] event on [changeController].
  void emitIdChangedChange(T item, String oldId, String newId) {
    emitChange(RepositoryChange<T>.idChanged(item, oldId, newId));
  }

  /// Safely notifies [RetryExecutor] that new outbox work is available.
  ///
  /// No-op when `SynquillStorage` is not initialized (e.g., standalone
  /// repositories in unit tests).
  void notifyRetryExecutorWorkAvailable() {
    try {
      SynquillStorage.retryExecutor.notifyWorkAvailable();
    } catch (_) {
      // Safe no-op when SynquillStorage is not initialized.
    }
  }

  /// Enqueues a `localFirst` save into the SQLite outbox inside the caller's
  /// transaction without spawning a competing background writer.
  Future<int> enqueueLocalFirstSaveToOutbox(
    T item,
    SyncOperation operation,
    Map<String, String>? headers,
    Map<String, dynamic>? extra,
  ) async {
    final idempotencyKey = '${item.id}-${operation.name}-${cuid()}';
    final entry = await _prepareSyncQueueForSave(
      item,
      operation,
      idempotencyKey,
      headers,
      extra,
    );
    return entry.syncQueueId;
  }

  /// Creates and enqueues a NetworkTask for immediate sync execution.
  @Deprecated(
    'Single-Writer Outbox routes background sync through RetryExecutor. '
    'Will be removed in v2.0.0.',
  )
  Future<void> enqueueImmediateSyncTask(
    SyncOperation operation,
    T item,
    String idempotencyKey,
    Map<String, String>? headers,
    Map<String, dynamic>? extra,
  ) async {
    final syncTask = NetworkTask<void>(
      exec: () => executeSyncOperation(operation, item, headers, extra),
      idempotencyKey: idempotencyKey,
      operation: operation,
      modelType: T.toString(),
      modelId: item.id,
      taskName: 'BackgroundSync-${T.toString()}-${item.id}',
    );

    await queueManager.enqueueTask(syncTask, queueType: QueueType.background);
  }

  /// Manages sync queue entries for save operations.
  @Deprecated(
    'Single-Writer Outbox manages queue entries transactionally inside save(). '
    'Will be removed in v2.0.0.',
  )
  Future<int> manageSyncQueueForSave(
    T item,
    SyncOperation operation,
    String idempotencyKey,
    Map<String, String>? headers,
    Map<String, dynamic>? extra,
  ) async {
    final entry = await _prepareSyncQueueForSave(
      item,
      operation,
      idempotencyKey,
      headers,
      extra,
    );
    return entry.syncQueueId;
  }

  Future<_SaveSyncQueueEntry> _prepareSyncQueueForSave(
    T item,
    SyncOperation operation,
    String idempotencyKey,
    Map<String, String>? headers,
    Map<String, dynamic>? extra,
  ) async {
    final syncQueueDao = SyncQueueDao(db);
    final sanitizedHeaders = sanitizeHeadersForQueue(headers);
    final encodedHeaders =
        sanitizedHeaders != null ? convert.jsonEncode(sanitizedHeaders) : null;
    final encodedExtra = extra != null ? convert.jsonEncode(extra) : null;
    final encodedPayload = convert.jsonEncode(item.toJson());
    int syncQueueId;

    Future<void> updatePreservingActiveLease(
      int existingId, {
      String? newOperation,
    }) async {
      final existingRow = await syncQueueDao.getTaskById(existingId);
      final nowMs = DateTime.now().toUtc().millisecondsSinceEpoch;
      final isActiveLease = existingRow != null &&
          existingRow['status'] == SyncStatus.processing.name &&
          ((existingRow['lease_expires_at'] as int?) ?? 0) > nowMs;

      await syncQueueDao.updateItem(
        id: existingId,
        operation: newOperation,
        payload: encodedPayload,
        idempotencyKey: idempotencyKey,
        attemptCount: 0,
        clearNextRetryAt: true,
        clearLastError: true,
        headers: encodedHeaders,
        clearHeaders: sanitizedHeaders == null,
        extra: encodedExtra,
        clearExtra: extra == null,
        status: isActiveLease ? null : SyncStatus.pending.name,
        clearLeaseExpiresAt: !isActiveLease,
        incrementRevision: true,
      );
      await syncQueueDao.recomputeModelSyncStatus(T.toString(), item.id);
    }

    // First check if there's already an active CREATE task for this model.
    // If so, update it with new payload regardless of current operation.
    final existingCreateTaskId = await syncQueueDao.findPendingSyncTask(
      T.toString(),
      item.id,
      SyncOperation.create.name,
    );

    if (existingCreateTaskId != null) {
      await updatePreservingActiveLease(existingCreateTaskId);
      syncQueueId = existingCreateTaskId;
      log.fine(
        'Updated existing CREATE sync queue entry $syncQueueId for '
        '${item.id} with new data',
      );
      operation = SyncOperation.create;
    } else {
      // Check if there's an active DELETE task for this model so save(X) after
      // delete(X) coalesces instead of queuing POST X followed by DELETE X.
      final existingDeleteTaskId = await syncQueueDao.findPendingSyncTask(
        T.toString(),
        item.id,
        SyncOperation.delete.name,
      );

      if (existingDeleteTaskId != null) {
        final existingDeleteRow =
            await syncQueueDao.getTaskById(existingDeleteTaskId);
        final nowMs = DateTime.now().toUtc().millisecondsSinceEpoch;
        final isActiveLease = existingDeleteRow != null &&
            existingDeleteRow['status'] == SyncStatus.processing.name &&
            ((existingDeleteRow['lease_expires_at'] as int?) ?? 0) > nowMs;
        final coalescedOp =
            isActiveLease ? SyncOperation.create : SyncOperation.update;
        final conflictingTargetId = await syncQueueDao.findPendingSyncTask(
          T.toString(),
          item.id,
          coalescedOp.name,
        );

        if (conflictingTargetId != null &&
            conflictingTargetId != existingDeleteTaskId) {
          if (!isActiveLease) {
            await syncQueueDao.deleteTask(existingDeleteTaskId);
            await updatePreservingActiveLease(conflictingTargetId);
            syncQueueId = conflictingTargetId;
          } else {
            await syncQueueDao.deleteTask(conflictingTargetId);
            await updatePreservingActiveLease(
              existingDeleteTaskId,
              newOperation: coalescedOp.name,
            );
            syncQueueId = existingDeleteTaskId;
          }
        } else {
          await updatePreservingActiveLease(
            existingDeleteTaskId,
            newOperation: coalescedOp.name,
          );
          syncQueueId = existingDeleteTaskId;
        }
        operation = coalescedOp;
        log.fine(
          'Coalesced existing DELETE sync queue entry $syncQueueId for '
          '${item.id} into ${coalescedOp.name}',
        );
      } else if (operation == SyncOperation.update) {
        final existingUpdateTaskId = await syncQueueDao.findPendingSyncTask(
          T.toString(),
          item.id,
          operation.name,
        );

        if (existingUpdateTaskId != null) {
          await updatePreservingActiveLease(existingUpdateTaskId);
          syncQueueId = existingUpdateTaskId;
          log.fine(
            'Updated existing UPDATE sync queue entry $syncQueueId for '
            '${item.id} with new data',
          );
        } else {
          syncQueueId = await syncQueueDao.insertItem(
            modelId: item.id,
            modelType: T.toString(),
            payload: encodedPayload,
            operation: operation.name,
            idempotencyKey: idempotencyKey,
            headers: encodedHeaders,
            extra: encodedExtra,
          );
          log.fine('Created sync queue entry $syncQueueId for ${item.id}');
        }
      } else {
        syncQueueId = await syncQueueDao.insertItem(
          modelId: item.id,
          modelType: T.toString(),
          payload: encodedPayload,
          operation: operation.name,
          idempotencyKey: idempotencyKey,
          headers: encodedHeaders,
          extra: encodedExtra,
        );
        log.fine('Created sync queue entry $syncQueueId for ${item.id}');
      }
    }

    return _SaveSyncQueueEntry(
      syncQueueId: syncQueueId,
      operation: operation,
    );
  }

  /// Attempts immediate sync execution and removes queue entry on success.
  @Deprecated(
    'Single-Writer Outbox routes background sync through RetryExecutor. '
    'Will be removed in v2.0.0.',
  )
  Future<void> tryImmediateSyncAndCleanup(
    SyncOperation operation,
    T item,
    String idempotencyKey,
    int syncQueueId,
    Map<String, String>? headers,
    Map<String, dynamic>? extra,
  ) async {
    final syncTask = NetworkTask<void>(
      exec: () => executeSyncOperation(operation, item, headers, extra),
      idempotencyKey: idempotencyKey,
      operation: operation,
      modelType: T.toString(),
      modelId: item.id,
      taskName: 'BackgroundSync-${T.toString()}-${item.id}',
    );

    await executeBackgroundTaskAndCleanup(syncTask, syncQueueId);
  }

  /// Starts immediate sync execution without blocking the caller.
  ///
  /// On success the sync queue entry is removed. On failure the queue entry is
  /// left in place so RetryExecutor can retry it later.
  void startBackgroundTaskAndCleanup(
    NetworkTask<void> syncTask,
    int syncQueueId,
  ) {
    unawaited(executeBackgroundTaskAndCleanup(syncTask, syncQueueId));
  }

  /// Executes a prepared background task and removes its queue entry
  /// on success.
  Future<void> executeBackgroundTaskAndCleanup(
    NetworkTask<void> syncTask,
    int syncQueueId,
  ) async {
    final syncQueueDao = SyncQueueDao(db);

    try {
      await queueManager.enqueueTask(
        syncTask,
        queueType: QueueType.background,
      );

      // If immediate sync succeeded, remove from sync queue
      await syncQueueDao.deleteTask(syncQueueId);
      log.fine(
        'Immediate sync succeeded, removed sync queue entry $syncQueueId',
      );
    } catch (e, stackTrace) {
      log.warning(
        'Immediate background sync failed for ${syncTask.modelId}, '
        'task will be retried by RetryExecutor',
        e,
        stackTrace,
      );
      // Don't fail the save operation if immediate sync fails
      // The sync queue entry remains for retry by RetryExecutor
    }
  }

  /// Processes background sync operations for localFirst saves.
  ///
  /// This method coordinates the full background sync workflow:
  /// 1. Creates or updates sync queue entries
  /// 2. Starts immediate sync execution without blocking the caller
  /// 3. Manages queue cleanup on immediate-sync success
  ///
  /// This ensures proper background sync behavior while maintaining
  /// local-first semantics.
  /// Processes background sync for localFirst save operations.
  ///
  /// Under Single-Writer Outbox, this writes the outbox entry into SQLite
  /// (participating in any active `db.transaction`) and optionally notifies
  /// [RetryExecutor] when [notify] is `true`.
  Future<void> processBackgroundSync(
    T item,
    SyncOperation operation,
    Map<String, String>? headers,
    Map<String, dynamic>? extra, {
    bool notify = true,
  }) async {
    try {
      await enqueueLocalFirstSaveToOutbox(item, operation, headers, extra);
      if (notify) {
        notifyRetryExecutorWorkAvailable();
      }
    } catch (e, stackTrace) {
      log.warning(
        'Error during background sync processing for ${item.id}',
        e,
        stackTrace,
      );
      rethrow;
    }
  }

  /// Checks if the repository has access to required sync components.
  ///
  /// This method validates that the repository can access the queue manager
  /// and sync queue DAO needed for background sync operations.
  bool get canPerformBackgroundSync {
    try {
      // Try to access key sync components to ensure they work
      queueManager;
      SynquillStorage.database;
      return true;
    } catch (e) {
      log.fine('Background sync components not available: $e');
      return false;
    }
  }

  /// Gets queue statistics for monitoring sync operations.
  ///
  /// Returns a map of queue types to their current statistics,
  /// useful for debugging and monitoring sync performance.
  Map<QueueType, QueueStats> getSyncQueueStats() {
    try {
      return queueManager.getQueueStats();
    } catch (e) {
      log.warning('Failed to get sync queue stats: $e');
      return {};
    }
  }

  /// Triggers immediate processing of pending sync tasks.
  ///
  /// This method can be used to manually trigger sync operations,
  /// useful for testing or when connectivity is restored.
  Future<void> processPendingSyncTasks({bool forceSync = false}) async {
    try {
      final retryExecutor = SynquillStorage.retryExecutor;
      await retryExecutor.processDueTasksNow(forceSync: forceSync);
      log.info('Pending sync tasks processed successfully');
    } catch (e, stackTrace) {
      log.warning('Failed to process pending sync tasks', e, stackTrace);
      rethrow;
    }
  }
}
