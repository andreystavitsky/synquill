import 'dart:async';
import 'dart:convert';

import 'package:gql/ast.dart' as gql_ast;
import 'package:gql/language.dart' as gql_language;
import 'package:meta/meta.dart';
import 'package:synquill/synquill_contracts.dart';
import 'package:synquill/synquill_rest.dart';
import 'package:synquill_graphql/src/graphql_batch_options.dart';
import 'package:synquill_graphql/src/mixins/graphql_error_handling_mixin.dart';
import 'package:synquill_graphql/src/mixins/graphql_response_parsing_mixin.dart';

/// Mixin for executing GraphQL operations using the Dio HTTP client.
mixin GraphQLExecutionMixin<TModel extends SynquillDataModel<TModel>>
    on
        ApiAdapterBase<TModel>,
        DioClientMixin<TModel>,
        GraphQLErrorHandlingMixin<TModel>,
        GraphQLResponseParsingMixin<TModel> {
  final Map<_GraphQLBatchKey, _GraphQLBatch> _pendingBatches =
      <_GraphQLBatchKey, _GraphQLBatch>{};
  final Set<_GraphQLBatchItem> _inFlightBatchItems = <_GraphQLBatchItem>{};
  final Map<String, gql_ast.DocumentNode> _documentCache =
      <String, gql_ast.DocumentNode>{};
  bool _disposed = false;

  /// Configuration for GraphQL HTTP query batching.
  GraphQLBatchOptions get batchOptions => const GraphQLBatchOptions.disabled();

  /// Determines whether a GraphQL operation should use the batch queue.
  ///
  /// Override this to customize batching eligibility. The default
  /// implementation uses only [operation] and [extra]; [variables], [headers],
  /// and [operationName] are provided for subclass-specific decisions.
  @protected
  bool shouldBatchGraphQLOperation({
    required String operation,
    Map<String, dynamic>? variables,
    Map<String, String>? headers,
    String? operationName,
    Map<String, dynamic>? extra,
  }) {
    if (!batchOptions.enabled || extra != null) return false;

    final document = documentFromOperation(operation);
    final operationDefinition = resolveGraphQLOperation(
      document,
      operationName: operationName,
    );
    return operationDefinition.type == gql_ast.OperationType.query;
  }

  /// Parses [operation] into a GraphQL [gql_ast.DocumentNode].
  ///
  /// Results are cached by exact operation string. Parser errors are wrapped
  /// into [ApiException] so callers do not need to depend on `gql` exceptions.
  @protected
  gql_ast.DocumentNode documentFromOperation(String operation) {
    final cached = _documentCache[operation];
    if (cached != null) {
      return cached;
    }

    try {
      final document = gql_language.parseString(operation);
      if (_documentCache.length >= 256) {
        _documentCache.clear();
      }
      _documentCache[operation] = document;
      return document;
    } catch (e) {
      throw ApiException('Invalid GraphQL document: $e');
    }
  }

  /// Resolves the executable operation from [document].
  ///
  /// If [operationName] is null, the document must contain exactly one
  /// operation. Fragment-only documents and ambiguous multi-operation
  /// documents are rejected before transport execution.
  @protected
  gql_ast.OperationDefinitionNode resolveGraphQLOperation(
    gql_ast.DocumentNode document, {
    String? operationName,
  }) {
    final operations =
        document.definitions.whereType<gql_ast.OperationDefinitionNode>();
    final operationList = operations.toList();

    if (operationList.isEmpty) {
      throw ApiException(
        'Invalid GraphQL document: expected an executable operation.',
      );
    }

    if (operationName != null) {
      for (final operation in operationList) {
        if (operation.name?.value == operationName) {
          return operation;
        }
      }
      throw ApiException(
        'Invalid GraphQL document: operation "$operationName" was not found.',
      );
    }

    if (operationList.length == 1) {
      return operationList.single;
    }

    throw ApiException(
      'Invalid GraphQL document: operationName is required when a document '
      'contains multiple operations.',
    );
  }

  /// Cancels pending GraphQL batches and fails queued batch operations.
  ///
  /// In-flight HTTP requests are not cancelled. Their responses are ignored for
  /// operations that were already completed during disposal.
  @protected
  void disposeGraphQLBatching() {
    if (_disposed) return;
    _disposed = true;

    final exception = ApiException('GraphQL adapter has been disposed.');
    for (final batch in _pendingBatches.values) {
      batch.timer.cancel();
      for (final item in batch.items) {
        _completeIfPending(item.completer, exception);
      }
    }
    _pendingBatches.clear();

    for (final item in _inFlightBatchItems.toList()) {
      _completeIfPending(item.completer, exception);
    }
    _inFlightBatchItems.clear();
  }

  /// Core method: sends a GraphQL operation via POST to the endpoint.
  @protected
  Future<Map<String, dynamic>> executeGraphQLOperation({
    required String operation,
    Map<String, dynamic>? variables,
    Map<String, String>? headers,
    String? operationName,
    Map<String, dynamic>? extra,
  }) async {
    if (_disposed) {
      throw ApiException('GraphQL adapter has been disposed.');
    }
    resolveGraphQLOperation(
      documentFromOperation(operation),
      operationName: operationName,
    );

    final operationBody = _GraphQLTransportOperation(
      operation: operation,
      variables: variables,
      operationName: operationName,
    );

    try {
      final shouldBatch = shouldBatchGraphQLOperation(
        operation: operation,
        variables: variables,
        headers: headers,
        operationName: operationName,
        extra: extra,
      );

      final mergedHeaders = await mergeHeadersWithContentType(
        headers,
        extra: extra,
      );

      if (_disposed) {
        throw ApiException('GraphQL adapter has been disposed.');
      }

      if (shouldBatch) {
        return await _enqueueGraphQLOperation(
          operation: operationBody,
          headers: mergedHeaders,
        );
      }

      final response = await _postGraphQLOperation(
        data: operationBody.toJson(),
        headers: mergedHeaders,
        extra: extra,
      );

      final responseData = response.data;
      if (responseData is! Map<String, dynamic>) {
        throw ApiException(
          'Invalid GraphQL response format. Expected JSON Object.',
          statusCode: response.statusCode,
        );
      }

      checkGraphQLErrors(responseData, response.statusCode);

      final data = responseData['data'];
      if (data is! Map<String, dynamic>) {
        return const {};
      }
      return data;
    } on DioException catch (e) {
      throw mapDioErrorToSynquillStorageException(e);
    } catch (e, st) {
      if (e is SynquillStorageException) rethrow;
      logger.severe('Unexpected error executing GraphQL operation', e, st);
      throw ApiException('GraphQL execution failed: $e');
    }
  }

  Future<Response<dynamic>> _postGraphQLOperation({
    required Object data,
    required Map<String, String> headers,
    Map<String, dynamic>? extra,
    bool useZoneCancelToken = true,
  }) {
    return dio.post<dynamic>(
      baseUrl.toString(),
      data: data,
      cancelToken: useZoneCancelToken
          ? NetworkTaskCancellationContext.current?.cancelToken
          : null,
      options: Options(
        headers: headers,
        extra: extra,
      ),
    );
  }

  Future<Map<String, dynamic>> _enqueueGraphQLOperation({
    required _GraphQLTransportOperation operation,
    required Map<String, String> headers,
  }) {
    if (_disposed) {
      return Future<Map<String, dynamic>>.error(
        ApiException('GraphQL adapter has been disposed.'),
      );
    }

    final callerCancelToken =
        NetworkTaskCancellationContext.current?.cancelToken;
    if (callerCancelToken != null && callerCancelToken.isCancelled) {
      return Future<Map<String, dynamic>>.error(
        ApiException('Request cancelled: ${callerCancelToken.cancelError}'),
      );
    }

    final key = _GraphQLBatchKey(
      endpoint: baseUrl.toString(),
      headersKey: _canonicalHeadersKey(headers),
    );
    final batch = _pendingBatches.putIfAbsent(
      key,
      () => _GraphQLBatch(
        timer: Timer(batchOptions.window, () => _flushGraphQLBatch(key)),
      ),
    );

    final completer = Completer<Map<String, dynamic>>();
    if (callerCancelToken != null) {
      unawaited(
        callerCancelToken.whenCancel.then((cancelError) {
          _completeIfPending(
            completer,
            ApiException('Request cancelled: $cancelError'),
          );
        }),
      );
    }

    batch.items.add(
      _GraphQLBatchItem(
        operation: operation,
        headers: headers,
        completer: completer,
      ),
    );

    if (batch.items.length >= batchOptions.maxBatchSize) {
      _flushGraphQLBatch(key);
    }

    return completer.future;
  }

  void _flushGraphQLBatch(_GraphQLBatchKey key) {
    final batch = _pendingBatches.remove(key);
    if (batch == null || batch.items.isEmpty) return;

    batch.timer.cancel();
    unawaited(_executeGraphQLBatch(batch.items));
  }

  Future<void> _executeGraphQLBatch(List<_GraphQLBatchItem> items) async {
    _inFlightBatchItems.addAll(items);

    try {
      final response = await _postGraphQLOperation(
        data: items.map((item) => item.operation.toJson()).toList(),
        headers: items.first.headers,
        useZoneCancelToken: false,
      );

      final responseData = response.data;
      if (responseData is! List || responseData.length != items.length) {
        throw ApiException(
          'Invalid GraphQL batch response format. Expected JSON Array with '
          '${items.length} entries.',
          statusCode: response.statusCode,
        );
      }

      for (var i = 0; i < items.length; i++) {
        final item = items[i];
        try {
          final entry = responseData[i];
          if (entry is! Map<String, dynamic>) {
            throw ApiException(
              'Invalid GraphQL batch response format. Expected JSON Object.',
              statusCode: response.statusCode,
            );
          }

          checkGraphQLErrors(entry, response.statusCode);

          final data = entry['data'];
          _completeIfPending(
            item.completer,
            data is Map<String, dynamic> ? data : const <String, dynamic>{},
          );
        } catch (e, st) {
          _completeIfPending(item.completer, e, st);
        }
      }
    } on DioException catch (e, st) {
      final exception = mapDioErrorToSynquillStorageException(e);
      for (final item in items) {
        _completeIfPending(item.completer, exception, st);
      }
    } catch (e, st) {
      final exception = e is SynquillStorageException
          ? e
          : ApiException('GraphQL batch execution failed: $e');
      for (final item in items) {
        _completeIfPending(item.completer, exception, st);
      }
    } finally {
      _inFlightBatchItems.removeAll(items);
    }
  }

  String _canonicalHeadersKey(Map<String, String> headers) {
    final sortedKeys = headers.keys.toList()..sort();
    return jsonEncode({
      for (final key in sortedKeys) key: headers[key]!,
    });
  }

  void _completeIfPending(
    Completer<Map<String, dynamic>> completer,
    Object valueOrError, [
    StackTrace? stackTrace,
  ]) {
    if (completer.isCompleted) return;
    if (valueOrError is Map<String, dynamic>) {
      completer.complete(valueOrError);
    } else {
      completer.completeError(valueOrError, stackTrace);
    }
  }

  /// Converts [QueryParams] to GraphQL variables.
  @protected
  Map<String, dynamic> queryParamsToGraphQLVariables(QueryParams? queryParams) {
    final normalized = QueryNormalizer.normalize(queryParams);
    final effective = normalized.queryParams;
    if (!effective.hasParameters) {
      return const {};
    }

    final variables = <String, dynamic>{};

    // 1. Map Filters
    if (effective.hasFilters) {
      final filterMap = <String, Map<String, dynamic>>{};
      for (final filter in effective.filters) {
        final fieldName = filter.field.fieldName;
        final op = _getOperatorString(filter.operator);
        final val = _getFilterValue(filter.value);

        final fieldOps = filterMap.putIfAbsent(fieldName, () => {});
        if (fieldOps.containsKey(op)) {
          throw ArgumentError(
            'Duplicate filter operator "$op" for field "$fieldName".',
          );
        }
        fieldOps[op] = val;
      }
      variables['filter'] = filterMap;
    }

    // 2. Map Sorts
    if (effective.hasSorts) {
      final sortList = effective.sorts.map((sort) {
        return {
          'field': sort.field.fieldName,
          'direction':
              sort.direction == SortDirection.ascending ? 'ASC' : 'DESC',
        };
      }).toList();
      variables['sort'] = sortList;
    }

    // 3. Map Pagination
    if (effective.hasPagination) {
      final pag = effective.pagination!;
      variables['pagination'] = {
        'limit': pag.limit,
        'offset': pag.offset,
      };
    }

    return variables;
  }

  String _getOperatorString(FilterOperator op) {
    switch (op) {
      case FilterOperator.equals:
        return 'eq';
      case FilterOperator.notEquals:
        return 'neq';
      case FilterOperator.greaterThan:
        return 'gt';
      case FilterOperator.greaterThanOrEqual:
        return 'gte';
      case FilterOperator.lessThan:
        return 'lt';
      case FilterOperator.lessThanOrEqual:
        return 'lte';
      case FilterOperator.contains:
        return 'contains';
      case FilterOperator.startsWith:
        return 'startsWith';
      case FilterOperator.endsWith:
        return 'endsWith';
      case FilterOperator.inList:
        return 'in';
      case FilterOperator.notInList:
        return 'notIn';
      case FilterOperator.isNull:
        return 'isNull';
      case FilterOperator.isNotNull:
        return 'isNotNull';
    }
  }

  dynamic _getFilterValue(FilterValue value) {
    switch (value) {
      case SingleValue(:final value):
        return _serializeFilterScalar(value);
      case ListValue(:final values):
        return values.map(_serializeFilterScalar).toList();
      case NoValue():
        return true;
    }
  }

  dynamic _serializeFilterScalar(dynamic value) {
    if (value is DateTime) {
      return value.toIso8601String();
    }
    return value;
  }

  /// Executes a single document findOne request.
  @protected
  Future<TModel?> executeFindOneRequest({
    required String query,
    required String responseField,
    required String id,
    Map<String, String>? headers,
    Map<String, dynamic>? extra,
  }) async {
    final data = await executeGraphQLOperation(
      operation: query,
      variables: {'id': id},
      headers: headers,
      extra: extra,
    );
    return parseFindOneGraphQLResponse(data, responseField);
  }

  /// Executes a findOne request, merging [queryParams] variables when present
  /// and delegating to [executeFindOneRequest] otherwise (H13).
  @protected
  Future<TModel?> executeFindOneRequestWithQueryParams({
    required String query,
    required String responseField,
    required String id,
    QueryParams? queryParams,
    Map<String, String>? headers,
    Map<String, dynamic>? extra,
  }) async {
    if (queryParams == null || !queryParams.hasParameters) {
      return executeFindOneRequest(
        query: query,
        responseField: responseField,
        id: id,
        headers: headers,
        extra: extra,
      );
    }
    final normalized = QueryNormalizer.normalize(queryParams);
    if (normalized.isUnsatisfiable) {
      return null;
    }
    final vars = <String, dynamic>{
      'id': id,
      ...queryParamsToGraphQLVariables(normalized.queryParams),
    };
    final data = await executeGraphQLOperation(
      operation: query,
      variables: vars,
      headers: headers,
      extra: extra,
    );
    return parseFindOneGraphQLResponse(data, responseField);
  }

  /// Executes a findAll query request.
  @protected
  Future<List<TModel>> executeFindAllRequest({
    required String query,
    required String responseField,
    QueryParams? queryParams,
    Map<String, String>? headers,
    Map<String, dynamic>? extra,
  }) async {
    final normalized = QueryNormalizer.normalize(queryParams);
    if (normalized.isUnsatisfiable) {
      return <TModel>[];
    }
    final vars = queryParamsToGraphQLVariables(normalized.queryParams);
    final data = await executeGraphQLOperation(
      operation: query,
      variables: vars.isEmpty ? null : vars,
      headers: headers,
      extra: extra,
    );
    return parseFindAllGraphQLResponse(data, responseField);
  }

  /// Executes a createOne mutation request.
  @protected
  Future<TModel?> executeCreateRequest({
    required String mutation,
    required String responseField,
    required TModel model,
    Map<String, String>? headers,
    Map<String, dynamic>? extra,
  }) async {
    final data = await executeGraphQLOperation(
      operation: mutation,
      variables: {'input': toJson(model)},
      headers: headers,
      extra: extra,
    );
    return parseCreateGraphQLResponse(data, responseField);
  }

  /// Executes an updateOne mutation request.
  @protected
  Future<TModel?> executeUpdateRequest({
    required String mutation,
    required String responseField,
    required String id,
    required Map<String, dynamic> updateFields,
    Map<String, String>? headers,
    Map<String, dynamic>? extra,
  }) async {
    final data = await executeGraphQLOperation(
      operation: mutation,
      variables: {'id': id, 'input': updateFields},
      headers: headers,
      extra: extra,
    );
    return parseUpdateGraphQLResponse(data, responseField);
  }

  /// Executes a replaceOne mutation request.
  @protected
  Future<TModel?> executeReplaceRequest({
    required String mutation,
    required String responseField,
    required TModel model,
    Map<String, String>? headers,
    Map<String, dynamic>? extra,
  }) async {
    final data = await executeGraphQLOperation(
      operation: mutation,
      variables: {'id': model.id, 'input': toJson(model)},
      headers: headers,
      extra: extra,
    );
    return parseReplaceGraphQLResponse(data, responseField);
  }

  /// Executes a deleteOne mutation request.
  @protected
  Future<void> executeDeleteRequest({
    required String mutation,
    required String responseField,
    required String id,
    Map<String, String>? headers,
    Map<String, dynamic>? extra,
  }) async {
    final data = await executeGraphQLOperation(
      operation: mutation,
      variables: {'id': id},
      headers: headers,
      extra: extra,
    );
    if (data.containsKey(responseField)) {
      final result = data[responseField];
      if (result == null || result == false) {
        throw ApiException(
          'Delete mutation "$responseField" returned $result for id "$id".',
        );
      }
    } else if (data.isEmpty) {
      throw ApiException(
        'Delete mutation returned empty data; expected "$responseField".',
      );
    } else {
      logger.warning(
        'Delete mutation data did not contain "$responseField" '
        '(keys: ${data.keys.join(', ')}). Consider overriding '
        'deleteResponseField.',
      );
    }
  }
}

