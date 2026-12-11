import 'dart:async';
import 'package:drift/drift.dart';
import 'package:logging/logging.dart';
import 'package:synquill/src/core/date_time_utils.dart';
import 'package:synquill/src/core/exceptions.dart';
import 'package:synquill/src/core/model_info_registry_provider.dart';
import 'package:synquill/src/core/synquill_storage.dart';
import 'package:synquill/src/drift/drift_table_schema_helper.dart';
import 'package:synquill/src/drift/sync_queue_dao.dart';
import 'package:synquill/src/runtime/id_negotiation_service.dart';
import 'package:synquill_utils/synquill_utils.dart';

export 'package:synquill/src/core/exceptions.dart' show IdConflictException;

/// Service for resolving ID conflicts during server ID negotiation.
///
/// This service handles complex scenarios that arise when server-assigned IDs
/// conflict with existing local data or when multiple concurrent operations
/// attempt to modify the same resources.
class IdConflictResolver {
  /// The database instance.
  final GeneratedDatabase _db;

  /// Logger instance for this service
  static Logger get _log {
    try {
      return SynquillStorage.logger;
    } catch (_) {
      return Logger('IdConflictResolver');
    }
  }

  /// Maximum number of retry attempts for ID conflict resolution
  static const int maxRetryAttempts = 3;

  /// Timeout duration for ID conflict resolution operations
  @Deprecated('Unused in v1; will be removed in v2.')
  static const Duration conflictResolutionTimeout = Duration(seconds: 30);

  /// Creates a new [IdConflictResolver] instance.
  IdConflictResolver(this._db);

  /// Resolves ID conflicts that may occur during server ID negotiation.
  ///
  /// Uses a linear iterative retry loop (at most [maxRetryAttempts] retries).
  Future<String> resolveIdConflict({
    required String temporaryId,
    required String proposedServerId,
    required String modelType,
    int retryCount = 0,
    bool allowRetryDelay = true,
  }) async {
    for (var attempt = retryCount; attempt <= maxRetryAttempts; attempt++) {
      _log.info(
        'Resolving ID conflict: $temporaryId -> $proposedServerId '
        '(attempt ${attempt + 1}/${maxRetryAttempts + 1})',
      );

      // 1. Check if proposed server ID already exists locally
      if (await _idExistsLocally(proposedServerId, modelType)) {
        final collisionResult = await _handleIdCollision(
          temporaryId,
          proposedServerId,
          modelType,
          attempt,
        );
        if (collisionResult != null) {
          return collisionResult;
        }
        // Collision with temporary record: wait and continue linear loop
        if (attempt < maxRetryAttempts) {
          if (allowRetryDelay) {
            await Future.delayed(Duration(milliseconds: 50 * (attempt + 1)));
          }
          continue;
        }
        throw IdConflictException(
          'Server ID $proposedServerId conflicts with temporary local record '
          'after $maxRetryAttempts retries.',
          temporaryId: temporaryId,
          proposedServerId: proposedServerId,
          modelType: modelType,
        );
      }

      // 2. Check for concurrent operations on the same temporary ID
      if (await _hasConcurrentOperations(temporaryId, modelType)) {
        _log.warning(
          'Concurrent operations detected for $temporaryId, waiting...',
        );
        if (attempt < maxRetryAttempts) {
          if (allowRetryDelay) {
            await Future.delayed(const Duration(milliseconds: 50));
          }
          continue;
        }
        throw IdConflictException(
          'Too many concurrent operations for $temporaryId',
          temporaryId: temporaryId,
          proposedServerId: proposedServerId,
          modelType: modelType,
        );
      }

      // 3. Validate foreign key integrity before accepting server ID
      await _validateForeignKeyIntegrity(
        temporaryId,
        proposedServerId,
        modelType,
      );

      // 4. Check for deadlock potential
      if (await _hasDeadlockPotential(
        temporaryId,
        proposedServerId,
        modelType,
      )) {
        _log.warning(
          'Deadlock potential detected, using alternative strategy',
        );
        if (attempt < maxRetryAttempts) {
          if (allowRetryDelay) {
            await Future.delayed(Duration(milliseconds: 50 * (attempt + 1)));
          }
          continue;
        }
        throw IdConflictException(
          'Cannot resolve deadlock potential for ID replacement',
          temporaryId: temporaryId,
          proposedServerId: proposedServerId,
          modelType: modelType,
        );
      }

      // 5. All checks passed
      _log.info('ID conflict resolved: using server ID $proposedServerId');
      return proposedServerId;
    }

    throw IdConflictException(
      'Unable to resolve ID conflict for $temporaryId -> $proposedServerId',
      temporaryId: temporaryId,
      proposedServerId: proposedServerId,
      modelType: modelType,
    );
  }

