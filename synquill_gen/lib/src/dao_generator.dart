// ignore_for_file: deprecated_member_use, depend_on_referenced_packages

import 'package:synquill_gen/src/model_info.dart';
import 'package:synquill_gen/src/builder_utils.dart';

/// Generates DAO classes for Drift database operations
class DaoGenerator {
  /// Generate Fields class for typed field selectors
  static String generateFieldsClass(ModelInfo model) {
    final buffer = StringBuffer();
    final fieldsClassName = '${model.className}Fields';

    buffer.writeln('/// Typed field selectors for ${model.className} model');
    buffer.writeln('class $fieldsClassName {');

    // Track which sync metadata fields we've already added
    final addedSyncFields = <String>{};

    // Generate field selectors for each field (skip OneToMany relations
    // and internal fields)
    for (final field in model.fields) {
      if (field.isOneToMany) continue;

      final fieldName = field.name;

      // Skip internal fields that start with $
      if (fieldName.startsWith('\$')) continue;

      // Track sync metadata fields to avoid duplication
      if ([
        'createdAt',
        'updatedAt',
        'lastSyncedAt',
        'syncStatus',
      ].contains(fieldName)) {
        addedSyncFields.add(fieldName);
      }

      final dartTypeName = field.dartType.getDisplayString(
        withNullability: false,
      );

      buffer.writeln('  /// Field selector for $fieldName');
      buffer.writeln(
        '  static const FieldSelector<$dartTypeName> $fieldName = ',
      );
      buffer.writeln(
        '      FieldSelector<$dartTypeName>(\'$fieldName\', $dartTypeName);',
      );
      buffer.writeln();
    }

    // Add sync metadata fields if not already present
    if (!addedSyncFields.contains('createdAt')) {
      buffer.writeln('  /// Field selector for createdAt');
      buffer.writeln('  static const FieldSelector<DateTime> createdAt = ');
      buffer.writeln('      FieldSelector<DateTime>(\'createdAt\', DateTime);');
      buffer.writeln();
    }

    if (!addedSyncFields.contains('updatedAt')) {
      buffer.writeln('  /// Field selector for updatedAt');
      buffer.writeln('  static const FieldSelector<DateTime> updatedAt = ');
      buffer.writeln('      FieldSelector<DateTime>(\'updatedAt\', DateTime);');
      buffer.writeln();
    }

    if (!addedSyncFields.contains('lastSyncedAt')) {
      buffer.writeln('  /// Field selector for lastSyncedAt');
      buffer.writeln('  static const FieldSelector<DateTime?> lastSyncedAt = ');
      buffer.writeln(
        '      FieldSelector<DateTime?>(\'lastSyncedAt\', DateTime);',
      );
      buffer.writeln();
    }

    if (!addedSyncFields.contains('syncStatus')) {
      buffer.writeln('  /// Field selector for syncStatus');
      buffer.writeln('  static const FieldSelector<SyncStatus> syncStatus = ');
      buffer.writeln(
        '      FieldSelector<SyncStatus>(\'syncStatus\', SyncStatus);',
      );
    }

    buffer.writeln('}');
    buffer.writeln();

    return buffer.toString();
  }

