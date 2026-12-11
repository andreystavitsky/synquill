## 0.10.0

### Breaking Changes
- Raised minimum Dart SDK constraint to `>=3.10.0 <4.0.0` and aligned
  dependencies (`synquill: ^0.10.0`, `dio: ^5.10.0`).
- Canonicalized all 7 default `*ResponseField` getters (`findOne`, `findAll`,
  `create`, `update`, `replace`, `delete`, `subscribeEvents`) to
  camelCase/PascalCase (for example, `todo_item` -> `todoItem`,
  `createTodo_item` -> `createTodoItem`). Override the getter if your server
  returns snake_case keys.
- Missing expected keys in GraphQL `data` (and `null`/`false`/empty `data` on
  delete mutations) now throw `ApiException` instead of silently returning
  `null` or `[]`.
- `QueryNormalizer.normalize(...)` is now enforced for GraphQL queries:
  `DateTime` filter values serialize to ISO-8601 strings and duplicate
  `(field, operator)` filters are rejected.

### Added
- Added `@protected executeFindOneRequestWithQueryParams(...)` preserving
  `executeFindOneRequest` override compatibility.
- Added opt-in `enforceSecureWebSocket` and `shouldForwardSubscriptionHeader`
  controls for GraphQL subscriptions.

### Changed
- Added `DioExceptionType.transformTimeout` handling in
  `GraphQLErrorHandlingMixin`.
- Hardened batching (`CancelToken` isolation, `_documentCache` cap of 256) and
  subscriptions (active link cancellation on dispose, exact
  `gql_link.ServerException` classification, and web-safe IO error detection).

## 0.9.0

- Updated the `synquill` dependency constraint for the 0.9.x runtime.

## 0.8.2

- Resolve critical runtime and generator issues.

## 0.8.0

- Initial release of `synquill_graphql` package.
- Implements `GraphQLApiAdapter` supporting GraphQL CRUD operations.
- Added modular execution layers via mixins:
  - `GraphQLExecutionMixin` for sending queries/mutations with built-in AST document caching.
  - `GraphQLResponseParsingMixin` for decoding standardized GraphQL response envelopes.
  - `GraphQLSubscriptionMixin` for managing WebSocket subscription lifecycles over `graphql-transport-ws`.
  - `GraphQLErrorHandlingMixin` for mapping remote errors to standard domain exceptions.
- Added query batching engine (`GraphQLBatchOptions`) with execution safety configurations and debouncing logic.