class _GraphQLTransportOperation {
  const _GraphQLTransportOperation({
    required this.operation,
    this.variables,
    this.operationName,
  });

  final String operation;
  final Map<String, dynamic>? variables;
  final String? operationName;

  Map<String, dynamic> toJson() {
    return {
      'query': operation,
      if (variables != null) 'variables': variables,
      if (operationName != null) 'operationName': operationName,
    };
  }
}

class _GraphQLBatchKey {
  const _GraphQLBatchKey({
    required this.endpoint,
    required this.headersKey,
  });

  final String endpoint;
  final String headersKey;

  @override
  bool operator ==(Object other) {
    return other is _GraphQLBatchKey &&
        endpoint == other.endpoint &&
        headersKey == other.headersKey;
  }

  @override
  int get hashCode => Object.hash(endpoint, headersKey);
}

class _GraphQLBatch {
  _GraphQLBatch({required this.timer});

  final Timer timer;
  final List<_GraphQLBatchItem> items = <_GraphQLBatchItem>[];
}

class _GraphQLBatchItem {
  _GraphQLBatchItem({
    required this.operation,
    required this.headers,
    required this.completer,
  });

  final _GraphQLTransportOperation operation;
  final Map<String, String> headers;
  final Completer<Map<String, dynamic>> completer;
}
