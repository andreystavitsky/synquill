import 'dart:async';
import 'dart:convert' as convert;
import 'package:drift/drift.dart';
import 'package:logging/logging.dart';
import 'package:synquill/src/core/date_time_utils.dart';
import 'package:synquill/src/core/repository_mixins/repository_types.dart';
import 'package:synquill/src/core/sync_status.dart';
import 'package:synquill/src/core/synquill_storage.dart';
import 'package:synquill/src/drift/drift_table_schema_helper.dart';
import 'package:synquill/src/runtime/foreign_key_update_service.dart';
import 'package:synquill/src/runtime/id_negotiation_service.dart';
import 'package:synquill_utils/synquill_utils.dart';

/// Data Access Object for managing sync queue items.
///
/// This DAO provides methods for querying and manipulating sync queue items
/// in the database. It works with any database that includes the
/// [SyncQueueItems] table.
///
/// Note: This is a base implementation that works without generated files.
/// Client applications may extend this with more specific generated methods.
class SyncQueueDao {
  /// The database instance.
  final GeneratedDatabase _db;

  /// Cache for table name to table mapping for performance optimization.
  /// Maps table name (e.g., 'users') to the corresponding Drift table.
  final Map<String, TableInfo<Table, dynamic>> _tableCache = {};

  /// Whether the table cache has been initialized.
  bool _cacheInitialized = false;

  /// Logger instance for this DAO
  static Logger get _log {
    try {
      return SynquillStorage.logger;
    } catch (_) {
      return Logger('SyncQueueDao');
    }
  }

  /// Creates a new [SyncQueueDao] instance.
  SyncQueueDao(this._db);

  /// Initializes the table cache by mapping table names to their tables.
  ///
  /// This method builds a cache of table names to Drift table instances
  /// for efficient table lookups during sync status updates.
  void _initializeTableCache() {
    if (_cacheInitialized) return;

    try {
      _tableCache.clear();

      for (final table in _db.allTables) {
        final tableName = table.actualTableName;

        // Skip sync_queue_items table as it's not a model table
        if (tableName == 'sync_queue_items') continue;

        // Cache table directly by its name
        _tableCache[tableName] = table;
      }

      _cacheInitialized = true;
      _log.fine(
        'Table cache initialized with ${_tableCache.length} model tables',
      );
    } catch (e, stack) {
      _log.warning('Failed to initialize table cache', e, stack);
      // Don't prevent DAO from working if cache initialization fails
    }
  }

  /// Gets a cached table for the given table name.
  ///
  /// Returns null if the table is not found or not cached.
  TableInfo<Table, dynamic>? _getCachedTable(String tableName) {
    if (!_cacheInitialized) {
      _initializeTableCache();
    }
    return _tableCache[tableName];
  }

  /// Retrieves all items from the sync queue.
  /// Returns raw data as `Map<String, dynamic>` since generated types
  /// are not available in the library.
  Future<List<Map<String, dynamic>>> getAllItems() async {
    final results = await _db
        .customSelect(
          'SELECT * FROM sync_queue_items ORDER BY created_at ASC',
        )
        .get();
    return results.map((row) => row.data).toList();
  }

  /// Gets items by model type.
  Future<List<Map<String, dynamic>>> getItemsByModelType(
    String modelType,
  ) async {
    final results = await _db.customSelect(
      'SELECT * FROM sync_queue_items WHERE model_type = ?',
      variables: [Variable.withString(modelType)],
    ).get();
    return results.map((row) => row.data).toList();
  }

  /// Reclaims expired leases (`status = 'processing'` with
  /// `lease_expires_at IS NULL OR lease_expires_at <= nowMs`) back to
  /// `'pending'` and recomputes model `sync_status` for each recovered row.
  Future<int> reclaimExpiredLeases(int nowMs) async {
    return _db.transaction(() async {
      final expiredRows = await _db.customSelect(
        'SELECT DISTINCT model_type, model_id FROM sync_queue_items '
        'WHERE status = ? '
        'AND (lease_expires_at IS NULL OR lease_expires_at <= ?)',
        variables: [
          Variable.withString(SyncStatus.processing.name),
          Variable.withInt(nowMs),
        ],
      ).get();

      if (expiredRows.isEmpty) return 0;

      final reclaimed = await _db.customUpdate(
        'UPDATE sync_queue_items '
        'SET status = ?, lease_expires_at = NULL '
        'WHERE status = ? '
        'AND (lease_expires_at IS NULL OR lease_expires_at <= ?)',
        variables: [
          Variable.withString(SyncStatus.pending.name),
          Variable.withString(SyncStatus.processing.name),
          Variable.withInt(nowMs),
        ],
      );

      for (final row in expiredRows) {
        await _recomputeModelSyncStatus(
          row.read<String>('model_type'),
          row.read<String>('model_id'),
        );
      }
      return reclaimed;
    });
  }

  /// Retrieves all sync queue items that are due for processing.
  ///
  /// Reads only `status = 'pending'` items whose `next_retry_at` is null or
  /// `<= now`, without prematurely claiming leases.
  Future<List<Map<String, dynamic>>> getDueTasks({DateTime? now}) async {
    final effectiveNow = (now ?? DateTime.now()).toUtc();
    final results = await _db.customSelect(
      'SELECT * FROM sync_queue_items '
      'WHERE status = ? AND (next_retry_at IS NULL OR next_retry_at <= ?) '
      'ORDER BY created_at ASC, id ASC',
      variables: [
        Variable.withString(SyncStatus.pending.name),
        Variable.withDateTime(effectiveNow),
      ],
    ).get();
    return results.map((row) => row.data).toList();
  }

