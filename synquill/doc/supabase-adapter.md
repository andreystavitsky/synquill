# Supabase API Adapter

The `synquill_supabase` package lets Synquill repositories use Supabase as the
remote API data source. It is a sibling transport package to
`synquill_graphql`.

## Table of Contents

- [Installation](#installation)
- [Defining Models and Adapters](#defining-models-and-adapters)
- [Table Requirements](#table-requirements)
- [Write Payload Filtering](#write-payload-filtering)
- [Create, Update, Replace & Delete Semantics](#create-update-replace--delete-semantics)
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
  # If using code generation:
  json_annotation: ^4.9.0

dev_dependencies:
  # If using code generation:
  synquill_gen: ^0.10.0
  json_serializable: ^6.9.5
  build_runner: ^2.15.2
```

The package requires Dart `>=3.10.0`. Use the pure Dart `supabase` package;
Flutter applications can create the client through `supabase_flutter` and pass
the shared client into adapters.

`package:supabase` (and `package:supabase_flutter`) export `SortDirection`
(which clashes with Synquill's `SortDirection`) and a top-level `toJson` helper
(which shadows `ApiAdapterBase.toJson(model)` inside adapter overrides). Hide
both in files that import Synquill alongside Supabase:

```dart
import 'package:supabase/supabase.dart' hide SortDirection, toJson;
import 'package:synquill/synquill.dart';
// Or `package:synquill/synquill_contracts.dart` in standalone transport files.
```

---

## Defining Models and Adapters

Define an adapter mixin and attach it to a `@JsonSerializable()` model (so
`json_serializable` generates `fromJson` and `toJson` into `todo.g.dart`):

```dart
import 'package:json_annotation/json_annotation.dart';
import 'package:supabase/supabase.dart' hide SortDirection, toJson;
import 'package:synquill/synquill.dart';
import 'package:synquill_supabase/synquill_supabase.dart';

part 'todo.g.dart';

final appSupabaseClient = SupabaseClient(supabaseUrl, supabaseAnonKey);
// Or, when using supabase_flutter:
// final appSupabaseClient = Supabase.instance.client;

mixin TodoSupabaseAdapter on SupabaseApiAdapter<Todo> {
  @override
  SupabaseClient get supabaseClient => appSupabaseClient;

  @override
  String get tableName => 'todos';
}

@JsonSerializable()
@SynquillRepository(adapters: [TodoSupabaseAdapter])
class Todo extends SynquillDataModel<Todo> {
  // id, fields, constructors, _$TodoFromJson / _$TodoToJson...
}
```

Then run `dart run build_runner build`.

### Code generation notes

- `synquill_gen` detects Supabase adapters from a direct
  `on SupabaseApiAdapter<T>` constraint on the adapter mixin. A mixin
  constrained on a custom intermediate base class is not automatically
  recognized as extending `SupabaseApiAdapter`.
- A single `@SynquillRepository` model cannot mix `GraphQLApiAdapter` and
  `SupabaseApiAdapter` mixins — the generator rejects conflicting transport
  bases at build time with a `StateError`.

Adapters can also be written without code generation:
`synquill_supabase/example/main.dart` contains a hand-written
`TodoSupabaseAdapter extends SupabaseApiAdapter<Todo>` with matching
`fromJson`/`toJson`, and `synquill_supabase/example/schema.sql` contains the
Postgres table, RLS policies, and Realtime setup it expects. The example schema
enables RLS, so the program signs in with `SUPABASE_EMAIL`/`SUPABASE_PASSWORD`
before issuing any request.

---

## Table Requirements

For full CRUD, RLS, and Realtime support, configure each backing Postgres table
as follows:

- **`idColumn` (default `id`):**
  - Must be a **string** column (`text` or `uuid`). Integer / `bigint` columns
    break `fromJson` (`SynquillDataModel.id` is `String`) and realtime `DELETE`
    event parsing.
  - Must be `PRIMARY KEY` or `UNIQUE` so `createOne` (`ON CONFLICT (idColumn)`,
    otherwise SQLSTATE `42P10` → `400`) and single-row `updateOne`/`replaceOne`
    (otherwise `406`) work reliably.
  - Must specifically be the **`PRIMARY KEY`** when using Realtime `DELETE`
    with RLS enabled, because Supabase Realtime scrubs `oldRecord` down to
    primary key columns only.
- **Grants & RLS policies:**
  - `GRANT SELECT, INSERT, UPDATE, DELETE` to the calling role (`authenticated`
    or `anon` as appropriate).
  - **`SELECT` policy:** required for reads, for `.select(...)` return values on
    `createOne` / `updateOne` / `replaceOne`, and for `deleteOne` verification.
  - **`INSERT` policy:** required for `createOne`.
  - **`UPDATE` policy:** required for `updateOne` / `replaceOne` and for
    `createOne` duplicate recovery (unless `isAppendOnly => true`).
  - **`DELETE` policy:** required for `deleteOne`.
- **Realtime:**
  - Add the table to the `supabase_realtime` publication.
  - `REPLICA IDENTITY FULL` is optional: it populates full old row values on
    `UPDATE` (and on `DELETE` when RLS is disabled).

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

## Create, Update, Replace & Delete Semantics

### Requirements on `idColumn`

See [Table Requirements](#table-requirements) for the full Postgres checklist
(`text`/`uuid` type, `PRIMARY KEY`/`UNIQUE` constraint, and `PRIMARY KEY`
requirement for Realtime `DELETE` under RLS).

### Idempotent `createOne`

`useUpsertForCreate` defaults to `true`. Idempotent upsert is activated **only**
when `toSupabaseInsertJson(model)` contains a non-null value under the **exact
key `idColumn`**. If `idColumn` is customized (for example `todo_id`) while
`toJson()` still emits `id`, or if `idColumn` was added to
`excludedWriteFields`, `createOne` silently falls back to a plain `insert` and
retries fail with `23505`.

When `values[idColumn]` is non-null, `createOne` runs:

1. `upsert(..., ignoreDuplicates: true)` —
   `INSERT ... ON CONFLICT DO NOTHING`, which needs only `INSERT` write
   privileges (plus `SELECT` for `.select()` to return the inserted row — no
   `UPDATE` policy is required) and returns the new row when the id was free.
2. If the row already existed and `isAppendOnly == false`, `update(...)` with
   `toSupabaseUpdateJson(model)` pushes the current local state
   (last-write-wins, like `updateOne`), so edits merged into a pending create
   task are never lost. By default `toSupabaseUpdateJson` returns the same map
   as `toSupabaseInsertJson`, unless you override one of them.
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
  existing readable row — idempotent retries without `42501`. If the existing
  row is not readable (hidden by `SELECT` RLS), `createOne` throws
  `ConflictException`.
- `updateOne` and `replaceOne` throw `AuthorizationException` immediately,
  without any network request, so a locally edited synced row cannot be reported
  as successfully saved.
- `deleteOne` is not blocked locally by `isAppendOnly`: if an append-only table
  has no `DELETE` RLS policy, `deleteOne` throws `AuthorizationException` once
  the zero-row delete is verified against `selectOne`, while tables that allow
  `DELETE` alongside insert-only writes continue to work.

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
  if (isAppendOnly) {
    throw AuthorizationException(
      'Supabase replaceOne is not supported on append-only table '
      '"$schema.$tableName".',
    );
  }
  final Map<String, dynamic>? row;
  try {
    row = await transport.upsert(
      SupabaseMutationRequest(
        schema: schema,
        table: tableName,
        selectColumns: selectColumns,
        idColumn: idColumn,
        values: toSupabaseReplaceJson(model),
        headers: await mergeHeaders(headers, extra: extra),
      ),
    );
  } on SupabaseTransportException catch (error) {
    throw mapSupabaseErrorToSynquillException(error);
  }
  if (row == null) return null;
  try {
    return fromJson(row);
  } catch (error) {
    throw ApiException('Failed to parse Supabase row for replaceOne: $error');
  }
}
```

Keep two requirements in mind when overriding `replaceOne` with `upsert`:

- Postgres requires both `INSERT` and `UPDATE` RLS policies (plus `SELECT` to
  return the row).
- The payload must include every `NOT NULL` column without a server default;
  otherwise the `INSERT` path of `UPSERT` fails with `23502`
  (`ValidationException`).

### `deleteOne`

- `SupabaseSdkTransport.delete` sends
  `.delete().eq(idColumn, id).select(idColumn)`, so the table needs a `SELECT`
  policy alongside `DELETE` (same as writes).
- When a row is deleted, `deleteOne` completes in a single request.
- When zero rows are deleted, the transport checks `selectOne` for `idColumn`:
  - if the row is still readable (for example, a shared row whose `DELETE` RLS
    policy denied the caller), `deleteOne` throws `AuthorizationException`
    instead of silently succeeding;
  - if the row is not readable, `deleteOne` returns without error — making
    retries of already-deleted rows idempotent. Note, however, that if a row
    exists on the server but is hidden from the caller by a `SELECT` RLS policy
    (and also denied by `DELETE` RLS), Postgres does not distinguish it from a
    missing row, so `deleteOne` succeeds silently while the server row remains.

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
- `Authorization` and `apikey` are **not** filtered out: passing them via
  `baseHeaders` or per-call `headers` intentionally overrides the Supabase
  SDK's default auth/API key headers. Avoid setting them unless you explicitly
  want to override the active client session.
- The `extra` map stays an adapter-level hook for overrides such as
  `mergeHeaders` or custom request builders; Synquill does not forward it to the
  Supabase SDK as metadata.

---

## Query Mapping

`QueryParams` filters map to Supabase/PostgREST operators:

- equality and inequality: `eq`, `neq` (passing `null` to single-value filters
  such as `equals(null)` throws `ApiException(statusCode: 400)`; use `isNull` /
  `isNotNull` instead)
- comparisons: `gt`, `gte`, `lt`, `lte`
- strings: `ilike` (case-insensitive) with contains, starts-with, and ends-with
  patterns. Note that PostgreSQL `ILIKE` is case-insensitive for full Unicode,
  which can differ from local SQLite/Drift `LIKE` on non-ASCII characters. `\`,
  `%`, and `_` in the value are escaped (backslash first), so `50%_off` matches
  only itself (case-insensitively). **PostgREST limitation:** PostgREST
  unconditionally rewrites `*` to `%` in `like`/`ilike` patterns before
  PostgreSQL sees them, so `*` in user input acts as a wildcard and cannot be
  escaped to match a literal `*` via `ilike`.
- lists: `in`, `not.in` (an empty list throws `ApiException`)
- null checks: `is`, `not.is`

Sorting maps to ordered `order` calls. Limit-only pagination maps to `limit`.
Offset pagination maps to an inclusive `range`, so an offset requires a limit.
Invalid pagination (`limit <= 0`, `offset < 0`, or `offset` without `limit`)
throws `ApiException`.

`findOne(id, queryParams: ...)` applies both the id lookup and supported query
filters, which is useful for tenant or soft-delete constraints.

---

## Realtime

`SupabaseApiAdapter` implements Synquill's realtime adapter contract. Repository
watch methods can use `watchRemote: true` when Supabase Realtime is enabled for
the table.

Add the table to the `supabase_realtime` publication. Setting
`REPLICA IDENTITY FULL` is useful when you want full old row values in
`UPDATE` events (and in `DELETE` events when RLS is disabled; with RLS enabled,
Supabase Realtime still sends only primary key columns in `DELETE`
`oldRecord`).

After signing in, push the session token to Realtime explicitly before
subscribing so the first channel join does not race the SDK's asynchronous auth
listener (see `synquill_supabase/example/main.dart`):

```dart
final auth = await client.auth.signInWithPassword(
  email: email,
  password: password,
);
await client.realtime.setAuth(auth.session?.accessToken);
// Or reuse the active session:
// await client.realtime.setAuth(client.auth.currentSession?.accessToken);
```

Supabase Realtime supports one Postgres change filter per subscription.
Synquill maps an `id` subscription to an `eq` filter on `idColumn`, or maps one
query filter using `eq`, `neq`, `gt`, `gte`, `lt`, `lte`, or `inList`. Combining
`id` with query filters, passing multiple filters, or using unsupported filter
operators throws `ApiException` instead of subscribing too broadly.

Incoming events are parsed through
`SupabaseRealtimePayload.fromSdk(PostgresChangePayload)`, a strictly typed
factory: `INSERT`/`UPDATE` provide `newRecord`, `DELETE` provides `oldRecord`,
and empty records become `null`.

Supabase Realtime limitations to keep in mind:

- **DELETE events are not filterable and bypass RLS:** Supabase Realtime does
  not apply subscription filters to `DELETE` events and does not apply `SELECT`
  RLS policies to `DELETE` events — primary keys of deleted rows are broadcast
  to all subscribers on the table, regardless of filter or row ownership.
- **RLS and `oldRecord`:** When RLS is enabled, Supabase Realtime scrubs
  `oldRecord` to primary key columns only (even with `REPLICA IDENTITY FULL`).
  Because delete event parsing reads `idColumn` from `oldRecord`, `idColumn`
  must be the table's `PRIMARY KEY` (and a string column) for `DELETE` events
  to parse.
- **`in` filter limit:** Supabase Realtime supports at most 100 values in an
  `in` filter (this server-side limit is not validated client-side by Synquill).
- **`selectColumns` ignored:** Realtime Postgres Changes always delivers all
  table columns to `fromJson`, regardless of `selectColumns`.
- **Sorting and pagination ignored:** `QueryParams` sorting and pagination are
  silently ignored by Realtime subscriptions; only filters are sent.
- **Rows leaving filter / RLS scope on `UPDATE`:** Per the
  [Supabase Postgres Changes documentation](https://supabase.com/docs/guides/realtime/postgres-changes),
  Supabase evaluates subscription filters and `SELECT` RLS policies against the
  new row state on `UPDATE`. If an `UPDATE` causes a row to stop matching the
  filter or RLS policy, Supabase does not emit a removal event, so the local
  cache can remain stale until the next `findAll`/`findOne`.
- **Soft deletes (`applyRealtimeDelete`):** Incoming `DELETE` events trigger
  repository cascade deletion via `applyRealtimeDelete`. To customize this for
  soft deletes, subclass the generated repository (for example
  `class CustomTodoRepository extends TodoRepository`), override
  `applyRealtimeDelete`, and register it with
  `SynquillRepositoryProvider.register<Todo>((db) => CustomTodoRepository(db))`
  after `SynquillStorage.init(...)` (or handle soft deletes as `UPDATE` events
  on a `deleted_at` column when the backend does not run SQL `DELETE`).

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
| numeric `100..599` | as sent | by status (`410` → `ApiExceptionGone`, `429` → retryable `ApiException`, `>=500` → `ServerException`) |
| unknown non-SQLSTATE / `null` code | `null` | `ApiException(statusCode: null)` (terminal) |

Unknown five-character codes fall back to the SQLSTATE class: `08`, `40`, `53`,
`57` → `503`; `22`, `23` → `400` with `isValidationError: true`; `42` → `400`
without it.

Notes:

- `AuthRetryableFetchException` is tested before `AuthException` (it is a
  subclass) and maps to `NetworkException`, so a network failure during token
  refresh is retried instead of dead-lettering the queue.
- `AuthUnknownException` wrapping a `TimeoutException`, `SocketException`, or
  `ClientException` maps to `NetworkException` (retried).
- `AuthException` with `403` → `AuthorizationException`; `408`, `425`, `429`,
  `>= 500` → that numeric status; otherwise `AuthenticationException`.
- `400` responses with `isValidationError: true` (or `fieldErrors != null`)
  become `ValidationException`. Note that `SupabaseSdkTransport` does **not**
  populate `fieldErrors` (`fieldErrors` is `null` unless a custom
  `SupabaseTransport` or `mapSupabaseErrorToSynquillException` override parses
  Postgres `details`).
- `PGRST205`/`42P01` deliberately map to `400` and not `404`: `RetryPolicy`
  discards `404` on `delete`, so a missing table would silently drop deletions
  and push updates into the create fallback.
- `23503` keeps `code`, `details`, and `hint` so an application can specialise
  `mapSupabaseErrorToSynquillException`. Prefer declaring the relation with
  `@ManyToOne` in `@SynquillRepository(relations: [...])`, which makes the
  `DependencyResolver` write parents before children.

Realtime subscriptions do **not** run through the sync queue: reconnection is
handled by Synquill's repository realtime loop when `watchRemote: true`,
`retryOnFail: true` (the default), and `RetryPolicy` classifies the error as
retryable.

Realtime status and `channelError` classification:

| Condition / status | Result | Realtime reconnect (`retryOnFail: true`) |
|---|---|---|
| `timedOut`, `closed`, network drop, `null` error, `AuthRetryableFetchException`, `AuthException` with retryable status (`408`, `425`, `429`, `>= 500`), or any other unrecognized `channelError` | `NetworkException` | retried with backoff; the subscription is re-established |
| auth (`jwt expired`, `unauthorized`, non-retryable `AuthException`) | `AuthenticationException` | terminal, no resubscribe |
| authorization / RLS (`permission denied`, `forbidden`, `rls policy`, `Unauthorized: You do not have permissions...`) | `AuthorizationException` | terminal, no resubscribe |
| configuration (`mismatch between server and client bindings`, `Unable to subscribe... check Realtime is enabled`, `not in publication`, `publication .* does not exist`, `relation .* does not exist`, `unknown schema`, `invalid filter`) | `ApiException(statusCode: 400)` | terminal, no resubscribe |

Matching uses whole-word/phrase regular expressions, so `urls` never matches
`rls`, and misconfiguration is reported once instead of triggering an endless
resubscribe loop. Retryable `AuthException` statuses (`408`, `425`, `429`,
`>= 500`) reconnect even if the error message looks auth-related, and any
unrecognized `channelError` defaults to `NetworkException` (retrying with
backoff indefinitely while `retryOnFail: true`). Cancelled subscriptions ignore
late `closed`, `timedOut`, and `channelError` events.

---

## Customization

Override:

- `schema`, default `public`
- `tableName`, default `pluralType` — plural `snake_case` of the model class
  name (for example `TodoItem` → `todo_items`)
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

- Call `adapter.dispose()` on a hand-managed adapter when it is no longer used.
  It emits `ApiException('Supabase adapter has been disposed.')` to active
  realtime stream listeners, closes their controllers, and cancels their
  Supabase channel subscriptions.
- `adapter.dispose()` does **not** close `SupabaseClient`; the application
  remains responsible for calling `client.dispose()`.
- For generated repositories, `SynquillRepositoryBase.dispose()` /
  `disposeRealtime()` (and `SynquillStorage.close()`) cancel active realtime
  stream subscriptions — which removes their Supabase channels — without
  calling `adapter.dispose()`.
