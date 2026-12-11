import 'package:drift/drift.dart';

/// Validated SQLite table schema metadata resolved from Drift or
/// `sqlite_master`.
class ValidatedTableSchema {
  /// The validated table name.
  final String tableName;

  /// The set of valid column names for [tableName].
  final Set<String> columns;

  /// Creates a [ValidatedTableSchema].
  const ValidatedTableSchema({
    required this.tableName,
    required this.columns,
  });

  /// Returns `true` if [columnName] is a valid column in this table.
  bool hasColumn(String columnName) => columns.contains(columnName);
}

/// Internal helper that validates SQLite table and column identifiers against
/// an allowlist from [GeneratedDatabase.allTables], with a cached fallback to
/// `sqlite_master` + `PRAGMA table_info(...)` for test databases whose
/// `allTables` is empty.
class DriftTableSchemaHelper {
  static final Expando<Map<String, ValidatedTableSchema?>> _cache =
      Expando<Map<String, ValidatedTableSchema?>>('DriftTableSchemaHelper');

  /// Quotes a SQLite identifier safely using double quotes.
  static String quoteIdentifier(String identifier) {
    return '"${identifier.replaceAll('"', '""')}"';
  }

  /// Clears the cached schema entries for [db].
  static void clearCache(GeneratedDatabase db) {
    _cache[db]?.clear();
  }

  /// Resolves and validates [tableName] against [db].
  ///
  /// Returns `null` if [tableName] does not exist in `db.allTables` or
  /// `sqlite_master` (so callers like `updateModelSyncStatus` can skip updates
  /// on minimal test databases, while FK update services can throw
  /// [StateError]).
  static Future<ValidatedTableSchema?> resolveTable(
    GeneratedDatabase db,
    String tableName,
  ) async {
    final dbCache = _cache[db] ??= <String, ValidatedTableSchema?>{};
    if (dbCache.containsKey(tableName)) {
      return dbCache[tableName];
    }

    // 1. Check db.allTables allowlist first.
    for (final table in db.allTables) {
      if (table.actualTableName == tableName) {
        final cols = table.$columns.map((c) => c.$name).toSet();
        final schema = ValidatedTableSchema(
          tableName: table.actualTableName,
          columns: cols,
        );
        dbCache[tableName] = schema;
        return schema;
      }
    }

    // 2. Fallback to sqlite_master + PRAGMA table_info for test DBs with empty
    // allTables or dynamically created tables.
    final masterRows = await db.customSelect(
      "SELECT name FROM sqlite_master WHERE type = 'table' AND name = ?",
      variables: [Variable.withString(tableName)],
    ).get();

    if (masterRows.isEmpty) {
      dbCache[tableName] = null;
      return null;
    }

    final actualName = masterRows.first.read<String>('name');
    final pragmaRows = await db
        .customSelect('PRAGMA table_info(${quoteIdentifier(actualName)})')
        .get();
    final cols = pragmaRows.map((row) => row.read<String>('name')).toSet();

    final schema = ValidatedTableSchema(
      tableName: actualName,
      columns: cols,
    );
    dbCache[tableName] = schema;
    return schema;
  }

  /// Resolves [tableName] and validates that every column in [requiredColumns]
  /// exists on the table.
  ///
  /// Throws [StateError] if the table does not exist or any required column is
  /// missing.
  static Future<ValidatedTableSchema> requireTableAndColumns(
    GeneratedDatabase db,
    String tableName,
    Iterable<String> requiredColumns,
  ) async {
    final schema = await resolveTable(db, tableName);
    if (schema == null) {
      throw StateError(
        'Table "$tableName" does not exist in database schema.',
      );
    }
    for (final col in requiredColumns) {
      if (!schema.hasColumn(col)) {
        throw StateError(
          'Column "$col" does not exist in table "${schema.tableName}".',
        );
      }
    }
    return schema;
  }
}
