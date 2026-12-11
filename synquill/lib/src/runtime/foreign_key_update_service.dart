import 'dart:async';
import 'package:drift/drift.dart';
import 'package:logging/logging.dart';
import 'package:synquill/src/core/model_info_registry_provider.dart';
import 'package:synquill/src/core/synquill_storage.dart';
import 'package:synquill/src/drift/drift_table_schema_helper.dart';
import 'package:synquill_utils/synquill_utils.dart';

/// Function type for getting column name using DAO's getColumnForField method
@Deprecated('Unused in v1; will be removed in v2.')
typedef GetColumnForFieldFunction = String? Function(
  String tableName,
  String fieldName,
);

/// Service for updating foreign key references when model IDs change.
///
/// This service handles the complex task of updating all foreign key references
/// in related models when a primary model's ID changes, typically during
/// server ID negotiation for models with server-generated IDs.
class ForeignKeyUpdateService {
  /// The database instance.
  final GeneratedDatabase _db;

  /// Function to get table info for proper column name resolution
  final Set<TableInfo<Table, dynamic>>? Function(String tableName)
      _getTableInfo;

  /// Logger instance for this service
  static Logger get _log {
    try {
      return SynquillStorage.logger;
    } catch (_) {
      return Logger('ForeignKeyUpdateService');
    }
  }

  /// Creates a new [ForeignKeyUpdateService] instance.
  ForeignKeyUpdateService(
    this._db,
    this._getTableInfo,
  );

  /// Updates all foreign key references when a model's ID changes.
  ///
  /// This method finds all foreign key fields that reference the changed model
  /// and updates them to point to the new ID. This is typically called during
  /// server ID negotiation when a temporary ID is replaced with a server ID.
  ///
  /// Important: This method should be called within a database transaction
  /// to ensure consistency. Errors are rethrown so the enclosing transaction
  /// rolls back atomically.
  ///
  /// - [oldId]: The old ID that was changed
  /// - [newId]: The new ID assigned by the server
  /// - [modelType]: The type of model whose ID was changed
  Future<void> updateForeignKeyReferences(
    String oldId,
    String newId,
    String modelType,
  ) async {
    try {
      // Get all foreign key relations that reference this model type
      final foreignKeyRelations =
          ModelInfoRegistryProvider.getForeignKeyRelations(modelType);

      // Deduplicate relations to avoid multiple updates to the same field
      final deduplicatedRelations = <ForeignKeyRelation>[];
      final seenRelations = <String>{};

      for (final relation in foreignKeyRelations) {
        final key = '${relation.sourceTable}.${relation.fieldName}';
        if (!seenRelations.contains(key)) {
          deduplicatedRelations.add(relation);
          seenRelations.add(key);
        }
      }

      if (deduplicatedRelations.isEmpty) {
        _log.fine('No foreign key relations found for $modelType');
        return;
      }

      _log.info(
        'Updating ${deduplicatedRelations.length} foreign key references '
        'for $modelType: $oldId -> $newId',
      );

      // Update each foreign key reference
      for (final relation in deduplicatedRelations) {
        await _updateSingleForeignKeyReference(
          relation,
          oldId,
          newId,
          modelType,
        );
      }

      _log.info(
        'Completed foreign key reference updates for $modelType',
      );
    } catch (e, stackTrace) {
      _log.severe(
        'Error updating foreign key references for '
        '$modelType: $oldId -> $newId',
        e,
        stackTrace,
      );
      rethrow;
    }
  }

  /// Updates a single foreign key reference using validated schema identifiers.
  Future<void> _updateSingleForeignKeyReference(
    ForeignKeyRelation relation,
    String oldId,
    String newId,
    String modelType,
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

      // Resolve column via Drift table info when available, falling back to
      // snake_case / exact field name validated against schema allowlist.
      final tableInfos = _getTableInfo(sourceTable);
      String candidateColumn = PluralizationUtils.toSnakeCase(foreignKeyField);
      if (tableInfos != null && tableInfos.isNotEmpty) {
        final table = tableInfos.first;
        final col = table.columnsByName[foreignKeyField] ??
            table.columnsByName[candidateColumn];
        if (col != null) {
          candidateColumn = col.$name;
        }
      }

      if (!schema.hasColumn(candidateColumn)) {
        throw StateError(
          'Foreign key column "$candidateColumn" does not exist on table '
          '"${schema.tableName}".',
        );
      }

      final quotedTable =
          DriftTableSchemaHelper.quoteIdentifier(schema.tableName);
      final quotedCol = DriftTableSchemaHelper.quoteIdentifier(candidateColumn);

      final updateCount = await _db.customUpdate(
        'UPDATE $quotedTable SET $quotedCol = ? WHERE $quotedCol = ?',
        variables: [
          Variable.withString(newId),
          Variable.withString(oldId),
        ],
        updates: tableInfos,
        updateKind: UpdateKind.update,
      );

      _log.fine(
        'Updated $updateCount foreign key references in '
        '${schema.tableName}.$candidateColumn: $oldId -> $newId',
      );
    } catch (e, stackTrace) {
      _log.warning(
        'Failed to update foreign key reference '
        '$sourceTable.$foreignKeyField: $oldId -> $newId',
        e,
        stackTrace,
      );
      rethrow;
    }
  }
}
