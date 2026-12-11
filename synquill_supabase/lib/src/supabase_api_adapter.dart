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
import 'package:synquill_supabase/src/supabase_sdk_transport.dart';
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

  NormalizedQuery _normalizeQueryParams(QueryParams? queryParams) {
    try {
      return QueryNormalizer.normalize(queryParams);
    } on ArgumentError catch (e) {
      throw ApiException(
        e.message?.toString() ?? e.toString(),
        statusCode: 400,
      );
    }
  }

  SupabaseSelectRequest _selectRequestFromPlan({
    String? id,
    required SupabaseQueryPlan plan,
    required Map<String, String> headers,
  }) {
    return SupabaseSelectRequest(
      schema: schema,
      table: tableName,
      selectColumns: selectColumns,
      idColumn: idColumn,
      id: id,
      filters: plan.filters,
      sorts: plan.sorts,
      limit: plan.limit,
      rangeFrom: plan.rangeFrom,
      rangeTo: plan.rangeTo,
      headers: headers,
    );
  }

  SupabaseSelectRequest _selectRequest({
    String? id,
    QueryParams? queryParams,
    required Map<String, String> headers,
  }) {
    final mapped = queryParamsToSupabaseQuery(queryParams);
    return _selectRequestFromPlan(id: id, plan: mapped, headers: headers);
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

    final normalized = _normalizeQueryParams(queryParams);
    final filters = normalized.filters.map(_filterToSupabaseFilter).toList();
    final sorts = normalized.sorts.map((sort) {
      return SupabaseSort(
        field: sort.field.fieldName,
        ascending: sort.direction == SortDirection.ascending,
      );
    }).toList();

    final pagination = normalized.pagination;
    if (pagination == null) {
      return SupabaseQueryPlan(
        filters: filters,
        sorts: sorts,
        isUnsatisfiable: normalized.isUnsatisfiable,
      );
    }

    final limit = pagination.limit;
    final offset = pagination.offset;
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
        isUnsatisfiable: normalized.isUnsatisfiable,
      );
    }

    return SupabaseQueryPlan(
      filters: filters,
      sorts: sorts,
      limit: limit,
      isUnsatisfiable: normalized.isUnsatisfiable,
    );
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

  /// Escapes PostgreSQL `ilike` wildcards (`\`, `%`, `_`) so user input is
  /// matched literally.
  ///
  /// `*` is intentionally not escaped: PostgREST unconditionally maps `*` to
  /// `%` before passing `like`/`ilike` patterns to PostgreSQL, so `\*` would
  /// become `\%` and match a literal `%` instead of `*`.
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
    final plan = queryParamsToSupabaseQuery(queryParams);
    if (plan.isUnsatisfiable) {
      return null;
    }
    final mergedHeaders = await mergeHeaders(headers, extra: extra);
    final row = await _executeTransport(
      'findOne',
      () => transport.selectOne(
        _selectRequestFromPlan(id: id, plan: plan, headers: mergedHeaders),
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
    final plan = queryParamsToSupabaseQuery(queryParams);
    if (plan.isUnsatisfiable) {
      return <TModel>[];
    }
    final mergedHeaders = await mergeHeaders(headers, extra: extra);
    final rows = await _executeTransport(
      'findAll',
      () => transport.selectMany(
        _selectRequestFromPlan(plan: plan, headers: mergedHeaders),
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
                    logger.warning(
                      'Skipping malformed Supabase realtime payload',
                      e,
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
  @override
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
    this.isUnsatisfiable = false,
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

  /// Whether the query contains an unsatisfiable predicate (such as
  /// `inList([])`), allowing callers to short-circuit without hitting the
  /// transport.
  final bool isUnsatisfiable;
}
