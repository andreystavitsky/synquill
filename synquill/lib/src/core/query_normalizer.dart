import 'package:synquill/src/core/query_parameters.dart';

/// Result of normalizing a [QueryParams] via [QueryNormalizer.normalize].
class NormalizedQuery {
  /// Canonicalized filter conditions.
  final List<FilterCondition> filters;

  /// Sort conditions preserved in order.
  final List<SortCondition> sorts;

  /// Validated pagination parameters, if any.
  final PaginationParams? pagination;

  /// `true` when the query contains an unsatisfiable predicate (such as
  /// `inList([])`), meaning backends can short-circuit and return an empty
  /// list.
  final bool isUnsatisfiable;

  /// Creates a [NormalizedQuery].
  const NormalizedQuery({
    this.filters = const [],
    this.sorts = const [],
    this.pagination,
    this.isUnsatisfiable = false,
  });

  /// Converts this normalized query back into a [QueryParams] instance.
  QueryParams toQueryParams() => QueryParams(
        filters: filters,
        sorts: sorts,
        pagination: pagination,
      );

  /// Alias getter for [toQueryParams], used by generated DAOs.
  QueryParams get queryParams => toQueryParams();
}

/// Pure query normalizer shared by all Synquill backends (Drift, REST, GraphQL,
/// and Supabase).
class QueryNormalizer {
  const QueryNormalizer._();

  /// Validates and canonicalizes [queryParams].
  ///
  /// 1. Validates [PaginationParams]: `limit > 0`, `offset >= 0` (throws
  ///    [ArgumentError] otherwise).
  /// 2. Canonicalizes `equals(null)` to `isNull` and `notEquals(null)` to
  ///    `isNotNull`.
  /// 3. Rejects `null` values in `contains`, `startsWith`, `endsWith`, range
  ///    operators, and elements of `inList` / `notInList` with [ArgumentError].
  /// 4. Drops `notInList([])` (tautology) and sets
  ///    [NormalizedQuery.isUnsatisfiable] to `true` for `inList([])`.
  static NormalizedQuery normalize(QueryParams? queryParams) {
    if (queryParams == null) {
      return const NormalizedQuery();
    }

    final pagination = queryParams.pagination;
    if (pagination != null) {
      if (pagination.limit != null && pagination.limit! <= 0) {
        throw ArgumentError.value(
          pagination.limit,
          'pagination.limit',
          'Pagination limit must be greater than 0',
        );
      }
      if (pagination.offset != null && pagination.offset! < 0) {
        throw ArgumentError.value(
          pagination.offset,
          'pagination.offset',
          'Pagination offset must be greater than or equal to 0',
        );
      }
    }

    final normalizedFilters = <FilterCondition>[];
    var isUnsatisfiable = false;

    for (final filter in queryParams.filters) {
      switch (filter.operator) {
        case FilterOperator.equals:
          final val = filter.value;
          if (val is SingleValue && val.value == null) {
            normalizedFilters.add(filter.field.isNull());
          } else {
            normalizedFilters.add(filter);
          }
        case FilterOperator.notEquals:
          final val = filter.value;
          if (val is SingleValue && val.value == null) {
            normalizedFilters.add(filter.field.isNotNull());
          } else {
            normalizedFilters.add(filter);
          }
        case FilterOperator.contains:
        case FilterOperator.startsWith:
        case FilterOperator.endsWith:
        case FilterOperator.greaterThan:
        case FilterOperator.greaterThanOrEqual:
        case FilterOperator.lessThan:
        case FilterOperator.lessThanOrEqual:
          final val = filter.value;
          if (val is SingleValue && val.value == null) {
            throw ArgumentError.value(
              null,
              filter.field.fieldName,
              'Operator ${filter.operator.name} does not accept a null value',
            );
          }
          normalizedFilters.add(filter);
        case FilterOperator.inList:
          final val = filter.value;
          if (val is ListValue) {
            if (val.values.any((element) => element == null)) {
              throw ArgumentError.value(
                val.values,
                filter.field.fieldName,
                'Operator inList does not accept null elements',
              );
            }
            if (val.values.isEmpty) {
              isUnsatisfiable = true;
            } else {
              normalizedFilters.add(filter);
            }
          } else {
            normalizedFilters.add(filter);
          }
        case FilterOperator.notInList:
          final val = filter.value;
          if (val is ListValue) {
            if (val.values.any((element) => element == null)) {
              throw ArgumentError.value(
                val.values,
                filter.field.fieldName,
                'Operator notInList does not accept null elements',
              );
            }
            if (val.values.isEmpty) {
              // Tautology: NOT IN () is always true, so omit it.
              continue;
            }
            normalizedFilters.add(filter);
          } else {
            normalizedFilters.add(filter);
          }
        case FilterOperator.isNull:
        case FilterOperator.isNotNull:
          normalizedFilters.add(filter);
      }
    }

    return NormalizedQuery(
      filters: List<FilterCondition>.unmodifiable(normalizedFilters),
      sorts: List<SortCondition>.unmodifiable(queryParams.sorts),
      pagination: pagination,
      isUnsatisfiable: isUnsatisfiable,
    );
  }
}
