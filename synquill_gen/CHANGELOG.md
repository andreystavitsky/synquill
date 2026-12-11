## 0.10.0

### Breaking Changes
- Raised minimum Dart SDK constraint to `>=3.10.0 <4.0.0` and updated code
  generation dependencies (`analyzer: '>=11.0.0 <15.0.0'`,
  `build: '>=3.0.0 <6.0.0'`, `source_gen: ^4.0.0`,
  `drift_dev: ^2.32.0`, `synquill_utils: ^0.10.0`).
- `FieldValidator` now rejects unsupported field types at build time with
  `InvalidGenerationSourceError`.
- `ModelAnalyzer` now validates `ManyToOne` foreign key fields (default
  `${camelCase(targetType)}Id` and `String`/`String?` types) and skips concrete
  computed getters while keeping `@freezed` abstract getters.
- Generated DAOs now throw `ArgumentError` on unsupported `(operator, fieldType)`
  pairs.
- Upgraded generated `SyncQueueItems` table schema with `lease_expires_at`,
  `revision`, updated defaults (`id_negotiation_status = 'completed'`,
  `status = 'pending'`), and partial unique indexes (`idx_sync_queue_active_op`,
  `idx_temporary_client_id`). Code must be re-generated via `build_runner`.

### Added
- Added code generation support for `SupabaseApiAdapter`-backed repositories:
  detects `SupabaseApiAdapter` superclass constraints on adapter mixins,
  generates adapters extending `SupabaseApiAdapter<Model>`, and automatically
  imports `package:synquill_supabase/synquill_supabase.dart` in generated
  aggregate files.
- Added build-time validation rejecting conflicting `GraphQLApiAdapter` and
  `SupabaseApiAdapter` mixins on the same model.
- Generated `SynquillDatabase` now invokes
  `SynquillMigrations.migrateInternalTables(...)` in `beforeOpen` (with
  `CREATE INDEX IF NOT EXISTS` statements for `mappedBy` and `createdAt`) and
  supports an optional `onBeforeOpen` callback.
- Generated DAOs now use `QueryNormalizer.normalize(...)`, typed
  `notExistsQuery` in `tryGetAllWithoutPendingSyncOps`, Dart fallback for
  `> 500` IDs in `getAllExcludingIds`, and proper `LIKE` escaping.
- Generated repositories now implement `disposeAdapterIfInitialized()`.

### Changed
- `ModelAnalyzer` now respects `@JsonKey` annotations.
- `build.yaml` aligns `aggregateBuilder` outputs and `runs_before` with
  `drift_dev`.
- `AggregateBuilder` caches `ClassElement` lookups in a single pass.

### Deprecated
- `ModelInfo.endpoint`, `FieldInfo.mappedBy`, and `FieldInfo.cascadeDelete`.

## 0.9.0

### Added
- Added code generation support for `@SynquillIdKey`.
- Added inference of custom id JSON keys from `@JsonKey(name: ...)` on the
  model `id` field when `@SynquillIdKey` is not present.
- Generated model metadata now registers custom API JSON id keys with the
  runtime registry.
- Generated repositories pass custom id JSON keys into server-ID negotiation.
- Generated `$replaceIdEverywhere` methods now update the configured API JSON
  id key instead of hardcoding `id`.

## 0.8.3

### Changed
- Generated ManyToOne watch methods now watch the source object with
  `DataLoadPolicy.localOnly` explicitly, derive a foreign-key stream, apply
  `distinct()`, and only switch target watchers when the foreign key changes.

## 0.8.2

- Resolve critical runtime and generator issues.

## 0.8.1

### Fixes
- Generated repositories now reuse their adapter instance so stateful adapter
  features such as GraphQL HTTP query batching keep their per-adapter state.

## 0.8.0

### Improvements
- Added support for generating adapters extending `GraphQLApiAdapter` based on base class constraints resolved during model analysis.
- Generated relationship watchers (`watchRemote`, `retryOnFail`, etc.) now properly accept and forward realtime parameters.
- Added inline warnings to generated relationship loaders warning of potential N+1 subscription performance issues.

## 0.7.1
* Fixes typos in `synquill_gen`

## 0.7.0
- **Breaking Change**: Migrated the generator's internal `part`/`part of` structure to independent modular libraries and moved internal files to `lib/src/`.
- Generate implementation for `getAllExcludingIds` in DAOs.
- Explicitly add `@override` to `saveModel`, `deleteById`, and `deleteAll` in generated code.
- Synchronized version with `synquill`.

## 0.5.1
- Generate `localOnly` property for repository implementations.
> Note: code must be re-generated via build_runner

## 0.5.0
- Initial version.