  /// Returns `'$modelType::$modelId'` (and `'$modelType::$temporaryClientId'`
  /// when distinct) for every `create` task in `sync_queue_items` that has
  /// not completed (`status IN ('pending', 'processing', 'dead')`).
  Future<Set<String>> getUnsyncedCreateKeys() async {
    final rows = await _db.customSelect(
      'SELECT model_type, model_id, temporary_client_id '
      'FROM sync_queue_items '
      'WHERE op = ? AND status IN (?, ?, ?)',
      variables: [
        Variable.withString(SyncOperation.create.name),
        Variable.withString(SyncStatus.pending.name),
        Variable.withString(SyncStatus.processing.name),
        Variable.withString(SyncStatus.dead.name),
      ],
    ).get();
    final keys = <String>{};
    for (final row in rows) {
      final modelType = row.read<String>('model_type');
      final modelId = row.read<String>('model_id');
      keys.add('$modelType::$modelId');
      final tempId = row.readNullable<String>('temporary_client_id');
      if (tempId != null && tempId.isNotEmpty && tempId != modelId) {
        keys.add('$modelType::$tempId');
      }
    }
    return keys;
  }

  /// Returns all `delete` tasks in `sync_queue_items` that have not completed
  /// (`status IN ('pending', 'processing', 'dead')`), keyed by task `id`.
  Future<Map<int, Map<String, dynamic>>> getUnsyncedDeleteTasks() async {
    final rows = await _db.customSelect(
      'SELECT id, model_type, model_id, payload '
      'FROM sync_queue_items '
      'WHERE op = ? AND status IN (?, ?, ?)',
      variables: [
        Variable.withString(SyncOperation.delete.name),
        Variable.withString(SyncStatus.pending.name),
        Variable.withString(SyncStatus.processing.name),
        Variable.withString(SyncStatus.dead.name),
      ],
    ).get();
    return {
      for (final row in rows) row.read<int>('id'): row.data,
    };
  }

  /// Purges obsolete `status = 'dead'` `create` rows for `(modelType, modelId)`
  /// (and optional [temporaryClientId]) once a record is confirmed created or
  /// updated on the server, so stale dead rows never keep children blocked.
  Future<void> purgeDeadCreateTasks(
    String modelType,
    String modelId, {
    String? temporaryClientId,
  }) async {
    if (temporaryClientId != null &&
        temporaryClientId.isNotEmpty &&
        temporaryClientId != modelId) {
      await _db.customUpdate(
        'DELETE FROM sync_queue_items '
        'WHERE model_type = ? AND op = ? AND status = ? '
        'AND (model_id = ? OR model_id = ? OR temporary_client_id = ? '
        'OR temporary_client_id = ?)',
        variables: [
          Variable.withString(modelType),
          Variable.withString(SyncOperation.create.name),
          Variable.withString(SyncStatus.dead.name),
          Variable.withString(modelId),
          Variable.withString(temporaryClientId),
          Variable.withString(modelId),
          Variable.withString(temporaryClientId),
        ],
      );
      return;
    }

    await _db.customUpdate(
      'DELETE FROM sync_queue_items '
      'WHERE model_type = ? AND op = ? AND status = ? '
      'AND (model_id = ? OR temporary_client_id = ?)',
      variables: [
        Variable.withString(modelType),
        Variable.withString(SyncOperation.create.name),
        Variable.withString(SyncStatus.dead.name),
        Variable.withString(modelId),
        Variable.withString(modelId),
      ],
    );
  }

  /// Atomically claims a single `'pending'` task for processing by setting
  /// `status = 'processing'` and `lease_expires_at`, then re-reads the fresh
  /// row from SQLite. Returns `null` if the task was already claimed or
  /// deleted.
  Future<Map<String, dynamic>?> claimTaskForProcessing(
    int taskId, {
    required Duration leaseDuration,
  }) async {
    return _db.transaction(() async {
      final leaseExpiresAtMs = DateTime.now().toUtc().millisecondsSinceEpoch +
          leaseDuration.inMilliseconds;
      final updated = await _db.customUpdate(
        'UPDATE sync_queue_items '
        'SET status = ?, lease_expires_at = ? '
        'WHERE id = ? AND status = ?',
        variables: [
          Variable.withString(SyncStatus.processing.name),
          Variable.withInt(leaseExpiresAtMs),
          Variable.withInt(taskId),
          Variable.withString(SyncStatus.pending.name),
        ],
      );
      if (updated == 0) return null;

      final row = await getTaskById(taskId);
      if (row == null) return null;

      await _recomputeModelSyncStatus(
        row['model_type'] as String,
        row['model_id'] as String,
      );
      return row;
    });
  }

