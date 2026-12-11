## 0.10.0

### Added
- Initial release of `synquill_supabase` with `SupabaseApiAdapter`,
  `SupabaseTransport`, `SupabaseSdkTransport`, `SupabaseQueryPlan`,
  `SupabaseRealtimePayload`, and `SupabaseTransportException`.
- Typed Supabase SDK transport (`supabase: ^2.16.0`) using `.select()` list
  responses for mutations (avoiding PostgREST `PGRST116` message-mismatch
  issues) and case-insensitive stripping of SDK-managed headers (`Accept`,
  `Content-Type`, `Prefer`).
- Idempotent `createOne` (`upsert(ignoreDuplicates: true)` -> `update` ->
  `selectOne`), `ApiExceptionNotFound` on zero-row `updateOne`/`replaceOne`
  (triggering core create-fallback), RLS-aware `deleteOne` (`.select(idColumn)`
  with `selectOne` verification to surface `AuthorizationException` on denied
  deletes while keeping already-deleted rows idempotent), and `isAppendOnly`
  support for append-only tables.
- Write payload filtering (`defaultExcludedWriteFields`,
  `excludedWriteFields`, `sanitizeSupabaseWriteJson`) so Synquill local
  metadata columns are stripped before PostgREST writes.
- `QueryParams` mapping for filters, sorting, limit, and range with `%`, `_`,
  and `\` escaping in `contains`, `startsWith`, and `endsWith`.
- Error mapping for PostgREST (`PGRST*`), PostgreSQL SQLSTATE codes (including
  SQLSTATE class-level fallbacks), and GoTrue (`AuthException` and
  `AuthRetryableFetchException`).
- `RealtimeApiAdapter` support via Supabase Realtime Postgres changes, with
  structured `channelError` classification (network retry vs. terminal
  auth/RLS/configuration failures) and clean disposal.
- Runnable example (`example/main.dart`, `example/schema.sql`) and opt-in local
  Supabase integration tests (`test/integration/supabase/`).

### Requirements
- Dart SDK `>=3.10.0 <4.0.0`, `synquill: ^0.10.0`, `supabase: ^2.16.0`.
