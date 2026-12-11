import 'dart:async';

import 'package:supabase/supabase.dart' show PostgresChangePayload;

/// Transport-neutral description of a Supabase select request.
class SupabaseSelectRequest {
  /// Creates a select request.
  const SupabaseSelectRequest({
    required this.schema,
    required this.table,
    required this.selectColumns,
    required this.idColumn,
    this.filters = const [],
    this.sorts = const [],
    this.id,
    this.limit,
    this.rangeFrom,
    this.rangeTo,
    this.headers = const {},
  });

  /// The Postgres schema name.
  final String schema;

  /// The Supabase table or view name.
  final String table;

  /// The columns passed to Supabase `select()`.
  final String selectColumns;

  /// The model identity column.
  final String idColumn;

  /// Optional model id for single-record lookups.
  final String? id;

  /// Filters applied to the select request.
  final List<SupabaseFilter> filters;

  /// Sorts applied to the select request.
  final List<SupabaseSort> sorts;

  /// Supabase limit value.
  final int? limit;

  /// Inclusive range start.
  final int? rangeFrom;

  /// Inclusive range end.
  final int? rangeTo;

  /// Request headers merged from adapter defaults and per-call overrides.
  final Map<String, String> headers;
}

/// A transport-neutral Supabase filter.
class SupabaseFilter {
  /// Creates a filter.
  const SupabaseFilter({
    required this.field,
    required this.operator,
    required this.value,
  });

  /// Column name.
  final String field;

  /// Supabase/PostgREST operator.
  final String operator;

  /// Filter value.
  final Object? value;
}

/// A transport-neutral Supabase sort.
class SupabaseSort {
  /// Creates a sort.
  const SupabaseSort({required this.field, required this.ascending});

  /// Column name.
  final String field;

  /// Whether the sort is ascending.
  final bool ascending;
}

/// Transport-neutral description of a Supabase mutation request.
class SupabaseMutationRequest {
  /// Creates a mutation request.
  const SupabaseMutationRequest({
    required this.schema,
    required this.table,
    required this.selectColumns,
    required this.idColumn,
    required this.values,
    this.id,
    this.headers = const {},
  });

  /// The Postgres schema name.
  final String schema;

  /// The Supabase table or view name.
  final String table;

  /// The columns passed to Supabase `select()`.
  final String selectColumns;

  /// The model identity column.
  final String idColumn;

  /// Optional model id for update-like mutations.
  final String? id;

  /// Values sent to Supabase.
  final Map<String, dynamic> values;

  /// Request headers merged from adapter defaults and per-call overrides.
  final Map<String, String> headers;
}

/// Transport-neutral description of a Supabase delete request.
class SupabaseDeleteRequest {
  /// Creates a delete request.
  const SupabaseDeleteRequest({
    required this.schema,
    required this.table,
    required this.idColumn,
    required this.id,
    this.headers = const {},
  });

  /// The Postgres schema name.
  final String schema;

  /// The Supabase table or view name.
  final String table;

  /// The model identity column.
  final String idColumn;

  /// The model id to delete.
  final String id;

  /// Request headers merged from adapter defaults and per-call overrides.
  final Map<String, String> headers;
}

/// Transport-neutral description of a Supabase realtime subscription.
class SupabaseRealtimeRequest {
  /// Creates a realtime request.
  const SupabaseRealtimeRequest({
    required this.schema,
    required this.table,
    required this.idColumn,
    this.id,
    this.filters = const [],
  });

  /// The Postgres schema name.
  final String schema;

  /// The Supabase table or view name.
  final String table;

  /// The model identity column.
  final String idColumn;

  /// Optional model id filter.
  final String? id;

  /// Additional query filters requested by Synquill.
  final List<SupabaseFilter> filters;
}

/// Transport-neutral Supabase realtime payload.
class SupabaseRealtimePayload {
  /// Creates a realtime payload.
  const SupabaseRealtimePayload({
    required this.eventType,
    this.newRecord,
    this.oldRecord,
    this.raw,
  });

  /// Supabase event type, such as INSERT, UPDATE, or DELETE.
  final String eventType;