  /// Completes a claimed task using Compare-And-Swap on
  /// `(id, status = 'processing', lease_expires_at =
  /// expectedLeaseExpiresAtMs)`.
  ///
  /// Returns `true` (`needsRerun`) when a newer local mutation arrived while
  /// this task was in flight and the row was reset to `'pending'` for rerun.
  Future<bool> completeTaskIfRevisionMatches(
    int id,
    int expectedRevision,
    int expectedLeaseExpiresAtMs, {
    bool isCreate = false,
    String? assignedServerId,
    String idJsonKey = 'id',
  }) async {
    return _db.transaction(() async {
      final row = await getTaskById(id);
      if (row == null ||
          row['status'] != SyncStatus.processing.name ||
          row['lease_expires_at'] != expectedLeaseExpiresAtMs) {
        return false;
      }

      final currentRevision = row['revision'] as int? ?? 1;
      final currentOp = row['op'] as String;
      final modelType = row['model_type'] as String;
      final modelId = row['model_id'] as String;

      // Branch 1: exact revision match and not a CREATE converted to DELETE.
      if (currentRevision == expectedRevision &&
          (!isCreate || currentOp != SyncOperation.delete.name)) {
        await _db.customUpdate(
          'DELETE FROM sync_queue_items '
          'WHERE id = ? AND status = ? AND lease_expires_at = ? '
          'AND revision = ?',
          variables: [
            Variable.withInt(id),
            Variable.withString(SyncStatus.processing.name),
            Variable.withInt(expectedLeaseExpiresAtMs),
            Variable.withInt(expectedRevision),
          ],
        );
        if (isCreate || currentOp != SyncOperation.delete.name) {
          await purgeDeadCreateTasks(
            modelType,
            assignedServerId ?? modelId,
            temporaryClientId: modelId,
          );
        }
        await _recomputeModelSyncStatus(
          modelType,
          assignedServerId ?? modelId,
        );
        return false;
      }

      // Helper to update payload[idJsonKey] when assignedServerId is provided.
      String updatedPayload = row['payload'] as String;
      if (assignedServerId != null) {
        try {
          final decoded = convert.jsonDecode(updatedPayload);
          if (decoded is Map<String, dynamic>) {
            decoded[idJsonKey] = assignedServerId;
            updatedPayload = convert.jsonEncode(decoded);
          }
        } catch (_) {
          // Leave payload as-is if it cannot be decoded as a JSON object.
        }
      }

      // Branch 2: non-CREATE with newer revision -> release lease for rerun.
      if (!isCreate && currentRevision != expectedRevision) {
        await _db.customUpdate(
          'UPDATE sync_queue_items '
          'SET status = ?, lease_expires_at = NULL '
          'WHERE id = ? AND status = ? AND lease_expires_at = ?',
          variables: [
            Variable.withString(SyncStatus.pending.name),
            Variable.withInt(id),
            Variable.withString(SyncStatus.processing.name),
            Variable.withInt(expectedLeaseExpiresAtMs),
          ],
        );
        if (currentOp != SyncOperation.delete.name) {
          await purgeDeadCreateTasks(modelType, modelId);
        }
        await _recomputeModelSyncStatus(modelType, modelId);
        return true;
      }

      // Branch 3: CREATE with newer save(V2) -> convert to UPDATE + rerun.
      if (isCreate &&
          currentOp == SyncOperation.create.name &&
          currentRevision != expectedRevision) {
        final targetModelId = assignedServerId ?? modelId;
        await _db.customUpdate(
          'UPDATE sync_queue_items '
          'SET op = ?, status = ?, lease_expires_at = NULL, '
          'model_id = ?, payload = ?, id_negotiation_status = ? '
          'WHERE id = ? AND status = ? AND lease_expires_at = ?',
          variables: [
            Variable.withString(SyncOperation.update.name),
            Variable.withString(SyncStatus.pending.name),
            Variable.withString(targetModelId),
            Variable.withString(updatedPayload),
            Variable.withString(IdNegotiationStatus.completed.name),
            Variable.withInt(id),
            Variable.withString(SyncStatus.processing.name),
            Variable.withInt(expectedLeaseExpiresAtMs),
          ],
        );
        await purgeDeadCreateTasks(
          modelType,
          targetModelId,
          temporaryClientId: modelId,
        );
        await _recomputeModelSyncStatus(modelType, targetModelId);
        return true;
      }

      // Branch 4: CREATE converted in-place to DELETE during flight -> rerun.
      final targetModelId = assignedServerId ?? modelId;
      await _db.customUpdate(
        'UPDATE sync_queue_items '
        'SET status = ?, lease_expires_at = NULL, '
        'model_id = ?, payload = ?, id_negotiation_status = ? '
        'WHERE id = ? AND status = ? AND lease_expires_at = ?',
        variables: [
          Variable.withString(SyncStatus.pending.name),
          Variable.withString(targetModelId),
          Variable.withString(updatedPayload),
          Variable.withString(IdNegotiationStatus.completed.name),
          Variable.withInt(id),
          Variable.withString(SyncStatus.processing.name),
          Variable.withInt(expectedLeaseExpiresAtMs),
        ],
      );
      await purgeDeadCreateTasks(
        modelType,
        targetModelId,
        temporaryClientId: modelId,
      );
      await _recomputeModelSyncStatus(modelType, targetModelId);
      return true;
    });
  }

  /// Handles a failed claimed task using CAS on
  /// `(id, status = 'processing', lease_expires_at =
  /// expectedLeaseExpiresAtMs)`.
  ///
  /// If a newer revision was saved while V1 failed, only releases the lease
  /// back to `'pending'` without incrementing `attempt_count`, without
  /// `next_retry_at`, and without marking V2 `'dead'`, returning `true`.
  Future<bool> failTaskIfRevisionMatches(
    int id,
    int expectedRevision,
    int expectedLeaseExpiresAtMs, {
    required bool markDead,
    required String lastError,
    DateTime? nextRetryAt,
    int? attemptCount,
  }) async {
    return _db.transaction(() async {
      final row = await getTaskById(id);
      if (row == null ||
          row['status'] != SyncStatus.processing.name ||
          row['lease_expires_at'] != expectedLeaseExpiresAtMs) {
        return false;
      }

      final currentRevision = row['revision'] as int? ?? 1;
      final modelType = row['model_type'] as String;
      final modelId = row['model_id'] as String;

      if (currentRevision != expectedRevision) {
        await _db.customUpdate(
          'UPDATE sync_queue_items '
          'SET status = ?, lease_expires_at = NULL '
          'WHERE id = ? AND status = ? AND lease_expires_at = ?',
          variables: [
            Variable.withString(SyncStatus.pending.name),
            Variable.withInt(id),
            Variable.withString(SyncStatus.processing.name),
            Variable.withInt(expectedLeaseExpiresAtMs),
          ],
        );
        await _recomputeModelSyncStatus(modelType, modelId);
        return true;
      }

      if (markDead) {
        await _db.customUpdate(
          'UPDATE sync_queue_items '
          'SET status = ?, lease_expires_at = NULL, last_error = ?, '
          'attempt_count = COALESCE(?, attempt_count) '
          'WHERE id = ? AND status = ? AND lease_expires_at = ?',
          variables: [
            Variable.withString(SyncStatus.dead.name),
            Variable.withString(lastError),
            attemptCount != null
                ? Variable.withInt(attemptCount)
                : const Variable(null),
            Variable.withInt(id),
            Variable.withString(SyncStatus.processing.name),
            Variable.withInt(expectedLeaseExpiresAtMs),
          ],
        );
      } else {
        await _db.customUpdate(
          'UPDATE sync_queue_items '
          'SET status = ?, lease_expires_at = NULL, last_error = ?, '
          'next_retry_at = ?, attempt_count = COALESCE(?, attempt_count) '
          'WHERE id = ? AND status = ? AND lease_expires_at = ?',
          variables: [
            Variable.withString(SyncStatus.pending.name),
            Variable.withString(lastError),
            nextRetryAt != null
                ? Variable.withDateTime(nextRetryAt.toUtc())
                : const Variable(null),
            attemptCount != null
                ? Variable.withInt(attemptCount)
                : const Variable(null),
            Variable.withInt(id),
            Variable.withString(SyncStatus.processing.name),
            Variable.withInt(expectedLeaseExpiresAtMs),
          ],
        );
      }

      await _recomputeModelSyncStatus(modelType, modelId);
      return false;
    });
  }

