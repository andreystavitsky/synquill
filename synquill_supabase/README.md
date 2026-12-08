# synquill_supabase

Supabase adapter for the Synquill offline-first data engine.

## Features

- CRUD sync through the Supabase Dart client
  (`supabase_transport.dart` + `SupabaseSdkTransport`).
- `QueryParams` mapping to Supabase/PostgREST filters, sorting, limit, and
  range, with `%`, `_`, and `\` escaped in `contains`/`startsWith`/`endsWith`.
- Idempotent `createOne` (`upsert(ignoreDuplicates: true)` → `update` →
  `selectOne`), correct `ApiExceptionNotFound` on zero-row updates, and
  append-only table support (`isAppendOnly`).
- Write payload filtering so Synquill's local metadata columns never reach
  PostgREST (`defaultExcludedWriteFields`, `excludedWriteFields`).
- `watchRemote` support through Supabase Realtime row change events, with
  reconnect on network `channelError` and terminal failures on auth/RLS/config
  errors.
- Full Synquill exception mapping for PostgREST `PGRST*` codes, PostgreSQL
  SQLSTATE (including class-level fallback), gotrue `AuthException` /
  `AuthRetryableFetchException`, validation, conflict, not found, gone, server,
  network, and unknown transport failures.

## Installation

```yaml
dependencies:
  synquill: ^0.10.0
  synquill_supabase: ^0.10.0
  supabase: ^2.16.0
```

Requires Dart `>=3.10.0`. Use the pure Dart `supabase` package; Flutter apps can
still create the client through `supabase_flutter` and pass the shared client
into adapters.

`package:supabase` and `package:synquill` both export a `SortDirection`, so any
file that imports both must hide the Supabase one:

```dart
import 'package:supabase/supabase.dart' hide SortDirection;
import 'package:synquill/synquill_contracts.dart';
```

## Quick Start

```dart
mixin TodoSupabaseAdapter on SupabaseApiAdapter<Todo> {
  @override
  SupabaseClient get supabaseClient => appSupabaseClient;

  @override
  String get tableName => 'todos';
}
```

Then annotate the model and run `dart run build_runner build`:

```dart
@SynquillRepository(adapters: [TodoSupabaseAdapter])
class Todo extends SynquillDataModel<Todo> {
  // id, fields, fromJson, toJson, fromDb...
}
```

Adapters can also be instantiated directly, without code generation — see
[`example/main.dart`](example/main.dart) for a complete program and
[`example/schema.sql`](example/schema.sql) for the matching Postgres schema
(RLS enabled, so the example signs in with `SUPABASE_EMAIL`/
`SUPABASE_PASSWORD` before issuing requests).

## Write Payload Filtering

`SynquillDataModel` holds four local bookkeeping fields — `syncStatus`,
`lastSyncedAt`, `createdAt`, `updatedAt` — and `toJson()` implementations
usually serialize them. PostgREST rejects unknown columns with `PGRST204`, so
`SupabaseApiAdapter` strips them from every write payload:

```dart
static const Set<String> defaultExcludedWriteFields = {
  'syncStatus', 'lastSyncedAt', 'createdAt', 'updatedAt',
  'sync_status', 'last_synced_at', 'created_at', 'updated_at',
};

@protected
Set<String> get excludedWriteFields => defaultExcludedWriteFields;