  /// Generate DAO class for a model
  static String generateDaoClass(ModelInfo model) {
    final buffer = StringBuffer();
    final daoName = '${model.className}Dao';
    final tableName = '${model.className}Table';
    final tableVariableName = '${BuilderUtils.camelCase(model.className)}Table';

    buffer.writeln('/// Data Access Object for ${model.className} operations');
    buffer.writeln('/// ');
    buffer.writeln(
      '/// Provides CRUD operations and query methods for ${model.className} entities',
    );
    buffer.writeln('/// in the SQLite database using Drift ORM.');
    buffer.writeln('@DriftAccessor(tables: [$tableName])');
    buffer.writeln('class $daoName extends DatabaseAccessor<SynquillDatabase>');
    buffer.writeln('    with _\$${model.className}DaoMixin,');
    buffer.writeln('       DaoHelpersMixin<$tableName, ${model.className}>, ');
    buffer.writeln('       BaseDaoMixin<${model.className}> {');
    buffer.writeln('  /// Creates a new ${model.className} DAO instance');
    buffer.writeln('  $daoName(super.attachedDatabase);');
    buffer.writeln();

    // Generate methods that work with Drift's generated data classes
    buffer.writeln(
      '  /// Get all ${model.className.toLowerCase()}s as Drift data',
    );
    buffer.writeln(
      '  Future<List<${model.className}>> getAllData() => '
      'select($tableVariableName).get();',
    );
    buffer.writeln();

    buffer.writeln('  /// Get ${model.className.toLowerCase()} data by ID');
    buffer.writeln('  Future<${model.className}?> getDataById(String id) =>');
    buffer.writeln('      (select($tableVariableName)..where((t) =>');
    buffer.writeln('        t.id.equals(id))).getSingleOrNull();');
    buffer.writeln();

    // High-level methods that work with model classes
    buffer.writeln(
      '  /// Get all ${model.className.toLowerCase()}s as model objects',
    );
    buffer.writeln(
      '  Future<List<${model.className}>> getAll('
      '{QueryParams? queryParams}) async {',
    );
    buffer.writeln(
      '    final normalized = QueryNormalizer.normalize(queryParams);',
    );
    buffer.writeln('    if (normalized.isUnsatisfiable) {');
    buffer.writeln('      return <${model.className}>[];');
    buffer.writeln('    }');
    buffer.writeln('    final query = select($tableVariableName);');
    buffer.writeln('    applyQueryParams(query, normalized.queryParams);');
    buffer.writeln('    final dataList = await query.get();');
    buffer.writeln('    return dataList;');
    buffer.writeln('  }');
    buffer.writeln();

    buffer.writeln(
      '  /// Get ${model.className.toLowerCase()} by ID as model object',
    );
    buffer.writeln(
      '  Future<${model.className}?> getById(String id, '
      '{QueryParams? queryParams}) async {',
    );
    buffer.writeln(
      '    final normalized = QueryNormalizer.normalize(queryParams);',
    );
    buffer.writeln('    if (normalized.isUnsatisfiable) {');
    buffer.writeln('      return null;');
    buffer.writeln('    }');
    buffer.writeln(
      '    final query = select($tableVariableName)..'
      'where((t) => t.id.equals(id));',
    );
    buffer.writeln('    applyQueryParams(query, normalized.queryParams);');
    buffer.writeln('    final data = await query.getSingleOrNull();');
    buffer.writeln('    return data;');
    buffer.writeln('  }');
    buffer.writeln();

    buffer.writeln('  /// Insert or update ${model.className.toLowerCase()}');
    buffer.writeln(
      '  Future<int> insertOrUpdate(${tableName}Companion entry) =>',
    );
    buffer.writeln(
      '      into($tableVariableName).insertOnConflictUpdate(entry);',
    );
    buffer.writeln();

    buffer.writeln('  /// Save ${model.className.toLowerCase()} model');
    buffer.writeln('  @override');
    buffer.writeln(
      '  Future<${model.className}> saveModel(${model.className} model) '
      'async {',
    );
    buffer.writeln('    final companion = ');
    buffer.writeln('     ${_generateCompanionCreation(model)};');
    buffer.writeln('    await insertOrUpdate(companion);');
    buffer.writeln('    return model;');
    buffer.writeln('  }');
    buffer.writeln();

    buffer.writeln('  /// Delete ${model.className.toLowerCase()} by ID');
    buffer.writeln('  @override');
    buffer.writeln('  Future<int> deleteById(String id) =>');
    buffer.writeln(
      '      (delete($tableVariableName)..where((t) => t.id.equals(id))).go();',
    );
    buffer.writeln();

    // Add watch methods for reactive streams
    buffer.writeln(
      '  /// Watch all ${model.className.toLowerCase()}s as a stream',
    );
    buffer.writeln(
      '  Stream<List<${model.className}>> watchAll('
      '{QueryParams? queryParams}) {',
    );
    buffer.writeln(
      '    final normalized = QueryNormalizer.normalize(queryParams);',
    );
    buffer.writeln('    if (normalized.isUnsatisfiable) {');
    buffer.writeln('      return Stream.value(<${model.className}>[]);');
    buffer.writeln('    }');
    buffer.writeln('    final query = select($tableVariableName);');
    buffer.writeln('    applyQueryParams(query, normalized.queryParams);');
    buffer.writeln('    return query.watch();');
    buffer.writeln('  }');
    buffer.writeln();

    buffer.writeln(
      '  /// Watch ${model.className.toLowerCase()} by ID as a stream',
    );
    buffer.writeln(
      '  Stream<${model.className}?> watchById(String id, '
      '{QueryParams? queryParams}) {',
    );
    buffer.writeln(
      '    final normalized = QueryNormalizer.normalize(queryParams);',
    );
    buffer.writeln('    if (normalized.isUnsatisfiable) {');
    buffer.writeln('      return Stream.value(null);');
    buffer.writeln('    }');
    buffer.writeln(
      '    final query = select($tableVariableName)..'
      'where((t) => t.id.equals(id));',
    );
    buffer.writeln('    applyQueryParams(query, normalized.queryParams);');
    buffer.writeln('    return query.watchSingleOrNull();');
    buffer.writeln('  }');
    buffer.writeln();

    // Generate field mapping for more efficient filtering
    _generateFieldMapping(buffer, model, tableName, tableVariableName);

    _generateSortingMethod(buffer, model, tableName);

    // Add typed methods that repositories expect
    _generateTypedMethods(buffer, model, tableName, tableVariableName);

    buffer.writeln('}');
    return buffer.toString();
  }