  Future<String> _requireTableName(String modelType) async {
    final candidate = PluralizationUtils.toSnakeCasePlural(modelType);
    final schema = await DriftTableSchemaHelper.resolveTable(_db, candidate);
    if (schema == null) {
      throw StateError(
        'Table "$candidate" for model "$modelType" does not exist in database.',
      );
    }
    return schema.tableName;
  }

  /// Checks if the proposed server ID already exists locally.
  Future<bool> _idExistsLocally(String serverId, String modelType) async {
    try {
      final tableName = await _requireTableName(modelType);
      final quotedTable = DriftTableSchemaHelper.quoteIdentifier(tableName);

      final result = await _db.customSelect(
        'SELECT COUNT(*) as count FROM $quotedTable WHERE id = ?',
        variables: [Variable.withString(serverId)],
      ).getSingleOrNull();

      final count = result?.data['count'] as int? ?? 0;
      return count > 0;
    } on StateError {
      rethrow;
    } catch (e) {
      _log.warning('Error checking if ID exists locally: $e');
      return false;
    }
  }

  /// Handles ID collision scenarios. Returns the resolved ID, or `null` to
  /// signal the caller's linear retry loop to retry.
  Future<String?> _handleIdCollision(
    String temporaryId,
    String proposedServerId,
    String modelType,
    int attempt,
  ) async {
    _log.warning(
      'ID collision detected: $proposedServerId already exists locally',
    );

    // Strategy 1: Check if the existing record is actually the same
    // as our temporary record
    if (await _isSameRecord(temporaryId, proposedServerId, modelType)) {
      _log.info(
        'Collision resolved: existing record $proposedServerId is the same '
        'as temporary $temporaryId',
      );

      await _cleanupTemporaryRecord(temporaryId, modelType);
      return proposedServerId;
    }

    // Strategy 2: Check if the existing record has a temporary status
    if (await _isTemporaryRecord(proposedServerId, modelType) &&
        attempt < maxRetryAttempts) {
      _log.info(
        'Collision with temporary record $proposedServerId, '
        'waiting for resolution...',
      );
      return null;
    }

    // Strategy 3: Check if we can merge the records
    final mergeResult = await _attemptRecordMerge(
      temporaryId,
      proposedServerId,
      modelType,
    );

    if (mergeResult != null) {
      _log.info(
        'Collision resolved through record merge: using ID $mergeResult',
      );
      return mergeResult;
    }

    // Strategy 4: Keep temporary, mark as conflict
    _log.warning(
      'Cannot resolve collision for $proposedServerId, '
      'keeping temporary ID $temporaryId',
    );

    await _markAsConflicted(temporaryId, proposedServerId, modelType);

    throw IdConflictException(
      'Server ID $proposedServerId conflicts with existing local record. '
      'Kept temporary ID $temporaryId for manual resolution.',
      temporaryId: temporaryId,
      proposedServerId: proposedServerId,
      modelType: modelType,
    );
  }

  /// Checks if there are concurrent operations on the same temporary ID.
  Future<bool> _hasConcurrentOperations(
    String temporaryId,
    String modelType,
  ) async {
    try {
      final syncQueueDao = SyncQueueDao(_db);
      final pendingTasks = await syncQueueDao.getTasksForModelId(
        modelType,
        temporaryId,
      );

      // Check for multiple pending ID negotiation tasks
      final idNegotiationTasks = pendingTasks
          .where(
            (task) =>
                task['id_negotiation_status'] ==
                IdNegotiationStatus.pending.name,
          )
          .toList();

      return idNegotiationTasks.length > 1;
    } catch (e) {
      _log.warning('Error checking concurrent operations: $e');
      return false;
    }
  }

