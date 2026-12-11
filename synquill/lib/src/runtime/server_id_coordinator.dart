// ignore_for_file: invalid_use_of_protected_member
import 'dart:convert' as convert;

import 'package:cuid2/cuid2.dart';
import 'package:drift/drift.dart';
import 'package:logging/logging.dart';
import 'package:synquill/src/core/model_info_registry_provider.dart';
import 'package:synquill/src/core/repository_mixins/repository_server_id_mixin.dart';
import 'package:synquill/src/core/repository_mixins/repository_types.dart';
import 'package:synquill/src/core/sync_status.dart';
import 'package:synquill/src/core/synquill_data_model.dart';
import 'package:synquill/src/core/synquill_repository.dart';
import 'package:synquill/src/drift/drift_table_schema_helper.dart';
import 'package:synquill/src/drift/sync_queue_dao.dart';
import 'package:synquill/src/runtime/foreign_key_update_service.dart';
import 'package:synquill/src/runtime/id_conflict_resolver.dart';
import 'package:synquill/src/runtime/id_negotiation_service.dart';
import 'package:synquill_utils/synquill_utils.dart';

/// Result of [ServerIdCoordinator.completeQueuedCreate].
class QueuedCreateResult {
  /// Whether this worker still owned the lease and applied the completion.
  final bool applied;

  /// Whether `RetryExecutor` should schedule a follow-up pass.
  final bool needsRerun;

  /// The final resolved server ID, if applied.
  final String? resolvedServerId;

  /// Whether the ID changed from `temporaryId` to `resolvedServerId`.
  final bool idChanged;

  /// Creates a [QueuedCreateResult].
  const QueuedCreateResult({
    required this.applied,
    required this.needsRerun,
    this.resolvedServerId,
    this.idChanged = false,
  });
}

/// Coordinates atomic server-ID negotiation for both queued (`localFirst`) and
/// direct (`remoteFirst`) creates.
class ServerIdCoordinator {
  final GeneratedDatabase _db;
  final SyncQueueDao _syncQueueDao;
  final Logger _log;

  /// Creates a [ServerIdCoordinator] bound to [_db].
  ServerIdCoordinator(
    this._db, {
    SyncQueueDao? syncQueueDao,
    Logger? logger,
  })  : _syncQueueDao = syncQueueDao ?? SyncQueueDao(_db),
        _log = logger ?? Logger('ServerIdCoordinator');

