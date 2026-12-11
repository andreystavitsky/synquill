import 'dart:async';
import 'dart:convert' as convert;
import 'package:cuid2/cuid2.dart';
import 'package:drift/drift.dart';
import 'package:meta/meta.dart';
import 'package:synquill/src/adapters/api_adapter.dart';
import 'package:synquill/src/core/database_provider.dart';
import 'package:synquill/src/core/model_info_registry_provider.dart';
import 'package:synquill/src/core/repository_mixins/repository_local_operations.dart';
import 'package:synquill/src/core/repository_mixins/repository_remote_operations.dart';
import 'package:synquill/src/core/repository_mixins/repository_server_id_mixin.dart';
import 'package:synquill/src/core/repository_mixins/repository_sync_operations.dart';
import 'package:synquill/src/core/repository_mixins/repository_types.dart';
import 'package:synquill/src/core/sync_status.dart';
import 'package:synquill/src/core/synquill_data_model.dart';
import 'package:synquill/src/core/synquill_repository.dart';
import 'package:synquill/src/core/synquill_repository_provider.dart';
import 'package:synquill/src/drift/sync_queue_dao.dart';
import 'package:synquill/src/runtime/id_negotiation_service.dart';
import 'package:synquill/src/runtime/request_queue.dart';
import 'package:synquill/src/runtime/server_id_coordinator.dart';

