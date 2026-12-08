# Supabase API Adapter

The `synquill_supabase` package lets Synquill repositories use Supabase as the
remote API data source. It is a sibling transport package to
`synquill_graphql`.

## Table of Contents

- [Installation](#installation)
- [Defining Models and Adapters](#defining-models-and-adapters)
- [Write Payload Filtering](#write-payload-filtering)
- [Create, Update & Replace Semantics](#create-update--replace-semantics)
- [Headers](#headers)
- [Query Mapping](#query-mapping)
- [Realtime](#realtime)
- [Error Mapping & Realtime Reconnect](#error-mapping--realtime-reconnect)
- [Customization](#customization)
- [Resource Disposal](#resource-disposal)

---

## Installation

```yaml
dependencies:
  synquill: ^0.10.0
  synquill_supabase: ^0.10.0
  supabase: ^2.16.0
```

The package requires Dart `>=3.10.0`. Use the pure Dart `supabase` package;
Flutter applications can create the client through `supabase_flutter` and pass
the shared client into adapters.

`package:supabase` exports a `SortDirection` that clashes with Synquill's, so
files that import both must hide the Supabase one:

```dart
import 'package:supabase/supabase.dart' hide SortDirection;
import 'package:synquill/synquill_contracts.dart';
```

---

## Defining Models and Adapters

Define an adapter mixin:

```dart
mixin TodoSupabaseAdapter on SupabaseApiAdapter<Todo> {
  @override
  SupabaseClient get supabaseClient => appSupabaseClient;

  @override
  String get tableName => 'todos';
}
```

Attach it to the model and run `dart run build_runner build`:

```dart
@SynquillRepository(adapters: [TodoSupabaseAdapter])
class Todo extends SynquillDataModel<Todo> {
  // id, fields, fromJson, toJson, fromDb...
}
```

Adapters can also be written without code generation:
`synquill_supabase/example/main.dart` contains a hand-written
`TodoSupabaseAdapter extends SupabaseApiAdapter<Todo>` with matching
`fromJson`/`toJson`, and `synquill_supabase/example/schema.sql` contains the
Postgres table, RLS policies, and Realtime setup it expects. The example schema
enables RLS, so the program signs in with `SUPABASE_EMAIL`/`SUPABASE_PASSWORD`
before issuing any request.

---

## Write Payload Filtering

`SynquillDataModel` keeps four local bookkeeping fields (`syncStatus`,
`lastSyncedAt`, `createdAt`, `updatedAt`) that `toJson()` implementations usually
serialize. PostgREST rejects unknown columns with `PGRST204`, so the adapter
filters them out of every write:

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
  all call `sanitizeSupabaseWriteJson(toJson(model))`, which returns a new map
  and never mutates the map from `toJson()`.
- Both `camelCase` and `snake_case` spellings are excluded, so `FieldRename.snake`
  and `@JsonKey(name: 'created_at')` models are covered.
- Excluded columns are still returned by reads; server defaults and triggers keep
  owning them.
- Extend the set when the app has extra local-only columns:

```dart
@override
Set<String> get excludedWriteFields => {
      ...SupabaseApiAdapter.defaultExcludedWriteFields,
      'localDraft',
    };
```

- Override `toSupabaseInsertJson` / `toSupabaseUpdateJson` /
  `toSupabaseReplaceJson` when the payload shape differs from the model JSON.

---

## Create, Update & Replace Semantics

### Requirements on `idColumn`

The column named by `idColumn` (default `id`) **must** be `PRIMARY KEY` or
`UNIQUE` in Postgres:

- `createOne` sends `ON CONFLICT (idColumn)`, otherwise Postgres returns
  SQLSTATE `42P10` → `ApiException(statusCode: 400)`.
- `updateOne` and `replaceOne` read `.select()` as a **list**; a filter that
  matched several rows is only detected after the statement ran and raises
  `ApiException(statusCode: 406)`. The unique constraint is what guarantees
  single-row statements.

### Idempotent `createOne`

`useUpsertForCreate` defaults to `true`. When the write payload contains a
non-null id, `createOne` runs:

1. `upsert(..., ignoreDuplicates: true)` —
   `INSERT ... ON CONFLICT DO NOTHING`, which needs only `INSERT` privileges and
   returns the new row when the id was free.
2. If the row already existed and `isAppendOnly == false`, `update(...)` with the
   same payload pushes the current local state (last-write-wins, exactly like
   `updateOne`), so edits merged into a pending create task are never lost.
3. If the update matched zero rows, `selectOne(id)` decides the outcome:
   readable but not updatable (another owner's shared row under RLS) →
   `AuthorizationException`; not readable at all (hidden by RLS) →
   `ConflictException`.

A retried `createOne` therefore never fails with `23505` on the identity column.
Conflicts on other unique columns (`code`, `email`, ...) are not covered by
`ON CONFLICT (idColumn)` and still surface as `ConflictException`.

Without an id value (server-generated ids) or with `useUpsertForCreate => false`,
`createOne` uses a plain `insert`.

### Append-only tables: `isAppendOnly => true`

Tables whose RLS allows `INSERT` + `SELECT` but forbids `UPDATE` should set:

```dart
@override
bool get isAppendOnly => true;
```

- On a duplicate, `createOne` skips the update, logs a warning, and returns the
  existing readable row — idempotent retries without `42501`.
- `updateOne` and `replaceOne` throw `AuthorizationException` immediately,
  without any network request, so a locally edited synced row cannot be reported
  as successfully saved.

### Tables without `ON CONFLICT` support: `useUpsertForCreate => false`

`useUpsertForCreate => false` makes `createOne` use a plain `insert`, without
`ON CONFLICT (idColumn)` and without duplicate recovery. Use it for views or
tables without `PRIMARY KEY`/`UNIQUE` on `idColumn`:

```dart
@override
bool get useUpsertForCreate => false; // no PK/UNIQUE on idColumn
```

Writes still request the written row back (`insert(...).select(...)`), so the
target table needs a `SELECT` policy for the returned columns; without one
Postgres answers `42501` → `AuthorizationException`. A truly write-only table
requires a custom `transport` whose `insert` omits `.select(...)`.

### `updateOne` and `replaceOne`

- `updateOne` sends a PostgREST `PATCH`; zero affected rows raise
  `ApiExceptionNotFound` (never `null`), which is what makes the Synquill
  update → create fallback work.
- `replaceOne` is also a `PATCH` (`update`), because the Dart `postgrest` builder
  has no `PUT`:
  - explicit `null` values in the payload are written as `NULL`;
  - columns missing from the payload — including filtered local metadata and
    server-managed columns — are **not** reset;
  - zero affected rows raise `ApiExceptionNotFound`.
- For upsert semantics, override `replaceOne` and call `transport.upsert(...)`
  with `ignoreDuplicates: false`:

```dart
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
```

---

## Headers

The adapter overrides the REST default with an empty map, so the Supabase SDK
owns the protocol-critical headers:

```dart
@override
FutureOr<Map<String, String>> get baseHeaders => const {};
```

- `SupabaseSdkTransport` ignores `Accept`, `Content-Type`, and `Prefer`
  case-insensitively when it applies headers to a PostgREST builder, so a
  per-call header cannot clobber `Prefer: return=representation` or
  `resolution=ignore-duplicates`.
- All other headers (`X-Synquill-Request`, tenant headers, ...) are forwarded
  with `setHeader`, and per-call headers win over `baseHeaders`.
- The `extra` map stays an adapter-level hook for overrides such as
  `mergeHeaders` or custom request builders; Synquill does not forward it to the
  Supabase SDK as metadata.

---

## Query Mapping

`QueryParams` filters map to Supabase/PostgREST operators:

- equality and inequality: `eq`, `neq`
- comparisons: `gt`, `gte`, `lt`, `lte`
- strings: `ilike` with contains, starts-with, and ends-with patterns; `\`,
  `%`, and `_` in the value are escaped (backslash first), so `50%_off` matches
  only itself
- lists: `in`, `not.in`
- null checks: `is`, `not.is`

Sorting maps to ordered `order` calls. Limit-only pagination maps to `limit`.
Offset pagination maps to an inclusive `range`, so an offset requires a limit.

`findOne(id, queryParams: ...)` applies both the id lookup and supported query
filters, which is useful for tenant or soft-delete constraints.

---

## Realtime

`SupabaseApiAdapter` implements Synquill's realtime adapter contract. Repository
watch methods can use `watchRemote: true` when Supabase Realtime is enabled for
the table.

For reliable delete events, and for update events that need old row data,
configure the table with `REPLICA IDENTITY FULL` and add it to the
`supabase_realtime` publication.

Supabase Realtime supports one Postgres change filter per subscription.
Synquill maps an `id` subscription to an `eq` filter on `idColumn`, or maps one
query filter using `eq`, `neq`, `gt`, `gte`, `lt`, `lte`, or `inList`. Combining
`id` with query filters, passing multiple filters, or using unsupported filter
operators throws `ApiException` instead of subscribing too broadly.

Incoming events are parsed through
`SupabaseRealtimePayload.fromSdk(PostgresChangePayload)`, a strictly typed
factory: `INSERT`/`UPDATE` provide `newRecord`, `DELETE` provides `oldRecord`,
and empty records become `null`.

---

## Error Mapping & Realtime Reconnect

`SupabaseTransportException` exposes `statusCode`, `code`, `details`, `hint`,
`fieldErrors`, `isNetworkError`, `isTimeout`, and `isValidationError`.
`mapSupabaseErrorToSynquillException` converts it into Synquill's exception
hierarchy, which drives `RetryPolicy`.

| Code | `statusCode` | Synquill exception |
|---|---|---|
| `PGRST301`, `PGRST302`, `PGRST303` | `401` | `AuthenticationException` |
| `42501` (`insufficient_privilege`, RLS) | `403` | `AuthorizationException` |
| `23505`, `23P01` | `409` | `ConflictException` |
| `23503`, `23502`, `23514`, `22P02`, `22001`, `22003`, `22007` | `400` | `ValidationException` |
| `PGRST204`, `PGRST205`, `42P01`, `42703`, `42P10` | `400` | `ApiException(statusCode: 400)` |
| `PGRST116`, `details` contains `0 rows` | `404` | `ApiExceptionNotFound` |
| `PGRST116`, other cases | `406` | `ApiException(statusCode: 406)` |
| `40001`, `40P01`, `57014`, `57P01`, `53300`, `PGRST000`, `PGRST001`, `PGRST003` | `503` | `ServerException` (retried) |
| numeric `100..599` | as sent | by status (`429` → retryable `ApiException`, `>=500` → `ServerException`) |

Unknown five-character codes fall back to the SQLSTATE class: `08`, `40`, `53`,
`57` → `503`; `22`, `23` → `400` with `isValidationError: true`; `42` → `400`
without it.

Notes:

- `AuthRetryableFetchException` is tested before `AuthException` (it is a
  subclass) and maps to `NetworkException`, so a network failure during token
  refresh is retried instead of dead-lettering the queue.
- `AuthException` with `403` → `AuthorizationException`; `408`, `425`, `429`,
  `>= 500` → that numeric status; otherwise `AuthenticationException`.
- `400` responses with `fieldErrors` or `isValidationError` become
  `ValidationException`, so constraint violations report per-field errors.
- `PGRST205`/`42P01` deliberately map to `400` and not `404`: `RetryPolicy`
  discards `404` on `delete`, so a missing table would silently drop deletions
  and push updates into the create fallback.
- `23503` keeps `code`, `details`, and `hint` so an application can specialise
  `mapSupabaseErrorToSynquillException`. Prefer declaring the relation with
  `@ManyToOne` in `@SynquillRepository(relations: [...])`, which makes the
  `DependencyResolver` write parents before children.

Realtime `channelError` classification:

| Condition | Result | Queue |
|---|---|---|
| network drop, `null` error, `AuthRetryableFetchException` | `NetworkException` | retried with backoff; the subscription is re-established |
| auth (`jwt expired`, `unauthorized`, non-retryable `AuthException`) | `AuthenticationException` | dead, no resubscribe |
| authorization / RLS (`permission denied`, `forbidden`, `rls policy`, `Unauthorized: You do not have permissions...`) | `AuthorizationException` | dead, no resubscribe |
| configuration (`mismatch between server and client bindings`, `Unable to subscribe... check Realtime is enabled`, `not in publication`, `unknown schema`, `invalid filter`) | `ApiException(statusCode: 400)` | dead, no resubscribe |

Matching uses whole-word/phrase regular expressions, so `urls` never matches
`rls`, and misconfiguration is reported once instead of triggering an endless
resubscribe loop. Transient socket failures reconnect automatically; cancelled
subscriptions ignore late `closed`/`channelError` events.

---

## Customization

Override:

- `schema`, default `public`
- `tableName`, default Synquill plural model type
- `idColumn`, default `id`
- `selectColumns`, default `*`
- `isAppendOnly` (default `false`) and `useUpsertForCreate` (default `true`)
- `excludedWriteFields`
- `toSupabaseInsertJson`, `toSupabaseUpdateJson`, `toSupabaseReplaceJson`
  when write payloads differ from model JSON
- `mapSupabaseErrorToSynquillException`, `parseSupabaseRealtimePayload`, and
  `logger` for custom error or event handling
- `transport` when tests or applications need a custom `SupabaseTransport`
  boundary; transport DTOs and `SupabaseTransportException` are exported by
  `package:synquill_supabase/synquill_supabase.dart`

---

## Resource Disposal

Call `dispose()` on an adapter that is no longer used. It closes the adapter's
realtime stream controllers and cancels their Supabase channel subscriptions.