  /// New row data for insert/update events.
  final Map<String, dynamic>? newRecord;

  /// Old row data for update/delete events.
  final Map<String, dynamic>? oldRecord;

  /// Raw SDK payload for diagnostics.
  final Object? raw;

  /// Creates a transport payload from a typed Supabase SDK payload.
  factory SupabaseRealtimePayload.fromSdk(PostgresChangePayload payload) {
    return SupabaseRealtimePayload(
      eventType: payload.eventType.name.toUpperCase(),
      newRecord: payload.newRecord.isEmpty
          ? null
          : Map<String, dynamic>.from(payload.newRecord),
      oldRecord: payload.oldRecord.isEmpty
          ? null
          : Map<String, dynamic>.from(payload.oldRecord),
      raw: payload,
    );
  }
}

/// Testable boundary around the Supabase SDK.
abstract class SupabaseTransport {
  /// Selects zero or one row.
  Future<Map<String, dynamic>?> selectOne(SupabaseSelectRequest request);

  /// Selects many rows.
  Future<List<Map<String, dynamic>>> selectMany(SupabaseSelectRequest request);

  /// Inserts one row and returns the selected server row when available.
  Future<Map<String, dynamic>?> insert(SupabaseMutationRequest request);

  /// Upserts one row using [SupabaseMutationRequest.idColumn] as the conflict
  /// target and returns the selected server row when available.
  ///
  /// When [ignoreDuplicates] is `true`, PostgreSQL executes
  /// `ON CONFLICT DO NOTHING` (requiring only `INSERT` permissions) and returns
  /// `null` when a conflicting row already exists.
  Future<Map<String, dynamic>?> upsert(
    SupabaseMutationRequest request, {
    bool ignoreDuplicates = false,
  });

  /// Updates one row and returns the selected server row when available.
  Future<Map<String, dynamic>?> update(SupabaseMutationRequest request);

  /// Deletes one row identified by [SupabaseDeleteRequest.id].
  ///
  /// Implementations should detect RLS-denied deletes on still-readable rows
  /// (for example by executing `.delete().eq(...).select(idColumn)` and, when
  /// zero rows are returned, checking [selectOne] for the same id) and throw a
  /// [SupabaseTransportException] with `statusCode: 403` so `deleteOne`
  /// surfaces `AuthorizationException` instead of silently succeeding.
  ///
  /// When zero rows are deleted and the row is not readable (already removed or
  /// hidden by a `SELECT` RLS policy), returning normally keeps retries of
  /// already-deleted rows idempotent (note that Postgres RLS does not
  /// distinguish a missing row from a hidden row).
  Future<void> delete(SupabaseDeleteRequest request);

  /// Subscribes to Supabase realtime row changes.
  Stream<SupabaseRealtimePayload> subscribeEvents(
    SupabaseRealtimeRequest request,
  );
}

/// Exception raised by the Supabase transport boundary.
class SupabaseTransportException implements Exception {
  /// Creates a transport exception.
  const SupabaseTransportException(
    this.message, {
    this.statusCode,
    this.code,
    this.details,
    this.hint,
    this.fieldErrors,
    this.isNetworkError = false,
    this.isTimeout = false,
    this.isValidationError = false,
  });

  /// Error message.
  final String message;

  /// HTTP status code when available.
  final int? statusCode;

  /// Supabase/PostgREST error code when available.
  final String? code;

  /// PostgREST `details` value when available.
  final String? details;

  /// PostgREST `hint` value when available.
  final String? hint;

  /// Whether this represents a server-side validation failure.
  final bool isValidationError;

  /// Field validation errors when available.
  final Map<String, List<String>>? fieldErrors;

  /// Whether this represents a network failure.
  final bool isNetworkError;

  /// Whether this represents a timeout.
  final bool isTimeout;

  @override
  String toString() {
    final status = statusCode == null ? '' : ' (Status: $statusCode)';
    final codeValue = code == null ? '' : ' (Code: $code)';
    final detailsValue = details == null ? '' : ' (Details: $details)';
    return 'SupabaseTransportException: $message$status$codeValue'
        '$detailsValue';
  }
}