/// Mixin providing save operations for repositories.
mixin RepositorySaveOperations<T extends SynquillDataModel<T>>
    on
        RepositoryLocalOperations<T>,
        RepositoryRemoteOperations<T>,
        RepositorySyncOperations<T> {
  /// The database connection used for atomic local+outbox transactions.
  @override
  GeneratedDatabase get db => DatabaseProvider.instance;

  /// Gets the default save policy from global configuration.
  @protected
  DataSavePolicy get defaultSavePolicy;

  /// Gets the API adapter for this repository.
  @override
  @protected
  ApiAdapterBase<T> get apiAdapter;

  /// The queue manager for handling API operations.
  @override
  RequestQueueManager get queueManager;

  /// The stream controller for repository change events.
  @override
  StreamController<RepositoryChange<T>> get changeController;

  /// Saves an item.
  ///
  /// [item] The item to save.
  /// [savePolicy] Controls whether to save to local storage, remote API,
  /// or both.
  /// [updateTimestamps] Whether to automatically update createdAt/updatedAt
  /// timestamps. Defaults to true. Set to false if you want to manually
  /// control timestamp values.
  Future<T> save(
    T item, {
    DataSavePolicy? savePolicy,
    Map<String, dynamic>? extra,
    Map<String, String>? headers,
    bool updateTimestamps = true,
  }) async {
    // Transparently redirect stale temporary IDs to their resolved server ID.
    final resolvedId = IdNegotiationService.resolveTemporaryId(item.id);
    if (resolvedId != null && resolvedId != item.id) {
      final idJsonKey = ModelInfoRegistryProvider.getIdJsonKey(T.toString());
      final json = item.toJson();
      json[idJsonKey] = resolvedId;
      item = item.fromJson(json);
    }

    // Check if this repository supports server ID negotiation and if the item
    // needs it. We check if 'this' is a RepositoryServerIdMixin

    if (this is RepositoryServerIdMixin<T>) {
      final idMixin = this as RepositoryServerIdMixin<T>;

      // For models that use server-generated IDs, check if this is a new model
      // that needs to be marked as temporary
      if (idMixin.modelUsesServerGeneratedId(item)) {
        final isExisting = await isExistingItem(item);

        if (!isExisting && !idMixin.hasTemporaryId(item)) {
          // This is a new model with a client-generated ID that should be
          // temporary

          idMixin.markAsTemporary(item, item.id);
        }

        if (idMixin.hasTemporaryId(item)) {
          return await _handleServerIdNegotiation(
            item,
            savePolicy: savePolicy,
            extra: extra,
            headers: headers,
            updateTimestamps: updateTimestamps,
          );
        }
      }
    }

    // Standard save flow for client-generated IDs
    return await _handleStandardSave(
      item,
      savePolicy: savePolicy,
      extra: extra,
      headers: headers,
      updateTimestamps: updateTimestamps,
    );
  }

  /// Handles save operations for models with server-generated IDs.
  /// This method implements the ID negotiation process.
  Future<T> _handleServerIdNegotiation(
    T item, {
    DataSavePolicy? savePolicy,
    Map<String, dynamic>? extra,
    Map<String, String>? headers,
    bool updateTimestamps = true,
  }) async {
    savePolicy ??= defaultSavePolicy;
    log.info(
      'Handling server ID negotiation for $T with temporary ID ${item.id} '
      'using policy ${savePolicy.name}',
    );

    switch (savePolicy) {
      case DataSavePolicy.localFirst:
        return await _handleLocalFirstWithIdNegotiation(
          item,
          extra: extra,
          headers: headers,
          updateTimestamps: updateTimestamps,
        );

      case DataSavePolicy.remoteFirst:
        // Determine if this is a create or update operation before modifying
        final isExisting = await isExistingItem(item);
        // Use the new localOnly property
        if (localOnly) {
          // For local-only repositories, just perform a local save and return
          await saveToLocal(item);
          emitSavedChange(item, isExisting: isExisting);
          log.fine('Local save for ${item.id} successful '
              '(local-only repository, remoteFirst policy).');
          return item;
        }
        return await _handleRemoteFirstWithIdNegotiation(
          item,
          extra: extra,
          headers: headers,
          updateTimestamps: updateTimestamps,
        );
    }
  }

  /// Standard save flow for client-generated IDs (original implementation).
  Future<T> _handleStandardSave(
    T item, {
    DataSavePolicy? savePolicy,
    Map<String, dynamic>? extra,
    Map<String, String>? headers,
    bool updateTimestamps = true,
  }) async {
    savePolicy ??= defaultSavePolicy;
    log.info('Saving $T with ID ${item.id} using policy ${savePolicy.name}');

    // Ensure the item has a repository reference.
    item.$setRepository(this as SynquillRepositoryBase<T>);

    // Determine if this is a create or update operation before modifying
    final isExisting = await isExistingItem(item);

    // Automatically update timestamps when saving (if enabled)
    if (updateTimestamps) {
      final now = DateTime.now();
      if (!isExisting && item.createdAt == null) {
        // For new items, set createdAt if not already set
        item.createdAt = now;
      }
      // Always update updatedAt when saving (for both new and existing items)
      item.updatedAt = now;
    }

    T resultItem;

    switch (savePolicy) {
      case DataSavePolicy.localFirst:
        log.info('Policy: localFirst. Saving $T to local database first.');

        final operation =
            isExisting ? SyncOperation.update : SyncOperation.create;

        // Atomically write local model and outbox row in a single SQLite
        // transaction, then notify RetryExecutor after commit.
        await db.transaction(() async {
          await saveToLocal(item);
          if (!localOnly) {
            await processBackgroundSync(
              item,
              operation,
              headers,
              extra,
              notify: false,
            );
          }
        });
        emitSavedChange(item, isExisting: isExisting);
        await Future<void>.microtask(() {});
        log.fine(
          'Local save for ${item.id} successful.',
        );

        if (!localOnly) {
          notifyRetryExecutorWorkAvailable();
        }

        resultItem = item;
        break;

      case DataSavePolicy.remoteFirst:
        log.info('Policy: remoteFirst. Saving $T to remote API first.');
        // Determine if this is a create or update operation before modifying
        final isExisting = await isExistingItem(item);

        if (localOnly) {
          // For local-only repositories, just perform a local save and return
          await saveToLocal(item);
          emitSavedChange(item, isExisting: isExisting);
          log.fine('Local save for ${item.id} successful '
              '(local-only repository, remoteFirst policy).');
          return item;
        }
        final operation =
            isExisting ? SyncOperation.update : SyncOperation.create;
        resultItem = await runRemoteFirstWriteTask<T>(
          execute: () => _saveToRemoteAndLocal(
            item,
            isExisting: isExisting,
            extra: extra,
            headers: headers,
          ),
          operation: operation,
          modelId: item.id,
          idempotencyKey: '${item.id}-remoteFirst-${operation.name}-${cuid()}',
          taskName: 'RemoteFirstSave-${T.toString()}-${item.id}',
          failureDescription: 'save $T ${item.id}',
        );
        break;
    }
    return resultItem;
  }

  Future<T> _saveToRemoteAndLocal(
    T item, {
    required bool isExisting,
    Map<String, dynamic>? extra,
    Map<String, String>? headers,
  }) async {
    T remoteItem;

    if (isExisting) {
      log.fine('Item ${item.id} exists, calling adapter.updateOne()');
      final T? updatedItem = await apiAdapter.updateOne(
        item,
        extra: extra,
        headers: headers,
      );
      if (updatedItem == null) {
        log.warning(
          'apiAdapter.updateOne for ${item.id} returned null. '
          'Using local item as fallback.',
        );
        remoteItem = item;
      } else {
        remoteItem = updatedItem;
      }
    } else {
      log.fine('Item ${item.id} is new, calling adapter.createOne()');
      final T? createdItem = await apiAdapter.createOne(
        item,
        extra: extra,
        headers: headers,
      );
      if (createdItem == null) {
        log.warning(
          'apiAdapter.createOne for ${item.id} returned null. '
          'Using local item as fallback.',
        );
        remoteItem = item;
      } else {
        remoteItem = createdItem;
      }
    }

    log.fine(
      'Remote save for ${item.id} successful. Updating local copy.',
    );
    // Ensure the remoteItem also has the repository set, especially if it is a
    // new instance from the adapter.
    remoteItem.$setRepository(this as SynquillRepositoryBase<T>);
    await saveToLocal(remoteItem);
    emitUpdatedChange(remoteItem);

    return remoteItem;
  }

  // ===== ID NEGOTIATION METHODS =====

  /// Handles local-first save with ID negotiation.
  Future<T> _handleLocalFirstWithIdNegotiation(
    T item, {
    Map<String, dynamic>? extra,
    Map<String, String>? headers,
    bool updateTimestamps = true,
  }) async {
    log.info('LocalFirst with ID negotiation for ${item.id}');

    // Set timestamps if needed
    if (updateTimestamps) {
      final now = DateTime.now();
      item.createdAt ??= now;
      item.updatedAt = now;
    }

    // Atomically write local model and ID-negotiation outbox row in one
    // SQLite transaction (Single-Writer Outbox).
    await db.transaction(() async {
      await saveToLocal(item);
      if (localOnly) {
        return;
      }

      final syncQueueDao = SyncQueueDao(db);
      final idempotencyKey = '${item.id}-create-${cuid()}';
      final sanitizedHeaders = sanitizeHeadersForQueue(headers);
      final encodedHeaders = sanitizedHeaders != null
          ? convert.jsonEncode(sanitizedHeaders)
          : null;
      final encodedExtra = extra != null ? convert.jsonEncode(extra) : null;
      final encodedPayload = convert.jsonEncode(item.toJson());

      final existingTaskId =
          await syncQueueDao.findPendingSyncTaskWithNegotiation(
        T.toString(),
        item.id,
        SyncOperation.create.name,
      );

      if (existingTaskId != null) {
        final existingRow = await syncQueueDao.getTaskById(existingTaskId);
        final nowMs = DateTime.now().toUtc().millisecondsSinceEpoch;
        final isActiveLease = existingRow != null &&
            existingRow['status'] == SyncStatus.processing.name &&
            ((existingRow['lease_expires_at'] as int?) ?? 0) > nowMs;

        await syncQueueDao.updateItem(
          id: existingTaskId,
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
        log.fine(
          'Updated existing ID negotiation task $existingTaskId for ${item.id}',
        );
      } else {
        final syncQueueId = await syncQueueDao.insertItemWithIdNegotiation(
          modelId: item.id,
          modelType: T.toString(),
          payload: encodedPayload,
          operation: SyncOperation.create.name,
          temporaryClientId: item.id,
          idNegotiationStatus: 'pending',
          idempotencyKey: idempotencyKey,
          headers: encodedHeaders,
          extra: encodedExtra,
        );
        log.fine('Created sync queue entry $syncQueueId with ID negotiation');
      }
    });

    emitSavedChange(item, isExisting: false);
    log.fine('Local save with temporary ID ${item.id} successful');

    if (!localOnly) {
      notifyRetryExecutorWorkAvailable();
    }

    return item;
  }

  /// Handles remote-first save with ID negotiation via [ServerIdCoordinator]
  /// without silent fallback to `localFirst` (H5).
  Future<T> _handleRemoteFirstWithIdNegotiation(
    T item, {
    Map<String, dynamic>? extra,
    Map<String, String>? headers,
    bool updateTimestamps = true,
  }) async {
    log.info('RemoteFirst with ID negotiation for ${item.id}');

    // Set timestamps if needed
    if (updateTimestamps) {
      final now = DateTime.now();
      item.createdAt ??= now;
      item.updatedAt = now;
    }

    final coordinator = ServerIdCoordinator(db, logger: log);
    return coordinator.completeRemoteFirstCreate<T>(
      repository: this as SynquillRepositoryBase<T>,
      item: item,
      extra: extra,
      headers: headers,
    );
  }
}