  /// Releases a claimed lease back to `'pending'` without incrementing
  /// `attempt_count` (used for D4 HTTP 401 auth-pause and stale-epoch retry).
  Future<bool> releaseLeaseToPendingIfRevisionMatches(
    int id,
    int expectedRevision,
    int expectedLeaseExpiresAtMs, {
    String? lastError,
    DateTime? nextRetryAt,
  }) async {
    return _db.transaction(() async {
      final row = await getTaskById(id);
      if (row == null ||
          row['status'] != SyncStatus.processing.name ||
          row['lease_expires_at'] != expectedLeaseExpiresAtMs) {
        return false;
      }

      final currentRevision = row['revision'] as int? ?? 1;
      final modelType = row['model_type'] as String;
      final modelId = row['model_id'] as String;

      if (currentRevision != expectedRevision) {
        await _db.customUpdate(
          'UPDATE sync_queue_items '
          'SET status = ?, lease_expires_at = NULL '
          'WHERE id = ? AND status = ? AND lease_expires_at = ?',
          variables: [
            Variable.withString(SyncStatus.pending.name),
            Variable.withInt(id),
            Variable.withString(SyncStatus.processing.name),
            Variable.withInt(expectedLeaseExpiresAtMs),
          ],
        );
        await _recomputeModelSyncStatus(modelType, modelId);
        return true;
      }

      await _db.customUpdate(
        'UPDATE sync_queue_items '
        'SET status = ?, lease_expires_at = NULL, '
        'last_error = COALESCE(?, last_error), next_retry_at = ? '
        'WHERE id = ? AND status = ? AND lease_expires_at = ?',
        variables: [
          Variable.withString(SyncStatus.pending.name),
          lastError != null
              ? Variable.withString(lastError)
              : const Variable(null),
          nextRetryAt != null
              ? Variable.withDateTime(nextRetryAt.toUtc())
              : const Variable(null),
          Variable.withInt(id),
          Variable.withString(SyncStatus.processing.name),
          Variable.withInt(expectedLeaseExpiresAtMs),
        ],
      );
      await _recomputeModelSyncStatus(modelType, modelId);
      return false;
    });
  }

  /// Type-safe alias for [getItemById], used by `ServerIdCoordinator` and
  /// `RetryExecutor`.
  Future<Map<String, dynamic>?> getTaskById(int id) => getItemById(id);

  /// Parses a Drift-stored timestamp column from a sync queue row.
  DateTime? parseTimestamp(Object? value) => parseDriftDateTime(value);

  /// Retrieves a specific sync queue item by its [id].
  /// Returns `null` if no item with the given [id] is found.
  Future<Map<String, dynamic>?> getItemById(int id) async {
    final results = await _db.customSelect(
      'SELECT * FROM sync_queue_items WHERE id = ?',
      variables: [Variable.withInt(id)],
    ).get();
    return results.isNotEmpty ? results.first.data : null;
  }

  /// Inserts a new item into the sync queue.
  /// Returns the `id` of the newly inserted item.
  ///
  /// For models using server-generated IDs, use [insertItemWithIdNegotiation]
  /// instead.
  Future<int> insertItem({
    required String modelType,
    required String modelId,
    required String payload, // Should be JSON string
    required String operation, // 'create', 'update', 'delete'
    int attemptCount = 0,
    String? lastError,
    DateTime? nextRetryAt,
    String? idempotencyKey,
    String status = 'pending',
    String? headers, // JSON string of headers
    String? extra, // JSON string of extra parameters
  }) async {
    // Use the enhanced method with default values for backward compatibility
    return insertItemWithIdNegotiation(
      modelType: modelType,
      modelId: modelId,
      payload: payload,
      operation: operation,
      temporaryClientId: null, // No temporary ID for standard client IDs
      idNegotiationStatus:
          IdNegotiationStatus.completed.name, // Already complete for client IDs
      attemptCount: attemptCount,
      lastError: lastError,
      nextRetryAt: nextRetryAt,
      idempotencyKey: idempotencyKey,
      status: status,
      headers: headers,
      extra: extra,
    );
  }

  /// Updates an existing item in the sync queue.
  /// Returns the number of rows affected (usually 1 if successful).
  ///
  /// Note: This method only updates the sync queue item. To update the
  /// model's syncStatus, use specific methods like markTaskAsDead() or
  /// updateTaskRetry().
  Future<int> updateItem({
    required int id,
    String? modelType,
    String? payload,
    String? operation,
    int? attemptCount,
    String? lastError,
    bool clearLastError = false,
    DateTime? nextRetryAt,
    bool clearNextRetryAt = false,
    String? idempotencyKey,
    String? status, // Added status
    String? headers, // JSON string of headers
    bool clearHeaders = false,
    String? extra, // JSON string of extra parameters
    bool clearExtra = false,
    String? idNegotiationStatus, // Added ID negotiation status
    bool incrementRevision = false,
    bool clearLeaseExpiresAt = false,
  }) async {
    final updates = <String>[];
    final variables = <Variable>[];

    if (modelType != null) {
      updates.add('model_type = ?');
      variables.add(Variable.withString(modelType));
    }
    if (payload != null) {
      updates.add('payload = ?');
      variables.add(Variable.withString(payload));
    }
    if (operation != null) {
      updates.add('op = ?');
      variables.add(Variable.withString(operation));
    }
    if (attemptCount != null) {
      updates.add('attempt_count = ?');
      variables.add(Variable.withInt(attemptCount));
    }
    if (clearLastError) {
      updates.add('last_error = ?');
      variables.add(const Variable(null));
    } else if (lastError != null) {
      updates.add('last_error = ?');
      variables.add(Variable.withString(lastError));
    }
    if (clearNextRetryAt) {
      updates.add('next_retry_at = ?');
      variables.add(const Variable(null));
    } else if (nextRetryAt != null) {
      updates.add('next_retry_at = ?');
      variables.add(Variable.withDateTime(nextRetryAt.toUtc()));
    }
    if (idempotencyKey != null) {
      updates.add('idempotency_key = ?');
      variables.add(Variable.withString(idempotencyKey));
    }
    if (status != null) {
      updates.add('status = ?');
      variables.add(Variable.withString(status));
    }
    if (clearHeaders) {
      updates.add('headers = ?');
      variables.add(const Variable(null));
    } else if (headers != null) {
      updates.add('headers = ?');
      variables.add(Variable.withString(headers));
    }
    if (clearExtra) {
      updates.add('extra = ?');
      variables.add(const Variable(null));
    } else if (extra != null) {
      updates.add('extra = ?');
      variables.add(Variable.withString(extra));
    }
    if (idNegotiationStatus != null) {
      updates.add('id_negotiation_status = ?');
      variables.add(Variable.withString(idNegotiationStatus));
    }
    if (clearLeaseExpiresAt) {
      updates.add('lease_expires_at = NULL');
    }
    if (incrementRevision) {
      updates.add('revision = revision + 1');
    }

    if (updates.isEmpty) {
      return 0; // No updates to perform
    }

    variables.add(Variable.withInt(id)); // For the WHERE clause

    final result = await _db.customUpdate(
      'UPDATE sync_queue_items SET ${updates.join(', ')} WHERE id = ?',
      variables: variables,
    );

    return result;
  }