@protected
Map<String, dynamic> sanitizeSupabaseWriteJson(Map<String, dynamic> json);
```

- `toSupabaseInsertJson`, `toSupabaseUpdateJson`, and `toSupabaseReplaceJson`
  all call `sanitizeSupabaseWriteJson(toJson(model))`.
- `sanitizeSupabaseWriteJson` always returns a **new** map, so the map returned
  by `toJson()` is never mutated.
- Columns such as `created_at` are still returned by reads; they are only
  removed from writes. Server-side defaults and triggers therefore stay in
  control of those columns.
- Override `excludedWriteFields` to exclude extra local fields — spread the
  default set to keep it:

```dart
class TodoSupabaseAdapter extends SupabaseApiAdapter<Todo> {
  @override
  Set<String> get excludedWriteFields => {
        ...SupabaseApiAdapter.defaultExcludedWriteFields,
        'localDraft',
      };
}
```

- Override `toSupabaseInsertJson` / `toSupabaseUpdateJson` /
  `toSupabaseReplaceJson` instead when the whole payload shape differs from the
  model JSON (`snake_case`, nested resources, computed columns, ...).

## Create, Update & Replace Semantics

### `idColumn` must be `PRIMARY KEY` or `UNIQUE`

The identity column configured by `idColumn` (default `id`) **must** have a
`PRIMARY KEY` or `UNIQUE` constraint in Postgres:

- `createOne` sends `ON CONFLICT (idColumn)`; without a unique constraint
  Postgres fails with SQLSTATE `42P10` → `ApiException(statusCode: 400)`.
- `updateOne` and `replaceOne` filter by `idColumn`, and mutations read
  `.select()` as a **list** (not a singular object). If the filter matched more
  than one row the adapter only notices afterwards and raises
  `ApiException(statusCode: 406)`, so a unique constraint is what keeps the
  statement single-row by construction.

### Idempotent `createOne`

With the default `useUpsertForCreate => true` and a non-null id value,
`createOne` is safe to retry after a timeout:

1. `transport.upsert(..., ignoreDuplicates: true)` —
   `INSERT ... ON CONFLICT (idColumn) DO NOTHING`, which needs only `INSERT`
   privileges and returns the inserted row when the id was free.
2. On a duplicate (`upsert` returned `null`) and `isAppendOnly == false`, it
   sends `transport.update(...)` with the same payload so the local edits merged
   into the pending create task by the core (last-write-wins, same as
   `updateOne`) still reach the server.
3. If the update matched zero rows, it reads `transport.selectOne(id)`:
   - row is readable but not updatable (for example another user's shared row
     under RLS) → `AuthorizationException`;
   - row is not readable at all (hidden by RLS) → `ConflictException`.

A conflict on a **different** unique column (e.g. `code`, `email`) is not caught
by `ON CONFLICT (idColumn)` and still surfaces as `23505` →
`ConflictException`.

If the payload has no `idColumn` value (server-generated ids) or
`useUpsertForCreate => false`, `createOne` falls back to a plain
`transport.insert`.

### Append-only tables: `isAppendOnly => true`

For tables whose RLS allows `INSERT` + `SELECT` but no `UPDATE`, set:

```dart
class AuditLogSupabaseAdapter extends SupabaseApiAdapter<AuditLog> {
  @override
  bool get isAppendOnly => true;
}
```

- `createOne` skips the `update` step on duplicates and returns the existing
  row from `selectOne` with a warning in the log, so a retried insert stays
  idempotent without a `42501`.
- `updateOne` and `replaceOne` throw `AuthorizationException` **immediately**,
  without a network request. This prevents the
  `updateOne → ApiExceptionNotFound → create fallback → append-only selectOne`
  chain from reporting a false success when a synced row is edited locally.

### Tables without `ON CONFLICT` support: `useUpsertForCreate => false`

`useUpsertForCreate => false` makes `createOne` use a plain `insert`, without
`ON CONFLICT (idColumn)` and without duplicate recovery. Use it for views or
tables where `ON CONFLICT` on `idColumn` is not supported (no `PRIMARY KEY` or
`UNIQUE`):

```dart
class LegacyTableSupabaseAdapter extends SupabaseApiAdapter<LegacyRow> {
  @override
  bool get useUpsertForCreate => false; // no PK/UNIQUE on idColumn
}
```

Every Supabase write still asks PostgREST to return the written row
(`insert(...).select(...)`, i.e. `Prefer: return=representation`), so the tables
this adapter writes to need a `SELECT` policy for the returned columns — a table
with no `SELECT` policy at all is rejected by Postgres with `42501` →
`AuthorizationException`. If a table must stay write-only, provide a custom
`transport` whose `insert` omits `.select(...)`.

### `updateOne`

`updateOne` sends a PostgREST `PATCH` limited to the identity row. When it
matches zero rows it throws `ApiExceptionNotFound` (and never returns `null`),
which is exactly what the Synquill retry executor needs to fall back to
`createOne`.

### `replaceOne`

`replaceOne` is also a PostgREST `PATCH` (`update`), not a `PUT`: the Dart
`postgrest` builder does not expose `PUT`. Consequences:

- Fields present in the payload with an explicit `null` are written as `NULL`.
- Columns **missing** from the payload — including the excluded local metadata
  fields and server-managed columns — are **not** reset.
- A missing row throws `ApiExceptionNotFound`.

If upsert semantics are required, override `replaceOne` and call the transport
directly:

```dart
class TodoSupabaseAdapter extends SupabaseApiAdapter<Todo> {
  @override
  Future<Todo?> replaceOne(
    Todo model, {
    Map<String, String>? headers,
    Map<String, dynamic>? extra,
  }) async {
    try {
      final row = await transport.upsert(
        SupabaseMutationRequest(
          schema: schema,
          table: tableName,
          selectColumns: selectColumns,
          idColumn: idColumn,
          values: toSupabaseReplaceJson(model),
          headers: await mergeHeaders(headers, extra: extra),
        ),
      );
      return row == null ? null : fromJson(row);
    } on SupabaseTransportException catch (error) {
      throw mapSupabaseErrorToSynquillException(error);
    }
  }
}
```

## Headers

`SupabaseApiAdapter` overrides the REST default so the SDK owns the
protocol-critical headers:

```dart
@override
FutureOr<Map<String, String>> get baseHeaders => const {};
```

- `SupabaseSdkTransport` drops `Accept`, `Content-Type`, and `Prefer`
  (case-insensitive) from the headers it applies to a PostgREST builder, so a
  per-call `Prefer` cannot clobber the SDK's own
  `Prefer: return=representation` or `resolution=ignore-duplicates`.
- Every other header — for example `X-Synquill-Request` or a custom tenant
  header — is forwarded with `setHeader`.
- Headers passed to adapter methods win over `baseHeaders`.
- `extra` remains an adapter-level hook for `mergeHeaders` / request-builder
  overrides; it is not forwarded to the Supabase SDK as metadata.

## Query Mapping

`QueryParams` filters map to Supabase/PostgREST operators:

- equality and inequality: `eq`, `neq`
- comparisons: `gt`, `gte`, `lt`, `lte`
- strings: `ilike` with contains, starts-with, and ends-with patterns;
  `\`, `%`, and `_` in the user value are escaped so a literal `50%_off` only
  matches itself
- lists: `in`, `not.in`
- null checks: `is`, `not.is`

Sorting maps to ordered `order` calls. Limit-only pagination maps to `limit`.
Offset pagination maps to an inclusive `range`, so an offset requires a limit.

`findOne(id, queryParams: ...)` applies both the id lookup and supported query
filters, which is useful for tenant or soft-delete constraints.

## Realtime

`SupabaseApiAdapter` implements Synquill's `RealtimeApiAdapter`, so repository
watch methods can use `watchRemote: true`.

Supabase Realtime must be enabled for the target table, and the table needs
`REPLICA IDENTITY FULL` for reliable delete events and for update events that
carry old row data.

Supabase Realtime supports a single Postgres change filter per subscription.
Synquill maps `id` subscriptions to an `eq` filter on `idColumn`, or maps one
query filter using `eq`, `neq`, `gt`, `gte`, `lt`, `lte`, or `inList`. Combining
`id` with query filters, passing multiple filters, or using unsupported
operators fails with `ApiException` instead of widening the subscription.

Payloads are parsed through the typed SDK model,
`SupabaseRealtimePayload.fromSdk(PostgresChangePayload)`, so `INSERT`, `UPDATE`,
and `DELETE` events carry `newRecord`/`oldRecord` (empty maps become `null`).

## Error Mapping & Realtime Reconnect

`SupabaseTransportException` carries `statusCode`, `code`, `details`, `hint`,
`fieldErrors`, `isNetworkError`, `isTimeout`, and `isValidationError`.
`mapSupabaseErrorToSynquillException` turns it into a Synquill exception.

Key PostgREST / PostgreSQL codes:

| Code | `statusCode` | Synquill exception |
|---|---|---|
| `PGRST301`, `PGRST302`, `PGRST303` | `401` | `AuthenticationException` |
| `42501` (RLS / `insufficient_privilege`) | `403` | `AuthorizationException` |
| `23505`, `23P01` | `409` | `ConflictException` |
| `23503`, `23502`, `23514`, `22P02`, `22001`, `22003`, `22007` | `400` | `ValidationException` |
| `PGRST204`, `PGRST205`, `42P01`, `42703`, `42P10` | `400` | `ApiException(statusCode: 400)` |
| `PGRST116` with `details` containing `0 rows` | `404` | `ApiExceptionNotFound` |
| `PGRST116` otherwise | `406` | `ApiException(statusCode: 406)` |
| `40001`, `40P01`, `57014`, `57P01`, `53300`, `PGRST000`, `PGRST001`, `PGRST003` | `503` | `ServerException` (retried) |
| numeric `100..599` | as sent | judged by status (`429` → `ApiException`, `>=500` → `ServerException`) |

Unrecognised five-character codes fall back to the SQLSTATE class: `08`, `40`,
`53`, `57` → `503`; `22`, `23` → `400` with `isValidationError: true`; `42` →
`400` without it.

Also mapped:

- `AuthRetryableFetchException` is checked **before** `AuthException` (it is a
  subclass) and becomes `NetworkException`, so a failed token refresh is
  retried instead of killing the sync queue.
- `AuthException` with status `403` → `AuthorizationException`; `408`, `425`,
  `429`, `>= 500` → that numeric status (`ServerException` / retryable
  `ApiException`); anything else → `AuthenticationException`.
- `400` with `fieldErrors` or `isValidationError` → `ValidationException`, so
  constraint violations are reported per field.
- `PGRST205` and `42P01` (missing table) map to `400`, **not** `404`: a `404`
  would make the retry policy discard deletions and send updates into the create
  fallback.
- `23503` (foreign key violation) keeps `code`, `details`, and `hint` on the
  transport exception so a custom
  `mapSupabaseErrorToSynquillException` can react to it. Declare the relation
  with `@ManyToOne` in `@SynquillRepository(relations: [...])` so the dependency
  resolver orders parent writes before child writes and `23503` does not happen
  in the first place.

Realtime `channelError`s are classified into four buckets:

| Condition | Result | Sync queue |
|---|---|---|
| network drop, `null` error, `AuthRetryableFetchException` | `NetworkException` | retried with backoff; the realtime subscription is re-established |
| auth (`jwt expired`, `unauthorized`, non-retryable `AuthException`) | `AuthenticationException` | dead, no resubscribe |
| authorization / RLS (`permission denied`, `forbidden`, `rls policy`, `Unauthorized: You do not have permissions...`) | `AuthorizationException` | dead, no resubscribe |
| configuration (`mismatch between server and client bindings`, `Unable to subscribe... check Realtime is enabled`, `not in publication`, `unknown schema`, `invalid filter`) | `ApiException(statusCode: 400)` | dead, no resubscribe |

Classification uses whole-word/phrase regular expressions, so `urls` does not
match `rls`, and configuration errors are never retried in an endless
resubscribe loop. A cancelled subscription ignores late
`closed`/`timeout`/`channelError` events.

## Customization

Override these getters when the Supabase project uses non-default names:

- `schema`, default `public`
- `tableName`, default Synquill plural model type
- `idColumn`, default `id`
- `selectColumns`, default `*`
- `isAppendOnly` (default `false`) and `useUpsertForCreate` (default `true`)
- `excludedWriteFields`, or `toSupabaseInsertJson` /
  `toSupabaseUpdateJson` / `toSupabaseReplaceJson`
- `logger`, `mapSupabaseErrorToSynquillException`, `parseSupabaseRealtimePayload`
- `transport` — for tests or custom SDK boundaries. The `SupabaseTransport`
  interface, its request DTOs, and `SupabaseTransportException` are exported from
  `package:synquill_supabase/synquill_supabase.dart`.

Call `dispose()` on an adapter that is no longer used to close its active
realtime streams.