  /// Validates foreign key integrity before ID replacement.
  Future<void> _validateForeignKeyIntegrity(
    String temporaryId,
    String proposedServerId,
    String modelType,
  ) async {
    try {
      // Get all foreign key relations that reference this model type
      final foreignKeyRelations =
          ModelInfoRegistryProvider.getForeignKeyRelations(modelType);

      if (foreignKeyRelations.isEmpty) {
        _log.fine('No foreign key relations to validate for $modelType');
        return;
      }

      _log.fine(
        'Validating foreign key integrity for ${foreignKeyRelations.length} '
        'relations before ID replacement',
      );

      // Check each relation for potential conflicts
      for (final relation in foreignKeyRelations) {
        await _validateSingleForeignKeyRelation(
          relation,
          temporaryId,
          proposedServerId,
        );
      }

      _log.fine('Foreign key integrity validation completed successfully');
    } catch (e, stackTrace) {
      _log.severe(
        'Foreign key integrity validation failed for '
        '$temporaryId -> $proposedServerId',
        e,
        stackTrace,
      );
      rethrow;
    }
  }

  /// Validates a single foreign key relation.
  Future<void> _validateSingleForeignKeyRelation(
    ForeignKeyRelation relation,
    String temporaryId,
    String proposedServerId,
  ) async {
    final sourceTable = relation.sourceTable;
    final foreignKeyField = relation.fieldName;

    try {
      final schema =
          await DriftTableSchemaHelper.resolveTable(_db, sourceTable);
      if (schema == null) {
        throw StateError(
          'Foreign key source table "$sourceTable" does not exist in database.',
        );
      }
      final candidateCol = PluralizationUtils.toSnakeCase(foreignKeyField);
      if (!schema.hasColumn(candidateCol)) {
        throw StateError(
          'Foreign key column "$candidateCol" does not exist on table '
          '"${schema.tableName}".',
        );
      }
      final quotedTable =
          DriftTableSchemaHelper.quoteIdentifier(schema.tableName);
      final quotedCol = DriftTableSchemaHelper.quoteIdentifier(candidateCol);

      final conflictCount = await _db.customSelect(
        'SELECT COUNT(*) as count FROM $quotedTable WHERE $quotedCol = ?',
        variables: [Variable.withString(proposedServerId)],
      ).getSingleOrNull();

      final count = conflictCount?.data['count'] as int? ?? 0;
      if (count > 0) {
        _log.warning(
          'Foreign key conflict detected: ${schema.tableName}.$candidateCol '
          'already has references to $proposedServerId',
        );
      }
    } on StateError {
      rethrow;
    } catch (e) {
      _log.warning(
        'Failed to validate foreign key relation '
        '$sourceTable.$foreignKeyField: $e',
      );
    }
  }

  /// Checks for potential deadlock scenarios.
  Future<bool> _hasDeadlockPotential(
    String temporaryId,
    String proposedServerId,
    String modelType,
  ) async {
    try {
      // Check if there are circular dependency chains that could cause deadlock
      final cascadeRelations =
          ModelInfoRegistryProvider.getCascadeDeleteRelations(modelType);

      if (cascadeRelations.isEmpty) {
        return false;
      }

      // Simple heuristic: check if there are pending operations
      // on related models
      // that might interfere with this ID replacement
      for (final relation in cascadeRelations) {
        final relatedTasks = await SyncQueueDao(_db).getItemsByModelType(
          relation.targetType,
        );

        final pendingRelatedTasks = relatedTasks
            .where(
              (task) => task['status'] == 'pending',
            )
            .toList();

        if (pendingRelatedTasks.length > 5) {
          _log.warning(
            'High number of pending tasks for related model '
            '${relation.targetType}, potential deadlock risk',
          );
          return true;
        }
      }

      return false;
    } catch (e) {
      _log.warning('Error checking deadlock potential: $e');
      return false;
    }
  }

  /// Checks if two records represent the same entity.
  Future<bool> _isSameRecord(
    String temporaryId,
    String existingId,
    String modelType,
  ) async {
    try {
      final tableName = await _requireTableName(modelType);
      final quotedTable = DriftTableSchemaHelper.quoteIdentifier(tableName);

      final tempRecord = await _db.customSelect(
        'SELECT * FROM $quotedTable WHERE id = ?',
        variables: [Variable.withString(temporaryId)],
      ).getSingleOrNull();

      final existingRecord = await _db.customSelect(
        'SELECT * FROM $quotedTable WHERE id = ?',
        variables: [Variable.withString(existingId)],
      ).getSingleOrNull();

      if (tempRecord == null || existingRecord == null) {
        return false;
      }

      // Compare non-ID fields to see if they represent the same entity
      final tempData = Map<String, dynamic>.from(tempRecord.data);
      final existingData = Map<String, dynamic>.from(existingRecord.data);
      final idJsonKey = ModelInfoRegistryProvider.getIdJsonKey(modelType);

      // Remove ID and timestamp fields for comparison
      for (final key in [
        'id',
        idJsonKey,
        'created_at',
        'updated_at',
        'sync_status',
      ]) {
        tempData.remove(key);
        existingData.remove(key);
      }

      return _deepEquals(tempData, existingData);
    } on StateError {
      rethrow;
    } catch (e) {
      _log.warning('Error comparing records: $e');
      return false;
    }
  }

