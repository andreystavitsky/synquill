## 0.10.0

### Added
- Added code generation support for `SupabaseApiAdapter`-backed repositories:
  detects `SupabaseApiAdapter` superclass constraints on adapter mixins,
  generates adapters extending `SupabaseApiAdapter<Model>`, and automatically
  imports `package:synquill_supabase/synquill_supabase.dart` in generated
  aggregate files.
- Added build-time validation rejecting conflicting `GraphQLApiAdapter` and
  `SupabaseApiAdapter` mixins on the same model.

### Changed
- Raised minimum Dart SDK constraint to `>=3.10.0 <4.0.0` and updated code
  generation dependencies (`analyzer: '>=13.0.0 <15.0.0'`,
  `build: '>=3.0.0 <6.0.0'`, `source_gen: '>=3.0.0 <5.0.0'`,
  `drift_dev: ^2.35.0`, `synquill_utils: ^0.10.0`).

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