  /// Completes a queued `localFirst` `CREATE` in a single SQLite transaction.
  ///
  /// Verifies lease ownership (`status == 'processing' && lease_expires_at ==
  /// expectedLeaseExpiresAtMs`), branches on `op == 'delete'`,
  /// `op == 'create' && revision > expectedRevision` (with `UNIQUE`
  /// coalescing), or `op == 'create' && revision == expectedRevision`, and
  /// synchronously records `tempId -> serverId` in [IdNegotiationService]
  /// after commit and before emitting `RepositoryChange.idChanged`.
  Future<QueuedCreateResult> completeQueuedCreate({
    required SynquillRepositoryBase<SynquillDataModel<dynamic>> repository,
    required int taskId,
    required String temporaryId,
    required SynquillDataModel<dynamic> serverItem,
    required String modelType,
    required int expectedRevision,
    required int expectedLeaseExpiresAtMs,
  }) async {
    var deletedDuringFlight = false;
    SynquillDataModel<dynamic> emittedItem = serverItem;

    final result = await _db.transaction(() async {
      final row = await _syncQueueDao.getTaskById(taskId);
      if (row == null ||
          row['status'] != SyncStatus.processing.name ||
          row['lease_expires_at'] != expectedLeaseExpiresAtMs) {
        return const QueuedCreateResult(applied: false, needsRerun: false);
      }

      final currentOp = row['op'] as String;
      final currentRevision = row['revision'] as int? ?? 1;
      final idJsonKey = ModelInfoRegistryProvider.getIdJsonKey(modelType);
      final proposedServerId = serverItem.id;

      // Branch 1: user deleted the model locally while POST was in flight.
      if (currentOp == SyncOperation.delete.name) {
        deletedDuringFlight = true;
        final deletePayload = convert.jsonEncode({idJsonKey: proposedServerId});
        await _db.customUpdate(
          'UPDATE sync_queue_items '
          'SET model_id = ?, payload = ?, status = ?, '
          'lease_expires_at = NULL, temporary_client_id = NULL, '
          'id_negotiation_status = ? '
          'WHERE id = ? AND status = ? AND lease_expires_at = ?',
          variables: [
            Variable.withString(proposedServerId),
            Variable.withString(deletePayload),
            Variable.withString(SyncStatus.pending.name),
            Variable.withString(IdNegotiationStatus.completed.name),
            Variable.withInt(taskId),
            Variable.withString(SyncStatus.processing.name),
            Variable.withInt(expectedLeaseExpiresAtMs),
          ],
        );
        await _syncQueueDao.purgeDeadCreateTasks(
          modelType,
          proposedServerId,
          temporaryClientId: temporaryId,
        );
        return QueuedCreateResult(
          applied: true,
          needsRerun: true,
          resolvedServerId: proposedServerId,
          idChanged: proposedServerId != temporaryId,
        );
      }

      // Resolve any ID conflict if server assigned a different ID.
      var resolvedServerId = proposedServerId;
      if (proposedServerId != temporaryId) {
        final existingWithServerId = await repository.fetchFromLocal(
          proposedServerId,
        );
        if (existingWithServerId != null) {
          final conflictResolver = IdConflictResolver(_db);
          resolvedServerId = await conflictResolver.resolveIdConflict(
            temporaryId: temporaryId,
            proposedServerId: proposedServerId,
            modelType: modelType,
            allowRetryDelay: false,
          );
        }

        // Rename local PK tempId -> resolvedServerId.
        final tableName = _syncQueueDao.modelTypeToTableName(modelType);
        final schema = await DriftTableSchemaHelper.requireTableAndColumns(
          _db,
          tableName,
          ['id'],
        );
        final quotedTable =
            DriftTableSchemaHelper.quoteIdentifier(schema.tableName);
        final modelTable = _findTable(schema.tableName);

        await _db.customUpdate(
          'UPDATE $quotedTable SET id = ? WHERE id = ?',
          variables: [
            Variable.withString(resolvedServerId),
            Variable.withString(temporaryId),
          ],
          updates: modelTable != null ? {modelTable} : null,
          updateKind: modelTable != null ? UpdateKind.update : null,
        );

        // Cascade update child FKs in local tables.
        final fkService = ForeignKeyUpdateService(_db, _tryGetTableSet);
        await fkService.updateForeignKeyReferences(
          temporaryId,
          resolvedServerId,
          modelType,
        );

        // Rewrite FK references in active child sync queue payloads.
        await _rewriteChildQueuePayloads(
          parentModelType: modelType,
          oldId: temporaryId,
          newId: resolvedServerId,
        );
      }

      // Branch 2: user saved V2 locally while POST V1 was in flight.
      if (currentOp == SyncOperation.create.name &&
          currentRevision > expectedRevision) {
        // Keep local V2 fields; do NOT overwrite with stale serverItem from V1.
        final updatedPayload = _rewritePayloadId(
          row['payload'] as String,
          idJsonKey,
          resolvedServerId,
        );

        // UNIQUE coalescing: check if a non-dead UPDATE already exists for
        // (modelType, resolvedServerId, 'update').
        final existingUpdateId = await _syncQueueDao.findPendingSyncTask(
          modelType,
          resolvedServerId,
          SyncOperation.update.name,
        );

        if (existingUpdateId != null && existingUpdateId != taskId) {
          await _db.customUpdate(
            'UPDATE sync_queue_items '
            'SET payload = ?, status = ?, lease_expires_at = NULL, '
            'revision = revision + 1, id_negotiation_status = ? '
            'WHERE id = ?',
            variables: [
              Variable.withString(updatedPayload),
              Variable.withString(SyncStatus.pending.name),
              Variable.withString(IdNegotiationStatus.completed.name),
              Variable.withInt(existingUpdateId),
            ],
          );
          await _db.customUpdate(
            'DELETE FROM sync_queue_items WHERE id = ?',
            variables: [Variable.withInt(taskId)],
          );
        } else {
          await _db.customUpdate(
            'UPDATE sync_queue_items '
            'SET op = ?, model_id = ?, payload = ?, status = ?, '
            'lease_expires_at = NULL, temporary_client_id = NULL, '
            'id_negotiation_status = ? '
            'WHERE id = ? AND status = ? AND lease_expires_at = ?',
            variables: [
              Variable.withString(SyncOperation.update.name),
              Variable.withString(resolvedServerId),
              Variable.withString(updatedPayload),
              Variable.withString(SyncStatus.pending.name),
              Variable.withString(IdNegotiationStatus.completed.name),
              Variable.withInt(taskId),
              Variable.withString(SyncStatus.processing.name),
              Variable.withInt(expectedLeaseExpiresAtMs),
            ],
          );
        }

        await _syncQueueDao.purgeDeadCreateTasks(
          modelType,
          resolvedServerId,
          temporaryClientId: temporaryId,
        );
        await _syncQueueDao.recomputeModelSyncStatus(
          modelType,
          resolvedServerId,
        );

        final localV2 = await repository.fetchFromLocal(resolvedServerId);
        if (localV2 != null) {
          emittedItem = localV2;
        }

        return QueuedCreateResult(
          applied: true,
          needsRerun: true,
          resolvedServerId: resolvedServerId,
          idChanged: resolvedServerId != temporaryId,
        );
      }

      // Branch 3: exact revision match — merge server fields and complete row.
      if (resolvedServerId == serverItem.id) {
        await repository.saveToLocal(serverItem);
        emittedItem = serverItem;
      } else {
        final localAfterResolve =
            await repository.fetchFromLocal(resolvedServerId);
        if (localAfterResolve != null) {
          emittedItem = localAfterResolve;
        }
      }

      final needsRerun = await _syncQueueDao.completeTaskIfRevisionMatches(
        taskId,
        expectedRevision,
        expectedLeaseExpiresAtMs,
        isCreate: true,
        assignedServerId: resolvedServerId,
        idJsonKey: idJsonKey,
      );

      return QueuedCreateResult(
        applied: true,
        needsRerun: needsRerun,
        resolvedServerId: resolvedServerId,
        idChanged: resolvedServerId != temporaryId,
      );
    });

    // Post-commit: always mark negotiation completed in IdNegotiationService
    // (even when serverId == temporaryId), and synchronously record
    // tempId -> serverId BEFORE emitting RepositoryChange.idChanged.
    if (result.applied && result.resolvedServerId != null) {
      if (repository is RepositoryServerIdMixin) {
        (repository as RepositoryServerIdMixin).completeIdNegotiation(
          temporaryId,
          result.resolvedServerId!,
        );
      }
      if (result.idChanged) {
        IdNegotiationService.recordTemporaryIdMapping(
          temporaryId,
          result.resolvedServerId!,
        );
        if (!deletedDuringFlight) {
          repository.emitIdChangedChange(
            emittedItem,
            temporaryId,
            result.resolvedServerId!,
          );
        }
      }
    }

    return result;
  }