  /// Generate companion object creation code
  static String _generateCompanionCreation(ModelInfo model) {
    final buffer = StringBuffer();
    final companionClass = '${model.className}TableCompanion';

    buffer.write('$companionClass(');

    // Collect existing field names to avoid duplicates
    final existingFieldNames = <String>{};

    // Add model fields (skip OneToMany fields and internal fields)
    bool hasFields = false;
    for (final field in model.fields) {
      if (field.isOneToMany) continue; // Skip OneToMany fields

      // Skip internal fields that start with $
      if (field.name.startsWith('\$')) continue;

      // Skip computed fields that shouldn't be stored in DB
      if (field.name == 'getSyncDetails') continue;

      existingFieldNames.add(field.name);

      if (hasFields) buffer.write(',\n        ');

      // Special handling for timestamp fields
      if (field.name == 'updatedAt') {
        buffer.write(
          '${field.name}: Value(model.${field.name} ?? '
          'DateTime.now())',
        );
      } else if (field.name == 'createdAt') {
        buffer.write(
          '${field.name}: Value.absentIfNull(model.${field.name})',
        );
      } else if (field.name == 'syncStatus') {
        // syncStatus needs to be serialized to String
        buffer.write('${field.name}: Value(model.${field.name} ?? '
            'SyncStatus.synced)');
      } else {
        buffer.write('${field.name}: Value(model.${field.name})');
      }
      hasFields = true;
    }

    // Add timestamp fields only if they don't exist in model
    if (!existingFieldNames.contains('createdAt')) {
      if (hasFields) buffer.write(', ');
      buffer.write('createdAt: Value.absentIfNull(model.createdAt)');
      hasFields = true;
    }

    // Set updatedAt only if it doesn't exist in model
    if (!existingFieldNames.contains('updatedAt')) {
      if (hasFields) buffer.write(', ');
      buffer.write('updatedAt: Value(DateTime.now())');
      hasFields = true;
    }

    // Set lastSyncedAt only if it doesn't exist in model
    if (!existingFieldNames.contains('lastSyncedAt')) {
      if (hasFields) buffer.write(', ');
      buffer.write('lastSyncedAt: Value(model.lastSyncedAt)');
      hasFields = true;
    }

    // Set syncStatus only if it doesn't exist in model
    if (!existingFieldNames.contains('syncStatus')) {
      if (hasFields) buffer.write(', ');
      buffer.write('syncStatus: Value(model.syncStatus ?? '
          'SyncStatus.synced)');
      hasFields = true;
    }

    buffer.write(')');
    return buffer.toString();
  }

