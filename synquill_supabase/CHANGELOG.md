## 0.10.0

### Added
- Initial release of `synquill_supabase` with `SupabaseApiAdapter`,
  `SupabaseTransport`, `SupabaseSdkTransport`, `SupabaseQueryPlan`,
  `SupabaseRealtimePayload`, and `SupabaseTransportException`.
- Typed Supabase SDK transport (`supabase: ^2.16.0`) using `.select()` list
  responses for mutations (avoiding PostgREST `PGRST116` message-mismatch
  issues) and case-insensitive stripping of SDK-managed headers (`Accept`,
  `Content-Type`, `Prefer`, `accept-profile`, `content-profile`).
- Idempotent `createOne` (`upsert(ignoreDuplicates: true)` -> `update` ->
  `selectOne`), `ApiExceptionNotFound` on zero-row `updateOne`/`replaceOne`
  (triggering core create-fallback), RLS-aware `deleteOne` (`.select(idColumn)`
  with `selectOne` verification to surface `AuthorizationException` on denied
  deletes while keeping already-deleted rows idempotent), and `isAppendOnly`
  support for append-only tables.
- Write payload filtering (`defaultExcludedWriteFields`,
  `excludedWriteFields`, `sanitizeSupabaseWriteJson`) so Synquill local
  metadata columns are stripped before PostgREST writes.
- `QueryParams` mapping via `QueryNormalizer.normalize(...)` (translating
  `ArgumentError` to `ApiException(statusCode: 400)`, short-circuiting empty
  `inList`, and escaping `%`, `_`, and `\` in `contains`, `startsWith`, and
  `endsWith`).
- Error mapping for PostgREST (`PGRST*`, including `PGRST116` and `PGRST002`),
  PostgreSQL SQLSTATE codes (including SQLSTATE class-level fallbacks), GoTrue
  (`AuthException` and `AuthRetryableFetchException`), typed
  `http.ClientException`, and web-safe conditional `SocketException` detection.
- `RealtimeApiAdapter` support via Supabase Realtime Postgres changes, with
  structured `channelError` classification (network retry vs. terminal
  auth/RLS/configuration failures), filter validation, microtask error
  buffering, and clean disposal.
- Runnable example (`example/main.dart`, hardened `example/schema.sql` with
  `set search_path = ''` and `revoke all ... from anon`) and opt-in local
  Supabase integration tests (`test/integration/supabase/`).

### Requirements
- Dart SDK `>=3.10.0 <4.0.0`, `synquill: ^0.10.0`, `supabase: ^2.16.0`,
  `http: ^1.6.0`.
