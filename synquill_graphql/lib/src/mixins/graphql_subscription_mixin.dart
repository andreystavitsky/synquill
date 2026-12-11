import 'dart:async';

import 'package:gql/ast.dart' as gql_ast;
import 'package:gql_exec/gql_exec.dart' as gql_exec;
import 'package:gql_link/gql_link.dart' as gql_link;
import 'package:gql_websocket_link/gql_websocket_link.dart';
import 'package:meta/meta.dart';
import 'package:synquill/synquill_contracts.dart';
import 'package:synquill_graphql/src/mixins/graphql_error_handling_mixin.dart';
import 'package:synquill_graphql/src/mixins/graphql_execution_mixin.dart';
import 'package:synquill_graphql/src/mixins/graphql_io_error_helper_stub.dart'
    if (dart.library.io) 'package:synquill_graphql/src/mixins/graphql_io_error_helper_io.dart';
import 'package:synquill_graphql/src/mixins/graphql_response_parsing_mixin.dart';

/// Mixin for executing GraphQL subscriptions over `graphql-transport-ws`.
mixin GraphQLSubscriptionMixin<TModel extends SynquillDataModel<TModel>>
    on
        ApiAdapterBase<TModel>,
        GraphQLErrorHandlingMixin<TModel>,
        GraphQLResponseParsingMixin<TModel>,
        GraphQLExecutionMixin<TModel> {
  final Set<StreamController<dynamic>> _activeSubscriptionControllers =
      <StreamController<dynamic>>{};
  final Set<StreamSubscription<gql_exec.Response>>
      _activeLinkSubscriptions = <StreamSubscription<gql_exec.Response>>{};
  final Set<gql_link.Link> _activeSubscriptionLinks = <gql_link.Link>{};
  bool _subscriptionsDisposed = false;

  /// When `true`, rejects non-loopback `ws://` subscription endpoints (H11).
  bool get enforceSecureWebSocket => false;

  /// WebSocket endpoint for GraphQL subscriptions.
  ///
  /// Defaults to the same host and path as [baseUrl], with `https` mapped to
  /// `wss` and `http` mapped to `ws`.
  Uri get graphqlSubscriptionEndpoint {
    final endpoint = baseUrl;
    final scheme = switch (endpoint.scheme) {
      'https' => 'wss',
      'http' => 'ws',
      _ => endpoint.scheme,
    };
    return endpoint.replace(scheme: scheme);
  }

  /// GraphQL subscription string for watching one model by ID.
  ///
  /// Return null to keep [subscribeOne] unsupported for this adapter.
  String? get subscribeOneSubscription => null;

  /// GraphQL subscription string for watching a collection of models.
  ///
  /// Return null to keep [subscribeAll] unsupported for this adapter.
  String? get subscribeAllSubscription => null;

  /// GraphQL subscription string for transport-neutral realtime events.
  ///
  /// Return null to keep repository-level realtime cache sync unsupported.
  String? get subscribeEventsSubscription => null;

  /// Response field used by [subscribeOne].
  String get subscribeOneResponseField => findOneResponseField;

  /// Response field used by [subscribeAll].
  String get subscribeAllResponseField => findAllResponseField;

  /// Response field used by [subscribeEvents].
  String get subscribeEventsResponseField => '${_camelCaseType(type)}Events';

  String _camelCaseType(String s) {
    if (s.isEmpty) return s;
    final parts = s.split('_').where((p) => p.isNotEmpty).toList();
    if (parts.isEmpty) return s;
    final first = parts.first;
    final camelFirst = first[0].toLowerCase() + first.substring(1);
    final rest = parts.skip(1).map(
          (p) => p[0].toUpperCase() + p.substring(1),
        );
    return '$camelFirst${rest.join()}';
  }

  /// Response JSON key for findOne queries.
  String get findOneResponseField;

  /// Response JSON key for findAll queries.
  String get findAllResponseField;

  /// Subscribes to real-time updates for a single model by [id].
  Stream<TModel?> subscribeOne(
    String id, {
    Map<String, String>? headers,
    Map<String, dynamic>? extra,
    String? operationName,
  }) {
    final subscription = subscribeOneSubscription;
    if (subscription == null) {
      return Stream<TModel?>.error(
        ApiException('subscribeOneSubscription is not configured.'),
      );
    }

    return executeGraphQLSubscription<TModel?>(
      subscription: subscription,
      variables: {'id': id},
      headers: headers,
      extra: extra,
      operationName: operationName,
      parseData: (data) => parseSubscribeOneGraphQLResponse(
        data,
        subscribeOneResponseField,
      ),
    );
  }

  /// Subscribes to real-time updates for a list of models.
  Stream<List<TModel>> subscribeAll({
    QueryParams? queryParams,
    Map<String, String>? headers,
    Map<String, dynamic>? extra,
    String? operationName,
  }) {
    final subscription = subscribeAllSubscription;
    if (subscription == null) {
      return Stream<List<TModel>>.error(
        ApiException('subscribeAllSubscription is not configured.'),
      );
    }

    final normalized = QueryNormalizer.normalize(queryParams);
    if (normalized.isUnsatisfiable) {
      return Stream<List<TModel>>.value(const []);
    }
    final variables = queryParamsToGraphQLVariables(normalized.queryParams);
    return executeGraphQLSubscription<List<TModel>>(
      subscription: subscription,
      variables: variables.isEmpty ? null : variables,
      headers: headers,
      extra: extra,
      operationName: operationName,
      parseData: (data) => parseSubscribeAllGraphQLResponse(
        data,
        subscribeAllResponseField,
      ),
    );
  }

  /// Subscribes to transport-neutral realtime events for repository cache sync.
  Stream<RealtimeEvent<TModel>> subscribeEvents({
    String? id,
    QueryParams? queryParams,
    Map<String, String>? headers,
    Map<String, dynamic>? extra,
  }) {
    final subscription = subscribeEventsSubscription;
    if (subscription == null) {
      return Stream<RealtimeEvent<TModel>>.error(
        ApiException('subscribeEventsSubscription is not configured.'),
      );
    }

    final normalized = QueryNormalizer.normalize(queryParams);
    if (normalized.isUnsatisfiable) {
      return Stream<RealtimeEvent<TModel>>.empty();
    }
    final variables = <String, dynamic>{};
    if (id != null) {
      variables['id'] = id;
    }
    variables.addAll(queryParamsToGraphQLVariables(normalized.queryParams));

    return executeGraphQLSubscription<RealtimeEvent<TModel>>(
      subscription: subscription,
      variables: variables.isEmpty ? null : variables,
      headers: headers,
      extra: extra,
      parseData: (data) => parseSubscribeEventGraphQLResponse(
        data,
        subscribeEventsResponseField,
      ),
    );
  }

  /// Creates the [gql_link.Link] used for one subscription stream.
  ///
  /// Realtime repository watchers own their retry policy. Direct GraphQL
  /// subscription users can override this for transport-specific retry
  /// behavior.
  @protected
  gql_link.Link createSubscriptionLink({
    required Uri endpoint,
    Map<String, String>? headers,
    Map<String, dynamic>? extra,
  }) {
    _validateWebSocketEndpoint(endpoint);
    return TransportWebSocketLink(
      TransportWsClientOptions(
        socketMaker: WebSocketMaker.url(() => endpoint.toString()),
        connectionParams: () => buildSubscriptionInitialPayload(
          headers: headers,
          extra: extra,
        ),
      ),
    );
  }

  void _validateWebSocketEndpoint(Uri endpoint) {
    if (endpoint.scheme != 'ws') return;
    final host = endpoint.host.toLowerCase();
    final isLoopback = host == 'localhost' ||
        host == '127.0.0.1' ||
        host == '::1' ||
        host == '[::1]';
    if (isLoopback) return;

    final message =
        'Insecure WebSocket subscription endpoint "$endpoint" uses ws:// on '
        'non-loopback host "${endpoint.host}". Use wss:// in production.';
    if (enforceSecureWebSocket) {
      throw ApiException(message);
    }
    logger.warning(message);
  }

  /// Determines whether a header with lowercased [normalizedName] should be
  /// forwarded in the WebSocket `connection_init` payload.
  @protected
  bool shouldForwardSubscriptionHeader(String normalizedName) {
    const blockedHeaders = {
      'cookie',
      'set-cookie',
      'proxy-authorization',
      'content-type',
      'host',
      'user-agent',
      'accept',
      'content-length',
    };
    if (blockedHeaders.contains(normalizedName)) return false;

    const allowedAuthHeaders = {
      'authorization',
      'x-api-key',
      'apikey',
      'x-auth-token',
      'x-access-token',
    };
    return allowedAuthHeaders.contains(normalizedName) ||
        normalizedName.startsWith('x-');
  }

  /// Builds the `connection_init` payload for the subscription transport.
  @protected
  FutureOr<Map<String, Object?>?> buildSubscriptionInitialPayload({
    Map<String, String>? headers,
    Map<String, dynamic>? extra,
  }) async {
    final mergedHeaders = await mergeHeaders(headers, extra: extra);
    final filtered = <String, Object?>{};
    for (final entry in mergedHeaders.entries) {
      if (shouldForwardSubscriptionHeader(entry.key.toLowerCase())) {
        filtered[entry.key] = entry.value;
      }
    }
    return filtered.isEmpty ? null : filtered;
  }

  /// Builds the [gql_exec.Request] sent through the subscription [Link].
  @protected
  gql_exec.Request buildSubscriptionRequest({
    required gql_ast.DocumentNode document,
    Map<String, dynamic>? variables,
    String? operationName,
    Map<String, dynamic>? extra,
  }) {
    return gql_exec.Request(
      operation: gql_exec.Operation(
        document: document,
        operationName: operationName,
      ),
      variables: variables ?? const <String, dynamic>{},
    );
  }

  /// Parses a subscription payload that represents one model.
  @protected
  TModel? parseSubscribeOneGraphQLResponse(
    Map<String, dynamic> data,
    String fieldName,
  ) {
    return parseFindOneGraphQLResponse(data, fieldName);
  }

  /// Parses a subscription payload that represents a list of models.
  @protected
  List<TModel> parseSubscribeAllGraphQLResponse(
    Map<String, dynamic> data,
    String fieldName,
  ) {
    return parseFindAllGraphQLResponse(data, fieldName);
  }

  /// Parses a subscription payload that represents one realtime event.
  @protected
  RealtimeEvent<TModel> parseSubscribeEventGraphQLResponse(
    Map<String, dynamic> data,
    String fieldName,
  ) {
    try {
      final event = _asStringDynamicMap(data[fieldName], fieldName);
      final typeValue = event['type'];
      if (typeValue is! String) {
        throw ApiException(
          'Failed to parse realtime event: expected string "type".',
        );
      }

      final eventType = _parseRealtimeEventType(typeValue);
      final itemValue = event['item'];
      final item = itemValue == null
          ? null
          : fromJson(_asStringDynamicMap(itemValue, 'item'));
      final idValue = event['id'] ?? item?.id;
      if (idValue is! String || idValue.isEmpty) {
        throw ApiException(
          'Failed to parse realtime event: expected non-empty string "id".',
        );
      }

      final metadataValue = event['metadata'];
      final metadata = metadataValue == null
          ? null
          : _asStringDynamicMap(metadataValue, 'metadata');

      return RealtimeEvent<TModel>(
        type: eventType,
        id: idValue,
        item: item,
        metadata: metadata,
        raw: event,
      );
    } catch (e, st) {
      if (e is SynquillStorageException) rethrow;
      logger.severe('Error parsing realtime event response', e, st);
      throw ApiException('Failed to parse realtime event response: $e');
    }
  }

  RealtimeEventType _parseRealtimeEventType(String value) {
    final normalized = value.toLowerCase();
    for (final type in RealtimeEventType.values) {
      if (type.name == normalized) {
        return type;
      }
    }
    throw ApiException('Failed to parse realtime event: unknown type $value.');
  }

  Map<String, dynamic> _asStringDynamicMap(Object? value, String fieldName) {
    if (value is! Map) {
      throw ApiException(
        'Failed to parse realtime event: expected object "$fieldName".',
      );
    }
    return value.map((key, val) => MapEntry(key.toString(), val));
  }

  /// Executes [subscription] through a GraphQL subscription [Link].
  @protected
  Stream<TResult> executeGraphQLSubscription<TResult>({
    required String subscription,
    Map<String, dynamic>? variables,
    Map<String, String>? headers,
    Map<String, dynamic>? extra,
    String? operationName,
    required TResult Function(Map<String, dynamic> data) parseData,
  }) {
    late final StreamController<TResult> controller;
    StreamSubscription<gql_exec.Response>? linkSubscription;
    gql_link.Link? link;
    var cleanedUp = false;

    Future<void> cleanup() async {
      if (cleanedUp) return;
      cleanedUp = true;
      _activeSubscriptionControllers.remove(controller);
      final activeSub = linkSubscription;
      linkSubscription = null;
      if (activeSub != null) {
        _activeLinkSubscriptions.remove(activeSub);
        await activeSub.cancel();
      }
      final activeLink = link;
      if (activeLink != null) {
        final shouldDispose = _activeSubscriptionLinks.remove(activeLink);
        if (shouldDispose) {
          await activeLink.dispose();
        }
      }
    }

    controller = StreamController<TResult>(
      onListen: () {
        if (_subscriptionsDisposed) {
          controller
              .addError(ApiException('GraphQL adapter has been disposed.'));
          unawaited(controller.close());
          return;
        }

        _activeSubscriptionControllers.add(controller);
        try {
          final document = documentFromOperation(subscription);
          final operationDefinition = resolveGraphQLOperation(
            document,
            operationName: operationName,
          );
          if (operationDefinition.type != gql_ast.OperationType.subscription) {
            throw ApiException(
              'Invalid GraphQL document: expected a subscription operation.',
            );
          }

          final request = buildSubscriptionRequest(
            document: document,
            variables: variables,
            operationName: operationName,
            extra: extra,
          );
          link = createSubscriptionLink(
            endpoint: graphqlSubscriptionEndpoint,
            headers: headers,
            extra: extra,
          );
          _activeSubscriptionLinks.add(link!);

          linkSubscription = link!.request(request).listen(
            (response) {
              if (controller.isClosed) return;
              try {
                checkGraphQLSubscriptionResponse(response);
                if (!controller.isClosed) {
                  controller.add(parseData(response.data ?? const {}));
                }
              } catch (e, st) {
                if (!controller.isClosed) {
                  controller.addError(mapSubscriptionError(e), st);
                }
              }
            },
            onError: (Object error, StackTrace stackTrace) {
              if (!controller.isClosed) {
                controller.addError(
                  mapSubscriptionError(error),
                  stackTrace,
                );
              }
            },
            onDone: () {
              unawaited(cleanup());
              if (!controller.isClosed) {
                unawaited(controller.close());
              }
            },
          );
          _activeLinkSubscriptions.add(linkSubscription!);
        } catch (e, st) {
          if (!controller.isClosed) {
            controller.addError(mapSubscriptionError(e), st);
          }
          unawaited(cleanup());
          if (!controller.isClosed) {
            unawaited(controller.close());
          }
        }
      },
      onCancel: cleanup,
    );

    return controller.stream;
  }

  /// Throws when a subscription [response] contains GraphQL errors.
  @protected
  void checkGraphQLSubscriptionResponse(gql_exec.Response response) {
    final errors = response.errors;
    if (errors == null || errors.isEmpty) {
      return;
    }

    checkGraphQLErrors(
      <String, dynamic>{
        'data': response.data,
        'errors': errors.map(graphQLErrorToJson).toList(),
      },
      null,
    );
  }

  /// Converts a `gql_exec` GraphQL error to a response-style JSON map.
  @protected
  Map<String, dynamic> graphQLErrorToJson(gql_exec.GraphQLError error) {
    return <String, dynamic>{
      'message': error.message,
      if (error.locations != null)
        'locations': error.locations!
            .map(
              (location) => <String, int>{
                'line': location.line,
                'column': location.column,
              },
            )
            .toList(),
      if (error.path != null) 'path': error.path,
      if (error.extensions != null) 'extensions': error.extensions,
    };
  }

  /// Maps subscription transport errors to Synquill exceptions.
  @protected
  Object mapSubscriptionError(Object error) {
    if (error is SynquillStorageException) {
      return error;
    }

    if (error is gql_link.ServerException) {
      final statusCode = error.statusCode;
      final detail = error.originalException ?? error;
      if (statusCode == 401) {
        return AuthenticationException(
          'GraphQL subscription authentication failed: $detail',
        );
      }
      if (statusCode == 403) {
        return AuthorizationException(
          'GraphQL subscription authorization failed: $detail',
        );
      }
      if (statusCode == 400) {
        return ApiException(
          'GraphQL subscription bad request: $detail',
          statusCode: 400,
        );
      }
      if (statusCode != null && statusCode >= 500) {
        return ServerException(
          'GraphQL subscription server error ($statusCode): $detail',
        );
      }
      return NetworkException(
        'GraphQL subscription server transport failure: $detail',
      );
    }

    if (error is gql_link.LinkException || isIoNetworkException(error)) {
      return NetworkException('GraphQL subscription transport failure: $error');
    }

    return ApiException('GraphQL subscription failed: $error');
  }

  /// Fails all active subscription streams and disposes their links.
  @protected
  void disposeGraphQLSubscriptions() {
    if (_subscriptionsDisposed) return;
    _subscriptionsDisposed = true;

    for (final sub in _activeLinkSubscriptions.toList()) {
      unawaited(sub.cancel());
    }
    _activeLinkSubscriptions.clear();

    final exception = ApiException('GraphQL adapter has been disposed.');
    for (final controller in _activeSubscriptionControllers.toList()) {
      if (!controller.isClosed) {
        controller.addError(exception);
        unawaited(controller.close());
      }
    }
    _activeSubscriptionControllers.clear();

    for (final link in _activeSubscriptionLinks.toList()) {
      unawaited(link.dispose());
    }
    _activeSubscriptionLinks.clear();
  }
}