  /// Deletes a specific sync queue item by its [id].
  /// Returns the number of rows affected (usually 1 if successful).
  Future<int> deleteTask(int id) async {
    return _db.transaction(() async {
      // Get task info before deletion to update model's syncStatus
      final task = await getItemById(id);

      final result = await _db.customUpdate(
        'DELETE FROM sync_queue_items WHERE id = ?',
        variables: [Variable.withInt(id)],
      );

      if (task != null && result > 0) {
        final modelType = task['model_type'] as String;
        final modelId = task['model_id'] as String;
        await _recomputeModelSyncStatus(modelType, modelId);
      }

      return result;
    });
  }

  /// Deletes all sync queue tasks in a single atomic SQL statement.
  ///
  /// Unlike [deleteTask], this method does NOT update the [SyncStatus] of
  /// individual models. It is intended for bulk-obliteration scenarios
  /// (e.g., [SynquillStorage.obliterateLocalStorage]) where all model data
  /// is deleted immediately afterward, making per-row status updates
  /// unnecessary and wasteful.
  ///
  /// Returns the number of rows deleted.
  Future<int> deleteAllTasks() async {
    final result = await _db.customUpdate(
      'DELETE FROM sync_queue_items',
      variables: [],
    );
    _log.fine('deleteAllTasks: removed $result sync queue entries');
    return result;
  }

  /// Returns the set of model IDs that have at least one non-dead pending
  /// sync operation for the given [modelType].
  ///
  /// Uses a single `SELECT DISTINCT` query — O(1) queries regardless of
  /// the number of models — intended to replace per-item [getTasksForModelId]
  /// calls in bulk-filtering scenarios.
  Future<Set<String>> getModelIdsWithPendingOps(String modelType) async {
    final results = await _db.customSelect(
      'SELECT DISTINCT model_id FROM sync_queue_items '
      'WHERE model_type = ? AND status != ?',
      variables: [
        Variable.withString(modelType),
        Variable.withString(SyncStatus.dead.name),
      ],
    ).get();
    return results.map((r) => r.read<String>('model_id')).toSet();
  }

  /// Marks a task as 'dead' and records the final error.
  /// This prevents the task from being retried indefinitely.
  Future<int> markTaskAsDead(
    int id,
    String error, {
    String? idNegotiationStatus,
  }) async {
    return _db.transaction(() async {
      // Get task info to update model's syncStatus
      final task = await getItemById(id);

      final result = await updateItem(
        id: id,
        status: SyncStatus.dead.name, // Set status to 'dead'
        lastError: error,
        clearLeaseExpiresAt: true,
        idNegotiationStatus: idNegotiationStatus,
      );

      // Update the model's syncStatus to reflect remaining queue items
      if (task != null && result > 0) {
        final modelType = task['model_type'] as String;
        final modelId = task['model_id'] as String;
        await _recomputeModelSyncStatus(modelType, modelId);
      }

      return result;
    });
  }

  /// Updates a task's retry information.
  Future<int> updateTaskRetry(
    int id,
    DateTime nextRetryAt,
    int attemptCount,
    String lastError,
  ) async {
    return _db.transaction(() async {
      // Get task info to update model's syncStatus
      final task = await getItemById(id);

      final result = await updateItem(
        id: id,
        nextRetryAt: nextRetryAt,
        attemptCount: attemptCount,
        lastError: lastError,
        status: SyncStatus.pending.name, // Ensure status is pending for retry
        clearLeaseExpiresAt: true,
      );

      if (task != null && result > 0) {
        final modelType = task['model_type'] as String;
        final modelId = task['model_id'] as String;
        await _recomputeModelSyncStatus(modelType, modelId);
      }

      return result;
    });
  }

  /// Finds sync queue tasks for a specific model type and model ID.
  ///
  /// This is useful to check if there are pending sync operations
  /// for a specific item (e.g., before deleting it locally).
  Future<List<Map<String, dynamic>>> getTasksForModelId(
    String modelType,
    String modelId,
  ) async {
    final results = await _db.customSelect(
      'SELECT * FROM sync_queue_items WHERE model_type = ? AND '
      'model_id = ? AND status != ?',
      variables: [
        Variable.withString(modelType),
        Variable.withString(modelId),
        Variable.withString(SyncStatus.dead.name), // Exclude dead tasks
      ],
    ).get();
    return results.map((row) => row.data).toList();
  }

  /// Deletes all pending sync tasks for a specific model type and model ID.
  ///
  /// This is useful when an item is deleted locally - we should cancel
  /// any pending CREATE/UPDATE operations for that item.
  /// Returns the number of tasks deleted.
  Future<int> deleteTasksForModelId(String modelType, String modelId) async {
    final result = await _db.customUpdate(
      'DELETE FROM sync_queue_items WHERE model_type = ? AND '
      'model_id = ? AND status != ?',
      variables: [
        Variable.withString(modelType),
        Variable.withString(modelId),
        Variable.withString(SyncStatus.dead.name), // Exclude dead tasks
      ],
    );

    if (result > 0) {
      await _recomputeModelSyncStatus(modelType, modelId);
    }

    return result;
  }