  /// Executes a `remoteFirst` create with server-ID negotiation via
  /// `runRemoteFirstWriteTask` without silent fallback to `localFirst` (H5).
  Future<T> completeRemoteFirstCreate<T extends SynquillDataModel<T>>({
    required SynquillRepositoryBase<T> repository,
    required T item,
    Map<String, dynamic>? extra,
    Map<String, String>? headers,
  }) async {
    final temporaryId = item.id;
    final serverItem = await repository.runRemoteFirstWriteTask<T>(
      execute: () async {
        final created = await repository.apiAdapter.createOne(
          item,
          extra: extra,
          headers: headers,
        );
        return created ?? item;
      },
      operation: SyncOperation.create,
      modelId: temporaryId,
      idempotencyKey: '$temporaryId-remoteFirst-create-${cuid()}',
      taskName: 'RemoteFirstCreate-${T.toString()}-$temporaryId',
      failureDescription: 'create $T $temporaryId',
    );

    serverItem.$setRepository(repository);
    await repository.saveToLocal(serverItem);

    if (repository is RepositoryServerIdMixin) {
      (repository as RepositoryServerIdMixin).completeIdNegotiation(
        temporaryId,
        serverItem.id,
      );
    }

    if (serverItem.id != temporaryId) {
      IdNegotiationService.recordTemporaryIdMapping(
        temporaryId,
        serverItem.id,
      );
      repository.emitChange(RepositoryChange<T>.created(serverItem));
      repository.emitIdChangedChange(serverItem, temporaryId, serverItem.id);
    } else {
      repository.emitChange(RepositoryChange<T>.created(serverItem));
    }

    return serverItem;
  }

