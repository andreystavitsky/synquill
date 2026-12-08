import 'dart:async';

import 'package:logging/logging.dart';
import 'package:meta/meta.dart';
// `SortDirection` is also exported by package:supabase (storage Iceberg types)
// and clashes with synquill's `SortDirection`; the synquill one is the one used.
// `toJson` is exported by package:supabase (realtime_client transformers) as a
// top-level function returning its argument. Library-scope declarations shadow
// inherited members for unqualified calls, so leaving it in scope would make
// `toJson(model)` call the SDK helper instead of `ApiAdapterBase.toJson`; it is
// hidden here, and the model conversions dispatch through an explicit
// `ApiAdapterBase` receiver.
import 'package:supabase/supabase.dart' hide SortDirection, toJson;
import 'package:synquill/synquill_contracts.dart';
import 'package:synquill_supabase/src/supabase_transport.dart';

/// Base class for implementing Supabase API adapters in Synquill.
abstract class SupabaseApiAdapter<TModel extends SynquillDataModel<TModel>>
    extends ApiAdapterBase<TModel>
    implements RealtimeApiAdapter<TModel> {
  final Map<
    StreamController<RealtimeEvent<TModel>>,
    StreamSubscription<SupabaseRealtimePayload>
  >
  _activeRealtimeSubscriptions =
      <
        StreamController<RealtimeEvent<TModel>>,
        StreamSubscription<SupabaseRealtimePayload>
      >{};
  bool _disposed = false;

  /// The Supabase client used by this adapter.
  SupabaseClient get supabaseClient;

  /// The Postgres schema used by this adapter.
  String get schema => 'public';

  /// The Supabase table or view used by this adapter.
  String get tableName => pluralType;

  /// The column that stores Synquill model ids.
  String get idColumn => 'id';

  /// The columns requested from Supabase.
  String get selectColumns => '*';

  /// Boundary used for executing Supabase operations.
  SupabaseTransport get transport => SupabaseSdkTransport(supabaseClient);

  @override
  Uri get baseUrl => Uri.parse('supabase://$schema/$tableName');

  /// Supabase manages its own transport headers (`Accept`, `Content-Type`,
  /// `Prefer`), so adapters start with an empty header map.
  @override
  FutureOr<Map<String, String>> get baseHeaders => const {};

  /// Logger for Supabase adapter operations.
  Logger get logger => Logger('SupabaseApiAdapter');

  SupabaseSelectRequest _selectRequest({
    String? id,
    QueryParams? queryParams,
    required Map<String, String> headers,
  }) {
    final mapped = queryParamsToSupabaseQuery(queryParams);
    return SupabaseSelectRequest(
      schema: schema,
      table: tableName,
      selectColumns: selectColumns,
      idColumn: idColumn,
      id: id,
      filters: mapped.filters,
      sorts: mapped.sorts,
      limit: mapped.limit,
      rangeFrom: mapped.rangeFrom,
      rangeTo: mapped.rangeTo,
      headers: headers,
    );
  }

  SupabaseMutationRequest _mutationRequest({
    required Map<String, dynamic> values,
    required Map<String, String> headers,
    String? id,
  }) {
    return SupabaseMutationRequest(
      schema: schema,
      table: tableName,
      selectColumns: selectColumns,
      idColumn: idColumn,
      id: id,
      values: values,
      headers: headers,
    );
  }

  SupabaseDeleteRequest _deleteRequest(
    String id, {
    required Map<String, String> headers,
  }) {
    return SupabaseDeleteRequest(
      schema: schema,
      table: tableName,
      idColumn: idColumn,
      id: id,
      headers: headers,
    );
  }

  SupabaseRealtimeRequest _realtimeRequest({
    String? id,
    QueryParams? queryParams,
  }) {
    final realtimeFilters = _realtimeFilters(queryParams, id: id);
    return SupabaseRealtimeRequest(
      schema: schema,
      table: tableName,
      idColumn: idColumn,
      id: id,
      filters: realtimeFilters,
    );
  }

  List<SupabaseFilter> _realtimeFilters(
    QueryParams? queryParams, {
    String? id,
  }) {
    final filters = queryParams?.filters ?? const <FilterCondition>[];
    if (filters.isEmpty) return const [];

    if (id != null) {
      throw ApiException(
        'Supabase realtime id subscriptions do not support additional '
        'query filters.',
      );
    }
    if (filters.length > 1) {
      throw ApiException(
        'Supabase realtime subscriptions support at most one query filter.',
      );
    }

    return [_filterToSupabaseRealtimeFilter(filters.single)];
  }

  SupabaseFilter _filterToSupabaseRealtimeFilter(FilterCondition filter) {
    final mapped = _filterToSupabaseFilter(filter);
    return SupabaseFilter(
      field: mapped.field,
      operator: _realtimeFilterOperator(mapped.operator),
      value: mapped.value,
    );
  }

  String _realtimeFilterOperator(String operator) {
    switch (operator) {
      case 'eq':
      case 'neq':
      case 'gt':
      case 'gte':
      case 'lt':
      case 'lte':
        return operator;
      case 'in':
        return operator;
      default:
        throw ApiException(
          'Supabase realtime subscriptions do not support filter operator '
          '$operator.',
        );
    }
  }

  /// Default Synquill local metadata keys excluded from Supabase write
  /// payloads.
  static const Set<String> defaultExcludedWriteFields = {
    'syncStatus',
    'lastSyncedAt',
    'createdAt',
    'updatedAt',
    'sync_status',
    'last_synced_at',
    'created_at',
    'updated_at',
  };

  /// Keys removed from [toJson] output before sending insert, update, or
  /// replace payloads to PostgREST.
  @protected
  Set<String> get excludedWriteFields => defaultExcludedWriteFields;

  /// Whether [createOne] uses idempotent
  /// `upsert(onConflict: idColumn, ignoreDuplicates: true)` with duplicate
  /// recovery when the write payload contains a non-null [idColumn] value.
  ///
  /// Requires a `PRIMARY KEY` or `UNIQUE` constraint on [idColumn] and a table
  /// readable by the calling role (a `SELECT` RLS policy) so the written row
  /// can be returned; an ignored duplicate yields an empty representation,
  /// which is how [createOne] recognizes "already exists" and enters duplicate
  /// recovery.
  ///
  /// Override to `false` for tables/views where `ON CONFLICT` on [idColumn]
  /// is not supported, or to skip upsert and duplicate recovery entirely.
  ///
  /// [SupabaseTransport.insert] always requests
  /// `Prefer: return=representation` (`.select(...)`), so on a table without a
  /// `SELECT` policy Postgres rejects the `RETURNING` read with `42501` and
  /// [createOne] throws [AuthorizationException] instead of returning a row.
  /// A truly write-only table needs a custom [transport] whose `insert` omits
  /// `.select(...)`.
  @protected
  bool get useUpsertForCreate => true;

  /// Whether this table is append-only (allows `INSERT` and `SELECT`, but
  /// intentionally forbids `UPDATE` via RLS).
  ///
  /// Defaults to `false`. When `false`, a duplicate in [createOne] attempts
  /// an `update` with the latest payload and throws [AuthorizationException]
  /// if the row is readable but cannot be updated (for example, editing a
  /// shared row owned by another user). When `true`, [createOne] skips the
  /// `update` attempt on duplicates and returns the existing readable row
  /// from `selectOne` with a warning log.
  @protected
  bool get isAppendOnly => false;

  /// Removes [excludedWriteFields] from a Supabase write payload.
  ///
  /// Always returns a new map so the source [toJson] output is never mutated.
  @protected
  Map<String, dynamic> sanitizeSupabaseWriteJson(Map<String, dynamic> json) {
    final excluded = excludedWriteFields;
    if (excluded.isEmpty) {
      return Map<String, dynamic>.of(json);
    }
    return <String, dynamic>{
      for (final entry in json.entries)
        if (!excluded.contains(entry.key)) entry.key: entry.value,
    };
  }

  /// Dispatches [ApiAdapterBase.toJson] through a typed receiver.
  ///
  /// `package:supabase` re-exports a top-level `toJson(dynamic)` helper, and a
  /// library-scope declaration shadows an inherited member for unqualified
  /// calls. The import hides that helper; this indirection keeps the dispatch
  /// explicit so it cannot regress if the import changes.
  Map<String, dynamic> _modelToJson(TModel model) {
    final ApiAdapterBase<TModel> adapter = this;
    return adapter.toJson(model);
  }

  /// Dispatches [ApiAdapterBase.fromJson] through a typed receiver.
  TModel _modelFromJson(Map<String, dynamic> json) {
    final ApiAdapterBase<TModel> adapter = this;
    return adapter.fromJson(json);
  }

  /// Converts a model into values for Supabase insert.
  @protected
  Map<String, dynamic> toSupabaseInsertJson(TModel model) =>
      sanitizeSupabaseWriteJson(_modelToJson(model));

  /// Converts a model into values for Supabase update.
  @protected
  Map<String, dynamic> toSupabaseUpdateJson(TModel model) =>
      sanitizeSupabaseWriteJson(_modelToJson(model));

  /// Converts a model into values for Supabase replace.
  ///
  /// Supabase has no `PUT`, so replace is executed as a PostgREST `PATCH`
  /// (`update`) with this payload: columns missing from the payload are left
  /// untouched, while columns explicitly present with `null` are set to
  /// `NULL`.
  @protected
  Map<String, dynamic> toSupabaseReplaceJson(TModel model) =>
      sanitizeSupabaseWriteJson(_modelToJson(model));

  /// Converts Synquill query parameters to a Supabase query plan.
  @protected
  SupabaseQueryPlan queryParamsToSupabaseQuery(QueryParams? queryParams) {
    if (queryParams == null || !queryParams.hasParameters) {
      return const SupabaseQueryPlan();
    }

    final filters = queryParams.filters.map(_filterToSupabaseFilter).toList();
    final sorts = queryParams.sorts.map((sort) {
      return SupabaseSort(
        field: sort.field.fieldName,
        ascending: sort.direction == SortDirection.ascending,
      );
    }).toList();

    final pagination = queryParams.pagination;
    if (pagination == null) {
      return SupabaseQueryPlan(filters: filters, sorts: sorts);
    }

    final limit = pagination.limit;
    final offset = pagination.offset;
    if (limit != null && limit <= 0) {
      throw ApiException('Supabase pagination limit must be greater than 0.');
    }
    if (offset != null && offset < 0) {
      throw ApiException('Supabase pagination offset cannot be negative.');
    }
    if (offset != null && limit == null) {
      throw ApiException(
        'Supabase offset pagination requires a limit so an inclusive range '
        'can be calculated.',
      );
    }
    if (offset != null) {
      return SupabaseQueryPlan(
        filters: filters,
        sorts: sorts,
        rangeFrom: offset,
        rangeTo: offset + limit! - 1,
      );
    }

    return SupabaseQueryPlan(filters: filters, sorts: sorts, limit: limit);
  }

  SupabaseFilter _filterToSupabaseFilter(FilterCondition filter) {
    final field = filter.field.fieldName;
    final value = filter.value;

    switch (filter.operator) {
      case FilterOperator.equals:
        return SupabaseFilter(
          field: field,
          operator: 'eq',
          value: _singleFilterValue(value, filter.operator),
        );
      case FilterOperator.notEquals:
        return SupabaseFilter(
          field: field,
          operator: 'neq',
          value: _singleFilterValue(value, filter.operator),
        );
      case FilterOperator.greaterThan:
        return SupabaseFilter(
          field: field,
          operator: 'gt',
          value: _singleFilterValue(value, filter.operator),
        );
      case FilterOperator.greaterThanOrEqual:
        return SupabaseFilter(
          field: field,
          operator: 'gte',
          value: _singleFilterValue(value, filter.operator),
        );
      case FilterOperator.lessThan:
        return SupabaseFilter(
          field: field,
          operator: 'lt',
          value: _singleFilterValue(value, filter.operator),
        );
      case FilterOperator.lessThanOrEqual:
        return SupabaseFilter(
          field: field,
          operator: 'lte',
          value: _singleFilterValue(value, filter.operator),
        );
      case FilterOperator.contains:
        return SupabaseFilter(
          field: field,
          operator: 'ilike',
          value:
              '%${_escapeLikePattern(_singleFilterValue(value, filter.operator))}%',
        );
      case FilterOperator.startsWith:
        return SupabaseFilter(
          field: field,
          operator: 'ilike',
          value:
              '${_escapeLikePattern(_singleFilterValue(value, filter.operator))}%',
        );
      case FilterOperator.endsWith:
        return SupabaseFilter(
          field: field,
          operator: 'ilike',
          value:
              '%${_escapeLikePattern(_singleFilterValue(value, filter.operator))}',
        );
      case FilterOperator.inList:
        return SupabaseFilter(
          field: field,
          operator: 'in',
          value: _listFilterValue(value, filter.operator),
        );
      case FilterOperator.notInList:
        return SupabaseFilter(
          field: field,
          operator: 'not.in',
          value: _listFilterValue(value, filter.operator),
        );
      case FilterOperator.isNull:
        return SupabaseFilter(field: field, operator: 'is', value: null);
      case FilterOperator.isNotNull:
        return SupabaseFilter(field: field, operator: 'not.is', value: null);
    }
  }

  Object? _singleFilterValue(FilterValue value, FilterOperator operator) {
    if (value is SingleValue) {
      return value.value;
    }
    throw ApiException('Supabase filter $operator requires a single value.');
  }

  List<Object?> _listFilterValue(FilterValue value, FilterOperator operator) {
    if (value is ListValue) {
      if (value.values.isEmpty) {
        throw ApiException('Supabase filter $operator requires values.');
      }
      return List<Object?>.from(value.values);
    }
    throw ApiException('Supabase filter $operator requires a list value.');
  }

  /// Escapes PostgREST `ilike` wildcards so user input is matched literally.
  String _escapeLikePattern(Object? value) {
    final raw = value?.toString() ?? '';
    return raw
        .replaceAll(r'\', r'\\')
        .replaceAll('%', r'\%')
        .replaceAll('_', r'\_');
  }

  /// Maps a Supabase transport error into Synquill exceptions.
  @protected
  SynquillStorageException mapSupabaseErrorToSynquillException(
    SupabaseTransportException error,
  ) {
    if (error.isNetworkError || error.isTimeout) {
      return NetworkException(error.message);
    }

    switch (error.statusCode) {
      case 400:
        if (error.fieldErrors != null || error.isValidationError) {
          return ValidationException(error.message, error.fieldErrors);
        }
        return ApiException(error.message, statusCode: error.statusCode);
      case 401:
        return AuthenticationException(error.message);
      case 403:
        return AuthorizationException(error.message);
      case 404:
        return ApiExceptionNotFound(error.message);
      case 409:
        return ConflictException(error.message);
      case 410:
        return ApiExceptionGone(error.message);
      default:
        final statusCode = error.statusCode;
        if (statusCode != null && statusCode >= 500) {
          return ServerException(error.message);
        }
        return ApiException(error.message, statusCode: statusCode);
    }
  }

  Future<TResult> _executeTransport<TResult>(
    String operation,
    Future<TResult> Function() action,
  ) async {
    try {
      return await action();
    } on SupabaseTransportException catch (e) {
      throw mapSupabaseErrorToSynquillException(e);
    } on SynquillStorageException {
      rethrow;
    } catch (e, st) {
      logger.severe('Unexpected Supabase $operation error', e, st);
      throw ApiException('Supabase $operation failed: $e');
    }
  }

  TModel? _parseOptionalRow(Map<String, dynamic>? row, String operation) {
    if (row == null) return null;
    try {
      return _modelFromJson(row);
    } catch (e, st) {
      logger.severe('Error parsing Supabase $operation row', e, st);
      throw ApiException('Failed to parse Supabase row for $operation: $e');
    }
  }

  List<TModel> _parseRows(List<Map<String, dynamic>> rows, String operation) {
    try {
      return rows.map(_modelFromJson).toList();
    } catch (e, st) {
      logger.severe('Error parsing Supabase $operation rows', e, st);
      throw ApiException('Failed to parse Supabase row for $operation: $e');
    }
  }

  @override
  Future<TModel?> findOne(
    String id, {
    Map<String, String>? headers,
    QueryParams? queryParams,
    Map<String, dynamic>? extra,
  }) async {
    final mergedHeaders = await mergeHeaders(headers, extra: extra);
    final row = await _executeTransport(
      'findOne',
      () => transport.selectOne(
        _selectRequest(
          id: id,
          queryParams: queryParams,
          headers: mergedHeaders,
        ),
      ),
    );
    return _parseOptionalRow(row, 'findOne');
  }

  @override
  Future<List<TModel>> findAll({
    Map<String, String>? headers,
    QueryParams? queryParams,
    Map<String, dynamic>? extra,
  }) async {
    final mergedHeaders = await mergeHeaders(headers, extra: extra);
    final rows = await _executeTransport(
      'findAll',
      () => transport.selectMany(
        _selectRequest(queryParams: queryParams, headers: mergedHeaders),
      ),
    );
    return _parseRows(rows, 'findAll');
  }

  @override
  Future<TModel?> createOne(
    TModel model, {
    Map<String, String>? headers,
    Map<String, dynamic>? extra,
  }) async {
    final mergedHeaders = await mergeHeaders(headers, extra: extra);
    final values = toSupabaseInsertJson(model);
    final idValue = values[idColumn];

    // Without a client-generated id (or when idempotent creates are disabled)
    // a plain insert is the only correct option.
    if (!useUpsertForCreate || idValue == null) {
      final inserted = await _executeTransport(
        'createOne',
        () => transport.insert(
          _mutationRequest(values: values, headers: mergedHeaders),
        ),
      );
      return _parseOptionalRow(inserted, 'createOne');
    }

    final idString = idValue.toString();

    // `ON CONFLICT DO NOTHING` needs only INSERT permissions, so it stays safe
    // for append-only tables and for retries after a lost response.
    final upserted = await _executeTransport(
      'createOne',
      () => transport.upsert(
        _mutationRequest(values: values, headers: mergedHeaders),
        ignoreDuplicates: true,
      ),
    );
    if (upserted != null) {
      return _parseOptionalRow(upserted, 'createOne');
    }

    // The row already exists. Unless the table is append-only, deliver the
    // current local payload with last-write-wins semantics like `updateOne`.
    if (!isAppendOnly) {
      final updated = await _executeTransport(
        'createOne',
        () => transport.update(
          _mutationRequest(
            id: idString,
            values: toSupabaseUpdateJson(model),
            headers: mergedHeaders,
          ),
        ),
      );
      if (updated != null) {
        return _parseOptionalRow(updated, 'createOne');
      }
    }

    final existing = await _executeTransport(
      'createOne',
      () => transport.selectOne(
        _selectRequest(id: idString, headers: mergedHeaders),
      ),
    );
    if (existing == null) {
      throw ConflictException(
        'Supabase createOne conflicted on $idColumn="$idString" in '
        '"$schema.$tableName", and the existing row is neither '
        'updatable nor readable.',
      );
    }

    if (isAppendOnly) {
      logger.warning(
        'Supabase createOne found an existing row for '
        '$idColumn="$idString" in "$schema.$tableName"; returning it '
        'because the table is append-only.',
      );
      return _parseOptionalRow(existing, 'createOne');
    }

    throw AuthorizationException(
      'Supabase createOne found an existing row for '
      '$idColumn="$idString" in "$schema.$tableName", '
      'but the row is not updatable.',
    );
  }

  @override
  Future<TModel?> updateOne(
    TModel model, {
    Map<String, String>? headers,
    Map<String, dynamic>? extra,
  }) async {
    if (isAppendOnly) {
      throw AuthorizationException(
        'Supabase updateOne is not supported on append-only table '
        '"$schema.$tableName".',
      );
    }
    final mergedHeaders = await mergeHeaders(headers, extra: extra);
    final row = await _executeTransport(
      'updateOne',
      () => transport.update(
        _mutationRequest(
          id: model.id,
          values: toSupabaseUpdateJson(model),
          headers: mergedHeaders,
        ),
      ),
    );
    if (row == null) {
      throw ApiExceptionNotFound(
        'Supabase updateOne matched no row in "$schema.$tableName" '
        'for $idColumn="${model.id}".',
      );
    }
    return _parseOptionalRow(row, 'updateOne');
  }

  @override
  Future<TModel?> replaceOne(
    TModel model, {
    Map<String, String>? headers,
    Map<String, dynamic>? extra,
  }) async {
    if (isAppendOnly) {
      throw AuthorizationException(
        'Supabase replaceOne is not supported on append-only table '
        '"$schema.$tableName".',
      );
    }
    final mergedHeaders = await mergeHeaders(headers, extra: extra);
    final row = await _executeTransport(
      'replaceOne',
      () => transport.update(
        _mutationRequest(
          id: model.id,
          values: toSupabaseReplaceJson(model),
          headers: mergedHeaders,
        ),
      ),
    );
    if (row == null) {
      throw ApiExceptionNotFound(
        'Supabase replaceOne matched no row in "$schema.$tableName" '
        'for $idColumn="${model.id}".',
      );
    }
    return _parseOptionalRow(row, 'replaceOne');
  }

  @override
  Future<void> deleteOne(
    String id, {
    Map<String, String>? headers,
    Map<String, dynamic>? extra,
  }) async {
    final mergedHeaders = await mergeHeaders(headers, extra: extra);
    return _executeTransport(
      'deleteOne',
      () => transport.delete(_deleteRequest(id, headers: mergedHeaders)),
    );
  }

  @override
  Stream<RealtimeEvent<TModel>> subscribeEvents({
    String? id,
    QueryParams? queryParams,
    Map<String, String>? headers,
    Map<String, dynamic>? extra,
  }) {
    late final StreamController<RealtimeEvent<TModel>> controller;

    Future<void> cleanup() async {
      final subscription = _activeRealtimeSubscriptions.remove(controller);
      await subscription?.cancel();
    }

    controller = StreamController<RealtimeEvent<TModel>>(
      onListen: () {
        if (_disposed) {
          controller.addError(
            ApiException('Supabase adapter has been disposed.'),
          );
          unawaited(controller.close());
          return;
        }

        try {
          final subscription = transport
              .subscribeEvents(
                _realtimeRequest(id: id, queryParams: queryParams),
              )
              .listen(
                (payload) {
                  try {
                    controller.add(parseSupabaseRealtimePayload(payload));
                  } catch (e, st) {
                    controller.addError(
                      e is SynquillStorageException
                          ? e
                          : ApiException(
                              'Failed to parse Supabase realtime payload: $e',
                            ),
                      st,
                    );
                  }
                },
                onError: (Object error, StackTrace stackTrace) {
                  controller.addError(
                    error is SupabaseTransportException
                        ? mapSupabaseErrorToSynquillException(error)
                        : error,
                    stackTrace,
                  );
                },
                onDone: () {
                  _activeRealtimeSubscriptions.remove(controller);
                  if (!controller.isClosed) {
                    unawaited(controller.close());
                  }
                },
              );
          _activeRealtimeSubscriptions[controller] = subscription;
        } catch (e, st) {
          controller.addError(
            e is SynquillStorageException
                ? e
                : ApiException('Supabase realtime subscription failed: $e'),
            st,
          );
          unawaited(controller.close());
        }
      },
      onCancel: cleanup,
    );

    return controller.stream;
  }

  /// Parses a Supabase realtime payload into Synquill's transport-neutral event.
  @protected
  RealtimeEvent<TModel> parseSupabaseRealtimePayload(
    SupabaseRealtimePayload payload,
  ) {
    final eventType = payload.eventType.toUpperCase();
    return switch (eventType) {
      'INSERT' => _parseRealtimeMutation(
        RealtimeEventType.created,
        payload.newRecord,
        payload,
      ),
      'UPDATE' => _parseRealtimeMutation(
        RealtimeEventType.updated,
        payload.newRecord,
        payload,
      ),
      'DELETE' => _parseRealtimeDelete(payload),
      _ => throw ApiException(
        'Unsupported Supabase realtime event type ${payload.eventType}.',
      ),
    };
  }

  RealtimeEvent<TModel> _parseRealtimeMutation(
    RealtimeEventType type,
    Map<String, dynamic>? record,
    SupabaseRealtimePayload payload,
  ) {
    if (record == null) {
      throw ApiException('Supabase realtime ${type.name} event missing row.');
    }
    final item = _parseOptionalRow(record, 'realtime ${type.name}');
    if (item == null) {
      throw ApiException('Supabase realtime ${type.name} event missing row.');
    }
    return RealtimeEvent<TModel>(
      type: type,
      id: item.id,
      item: item,
      raw: _rawRealtimePayload(payload),
    );
  }

  RealtimeEvent<TModel> _parseRealtimeDelete(SupabaseRealtimePayload payload) {
    final idValue =
        payload.oldRecord?[idColumn] ?? payload.newRecord?[idColumn];
    if (idValue is! String || idValue.isEmpty) {
      throw ApiException(
        'Supabase realtime delete event missing string id column "$idColumn".',
      );
    }
    return RealtimeEvent<TModel>(
      type: RealtimeEventType.deleted,
      id: idValue,
      raw: _rawRealtimePayload(payload),
    );
  }

  Map<String, dynamic> _rawRealtimePayload(SupabaseRealtimePayload payload) {
    return <String, dynamic>{
      'eventType': payload.eventType,
      if (payload.newRecord != null) 'newRecord': payload.newRecord,
      if (payload.oldRecord != null) 'oldRecord': payload.oldRecord,
    };
  }

  /// Disposes active realtime streams owned by this adapter.
  void dispose() {
    if (_disposed) return;
    _disposed = true;

    final exception = ApiException('Supabase adapter has been disposed.');
    for (final controller in _activeRealtimeSubscriptions.keys.toList()) {
      if (!controller.isClosed) {
        controller.addError(exception);
        unawaited(controller.close());
      }
    }
    for (final subscription in _activeRealtimeSubscriptions.values.toList()) {
      unawaited(subscription.cancel());
    }
    _activeRealtimeSubscriptions.clear();
  }
}

/// Transport-neutral query plan produced from [QueryParams].
class SupabaseQueryPlan {
  /// Creates a query plan.
  const SupabaseQueryPlan({
    this.filters = const [],
    this.sorts = const [],
    this.limit,
    this.rangeFrom,
    this.rangeTo,
  });

  /// Filters to apply.
  final List<SupabaseFilter> filters;

  /// Sorts to apply.
  final List<SupabaseSort> sorts;

  /// Limit to apply.
  final int? limit;

  /// Inclusive range start.
  final int? rangeFrom;

  /// Inclusive range end.
  final int? rangeTo;
}

/// Default Supabase SDK transport.
class SupabaseSdkTransport implements SupabaseTransport {
  /// Creates an SDK transport.
  const SupabaseSdkTransport(this.client);

  /// Headers owned by the Supabase SDK; adapter or per-call values for these
  /// are ignored so the SDK keeps control over `Accept`, `Content-Type`, and
  /// `Prefer` (for example `Prefer: return=representation`).
  static const Set<String> _sdkManagedHeaders = {
    'accept',
    'content-type',
    'prefer',
  };

  static final RegExp _sqlStateCodePattern = RegExp(r'^[0-9A-Z]{5}$');

  static final RegExp _authorizationChannelErrorPattern = RegExp(
    r'\bdo\s+not\s+have\s+permissions?\b'
    r'|\bpermission\s+denied\b'
    r'|\bforbidden\b'
    r'|\binsufficient_privilege\b'
    r'|\bnot\s+authorized\b'
    r'|\brow[- ]level\s+security\b'
    r'|\brls\b'
    r'|\bhttp\s+403\b'
    r'|\bstatus(?:\s+code)?[\s:=]+403\b',
    caseSensitive: false,
  );

  static final RegExp _authenticationChannelErrorPattern = RegExp(
    r'\bunauthorized\b'
    r'|\binvalid[\s_-]*jwt(?:\s*token)?\b'
    r'|\bjwt\s+expired\b'
    r'|\btoken\s+expired\b'
    r'|\bexpired\s+(?:jwt|token)\b'
    r'|\binvalid\s+token\b'
    r'|\bhttp\s+401\b'
    r'|\bstatus(?:\s+code)?[\s:=]+401\b',
    caseSensitive: false,
  );

  static final RegExp _configurationChannelErrorPattern = RegExp(
    r'mismatch between server and client bindings'
    r'|unable to subscribe'
    r'|check realtime is enabled'
    r'|not in publication'
    r'|publication .* does not exist'
    r'|relation .* does not exist'
    r'|unknown schema'
    r'|invalid filter',
    caseSensitive: false,
  );

  static int _realtimeTopicSequence = 0;

  /// Supabase client to call.
  final SupabaseClient client;

  static int _nextRealtimeTopicSequence() {
    _realtimeTopicSequence += 1;
    return _realtimeTopicSequence;
  }

  SupabaseQueryBuilder _table(String schema, String table) {
    if (schema == 'public') {
      return client.from(table);
    }
    return client.schema(schema).from(table);
  }

  @override
  Future<Map<String, dynamic>?> selectOne(SupabaseSelectRequest request) async {
    final id = request.id;
    if (id == null) {
      throw const SupabaseTransportException(
        'Supabase selectOne requires a non-null id.',
        statusCode: 400,
      );
    }

    final filtered = _applyFilters(
      _table(
        request.schema,
        request.table,
      ).select(request.selectColumns).eq(request.idColumn, id),
      request.filters,
    );
    final query = _applyTransformHeaders(
      _applyTransforms(filtered, request),
      request.headers,
    );

    // GET requests parse the JSON list locally, so `.maybeSingle()` is safe.
    return _wrapSdkCall<PostgrestMap?>(() => query.maybeSingle());
  }

  @override
  Future<List<Map<String, dynamic>>> selectMany(
    SupabaseSelectRequest request,
  ) async {
    final filtered = _applyFilters(
      _table(request.schema, request.table).select(request.selectColumns),
      request.filters,
    );
    final query = _applyTransformHeaders(
      _applyTransforms(filtered, request),
      request.headers,
    );
    return _wrapSdkCall<PostgrestList>(() => query);
  }

  @override
  Future<Map<String, dynamic>?> insert(SupabaseMutationRequest request) async {
    final rows = await _wrapSdkCall<PostgrestList>(
      () => _applyTransformHeaders(
        _table(
          request.schema,
          request.table,
        ).insert(request.values).select(request.selectColumns),
        request.headers,
      ),
    );
    return _singleOptionalRow(rows, 'insert');
  }

  @override
  Future<Map<String, dynamic>?> upsert(
    SupabaseMutationRequest request, {
    bool ignoreDuplicates = false,
  }) async {
    final rows = await _wrapSdkCall<PostgrestList>(
      () => _applyTransformHeaders(
        _table(request.schema, request.table)
            .upsert(
              request.values,
              onConflict: request.idColumn,
              ignoreDuplicates: ignoreDuplicates,
            )
            .select(request.selectColumns),
        request.headers,
      ),
    );
    return _singleOptionalRow(rows, 'upsert');
  }

  @override
  Future<Map<String, dynamic>?> update(SupabaseMutationRequest request) async {
    final id = request.id;
    if (id == null) {
      throw const SupabaseTransportException(
        'Supabase update requires a non-null id.',
        statusCode: 400,
      );
    }

    final rows = await _wrapSdkCall<PostgrestList>(
      () => _applyTransformHeaders(
        _table(request.schema, request.table)
            .update(request.values)
            .eq(request.idColumn, id)
            .select(request.selectColumns),
        request.headers,
      ),
    );
    return _singleOptionalRow(rows, 'update');
  }

  @override
  Future<void> delete(SupabaseDeleteRequest request) async {
    await _wrapSdkCall<void>(() async {
      await _applyTransformHeaders(
        _table(
          request.schema,
          request.table,
        ).delete().eq(request.idColumn, request.id),
        request.headers,
      );
    });
  }

  @override
  Stream<SupabaseRealtimePayload> subscribeEvents(
    SupabaseRealtimeRequest request,
  ) {
    final controller = StreamController<SupabaseRealtimePayload>();
    var cancelled = false;
    final scope = request.id ?? '*';
    final channel = client.channel(
      'synquill:${request.schema}:${request.table}:$scope:'
      '${_nextRealtimeTopicSequence()}',
    );

    void addErrorAndClose(SupabaseTransportException error) {
      scheduleMicrotask(() {
        if (cancelled || controller.isClosed) return;
        controller.addError(error);
        unawaited(controller.close());
      });
    }

    try {
      channel
          .onPostgresChanges(
            event: PostgresChangeEvent.all,
            schema: request.schema,
            table: request.table,
            filter: _postgresChangeFilter(request),
            callback: (PostgresChangePayload payload) {
              if (cancelled || controller.isClosed) return;
              controller.add(SupabaseRealtimePayload.fromSdk(payload));
            },
          )
          .subscribe((RealtimeSubscribeStatus status, [Object? error]) {
            if (cancelled) return;
            switch (status) {
              case RealtimeSubscribeStatus.subscribed:
                return;
              case RealtimeSubscribeStatus.timedOut:
                addErrorAndClose(
                  const SupabaseTransportException(
                    'Supabase realtime subscription timed out.',
                    isNetworkError: true,
                    isTimeout: true,
                  ),
                );
              case RealtimeSubscribeStatus.closed:
                addErrorAndClose(
                  const SupabaseTransportException(
                    'Supabase realtime subscription closed.',
                    isNetworkError: true,
                  ),
                );
              case RealtimeSubscribeStatus.channelError:
                addErrorAndClose(_channelErrorToTransportException(error));
            }
          });
    } on SupabaseTransportException catch (e, st) {
      scheduleMicrotask(() {
        if (cancelled || controller.isClosed) return;
        controller.addError(e, st);
        unawaited(controller.close());
      });
    } catch (e, st) {
      scheduleMicrotask(() {
        if (cancelled || controller.isClosed) return;
        controller.addError(_transportExceptionFromSdk(e), st);
        unawaited(controller.close());
      });
    }

    controller.onCancel = () async {
      cancelled = true;
      await client.removeChannel(channel);
    };
    return controller.stream;
  }

  Future<TResult> _wrapSdkCall<TResult>(
    FutureOr<TResult> Function() action,
  ) async {
    try {
      return await action();
    } on SupabaseTransportException {
      rethrow;
    } catch (e, st) {
      Error.throwWithStackTrace(_transportExceptionFromSdk(e), st);
    }
  }

  SupabaseTransportException _transportExceptionFromSdk(Object error) {
    if (error is SupabaseTransportException) return error;

    if (error is PostgrestException) {
      final mapping = _postgrestErrorMapping(error);
      return SupabaseTransportException(
        error.message,
        code: error.code,
        details: error.details?.toString(),
        hint: error.hint,
        statusCode: mapping.statusCode,
        isValidationError: mapping.isValidationError,
      );
    }

    // `AuthRetryableFetchException` extends `AuthException` and reports a
    // network failure while refreshing the token, so it must be checked first.
    if (error is AuthRetryableFetchException) {
      return SupabaseTransportException(
        error.message,
        code: error.code,
        isNetworkError: true,
      );
    }

    if (error is AuthUnknownException) {
      final originalError = error.originalError;
      if (originalError is TimeoutException) {
        return SupabaseTransportException(
          error.message,
          code: error.code,
          isNetworkError: true,
          isTimeout: true,
        );
      }
      if (_isSocketException(originalError) ||
          _isClientException(originalError)) {
        return SupabaseTransportException(
          error.message,
          code: error.code,
          isNetworkError: true,
        );
      }
      return _authExceptionToTransportException(error);
    }

    if (error is AuthException) {
      return _authExceptionToTransportException(error);
    }

    if (error is TimeoutException) {
      return SupabaseTransportException(
        error.message ?? error.toString(),
        isNetworkError: true,
        isTimeout: true,
      );
    }

    if (_isSocketException(error)) {
      return SupabaseTransportException(error.toString(), isNetworkError: true);
    }

    if (_isClientException(error)) {
      return SupabaseTransportException(error.toString(), isNetworkError: true);
    }

    return SupabaseTransportException('Supabase SDK request failed: $error');
  }

  ({int? statusCode, bool isValidationError}) _postgrestErrorMapping(
    PostgrestException error,
  ) {
    final code = error.code;
    if (code == null) {
      return (statusCode: null, isValidationError: false);
    }

    final numericCode = int.tryParse(code);
    if (numericCode != null && numericCode >= 100 && numericCode <= 599) {
      return (statusCode: numericCode, isValidationError: false);
    }

    switch (code) {
      case 'PGRST301' || 'PGRST302' || 'PGRST303':
        return (statusCode: 401, isValidationError: false);
      case '42501':
        return (statusCode: 403, isValidationError: false);
      case '23505' || '23P01':
        return (statusCode: 409, isValidationError: false);
      case '23503' ||
          '23502' ||
          '23514' ||
          '22P02' ||
          '22001' ||
          '22003' ||
          '22007':
        return (statusCode: 400, isValidationError: true);
      case 'PGRST204' || 'PGRST205' || '42P01' || '42703' || '42P10':
        // Configuration errors, intentionally not `404`: `RetryPolicy`
        // discards `404` on `delete`, which would silently drop deletions.
        return (statusCode: 400, isValidationError: false);
      case 'PGRST116':
        final details = error.details?.toString() ?? '';
        return (
          statusCode: details.contains('0 rows') ? 404 : 406,
          isValidationError: false,
        );
      case '40001' ||
          '40P01' ||
          '57014' ||
          '57P01' ||
          '53300' ||
          'PGRST000' ||
          'PGRST001' ||
          'PGRST003':
        return (statusCode: 503, isValidationError: false);
    }

    // SQLSTATE class fallback for codes not listed explicitly above. Explicit
    // codes win, so `23505` stays a conflict instead of a validation error.
    if (_sqlStateCodePattern.hasMatch(code)) {
      switch (code.substring(0, 2)) {
        case '08' || '40' || '53' || '57':
          return (statusCode: 503, isValidationError: false);
        case '22' || '23':
          return (statusCode: 400, isValidationError: true);
        case '42':
          return (statusCode: 400, isValidationError: false);
      }
    }

    return (statusCode: null, isValidationError: false);
  }

  /// Classifies an SDK auth failure by its status code.
  ///
  /// [message] overrides [AuthException.message] for callers that wrap the
  /// error in additional context, such as a realtime channel description.
  SupabaseTransportException _authExceptionToTransportException(
    AuthException error, {
    String? message,
  }) {
    final exceptionMessage = message ?? error.message;
    final parsed = int.tryParse(error.statusCode ?? '');
    if (parsed == 403) {
      return SupabaseTransportException(
        exceptionMessage,
        code: error.code,
        statusCode: 403,
      );
    }
    if (parsed != null && _isRetryableAuthStatusCode(parsed)) {
      return SupabaseTransportException(
        exceptionMessage,
        code: error.code,
        statusCode: parsed,
      );
    }
    return SupabaseTransportException(
      exceptionMessage,
      code: error.code,
      statusCode: 401,
    );
  }

  bool _isRetryableAuthStatusCode(int statusCode) =>
      statusCode == 408 ||
      statusCode == 425 ||
      statusCode == 429 ||
      statusCode >= 500;

  SupabaseTransportException _channelErrorToTransportException(Object? error) {
    final message =
        'Supabase realtime subscription failed: ${error ?? 'channel error'}';

    if (error is AuthRetryableFetchException) {
      return SupabaseTransportException(message, isNetworkError: true);
    }

    // A wrapped network failure is retried before any message pattern is
    // consulted: the server never answered, so an auth-looking message cannot
    // be trusted. Mirrors `_transportExceptionFromSdk`.
    if (error is AuthUnknownException) {
      final originalError = error.originalError;
      if (originalError is TimeoutException) {
        return SupabaseTransportException(
          message,
          isNetworkError: true,
          isTimeout: true,
        );
      }
      if (_isSocketException(originalError) ||
          _isClientException(originalError)) {
        return SupabaseTransportException(message, isNetworkError: true);
      }
    }

    final authStatusCode = error is AuthException
        ? int.tryParse(error.statusCode ?? '')
        : null;

    // A retryable auth status (408/425/429/5xx) is a transient failure even
    // when the message also looks like an authorization or authentication
    // error, so reconnect instead of tearing the subscription down.
    // `isNetworkError` keeps this `NetworkException` + `RetryPolicy.retry`,
    // matching the behavior pinned by `supabase_realtime_test.dart`.
    if (error is AuthException &&
        authStatusCode != null &&
        _isRetryableAuthStatusCode(authStatusCode)) {
      return SupabaseTransportException(
        message,
        statusCode: authStatusCode,
        isNetworkError: true,
      );
    }

    // A permanent `AuthUnknownException` (non-network `originalError`) carries
    // no trustworthy channel message, so classify it from its auth status code
    // like `_transportExceptionFromSdk` instead of running the pattern checks
    // below. A 403 status still yields `AuthorizationException`.
    if (error is AuthUnknownException) {
      return _authExceptionToTransportException(error, message: message);
    }

    // Authorization / RLS must be checked before authentication so a message
    // such as "Unauthorized: You do not have permissions to read from this
    // Channel topic" is classified as `403` and not as an expired token.
    if (authStatusCode == 403 ||
        _authorizationChannelErrorPattern.hasMatch(message)) {
      return SupabaseTransportException(message, statusCode: 403);
    }

    if (_authenticationChannelErrorPattern.hasMatch(message)) {
      return SupabaseTransportException(message, statusCode: 401);
    }

    // Retryable statuses returned above, so any remaining `AuthException` is a
    // permanent authentication failure.
    if (error is AuthException) {
      return SupabaseTransportException(message, statusCode: 401);
    }

    if (_configurationChannelErrorPattern.hasMatch(message)) {
      return SupabaseTransportException(message, statusCode: 400);
    }

    // Transient network or server failure: let the caller reconnect.
    return SupabaseTransportException(message, isNetworkError: true);
  }

  bool _isClientException(Object error) {
    final typeName = error.runtimeType.toString();
    return typeName == 'ClientException' ||
        typeName.endsWith('ClientException');
  }

  bool _isSocketException(Object error) {
    final typeName = error.runtimeType.toString();
    return typeName == 'SocketException' ||
        typeName.endsWith('SocketException');
  }

  PostgresChangeFilter? _postgresChangeFilter(SupabaseRealtimeRequest request) {
    final id = request.id;
    if (id != null) {
      if (request.filters.isNotEmpty) {
        throw const SupabaseTransportException(
          'Supabase realtime id subscriptions do not support additional '
          'query filters.',
          statusCode: 400,
        );
      }
      return PostgresChangeFilter(
        type: PostgresChangeFilterType.eq,
        column: request.idColumn,
        value: id,
      );
    }

    if (request.filters.isEmpty) return null;
    if (request.filters.length > 1) {
      throw const SupabaseTransportException(
        'Supabase realtime subscriptions support at most one query filter.',
        statusCode: 400,
      );
    }

    final filter = request.filters.single;
    return PostgresChangeFilter(
      type: _postgresChangeFilterType(filter.operator),
      column: filter.field,
      value: filter.value,
    );
  }

  PostgresChangeFilterType _postgresChangeFilterType(String operator) {
    switch (operator) {
      case 'eq':
        return PostgresChangeFilterType.eq;
      case 'neq':
        return PostgresChangeFilterType.neq;
      case 'lt':
        return PostgresChangeFilterType.lt;
      case 'lte':
        return PostgresChangeFilterType.lte;
      case 'gt':
        return PostgresChangeFilterType.gt;
      case 'gte':
        return PostgresChangeFilterType.gte;
      case 'in':
      case 'inFilter':
        return PostgresChangeFilterType.inFilter;
      default:
        throw SupabaseTransportException(
          'Unsupported Supabase realtime filter operator $operator',
          statusCode: 400,
        );
    }
  }

  Map<String, dynamic>? _singleOptionalRow(
    PostgrestList rows,
    String operation,
  ) {
    if (rows.isEmpty) return null;
    if (rows.length > 1) {
      throw SupabaseTransportException(
        'Supabase $operation returned ${rows.length} rows; expected at most 1.',
        statusCode: 406,
      );
    }
    return rows.single;
  }

  PostgrestFilterBuilder<PostgrestList> _applyFilters(
    PostgrestFilterBuilder<PostgrestList> query,
    List<SupabaseFilter> filters,
  ) {
    var current = query;
    for (final filter in filters) {
      current = _applyFilter(current, filter);
    }
    return current;
  }

  PostgrestTransformBuilder<PostgrestList> _applyTransforms(
    PostgrestTransformBuilder<PostgrestList> query,
    SupabaseSelectRequest request,
  ) {
    var current = query;
    for (final sort in request.sorts) {
      current = current.order(sort.field, ascending: sort.ascending);
    }

    final rangeFrom = request.rangeFrom;
    final rangeTo = request.rangeTo;
    final limit = request.limit;
    if (rangeFrom != null && rangeTo != null) {
      current = current.range(rangeFrom, rangeTo);
    } else if (limit != null) {
      current = current.limit(limit);
    }
    return current;
  }

  PostgrestTransformBuilder<T> _applyTransformHeaders<T>(
    PostgrestTransformBuilder<T> query,
    Map<String, String> headers,
  ) {
    var current = query;
    for (final entry in headers.entries) {
      if (_sdkManagedHeaders.contains(entry.key.toLowerCase())) {
        continue;
      }
      current = current.setHeader(entry.key, entry.value);
    }
    return current;
  }

  PostgrestFilterBuilder<PostgrestList> _applyFilter(
    PostgrestFilterBuilder<PostgrestList> query,
    SupabaseFilter filter,
  ) {
    final value = filter.value;
    switch (filter.operator) {
      case 'eq':
        return query.eq(filter.field, _requiredSingleValue(filter, value));
      case 'neq':
        return query.neq(filter.field, _requiredSingleValue(filter, value));
      case 'gt':
        return query.gt(filter.field, _requiredSingleValue(filter, value));
      case 'gte':
        return query.gte(filter.field, _requiredSingleValue(filter, value));
      case 'lt':
        return query.lt(filter.field, _requiredSingleValue(filter, value));
      case 'lte':
        return query.lte(filter.field, _requiredSingleValue(filter, value));
      case 'ilike':
        if (value is! String) {
          throw _invalidFilterValue(filter, 'a String value');
        }
        return query.ilike(filter.field, value);
      case 'in':
        return query.inFilter(filter.field, _requiredListValue(filter, value));
      case 'not.in':
        return query.not(filter.field, 'in', _requiredListValue(filter, value));
      case 'is':
        return query.isFilter(filter.field, _optionalBoolValue(filter, value));
      case 'not.is':
        return query.not(filter.field, 'is', _optionalBoolValue(filter, value));
      default:
        throw SupabaseTransportException(
          'Unsupported Supabase filter operator ${filter.operator}',
          statusCode: 400,
        );
    }
  }

  Object _requiredSingleValue(SupabaseFilter filter, Object? value) {
    if (value == null) {
      throw _invalidFilterValue(filter, 'a non-null value');
    }
    return value;
  }

  List<Object?> _requiredListValue(SupabaseFilter filter, Object? value) {
    if (value is List) {
      return List<Object?>.from(value);
    }
    throw _invalidFilterValue(filter, 'a list value');
  }

  bool? _optionalBoolValue(SupabaseFilter filter, Object? value) {
    if (value == null) return null;
    if (value is bool) return value;
    throw _invalidFilterValue(filter, 'a boolean or null value');
  }

  SupabaseTransportException _invalidFilterValue(
    SupabaseFilter filter,
    String expected,
  ) {
    return SupabaseTransportException(
      'Supabase filter ${filter.operator} on "${filter.field}" requires '
      '$expected.',
      statusCode: 400,
    );
  }
}