  /// Deletes specific types of operations for a model ID.
  ///
  /// This allows more granular control - for example, deleting only
  /// CREATE and UPDATE operations but keeping DELETE operations.
  Future<int> deleteTasksForModelIdAndOperations(
    String modelType,
    String modelId,
    List<String> operations,
  ) async {
    if (operations.isEmpty) return 0;

    final placeholders = operations.map((_) => '?').join(', ');
    final variables = [
      Variable.withString(modelType),
      Variable.withString(modelId),
      Variable.withString(SyncStatus.dead.name), // Exclude dead tasks
      ...operations.map((op) => Variable.withString(op)),
    ];

    final result = await _db.customUpdate(
      'DELETE FROM sync_queue_items '
      'WHERE model_type = ? AND model_id = ? AND status != ? AND '
      'op IN ($placeholders)',
      variables: variables,
    );

    if (result > 0) {
      await _recomputeModelSyncStatus(modelType, modelId);
    }

    return result;
  }

  /// Find the latest pending sync queue item for a specific model operation.
  ///
  /// This is useful when we want to update an existing sync queue item
  /// instead of creating a new one, for example when the same item is
  /// updated multiple times while offline.
  /// Returns the queue item ID if found, null otherwise.
  Future<int?> findPendingSyncTask(
    String modelType,
    String modelId,
    String operation,
  ) async {
    final results = await _db.customSelect(
      'SELECT id FROM sync_queue_items WHERE model_type = ? AND '
      'model_id = ? AND op = ? AND status != ? '
      'ORDER BY created_at DESC LIMIT 1',
      variables: [
        Variable.withString(modelType),
        Variable.withString(modelId),
        Variable.withString(operation),
        Variable.withString(SyncStatus.dead.name), // Exclude dead tasks
      ],
    ).get();

    return results.isNotEmpty ? results.first.data['id'] as int : null;
  }

  /// Checks if a specific operation exists for a model in the sync queue.
  ///
  /// Returns true if there's a pending operation of the specified type
  /// for the given model.
  Future<bool> hasOperationForModel(
    String modelType,
    String modelId,
    String operation,
  ) async {
    final results = await _db.customSelect(
      'SELECT 1 FROM sync_queue_items WHERE model_type = ? AND '
      'model_id = ? AND op = ? AND status != ? LIMIT 1',
      variables: [
        Variable.withString(modelType),
        Variable.withString(modelId),
        Variable.withString(operation),
        Variable.withString(SyncStatus.dead.name), // Exclude dead tasks
      ],
    ).get();

    return results.isNotEmpty;
  }

  /// Find a pending sync task that's undergoing ID negotiation.
  ///
  /// This is specifically for models with server-generated IDs that may
  /// have pending negotiations. Returns the task ID if found.
  Future<int?> findPendingSyncTaskWithNegotiation(
    String modelType,
    String modelId,
    String operation,
  ) async {
    final results = await _db.customSelect(
      'SELECT id FROM sync_queue_items WHERE model_type = ? AND '
      'model_id = ? AND op = ? AND status != ? AND '
      'id_negotiation_status IN (?, ?) '
      'ORDER BY created_at DESC LIMIT 1',
      variables: [
        Variable.withString(modelType),
        Variable.withString(modelId),
        Variable.withString(operation),
        Variable.withString(SyncStatus.dead.name),
        Variable.withString(IdNegotiationStatus.pending.name),
        Variable.withString(IdNegotiationStatus.inprogress.name),
      ],
    ).get();

    return results.isNotEmpty ? results.first.data['id'] as int : null;
  }