  Future<void> _rewriteChildQueuePayloads({
    required String parentModelType,
    required String oldId,
    required String newId,
  }) async {
    final fkRelations =
        ModelInfoRegistryProvider.getForeignKeyRelations(parentModelType);
    if (fkRelations.isEmpty) return;

    for (final relation in fkRelations) {
      final candidateKeys = <String>[
        if (relation.jsonKey.isNotEmpty) relation.jsonKey,
        relation.fieldName,
        PluralizationUtils.toSnakeCase(relation.fieldName),
      ];

      final rows = relation.sourceModelType.isNotEmpty
          ? await _db.customSelect(
              'SELECT id, payload FROM sync_queue_items '
              'WHERE model_type = ? AND status != ?',
              variables: [
                Variable.withString(relation.sourceModelType),
                Variable.withString(SyncStatus.dead.name),
              ],
            ).get()
          : await _db.customSelect(
              'SELECT id, payload FROM sync_queue_items '
              'WHERE status != ? AND payload LIKE ?',
              variables: [
                Variable.withString(SyncStatus.dead.name),
                Variable.withString('%$oldId%'),
              ],
            ).get();

      for (final row in rows) {
        final rowId = row.read<int>('id');
        final payloadStr = row.read<String>('payload');
        try {
          final decoded = convert.jsonDecode(payloadStr);
          if (decoded is! Map<String, dynamic>) continue;
          var modified = false;
          for (final key in candidateKeys) {
            if (decoded[key] == oldId) {
              decoded[key] = newId;
              modified = true;
            }
          }
          if (modified) {
            await _db.customUpdate(
              'UPDATE sync_queue_items '
              'SET payload = ?, revision = revision + 1 WHERE id = ?',
              variables: [
                Variable.withString(convert.jsonEncode(decoded)),
                Variable.withInt(rowId),
              ],
            );
          }
        } catch (e) {
          _log.fine('Skipping payload rewrite for queue item $rowId: $e');
        }
      }
    }
  }

  String _rewritePayloadId(String payloadStr, String idJsonKey, String newId) {
    try {
      final decoded = convert.jsonDecode(payloadStr);
      if (decoded is Map<String, dynamic>) {
        decoded[idJsonKey] = newId;
        return convert.jsonEncode(decoded);
      }
    } catch (_) {
      // Leave payload unchanged if it cannot be decoded.
    }
    return payloadStr;
  }

  TableInfo<Table, dynamic>? _findTable(String tableName) {
    for (final table in _db.allTables) {
      if (table.actualTableName == tableName) {
        return table;
      }
    }
    return null;
  }

  Set<TableInfo<Table, dynamic>>? _tryGetTableSet(String tableName) {
    final table = _findTable(tableName);
    return table != null ? {table} : null;
  }
}
