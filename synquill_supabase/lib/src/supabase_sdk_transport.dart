import 'dart:async';

import 'package:http/http.dart' as http;
import 'package:supabase/supabase.dart' hide SortDirection;
import 'package:synquill_supabase/src/socket_exception_stub.dart'
    if (dart.library.io) 'package:synquill_supabase/src/socket_exception_io.dart';
import 'package:synquill_supabase/src/supabase_transport.dart';

/// Default Supabase SDK transport.
class SupabaseSdkTransport implements SupabaseTransport {
  /// Creates an SDK transport.
  const SupabaseSdkTransport(this.client);

  /// Headers owned by the Supabase SDK; adapter or per-call values for these
  /// are ignored so the SDK keeps control over `Accept`, `Accept-Profile`,
  /// `Content-Profile`, `Content-Type`, and `Prefer` (for example
  /// `Prefer: return=representation`).
  static const Set<String> _sdkManagedHeaders = {
    'accept',
    'accept-profile',
    'content-profile',
    'content-type',
    'prefer',
  };

  static final RegExp _sqlStateCodePattern = RegExp(r'^[0-9A-Z]{5}$');
  static final RegExp _zeroRowsPattern = RegExp(r'\b0 rows\b');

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

    return _wrapSdkCall<PostgrestMap?>(() {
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
      return query.maybeSingle();
    });
  }

  @override
  Future<List<Map<String, dynamic>>> selectMany(
    SupabaseSelectRequest request,
  ) async {
    return _wrapSdkCall<PostgrestList>(() {
      final filtered = _applyFilters(
        _table(request.schema, request.table).select(request.selectColumns),
        request.filters,
      );
      return _applyTransformHeaders(
        _applyTransforms(filtered, request),
        request.headers,
      );
    });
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
    final rows = await _wrapSdkCall<PostgrestList>(
      () => _applyTransformHeaders(
        _table(
          request.schema,
          request.table,
        ).delete().eq(request.idColumn, request.id).select(request.idColumn),
        request.headers,
      ),
    );
    if (rows.isNotEmpty) {
      return;
    }

    // Zero deleted rows can mean either the row was already removed
    // (idempotent retry) or RLS denied DELETE on a readable row. Check whether
    // the row is still visible so a denied delete surfaces as 403 instead of
    // silently succeeding.
    final existing = await selectOne(
      SupabaseSelectRequest(
        schema: request.schema,
        table: request.table,
        selectColumns: request.idColumn,
        idColumn: request.idColumn,
        id: request.id,
        headers: request.headers,
      ),
    );
    if (existing != null) {
      throw SupabaseTransportException(
        'Supabase delete matched no row in "${request.schema}.${request.table}" '
        'for ${request.idColumn}="${request.id}", but the row still exists and '
        'cannot be deleted.',
        statusCode: 403,
      );
    }
  }

  @override
  Stream<SupabaseRealtimePayload> subscribeEvents(
    SupabaseRealtimeRequest request,
  ) {
    final controller = StreamController<SupabaseRealtimePayload>();
    var cancelled = false;
    RealtimeChannel? channel;

    SupabaseTransportException? pendingError;
    var pendingErrorPriority = -1;
    var errorFlushScheduled = false;

    // Priority: channelError (2) > timedOut (1) > closed (0).
    // A single microtask buffer ensures a `channelError` (e.g. binding
    // mismatch) is not masked by an immediately preceding `closed` status.
    void scheduleErrorAndClose(
      SupabaseTransportException error, {
      required int priority,
    }) {
      if (cancelled || controller.isClosed) return;
      if (pendingError == null || priority > pendingErrorPriority) {
        pendingError = error;
        pendingErrorPriority = priority;
      }
      if (errorFlushScheduled) return;
      errorFlushScheduled = true;
      scheduleMicrotask(() {
        if (cancelled || controller.isClosed) return;
        final errorToEmit = pendingError;
        if (errorToEmit != null) {
          controller.addError(errorToEmit);
        }
        unawaited(controller.close());
      });
    }

    controller.onListen = () {
      if (cancelled || controller.isClosed) return;
      try {
        final filter = _postgresChangeFilter(request);
        final scope = request.id ?? '*';
        final createdChannel = client.channel(
          'synquill:${request.schema}:${request.table}:$scope:'
          '${_nextRealtimeTopicSequence()}',
        );
        channel = createdChannel;

        createdChannel
            .onPostgresChanges(
              event: PostgresChangeEvent.all,
              schema: request.schema,
              table: request.table,
              filter: filter,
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
                  scheduleErrorAndClose(
                    const SupabaseTransportException(
                      'Supabase realtime subscription timed out.',
                      isNetworkError: true,
                      isTimeout: true,
                    ),
                    priority: 1,
                  );
                case RealtimeSubscribeStatus.closed:
                  scheduleErrorAndClose(
                    const SupabaseTransportException(
                      'Supabase realtime subscription closed.',
                      isNetworkError: true,
                    ),
                    priority: 0,
                  );
                case RealtimeSubscribeStatus.channelError:
                  scheduleErrorAndClose(
                    _channelErrorToTransportException(error),
                    priority: 2,
                  );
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
    };

    controller.onCancel = () async {
      cancelled = true;
      final activeChannel = channel;
      if (activeChannel != null) {
        await client.removeChannel(activeChannel);
      }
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
          statusCode: _zeroRowsPattern.hasMatch(details) ? 404 : 406,
          isValidationError: false,
        );
      case '40001' ||
          '40P01' ||
          '57014' ||
          '57P01' ||
          '53300' ||
          'PGRST000' ||
          'PGRST001' ||
          'PGRST002' ||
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

  bool _isClientException(Object? error) => error is http.ClientException;

  bool _isSocketException(Object? error) => isSocketException(error);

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
    final type = _postgresChangeFilterType(filter.operator);
    final value = _validateRealtimeFilterValue(filter, type);
    return PostgresChangeFilter(type: type, column: filter.field, value: value);
  }

  bool _isRealtimeScalar(Object? value) =>
      value is String || value is num || value is bool;

  Object _validateRealtimeFilterValue(
    SupabaseFilter filter,
    PostgresChangeFilterType type,
  ) {
    final value = filter.value;
    if (type == PostgresChangeFilterType.inFilter) {
      if (value is! List ||
          value.isEmpty ||
          value.any((element) => !_isRealtimeScalar(element))) {
        throw _invalidFilterValue(
          filter,
          'a non-empty list of non-null scalar values (String, num, or bool)',
        );
      }
      return List<Object>.from(value);
    }
    if (!_isRealtimeScalar(value)) {
      throw _invalidFilterValue(
        filter,
        'a non-null scalar value (String, num, or bool)',
      );
    }
    return value!;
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