  /// Smart delete logic for handling model deletion based on sync queue state.
  ///
  /// Logic:
  /// - If CREATE exists: just delete the CREATE record
  ///   (model never existed in API)
  /// - If UPDATE exists: delete UPDATE and create DELETE (model exists in API)
  /// - If DELETE already exists: do nothing
  /// - Otherwise: create DELETE (model exists in API)
  ///
  /// Returns a map with information about what action was taken:
  /// - 'action':
  /// 'removed_create' |
  /// 'replaced_update_with_delete' |
  /// 'created_delete' |
  /// 'delete_already_exists'
  /// - 'deleted_records': number of records deleted
  /// - 'created_delete_id': ID of newly created delete record (if any)
  Future<Map<String, dynamic>> handleModelDeletion({
    required String modelType,
    required String modelId,
    required String payload,
    String? idempotencyKey,
    bool scheduleDelete = false,
    String? headers,
    String? extra,
  }) async {
    return _db.transaction(() async {
      // Purge stale 'dead' rows for this model so an old dead DELETE never
      // blocks scheduling a fresh DELETE.
      await _db.customUpdate(
        'DELETE FROM sync_queue_items '
        'WHERE model_type = ? AND model_id = ? AND status = ?',
        variables: [
          Variable.withString(modelType),
          Variable.withString(modelId),
          Variable.withString(SyncStatus.dead.name),
        ],
      );

      // Check active (status != 'dead') operations for this model.
      final existingTasks = await getTasksForModelId(modelType, modelId);

      Map<String, dynamic>? createTask;
      bool hasUpdate = false;
      bool hasDelete = false;

      for (final task in existingTasks) {
        final operation = task['op'] as String;
        switch (operation) {
          case 'create':
            createTask = task;
            break;
          case 'update':
            hasUpdate = true;
            break;
          case 'delete':
            hasDelete = true;
            break;
        }
      }

      if (hasDelete) {
        // Active DELETE already exists, do nothing.
        return {
          'action': 'delete_already_exists',
          'deleted_records': 0,
          'created_delete_id': null,
        };
      }

      if (createTask != null) {
        final createStatus = createTask['status'] as String?;
        if (createStatus == SyncStatus.processing.name) {
          // Active CREATE is currently in flight (active lease): convert it
          // in-place to a deferred DELETE with revision + 1 while preserving
          // status='processing' and lease_expires_at so
          // completeTaskIfRevisionMatches will schedule DELETE once POST ends.
          final createId = createTask['id'] as int;
          await _db.customUpdate(
            'UPDATE sync_queue_items '
            'SET op = ?, payload = ?, revision = revision + 1, '
            'temporary_client_id = NULL, attempt_count = 0, '
            'next_retry_at = NULL, last_error = NULL, '
            'headers = COALESCE(?, headers), extra = COALESCE(?, extra), '
            'idempotency_key = COALESCE(?, idempotency_key) '
            'WHERE id = ?',
            variables: [
              Variable.withString(SyncOperation.delete.name),
              Variable.withString(payload),
              headers != null
                  ? Variable.withString(headers)
                  : const Variable(null),
              extra != null
                  ? Variable.withString(extra)
                  : const Variable(null),
              idempotencyKey != null
                  ? Variable.withString(idempotencyKey)
                  : const Variable(null),
              Variable.withInt(createId),
            ],
          );
          await _recomputeModelSyncStatus(modelType, modelId);
          return {
            'action': 'converted_processing_create_to_delete',
            'deleted_records': 0,
            'created_delete_id': createId,
          };
        }

        // Pending CREATE (never sent to API): remove CREATE & UPDATE rows.
        final deletedCount = await deleteTasksForModelIdAndOperations(
          modelType,
          modelId,
          [
            SyncOperation.create.name,
            SyncOperation.update.name,
          ],
        );
        return {
          'action': 'removed_create',
          'deleted_records': deletedCount,
          'created_delete_id': null,
        };
      }

      if (hasUpdate) {
        // Model exists in API with pending updates, replace with DELETE
        final deletedCount = await deleteTasksForModelIdAndOperations(
          modelType,
          modelId,
          [SyncOperation.update.name],
        );

        if (scheduleDelete) {
          // Create DELETE operation
          final deleteId = await insertItem(
            modelType: modelType,
            modelId: modelId,
            payload: payload,
            operation: SyncOperation.delete.name,
            idempotencyKey: idempotencyKey,
            headers: headers,
            extra: extra,
          );

          return {
            'action': 'replaced_update_with_delete',
            'deleted_records': deletedCount,
            'created_delete_id': deleteId,
          };
        }

        return {
          'action': 'cleared_update',
          'deleted_records': deletedCount,
          'created_delete_id': null,
        };
      }

      if (scheduleDelete) {
        // No pending operations, model exists in API, create DELETE
        final deleteId = await insertItem(
          modelType: modelType,
          modelId: modelId,
          payload: payload,
          operation: SyncOperation.delete.name,
          idempotencyKey: idempotencyKey,
          headers: headers,
          extra: extra,
        );

        return {
          'action': 'created_delete',
          'deleted_records': 0,
          'created_delete_id': deleteId,
        };
      }

      return {
        'action': 'cleared_no_operations',
        'deleted_records': 0,
        'created_delete_id': null,
      };
    });
  }

  /// Converts model type to table name using naming convention.
  ///
  /// Converts CamelCase model names to snake_case table names with plural form.
  /// Example: User -> users, TodoItem -> todo_items, Category -> categories
  String modelTypeToTableName(String modelType) {
    // Use proper pluralization first
    final pluralSnakeCase = PluralizationUtils.toSnakeCasePlural(modelType);

    // Remove leading underscore if present
    return pluralSnakeCase.startsWith('_')
        ? pluralSnakeCase.substring(1)
        : pluralSnakeCase;
  }

  /// Recomputes and persists the aggregated `sync_status` for
  /// `(modelType, modelId)` using strict priority:
  /// `dead > processing > pending > synced`.
  Future<void> recomputeModelSyncStatus(
    String modelType,
    String modelId,
  ) =>
      _recomputeModelSyncStatus(modelType, modelId);

  Future<void> _recomputeModelSyncStatus(
    String modelType,
    String modelId,
  ) async {
    final rows = await _db.customSelect(
      'SELECT status, COUNT(1) AS cnt FROM sync_queue_items '
      'WHERE model_type = ? AND model_id = ? GROUP BY status',
      variables: [
        Variable.withString(modelType),
        Variable.withString(modelId),
      ],
    ).get();

    final statuses = <String>{};
    for (final row in rows) {
      if ((row.read<int>('cnt')) > 0) {
        statuses.add(row.read<String>('status'));
      }
    }

    final String computed;
    if (statuses.contains(SyncStatus.dead.name)) {
      computed = SyncStatus.dead.name;
    } else if (statuses.contains(SyncStatus.processing.name)) {
      computed = SyncStatus.processing.name;
    } else if (statuses.contains(SyncStatus.pending.name)) {
      computed = SyncStatus.pending.name;
    } else {
      computed = SyncStatus.synced.name;
    }

    await updateModelSyncStatus(modelType, modelId, computed);
  }

  /// Updates the syncStatus field in the model table.
  ///
  /// Uses [DriftTableSchemaHelper] to validate table and column identifiers
  /// before executing SQL. Safely skips the update if the table does not exist
  /// (e.g., in minimal test databases).
  Future<void> updateModelSyncStatus(
    String modelType,
    String modelId,
    String syncStatus,
  ) async {
    final tableName = modelTypeToTableName(modelType);
    try {
      final schema = await DriftTableSchemaHelper.resolveTable(_db, tableName);
      if (schema == null ||
          !schema.hasColumn('sync_status') ||
          !schema.hasColumn('id')) {
        _log.fine(
          'Skipping syncStatus update: table "$tableName" or required columns '
          'not found for $modelType ($modelId)',
        );
        return;
      }

      final modelTable = _getCachedTable(schema.tableName);
      final quotedTable =
          DriftTableSchemaHelper.quoteIdentifier(schema.tableName);

      await _db.customUpdate(
        'UPDATE $quotedTable SET sync_status = ? WHERE id = ?',
        variables: [
          Variable.withString(syncStatus),
          Variable.withString(modelId),
        ],
        updates: modelTable != null ? {modelTable} : null,
        updateKind: modelTable != null ? UpdateKind.update : null,
      );
    } catch (e, stack) {
      _log.severe(
        'Failed to update syncStatus for $modelType with ID $modelId '
        'to $syncStatus',
        e,
        stack,
      );
    }
  }