  /// Generate field mapping for efficient filtering and sorting
  static void _generateFieldMapping(
    StringBuffer buffer,
    ModelInfo model,
    String tableName,
    String tableVariableName,
  ) {
    // Add table getter override
    buffer.writeln('  /// The primary table this DAO operates on.');
    buffer.writeln('  @override');
    buffer.writeln(
      '  TableInfo<$tableName, ${model.className}> get '
      'table => $tableVariableName;',
    );
    buffer.writeln();

    buffer.writeln('  /// Get column expression for a field name');
    buffer.writeln('  @override');
    buffer.writeln(
      '  Expression<Object>? getColumnForField(String fieldName) {',
    );
    buffer.writeln('    switch (fieldName) {');

    // Collect existing field names to avoid duplicates
    final existingFieldNames = <String>{};

    // Add model fields
    for (final field in model.fields) {
      if (field.isOneToMany) continue;
      // Skip internal fields that start with $
      if (field.name.startsWith('\$')) continue;

      existingFieldNames.add(field.name);
      buffer.writeln('      case \'${field.name}\':');
      buffer.writeln('        return $tableVariableName.${field.name};');
    }

    // Add sync metadata fields only if they don't already exist as model fields
    if (!existingFieldNames.contains('createdAt')) {
      buffer.writeln('      case \'createdAt\':');
      buffer.writeln('        return $tableVariableName.createdAt;');
    }
    if (!existingFieldNames.contains('updatedAt')) {
      buffer.writeln('      case \'updatedAt\':');
      buffer.writeln('        return $tableVariableName.updatedAt;');
    }
    if (!existingFieldNames.contains('lastSyncedAt')) {
      buffer.writeln('      case \'lastSyncedAt\':');
      buffer.writeln('        return $tableVariableName.lastSyncedAt;');
    }
    if (!existingFieldNames.contains('syncStatus')) {
      buffer.writeln('      case \'syncStatus\':');
      buffer.writeln('        return $tableVariableName.syncStatus;');
    }

    buffer.writeln('      default:');
    buffer.writeln('        return null;');
    buffer.writeln('    }');
    buffer.writeln('  }');
    buffer.writeln();

    // Generate field type mapping
    buffer.writeln('  /// Get the data type for a field name');
    buffer.writeln('  @override');
    buffer.writeln('  String? getFieldType(String fieldName) {');
    buffer.writeln('    switch (fieldName) {');

    for (final field in model.fields) {
      if (field.isOneToMany) continue;
      // Skip internal fields that start with $
      if (field.name.startsWith('\$')) continue;

      final dartTypeName = field.dartType.getDisplayString(
        withNullability: false,
      );
      buffer.writeln('      case \'${field.name}\':');
      buffer.writeln('        return \'$dartTypeName\';');
    }

    // Add sync metadata field types only if they don't already exist
    // as model fields
    final hasDateTimeFields = !existingFieldNames.contains('createdAt') ||
        !existingFieldNames.contains('updatedAt') ||
        !existingFieldNames.contains('lastSyncedAt');

    if (hasDateTimeFields) {
      if (!existingFieldNames.contains('createdAt')) {
        buffer.writeln('      case \'createdAt\':');
      }
      if (!existingFieldNames.contains('updatedAt')) {
        buffer.writeln('      case \'updatedAt\':');
      }
      if (!existingFieldNames.contains('lastSyncedAt')) {
        buffer.writeln('      case \'lastSyncedAt\':');
      }
      // Only write the return statement once for all DateTime fields
      buffer.writeln('        return \'DateTime\';');
    }
    if (!existingFieldNames.contains('syncStatus')) {
      buffer.writeln('      case \'syncStatus\':');
      buffer.writeln('        return \'SyncStatus\';');
    }

    buffer.writeln('      default:');
    buffer.writeln('        return null;');
    buffer.writeln('    }');
    buffer.writeln('  }');
    buffer.writeln();
  }

  /// Generate universal sorting method
  static void _generateSortingMethod(
    StringBuffer buffer,
    ModelInfo model,
    String tableName,
  ) {
    buffer.writeln('  /// Create ordering term for sorting');
    buffer.writeln('  @override');
    buffer.writeln(
      '  OrderingTerm createOrderingTerm(SortCondition sort, '
      '$tableName table) {',
    );
    buffer.writeln(
      '    final column = getColumnForField(sort.field.fieldName);',
    );
    buffer.writeln('    if (column == null) {');
    buffer.writeln(
      '      throw ArgumentError(\'Unknown field for sorting: '
      '\${sort.field.fieldName}\');',
    );
    buffer.writeln('    }');
    buffer.writeln();
    buffer.writeln('    return OrderingTerm(');
    buffer.writeln('      expression: column,');
    buffer.writeln('      mode: sort.direction == SortDirection.ascending');
    buffer.writeln('          ? OrderingMode.asc');
    buffer.writeln('          : OrderingMode.desc,');
    buffer.writeln('    );');
    buffer.writeln('  }');
    buffer.writeln();
  }