  /// Performs deep equality comparison of two maps.
  bool _deepEquals(Map<String, dynamic> map1, Map<String, dynamic> map2) {
    if (map1.length != map2.length) return false;

    for (final key in map1.keys) {
      if (!map2.containsKey(key)) return false;

      final value1 = map1[key];
      final value2 = map2[key];

      if (value1 != value2) {
        // Handle special cases like null vs empty string
        if ((value1 == null && value2 == '') ||
            (value1 == '' && value2 == null)) {
          continue;
        }
        return false;
      }
    }

    return true;
  }

  /// Cleans up a temporary record after successful collision resolution.
  Future<void> _cleanupTemporaryRecord(
    String temporaryId,
    String modelType,
  ) async {
    try {
      final tableName = await _requireTableName(modelType);
      final quotedTable = DriftTableSchemaHelper.quoteIdentifier(tableName);

      await _db.customUpdate(
        'DELETE FROM $quotedTable WHERE id = ?',
        variables: [Variable.withString(temporaryId)],
      );

      _log.fine('Cleaned up temporary record $temporaryId from $tableName');
    } on StateError {
      rethrow;
    } catch (e) {
      _log.warning('Failed to cleanup temporary record $temporaryId: $e');
    }
  }

  /// Checks if a record is marked as temporary (from concurrent operations).
  Future<bool> _isTemporaryRecord(String recordId, String modelType) async {
    try {
      final syncQueueDao = SyncQueueDao(_db);
      final pendingTasks = await syncQueueDao.getTasksForModelId(
        modelType,
        recordId,
      );

      // Check if there are any pending ID negotiation tasks for this ID
      final hasTemporaryStatus = pendingTasks.any(
        (task) =>
            task['id_negotiation_status'] == IdNegotiationStatus.pending.name ||
            task['temporary_client_id'] == recordId,
      );

      return hasTemporaryStatus;
    } catch (e) {
      _log.warning('Error checking temporary record status: $e');
      return false;
    }
  }

  /// Attempts to merge two records that have the same server ID.
  Future<String?> _attemptRecordMerge(
    String temporaryId,
    String existingId,
    String modelType,
  ) async {
    try {
      _log.fine('Attempting record merge: $temporaryId -> $existingId');

      // Get both records for comparison
      final tableName = await _requireTableName(modelType);
      final quotedTable = DriftTableSchemaHelper.quoteIdentifier(tableName);

      final tempRecord = await _db.customSelect(
        'SELECT * FROM $quotedTable WHERE id = ?',
        variables: [Variable.withString(temporaryId)],
      ).getSingleOrNull();

      final existingRecord = await _db.customSelect(
        'SELECT * FROM $quotedTable WHERE id = ?',
        variables: [Variable.withString(existingId)],
      ).getSingleOrNull();

      if (tempRecord == null || existingRecord == null) {
        _log.warning(
          'Cannot merge records: one or both records not found '
          '(temp: $temporaryId, existing: $existingId)',
        );
        return null;
      }

      _log.fine('Found both records for merge comparison');

      final tempData = tempRecord.data;
      final existingData = existingRecord.data;

      final tempCreatedAt = parseDriftDateTime(tempData['created_at']);
      final existingCreatedAt = parseDriftDateTime(existingData['created_at']);

      if (tempCreatedAt != null && existingCreatedAt != null) {
        _log.fine(
          'Comparing timestamps for merge: temp=$tempCreatedAt, '
          'existing=$existingCreatedAt',
        );

        if (tempCreatedAt.isAfter(existingCreatedAt)) {
          _log.fine(
            'Temporary record is newer, merging into existing record',
          );

          await _mergeRecordData(
            tableName,
            existingId,
            tempData,
            existingData,
            modelType,
          );

          await _cleanupTemporaryRecord(temporaryId, modelType);

          _log.fine(
            'Successfully merged records, using existing ID: $existingId',
          );
          return existingId;
        } else {
          _log.fine(
            'Records $temporaryId and $existingId cannot be merged: '
            'temporary created_at is not after existing created_at',
          );
        }
      } else {
        _log.warning(
          'Cannot compare timestamps for merge: '
          'temp=$tempCreatedAt, existing=$existingCreatedAt',
        );
      }

      return null;
    } on StateError {
      rethrow;
    } catch (e) {
      _log.warning('Error attempting record merge: $e');
      return null;
    }
  }