  // ===== ID NEGOTIATION METHODS =====

  /// Inserts an item with temporary ID tracking for server-generated IDs.
  /// This enhanced version supports ID negotiation for models that use
  /// server-generated IDs.
  Future<int> insertItemWithIdNegotiation({
    required String modelType,
    required String modelId,
    required String payload,
    required String operation,
    String? temporaryClientId,
    String idNegotiationStatus = 'completed',
    int attemptCount = 0,
    String? lastError,
    DateTime? nextRetryAt,
    String? idempotencyKey,
    String status = 'pending',
    String? headers,
    String? extra,
  }) async {
    return _db.transaction(() async {
      final itemId = await _db.customInsert(
        '''
        INSERT INTO sync_queue_items (
          model_type, model_id, payload, op, temporary_client_id, 
          id_negotiation_status, attempt_count, last_error, 
          next_retry_at, idempotency_key, status, created_at, headers, extra
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        ''',
        variables: [
          Variable.withString(modelType),
          Variable.withString(modelId),
          Variable.withString(payload),
          Variable.withString(operation),
          temporaryClientId != null
              ? Variable.withString(temporaryClientId)
              : const Variable(null),
          Variable.withString(idNegotiationStatus),
          Variable.withInt(attemptCount),
          lastError != null
              ? Variable.withString(lastError)
              : const Variable(null),
          nextRetryAt != null
              ? Variable.withDateTime(nextRetryAt)
              : const Variable(null),
          idempotencyKey != null
              ? Variable.withString(idempotencyKey)
              : const Variable(null),
          Variable.withString(status),
          Variable.withDateTime(DateTime.now().toUtc()),
          headers != null ? Variable.withString(headers) : const Variable(null),
          extra != null ? Variable.withString(extra) : const Variable(null),
        ],
      );

      // Update the model's syncStatus to reflect the new sync queue entry
      await _recomputeModelSyncStatus(modelType, modelId);

      return itemId;
    });
  }

  /// Updates all references to an old ID with a new ID after server ID
  /// negotiation.
  /// This method must update:
  /// 1. The sync queue item's modelId
  /// 2. The model table record's ID
  /// 3. All foreign key references in related models
  /// 4. Mark ID negotiation as complete
  Future<void> replaceIdEverywhere({
    required int taskId,
    required String oldId,
    required String newId,
    required String modelType,
  }) async {
    await _db.transaction(() async {
      // 1. Update the sync queue item
      await _db.customUpdate(
        '''
        UPDATE sync_queue_items 
        SET model_id = ?, id_negotiation_status = ?
        WHERE id = ?
        ''',
        variables: [
          Variable.withString(newId),
          Variable.withString(IdNegotiationStatus.completed.name),
          Variable.withInt(taskId),
        ],
      );

      // 2. Update the model table record
      final tableName = modelTypeToTableName(modelType);
      final schema = await DriftTableSchemaHelper.requireTableAndColumns(
        _db,
        tableName,
        ['id'],
      );
      final quotedTable =
          DriftTableSchemaHelper.quoteIdentifier(schema.tableName);
      final modelTable = _getCachedTable(schema.tableName);

      await _db.customUpdate(
        'UPDATE $quotedTable SET id = ? WHERE id = ?',
        variables: [
          Variable.withString(newId),
          Variable.withString(oldId),
        ],
        updates: modelTable != null ? {modelTable} : null,
        updateKind: modelTable != null ? UpdateKind.update : null,
      );

      // 3. Update foreign key references using dedicated service
      final foreignKeyService = ForeignKeyUpdateService(_db, _tryGetTable);
      await foreignKeyService.updateForeignKeyReferences(
        oldId,
        newId,
        modelType,
      );

      // 4. Update pending payloads referencing the old ID
      await _db.customUpdate(
        '''
        UPDATE sync_queue_items
        SET payload = REPLACE(payload, ?, ?)
        WHERE payload LIKE ?
        ''',
        variables: [
          Variable.withString(oldId),
          Variable.withString(newId),
          Variable.withString('%$oldId%'),
        ],
      );

      _log.info(
        'Replaced ID $oldId with $newId for $modelType in task $taskId',
      );
    });
  }

  /// Gets all sync queue items that are pending ID negotiation.
  Future<List<Map<String, dynamic>>> getPendingIdNegotiationItems() async {
    final results = await _db.customSelect(
      '''
      SELECT * FROM sync_queue_items 
      WHERE id_negotiation_status = ?
      ORDER BY created_at ASC
      ''',
      variables: [
        Variable.withString(IdNegotiationStatus.pending.name),
      ],
    ).get();
    return results.map((row) => row.data).toList();
  }

  /// Marks an ID negotiation as failed.
  Future<void> markIdNegotiationAsFailed({
    required int taskId,
    required String error,
  }) async {
    await _db.customUpdate(
      '''
      UPDATE sync_queue_items 
      SET id_negotiation_status = ?, last_error = ?
      WHERE id = ?
      ''',
      variables: [
        Variable.withString(IdNegotiationStatus.failed.name),
        Variable.withString(error),
        Variable.withInt(taskId),
      ],
    );
  }

  /// Gets all temporary IDs that need to be replaced for a given model type.
  Future<List<Map<String, dynamic>>> getTemporaryIds(String modelType) async {
    final results = await _db.customSelect(
      '''
      SELECT model_id, temporary_client_id, id
      FROM sync_queue_items 
      WHERE model_type = ? AND temporary_client_id IS NOT NULL
      AND id_negotiation_status = ?
      ''',
      variables: [
        Variable.withString(modelType),
        Variable.withString(IdNegotiationStatus.pending.name),
      ],
    ).get();
    return results.map((row) => row.data).toList();
  }

  /// Tries to get table info for a given table name.
  ///
  /// This method attempts to find the Drift table for the given table name
  /// to enable proper change tracking and reactive updates.
  /// Returns null if the table is not found.
  Set<TableInfo<Table, dynamic>>? _tryGetTable(String tableName) {
    try {
      final table = _getCachedTable(tableName);
      return table != null ? {table} : null;
    } catch (e) {
      _log.fine('Could not get table info for $tableName: $e');
      return null;
    }
  }
}