  /// Generate typed methods that repositories expect
  static void _generateTypedMethods(
    StringBuffer buffer,
    ModelInfo model,
    String tableName,
    String tableVariableName,
  ) {
    buffer.writeln('  // Implementation of BaseDaoMixin methods');
    buffer.writeln('  @override');
    buffer.writeln('  Future<${model.className}?> getByIdTyped(String id, ');
    buffer.writeln('   {QueryParams? queryParams}) async {');
    buffer.writeln('    return await getById(id, queryParams: queryParams);');
    buffer.writeln('  }');
    buffer.writeln();

    buffer.writeln('  @override');
    buffer.writeln(
      '  Future<List<${model.className}>> '
      'getAllTyped({QueryParams? queryParams}) async {',
    );
    buffer.writeln('    return await getAll(queryParams: queryParams);');
    buffer.writeln('  }');
    buffer.writeln();

    buffer.writeln('  @override');
    buffer.writeln(
      '  Stream<${model.className}?> watchByIdTyped(String id, '
      '{QueryParams? queryParams}) {',
    );
    buffer.writeln('    return watchById(id, queryParams: queryParams);');
    buffer.writeln('  }');
    buffer.writeln();

    buffer.writeln('  @override');
    buffer.writeln(
      '  Stream<List<${model.className}>> watchAllTyped('
      '{QueryParams? queryParams}) {',
    );
    buffer.writeln('    return watchAll(queryParams: queryParams);');
    buffer.writeln('  }');
    buffer.writeln();

    // getAllExcludingIds: single NOT IN query for <= 500 IDs, Dart fallback
    // for > 500 IDs to stay well under SQLite's variable limit.
    buffer.writeln(
      '  /// Returns all ${model.className.toLowerCase()}s whose IDs are '
      'not in [excludedIds].',
    );
    buffer.writeln('  @override');
    buffer.writeln(
      '  Future<List<${model.className}>> getAllExcludingIds(',
    );
    buffer.writeln('    Set<String> excludedIds, {');
    buffer.writeln('    QueryParams? queryParams,');
    buffer.writeln('  }) async {');
    buffer.writeln(
      '    final normalized = QueryNormalizer.normalize(queryParams);',
    );
    buffer.writeln('    if (normalized.isUnsatisfiable) {');
    buffer.writeln('      return <${model.className}>[];');
    buffer.writeln('    }');
    buffer.writeln('    if (excludedIds.length <= 500) {');
    buffer.writeln('      final query = select($tableVariableName);');
    buffer.writeln('      if (excludedIds.isNotEmpty) {');
    buffer.writeln(
      '        query.where((t) => t.id.isNotIn(excludedIds.toList()));',
    );
    buffer.writeln('      }');
    buffer.writeln('      applyQueryParams(query, normalized.queryParams);');
    buffer.writeln('      return query.get();');
    buffer.writeln('    }');
    buffer.writeln('    final query = select($tableVariableName);');
    buffer.writeln(
      '    applyQueryParams(query, normalized.queryParams, '
      'applyPagination: false);',
    );
    buffer.writeln('    final rows = await query.get();');
    buffer.writeln(
      '    var filtered = rows.where((item) => '
      '!excludedIds.contains(item.id)).toList();',
    );
    buffer.writeln('    final pagination = normalized.queryParams.pagination;');
    buffer.writeln('    if (pagination != null) {');
    buffer.writeln('      final offset = pagination.offset ?? 0;');
    buffer.writeln('      if (offset >= filtered.length) {');
    buffer.writeln('        return <${model.className}>[];');
    buffer.writeln('      }');
    buffer.writeln('      if (offset > 0) {');
    buffer.writeln('        filtered = filtered.sublist(offset);');
    buffer.writeln('      }');
    buffer.writeln('      final limit = pagination.limit;');
    buffer.writeln(
      '      if (limit != null && filtered.length > limit) {',
    );
    buffer.writeln('        filtered = filtered.sublist(0, limit);');
    buffer.writeln('      }');
    buffer.writeln('    }');
    buffer.writeln('    return filtered;');
    buffer.writeln('  }');
    buffer.writeln();

    // tryGetAllWithoutPendingSyncOps using typed Drift notExistsQuery
    final modelTypeLiteral = BuilderUtils.dartStringLiteral(model.className);
    buffer.writeln(
      '  /// Returns all ${model.className.toLowerCase()}s that have no '
      'active (non-dead) sync queue entries.',
    );
    buffer.writeln('  @override');
    buffer.writeln(
      '  Future<List<${model.className}>>? tryGetAllWithoutPendingSyncOps({',
    );
    buffer.writeln('    QueryParams? queryParams,');
    buffer.writeln('  }) async {');
    buffer.writeln(
      '    final normalized = QueryNormalizer.normalize(queryParams);',
    );
    buffer.writeln('    if (normalized.isUnsatisfiable) {');
    buffer.writeln('      return <${model.className}>[];');
    buffer.writeln('    }');
    buffer.writeln('    final query = select($tableVariableName)');
    buffer.writeln('      ..where((t) {');
    buffer.writeln(
      '        final pendingSubquery = selectOnly('
      'attachedDatabase.syncQueueItems)',
    );
    buffer.writeln('          ..addColumns([const Constant(1)])');
    buffer.writeln('          ..where(');
    buffer.writeln(
      '            attachedDatabase.syncQueueItems.modelType'
      '.equals($modelTypeLiteral) &',
    );
    buffer.writeln(
      '                attachedDatabase.syncQueueItems.modelId'
      '.equalsExp(t.id) &',
    );
    buffer.writeln(
      '                attachedDatabase.syncQueueItems.status'
      '.isNotIn(const [\'dead\']),',
    );
    buffer.writeln('          );');
    buffer.writeln('        return notExistsQuery(pendingSubquery);');
    buffer.writeln('      });');
    buffer.writeln('    applyQueryParams(query, normalized.queryParams);');
    buffer.writeln('    return query.get();');
    buffer.writeln('  }');
    buffer.writeln();

    // Add deleteAll method for bulk deletion
    buffer.writeln(
      '  /// Delete all ${model.className.toLowerCase()}s from the table',
    );
    buffer.writeln('  @override');
    buffer.writeln('  Future<int> deleteAll() =>');
    buffer.writeln('      delete($tableVariableName).go();');
    buffer.writeln();
  }