  /// Merges data from temporary record into existing record.
  Future<void> _mergeRecordData(
    String tableName,
    String targetId,
    Map<String, dynamic> tempData,
    Map<String, dynamic> existingData,
    String modelType,
  ) async {
    try {
      final schema =
          await DriftTableSchemaHelper.resolveTable(_db, tableName);
      if (schema == null) {
        throw StateError('Table "$tableName" does not exist in database.');
      }
      final quotedTable =
          DriftTableSchemaHelper.quoteIdentifier(schema.tableName);
      final idJsonKey = ModelInfoRegistryProvider.getIdJsonKey(modelType);

      final updateFields = <String>[];
      final updateValues = <Variable>[];

      for (final entry in tempData.entries) {
        final key = entry.key;
        final value = entry.value;

        // Skip ID and system fields (do not overwrite updated_at with an older
        // value from tempData).
        if (key == 'id' ||
            key == idJsonKey ||
            key == 'created_at' ||
            key == 'updated_at' ||
            key == 'sync_status') {
          continue;
        }

        if (value != null && value != existingData[key]) {
          if (!schema.hasColumn(key)) continue;
          final quotedCol = DriftTableSchemaHelper.quoteIdentifier(key);
          updateFields.add('$quotedCol = ?');
          updateValues.add(_toTypedVariable(value));
        }
      }

      if (updateFields.isNotEmpty) {
        if (schema.hasColumn('updated_at')) {
          final now = DateTime.now().toUtc();
          final existingUpdatedAt =
              parseDriftDateTime(existingData['updated_at']);
          final monotonicUpdatedAt = existingUpdatedAt != null &&
                  existingUpdatedAt.isAfter(now)
              ? existingUpdatedAt
              : now;
          updateFields.add(
            '${DriftTableSchemaHelper.quoteIdentifier('updated_at')} = ?',
          );
          updateValues.add(Variable.withDateTime(monotonicUpdatedAt));
        }

        updateValues.add(Variable.withString(targetId));

        await _db.customUpdate(
          'UPDATE $quotedTable SET ${updateFields.join(', ')} WHERE id = ?',
          variables: updateValues,
        );

        _log.info('Merged temporary data into existing record $targetId');
      }
    } catch (e) {
      _log.warning('Error merging record data: $e');
      rethrow;
    }
  }

  Variable _toTypedVariable(Object value) {
    if (value is int) return Variable.withInt(value);
    if (value is double) return Variable.withReal(value);
    if (value is bool) return Variable.withBool(value);
    if (value is DateTime) return Variable.withDateTime(value);
    if (value is Uint8List) return Variable.withBlob(value);
    return Variable.withString(value.toString());
  }

  /// Marks a record as conflicted for later manual resolution.
  Future<void> _markAsConflicted(
    String temporaryId,
    String proposedServerId,
    String modelType,
  ) async {
    try {
      // Update sync queue to mark conflict
      final syncQueueDao = SyncQueueDao(_db);
      final pendingTasks = await syncQueueDao.getTasksForModelId(
        modelType,
        temporaryId,
      );

      for (final task in pendingTasks) {
        final taskId = task['id'] as int;
        await syncQueueDao.updateItem(
          id: taskId,
          idNegotiationStatus: IdNegotiationStatus.conflict.name,
          lastError: 'ID conflict: server assigned $proposedServerId '
              'but it already exists locally',
        );
      }

      _log.warning(
        'Marked $temporaryId as conflicted due to server ID collision '
        'with $proposedServerId',
      );
    } catch (e) {
      _log.warning('Error marking record as conflicted: $e');
      // Non-critical error, continue operation
    }
  }
}
