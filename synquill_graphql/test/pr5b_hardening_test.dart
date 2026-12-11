import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:gql_link/gql_link.dart' as gql_link;
import 'package:logging/logging.dart';
import 'package:synquill/synquill.dart' show NetworkTask;
import 'package:synquill/synquill_contracts.dart';
import 'package:synquill_graphql/synquill_graphql.dart';
import 'package:test/test.dart';

import 'helpers/test_graphql_adapter.dart';
import 'helpers/test_model.dart';

class _HardeningAdapter extends TestGraphQLAdapter {
  _HardeningAdapter({
    this.customEndpoint,
    this.enforceSecure = false,
    Dio? customDio,
    GraphQLBatchOptions? customBatchOptions,
    String? customDeleteResponseField,
  })  : _customDio = customDio,
        _customBatchOptions = customBatchOptions,
        _customDeleteResponseField = customDeleteResponseField;

  final Uri? customEndpoint;
  final bool enforceSecure;
  final Dio? _customDio;
  final GraphQLBatchOptions? _customBatchOptions;
  final String? _customDeleteResponseField;

  @override
  Dio get dio => _customDio ?? super.dio;

  @override
  GraphQLBatchOptions get batchOptions =>
      _customBatchOptions ?? super.batchOptions;

  @override
  String get deleteResponseField =>
      _customDeleteResponseField ?? super.deleteResponseField;

  @override
  Uri get graphqlEndpoint => customEndpoint ?? super.graphqlEndpoint;

  @override
  bool get enforceSecureWebSocket => enforceSecure;

  Map<String, dynamic> exposeVariables(QueryParams? qp) =>
      queryParamsToGraphQLVariables(qp);

  Object exposeMapSubscriptionError(Object err) => mapSubscriptionError(err);

  bool exposeShouldForwardHeader(String name) =>
      shouldForwardSubscriptionHeader(name);

  void exposeValidateEndpoint() =>
      createSubscriptionLink(endpoint: graphqlSubscriptionEndpoint);
}

class _FakeHttpClientAdapter implements HttpClientAdapter {
  _FakeHttpClientAdapter(this.onFetch);

  final Future<ResponseBody> Function(RequestOptions options) onFetch;
  final List<RequestOptions> requests = [];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<List<int>>? requestStream,
    Future<void>? cancelFuture,
  ) {
    requests.add(options);
    return onFetch(options);
  }

  @override
  void close({bool force = false}) {}
}