  /// Generate all DAO related classes for a database
  static String generateAllDaoCode(List<ModelInfo> models) {
    final buffer = StringBuffer();

    // First, generate the DaoHelpersMixin
    buffer.writeln("""
/// Helper mixin for DAO classes to provide filtering and query operations
mixin DaoHelpersMixin<Tbl extends Table, D> 
  on DatabaseAccessor<SynquillDatabase> {
  /// Apply query parameters (filters, sorting, pagination) to a query
  void applyQueryParams(
    SimpleSelectStatement<Tbl, D> query,
    QueryParams queryParams, {
    bool applyPagination = true,
  }) {
    // Apply filters
    for (final filter in queryParams.filters) {
      applyFilter(query, filter);
    }

    // Apply sorting
    if (queryParams.sorts.isNotEmpty) {
      query.orderBy([
        for (final sort in queryParams.sorts)
          (t) => createOrderingTerm(sort, t),
      ]);
    }

    // Apply pagination
    if (applyPagination && queryParams.pagination != null) {
      final pagination = queryParams.pagination!;
      final limit = pagination.limit;
      final offset = pagination.offset;
      if (limit != null && offset != null) {
        query.limit(limit, offset: offset);
      } else if (limit != null) {
        query.limit(limit);
      } else if (offset != null) {
        query.limit(-1, offset: offset);
      }
    }
  }

  /// Escapes SQL LIKE wildcards (%, _, \\) for safe literal matching.
  String _escapeLike(String value) {
    return value
        .replaceAll(r'\\', r'\\\\')
        .replaceAll('%', r'\\%')
        .replaceAll('_', r'\\_');
  }

  /// Get column expression for a field name
  Expression<Object>? getColumnForField(String fieldName);

  /// Get the data type for a field name
  String? getFieldType(String fieldName);

  /// Apply a single filter to the query
  void applyFilter(
    SimpleSelectStatement<Tbl, D> query,
    FilterCondition filter,
  ) {
    final column = getColumnForField(filter.field.fieldName);
    if (column == null) {
      throw ArgumentError('Unknown field: \${filter.field.fieldName}');
    }

    final fieldType = getFieldType(filter.field.fieldName);
    applyFilterByType(query, column, filter, fieldType);
  }

  /// Apply filter based on field type
  void applyFilterByType(
    SimpleSelectStatement<Tbl, D> query,
    Expression<Object> column,
    FilterCondition filter,
    String? fieldType,
  ) {
    switch (filter.operator) {
      case FilterOperator.equals:
        _applySingleValueFilter(query, column, filter, fieldType, 
          (col, val) => col.equals(val));
        break;
      case FilterOperator.notEquals:
        _applySingleValueFilter(query, column, filter, fieldType, 
          (col, val) => col.equals(val).not());
        break;
      case FilterOperator.contains:
        if (fieldType != 'String' || filter.value is! SingleValue) {
          throw ArgumentError(
            'Operator \${filter.operator.name} is not supported for '
            'field "\${filter.field.fieldName}" of type "\$fieldType".',
          );
        }
        final value = _escapeLike((filter.value as SingleValue).value as String);
        query.where(
          (t) => (column as Expression<String>).like(
            '%\$value%',
            escapeChar: r'\\',
          ),
        );
        break;
      case FilterOperator.startsWith:
        if (fieldType != 'String' || filter.value is! SingleValue) {
          throw ArgumentError(
            'Operator \${filter.operator.name} is not supported for '
            'field "\${filter.field.fieldName}" of type "\$fieldType".',
          );
        }
        final value = _escapeLike((filter.value as SingleValue).value as String);
        query.where(
          (t) => (column as Expression<String>).like(
            '\$value%',
            escapeChar: r'\\',
          ),
        );
        break;
      case FilterOperator.endsWith:
        if (fieldType != 'String' || filter.value is! SingleValue) {
          throw ArgumentError(
            'Operator \${filter.operator.name} is not supported for '
            'field "\${filter.field.fieldName}" of type "\$fieldType".',
          );
        }
        final value = _escapeLike((filter.value as SingleValue).value as String);
        query.where(
          (t) => (column as Expression<String>).like(
            '%\$value',
            escapeChar: r'\\',
          ),
        );
        break;
      case FilterOperator.greaterThan:
      case FilterOperator.greaterThanOrEqual:
      case FilterOperator.lessThan:
      case FilterOperator.lessThanOrEqual:
        _applyComparisonFilter(query, column, filter, fieldType);
        break;
      case FilterOperator.isNull:
        query.where((t) => column.isNull());
        break;
      case FilterOperator.isNotNull:
        query.where((t) => column.isNotNull());
        break;
      case FilterOperator.inList:
        _applyListFilter(query, column, filter, fieldType, true);
        break;
      case FilterOperator.notInList:
        _applyListFilter(query, column, filter, fieldType, false);
        break;
    }
  }

  /// Apply filter for single value operations (equals, notEquals)
  void _applySingleValueFilter(
    SimpleSelectStatement<Tbl, D> query,
    Expression<Object> column,
    FilterCondition filter,
    String? fieldType,
    Expression<bool> Function(Expression<Object>, Object) operation,
  ) {
    if (fieldType == 'Uint8List') {
      throw ArgumentError(
        'Operator \${filter.operator.name} is not supported for '
        'BlobColumn field "\${filter.field.fieldName}" (Uint8List).',
      );
    }
    if (filter.value is! SingleValue) {
      throw ArgumentError(
        'Operator \${filter.operator.name} requires a SingleValue.',
      );
    }
    if (fieldType == 'SyncStatus') {
      final value = (filter.value as SingleValue).value;
      final statusName = value is SyncStatus ? value.name : value;
      query.where((t) => operation(column, statusName));
    } else {
      final value = (filter.value as SingleValue).value;
      query.where((t) => operation(column, value));
    }
  }

  /// Apply comparison filter for numeric and DateTime types
  void _applyComparisonFilter(
    SimpleSelectStatement<Tbl, D> query,
    Expression<Object> column,
    FilterCondition filter,
    String? fieldType,
  ) {
    if (filter.value is! SingleValue ||
        (fieldType != 'int' &&
            fieldType != 'double' &&
            fieldType != 'DateTime')) {
      throw ArgumentError(
        'Operator \${filter.operator.name} is not supported for '
        'field "\${filter.field.fieldName}" of type "\$fieldType".',
      );
    }
    final value = (filter.value as SingleValue).value;
    switch (fieldType) {
      case 'int':
        final col = column as Expression<int>;
        final v = Variable<int>(value as int);
        query.where((t) => _compareExpression(col, v, filter.operator));
        break;
      case 'double':
        final col = column as Expression<double>;
        final v = Variable<double>(value as double);
        query.where((t) => _compareExpression(col, v, filter.operator));
        break;
      case 'DateTime':
        final col = column as Expression<DateTime>;
        final v = Variable<DateTime>(value as DateTime);
        query.where((t) => _compareExpression(col, v, filter.operator));
        break;
    }
  }

  Expression<bool> _compareExpression<T extends Comparable<Object>>(
    Expression<T> column,
    Variable<T> value,
    FilterOperator operator,
  ) {
    switch (operator) {
      case FilterOperator.greaterThan:
        return column.isBiggerThan(value);
      case FilterOperator.greaterThanOrEqual:
        return column.isBiggerOrEqual(value);
      case FilterOperator.lessThan:
        return column.isSmallerThan(value);
      case FilterOperator.lessThanOrEqual:
        return column.isSmallerOrEqual(value);
      default:
        throw ArgumentError('Unsupported comparison operator: \${operator.name}');
    }
  }

  /// Apply list filter (inList, notInList)
  void _applyListFilter(
    SimpleSelectStatement<Tbl, D> query,
    Expression<Object> column,
    FilterCondition filter,
    String? fieldType,
    bool isInList,
  ) {
    if (fieldType == 'Uint8List') {
      throw ArgumentError(
        'Operator \${isInList ? "inList" : "notInList"} is not supported for '
        'BlobColumn field "\${filter.field.fieldName}" (Uint8List).',
      );
    }
    if (filter.value is ListValue) {
      final listValues = (filter.value as ListValue).values;
      
      switch (fieldType) {
        case 'String':
          final values = listValues.cast<String>();
          query.where((t) => isInList 
            ? (column as Expression<String>).isIn(values)
            : (column as Expression<String>).isNotIn(values));
          break;
        case 'int':
          final values = listValues.cast<int>();
          query.where((t) => isInList
            ? (column as Expression<int>).isIn(values)
            : (column as Expression<int>).isNotIn(values));
          break;
        case 'double':
          final values = listValues.cast<double>();
          query.where((t) => isInList
            ? (column as Expression<double>).isIn(values)
            : (column as Expression<double>).isNotIn(values));
          break;
        case 'bool':
          final values = listValues.cast<bool>();
          query.where((t) => isInList
            ? (column as Expression<bool>).isIn(values)
            : (column as Expression<bool>).isNotIn(values));
          break;
        case 'DateTime':
          final values = listValues.cast<DateTime>();
          query.where((t) => isInList
            ? (column as Expression<DateTime>).isIn(values)
            : (column as Expression<DateTime>).isNotIn(values));
          break;
        case 'SyncStatus':
          final statusNames = listValues.map((e) => e is SyncStatus ?
            e.name : e.toString()).toList();
          query.where((t) => isInList
            ? (column as Expression<String>).isIn(statusNames)
            : (column as Expression<String>).isNotIn(statusNames));
          break;
        default:
          throw ArgumentError(
            'Operator \${isInList ? "inList" : "notInList"} is not supported '
            'for field "\${filter.field.fieldName}" of type "\$fieldType".',
          );
      }
    } else {
      throw ArgumentError('\${isInList ? "inList" : "notInList"} '
      'operator requires a ListValue');
    }
  }

  /// Create ordering term for sorting
  OrderingTerm createOrderingTerm(SortCondition sort, Tbl table);

  /// The primary table this DAO operates on.
  TableInfo<Tbl, D> get table;
}
""");
    buffer.writeln();

    // Then generate all model-specific Fields classes and DAOs
    for (final model in models) {
      buffer.writeln(generateFieldsClass(model));
      buffer.writeln();
      buffer.writeln(generateDaoClass(model));
      buffer.writeln();
    }

    return buffer.toString();
  }
}