void main() {
  group('PR5b GraphQL hardening', () {
    test('QueryNormalizer serializes DateTime to ISO-8601 and rejects '
        'duplicate (field, operator)', () {
      final adapter = _HardeningAdapter();
      const createdField = FieldSelector<DateTime>('createdAt', DateTime);
      final ts = DateTime.utc(2025, 1, 15, 10, 30);

      final vars = adapter.exposeVariables(
        QueryParams(
          filters: [createdField.greaterThan(ts)],
        ),
      );
      expect(
        vars['filter'],
        equals({
          'createdAt': {'gt': ts.toIso8601String()},
        }),
      );

      expect(
        () => adapter.exposeVariables(
          QueryParams(
            filters: [
              createdField.greaterThan(ts),
              createdField.greaterThan(ts.add(const Duration(hours: 1))),
            ],
          ),
        ),
        throwsA(isA<ArgumentError>()),
      );
    });

    test('maps gql_link.ServerException status codes accurately', () {
      final adapter = _HardeningAdapter();

      expect(
        adapter.exposeMapSubscriptionError(
          const gql_link.ServerException(statusCode: 401),
        ),
        isA<AuthenticationException>(),
      );
      expect(
        adapter.exposeMapSubscriptionError(
          const gql_link.ServerException(statusCode: 403),
        ),
        isA<AuthorizationException>(),
      );
      expect(
        adapter.exposeMapSubscriptionError(
          const gql_link.ServerException(statusCode: 400),
        ),
        isA<ApiException>().having((e) => e.statusCode, 'statusCode', 400),
      );
      expect(
        adapter.exposeMapSubscriptionError(
          const gql_link.ServerException(statusCode: 503),
        ),
        isA<ServerException>(),
      );
    });

    test('shouldForwardSubscriptionHeader filters auth/x-* and blocks '
        'cookies/transport headers', () {
      final adapter = _HardeningAdapter();

      expect(adapter.exposeShouldForwardHeader('authorization'), isTrue);
      expect(adapter.exposeShouldForwardHeader('x-api-key'), isTrue);
      expect(adapter.exposeShouldForwardHeader('x-hasura-role'), isTrue);

      expect(adapter.exposeShouldForwardHeader('cookie'), isFalse);
      expect(adapter.exposeShouldForwardHeader('set-cookie'), isFalse);
      expect(adapter.exposeShouldForwardHeader('proxy-authorization'), isFalse);
      expect(adapter.exposeShouldForwardHeader('content-type'), isFalse);
      expect(adapter.exposeShouldForwardHeader('host'), isFalse);
    });

    test('enforceSecureWebSocket blocks non-loopback ws:// (H11)', () {
      final strictAdapter = _HardeningAdapter(
        customEndpoint: Uri.parse('http://api.example.com/graphql'),
        enforceSecure: true,
      );
      expect(
        strictAdapter.exposeValidateEndpoint,
        throwsA(isA<ApiException>()),
      );

      final loopbackAdapter = _HardeningAdapter(
        customEndpoint: Uri.parse('http://127.0.0.1:4000/graphql'),
        enforceSecure: true,
      );
      expect(loopbackAdapter.exposeValidateEndpoint, returnsNormally);
    });

    test('findAll short-circuits inList([]) without network call', () async {
      final adapter = _HardeningAdapter();
      const nameField = FieldSelector<String>('name', String);
      final result = await adapter.findAll(
        queryParams: QueryParams(filters: [nameField.inList(const [])]),
      );
      expect(result, isEmpty);
    });

    test('findOne short-circuits inList([]) without network call', () async {
      final adapter = _HardeningAdapter();
      const nameField = FieldSelector<String>('name', String);
      final result = await adapter.findOne(
        '1',
        queryParams: QueryParams(filters: [nameField.inList(const [])]),
      );
      expect(result, isNull);
    });

    test('ws:// on non-loopback host logs warning when enforceSecureWebSocket '
        'is false', () {
      final records = <LogRecord>[];
      final sub = Logger.root.onRecord.listen(records.add);
      addTearDown(sub.cancel);

      final adapter = _HardeningAdapter(
        customEndpoint: Uri.parse('http://api.example.com/graphql'),
        enforceSecure: false,
      );
      expect(adapter.exposeValidateEndpoint, returnsNormally);
      expect(
        records.any(
          (r) =>
              r.level == Level.WARNING &&
              r.message.contains('Insecure WebSocket subscription endpoint'),
        ),
        isTrue,
      );
    });

    test('executeFindOneRequestWithQueryParams merges id and queryParams '
        'variables', () async {
      Map<String, dynamic>? capturedVariables;
      final fakeHttp = _FakeHttpClientAdapter((options) async {
        final body = options.data as Map<String, dynamic>;
        capturedVariables = body['variables'] as Map<String, dynamic>?;
        return ResponseBody.fromString(
          jsonEncode({
            'data': {
              'testModel': {'id': '42', 'name': 'Widget', 'value': 7},
            },
          }),
          200,
          headers: {
            Headers.contentTypeHeader: [Headers.jsonContentType],
          },
        );
      });
      final dio = Dio()..httpClientAdapter = fakeHttp;
      final adapter = _HardeningAdapter(customDio: dio);
      addTearDown(adapter.dispose);

      const nameField = FieldSelector<String>('name', String);
      final model = await adapter.findOne(
        '42',
        queryParams: QueryParams(filters: [nameField.equals('Widget')]),
      );

      expect(model, isNotNull);
      expect(model!.id, '42');
      expect(model.name, 'Widget');
      expect(capturedVariables, isNotNull);
      expect(capturedVariables!['id'], '42');
      expect(
        capturedVariables!['filter'],
        equals({
          'name': {'eq': 'Widget'},
        }),
      );
    });

    test('deleteResponseField throws on false/null/empty and warns on '
        'unexpected key', () async {
      // Case 1: responseField returns false -> throws ApiException
      final falseHttp = _FakeHttpClientAdapter(
        (_) async => ResponseBody.fromString(
          jsonEncode({
            'data': {'removeItem': false},
          }),
          200,
          headers: {
            Headers.contentTypeHeader: [Headers.jsonContentType],
          },
        ),
      );
      final falseAdapter = _HardeningAdapter(
        customDio: Dio()..httpClientAdapter = falseHttp,
        customDeleteResponseField: 'removeItem',
      );
      addTearDown(falseAdapter.dispose);
      await expectLater(
        falseAdapter.deleteOne('1'),
        throwsA(isA<ApiException>()),
      );

      // Case 2: empty data -> throws ApiException
      final emptyHttp = _FakeHttpClientAdapter(
        (_) async => ResponseBody.fromString(
          jsonEncode({'data': <String, dynamic>{}}),
          200,
          headers: {
            Headers.contentTypeHeader: [Headers.jsonContentType],
          },
        ),
      );
      final emptyAdapter = _HardeningAdapter(
        customDio: Dio()..httpClientAdapter = emptyHttp,
        customDeleteResponseField: 'removeItem',
      );
      addTearDown(emptyAdapter.dispose);
      await expectLater(
        emptyAdapter.deleteOne('1'),
        throwsA(isA<ApiException>()),
      );

      // Case 3: unexpected key -> completes and logs warning
      final records = <LogRecord>[];
      final sub = Logger.root.onRecord.listen(records.add);
      addTearDown(sub.cancel);

      final warnHttp = _FakeHttpClientAdapter(
        (_) async => ResponseBody.fromString(
          jsonEncode({
            'data': {
              'otherDeleteKey': {'id': '1'},
            },
          }),
          200,
          headers: {
            Headers.contentTypeHeader: [Headers.jsonContentType],
          },
        ),
      );
      final warnAdapter = _HardeningAdapter(
        customDio: Dio()..httpClientAdapter = warnHttp,
        customDeleteResponseField: 'removeItem',
      );
      addTearDown(warnAdapter.dispose);
      await expectLater(warnAdapter.deleteOne('1'), completes);
      expect(
        records.any(
          (r) =>
              r.level == Level.WARNING &&
              r.message.contains('deleteResponseField'),
        ),
        isTrue,
      );
    });

    test('CancelToken batch isolation: pre-cancelled skips network and '
        'in-flight cancel isolates sibling', () async {
      final responseGate = Completer<void>();
      final fakeHttp = _FakeHttpClientAdapter((options) async {
        await responseGate.future;
        final payload = options.data;
        if (payload is List) {
          return ResponseBody.fromString(
            jsonEncode([
              for (var i = 0; i < payload.length; i++)
                {
                  'data': {
                    'testModel': {
                      'id': (payload[i] as Map)['variables']['id'],
                      'name': 'Item $i',
                      'value': i,
                    },
                  },
                },
            ]),
            200,
            headers: {
              Headers.contentTypeHeader: [Headers.jsonContentType],
            },
          );
        }
        return ResponseBody.fromString(
          jsonEncode({
            'data': {
              'testModel': {'id': '1', 'name': 'Single', 'value': 1},
            },
          }),
          200,
          headers: {
            Headers.contentTypeHeader: [Headers.jsonContentType],
          },
        );
      });

      final adapter = _HardeningAdapter(
        customDio: Dio()..httpClientAdapter = fakeHttp,
        customBatchOptions: const GraphQLBatchOptions(
          enabled: true,
          maxBatchSize: 2,
          window: Duration(milliseconds: 20),
        ),
      );
      addTearDown(adapter.dispose);

      // 1. Pre-cancelled task fails immediately without enqueuing a batch.
      final preCancelledTask = NetworkTask<TestModel?>(
        exec: () => adapter.findOne('0'),
        idempotencyKey: 'pre-cancelled',
        operation: SyncOperation.read,
        modelType: 'TestModel',
        modelId: '0',
      )..cancel('already cancelled');
      unawaited(preCancelledTask.execute());
      await expectLater(
        preCancelledTask.future,
        throwsA(anything),
      );
      await pumpEventQueue();
      expect(fakeHttp.requests, isEmpty);

      // 2. Cancelling caller A in a shared batch leaves caller B unaffected.
      final taskA = NetworkTask<TestModel?>(
        exec: () => adapter.findOne('a'),
        idempotencyKey: 'batch-a',
        operation: SyncOperation.read,
        modelType: 'TestModel',
        modelId: 'a',
      );
      final taskB = NetworkTask<TestModel?>(
        exec: () => adapter.findOne('b'),
        idempotencyKey: 'batch-b',
        operation: SyncOperation.read,
        modelType: 'TestModel',
        modelId: 'b',
      );

      unawaited(taskA.execute());
      unawaited(taskB.execute());
      await pumpEventQueue();

      taskA.cancel('caller A cancelled');
      await expectLater(taskA.future, throwsA(anything));

      responseGate.complete();
      final resultB = await taskB.future;
      expect(resultB, isNotNull);
      expect(resultB!.id, 'b');
    });
  });
}
