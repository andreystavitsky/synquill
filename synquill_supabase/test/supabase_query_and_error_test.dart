import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:supabase/supabase.dart' hide SortDirection;
import 'package:synquill/synquill.dart' show RetryDecisionAction, RetryPolicy;
import 'package:synquill/synquill_contracts.dart';
import 'package:synquill_supabase/synquill_supabase.dart';
import 'package:test/test.dart';

import 'helpers/test_model.dart';

class QueryAdapter extends SupabaseApiAdapter<TestModel> {
  QueryAdapter(this.transport);

  @override
  final QueryTransport transport;

  @override
  SupabaseClient get supabaseClient =>
      throw UnimplementedError('client is not used by query tests');

  @override
  TestModel fromJson(Map<String, dynamic> json) => TestModel.fromJsonData(json);

  @override
  Map<String, dynamic> toJson(TestModel model) => model.toJson();
}

/// Adapter backed by the real [SupabaseSdkTransport].
class SdkAdapter extends SupabaseApiAdapter<TestModel> {
  SdkAdapter(this.supabaseClient);

  @override
  final SupabaseClient supabaseClient;

  @override
  TestModel fromJson(Map<String, dynamic> json) => TestModel.fromJsonData(json);

  @override
  Map<String, dynamic> toJson(TestModel model) => model.toJson();
}

class QueryTransport implements SupabaseTransport {
  SupabaseSelectRequest? lastSelectOne;
  SupabaseSelectRequest? lastSelectMany;
  Object? error;

  @override
  Future<Map<String, dynamic>?> selectOne(SupabaseSelectRequest request) async {
    final thrown = error;
    if (thrown != null) throw thrown;
    lastSelectOne = request;
    return null;
  }

  @override
  Future<List<Map<String, dynamic>>> selectMany(
    SupabaseSelectRequest request,
  ) async {
    final thrown = error;
    if (thrown != null) throw thrown;
    lastSelectMany = request;
    return const [];
  }

  @override
  Future<Map<String, dynamic>?> insert(SupabaseMutationRequest request) async {
    final thrown = error;
    if (thrown != null) throw thrown;
    return null;
  }

  @override
  Future<Map<String, dynamic>?> upsert(
    SupabaseMutationRequest request, {
    bool ignoreDuplicates = false,
  }) async {
    final thrown = error;
    if (thrown != null) throw thrown;
    return null;
  }

  @override
  Future<Map<String, dynamic>?> update(SupabaseMutationRequest request) async {
    final thrown = error;
    if (thrown != null) throw thrown;
    return null;
  }

  @override
  Future<void> delete(SupabaseDeleteRequest request) async {
    final thrown = error;
    if (thrown != null) throw thrown;
  }

  @override
  Stream<SupabaseRealtimePayload> subscribeEvents(
    SupabaseRealtimeRequest request,
  ) {
    final thrown = error;
    if (thrown != null) throw thrown;
    return const Stream<SupabaseRealtimePayload>.empty();
  }
}

/// Reusable [SupabaseClient] + [SupabaseSdkTransport] harness.
///
/// A [SupabaseClient] spins up a JSON isolate in its constructor (about 1.4s
/// on Windows), so the SDK-backed tests share one client and swap the scripted
/// HTTP handler per test instead of building a client each time.
class _SdkHarness {
  _SdkHarness() {
    httpClient = _MockClient(_defaultHandler);
    client = SupabaseClient(
      'https://example.supabase.co',
      'test-key',
      httpClient: httpClient,
      accessToken: () => _tokenProvider(),
      // Automatic GET retries would mask the mapped exception and slow tests.
      postgrestOptions: const PostgrestClientOptions(retryEnabled: false),
    );
    adapter = SdkAdapter(client);
    transport = SupabaseSdkTransport(client);
  }

  late final _MockClient httpClient;
  late final SupabaseClient client;
  late final SdkAdapter adapter;
  late final SupabaseSdkTransport transport;

  Future<String?> Function() _tokenProvider = () async => 'test-key';

  void reset() {
    _tokenProvider = () async => 'test-key';
    httpClient.handler = _defaultHandler;
    httpClient.requests.clear();
  }

  Future<void> dispose() => client.dispose();

  void script(
    FutureOr<http.StreamedResponse> Function(http.BaseRequest) handler,
  ) {
    httpClient.handler = (request) async => handler(request);
  }

  void scriptError(
    String code, {
    int statusCode = 400,
    String? message,
    Object? details,
    String? hint,
  }) {
    final errorMessage = message ?? 'postgrest-error-$code';
    script(
      (request) => _jsonResponse(request, statusCode, {
        'message': errorMessage,
        'code': code,
        'details': details,
        'hint': hint,
      }, reasonPhrase: errorMessage),
    );
  }

  void scriptRows(Object? body, {int statusCode = 200}) {
    script((request) => _jsonResponse(request, statusCode, body));
  }

  void scriptRowsByMethod() {
    script(
      (request) => _jsonResponse(request, 200, switch (request.method) {
        'GET' => const [
          {'id': '1', 'name': 'Selected', 'value': 1},
        ],
        'DELETE' => const [
          {'id': '1'},
        ],
        _ => const [
          {'id': '1', 'name': 'Written', 'value': 2},
        ],
      }),
    );
  }

  void scriptRawError(Object error) {
    script((request) async => throw error);
  }

  void scriptTokenError(Object error) {
    _tokenProvider = () async => throw error;
  }

  Future<Object> mappedError() async {
    // PATCH is used instead of a GET so SDK-level failures (throwing access
    // token, socket errors) are surfaced exactly once: the PostgREST client
    // only auto-retries GET/HEAD requests, and each retry would re-run the
    // scripted handler with backoff.
    try {
      await adapter.updateOne(TestModel(id: '1', name: 'Probe', value: 1));
      fail('expected updateOne() to throw');
    } on SynquillStorageException catch (error) {
      return error;
    }
  }
}

Future<http.StreamedResponse> _defaultHandler(http.BaseRequest request) async {
  return _jsonResponse(request, 200, const <Map<String, dynamic>>[]);
}

void main() {
  late _SdkHarness harness;

  setUpAll(() {
    harness = _SdkHarness();
  });

  tearDownAll(() async {
    await harness.dispose();
  });

  setUp(() => harness.reset());

  group('SupabaseApiAdapter query mapping', () {
    const name = FieldSelector<String>('name', String);
    const value = FieldSelector<int>('value', int);
    const deletedAt = FieldSelector<String?>('deleted_at', String);

    test('maps every supported filter operator in order', () async {
      final transport = QueryTransport();
      final adapter = QueryAdapter(transport);

      await adapter.findAll(
        queryParams: QueryParams(
          filters: [
            name.equals('one'),
            name.notEquals('two'),
            value.greaterThan(1),
            value.greaterThanOrEqual(2),
            value.lessThan(3),
            value.lessThanOrEqual(4),
            name.contains('needle'),
            name.startsWith('prefix'),
            name.endsWith('suffix'),
            name.inList(['a', 'b']),
            name.notInList(['c', 'd']),
            deletedAt.isNull(),
            deletedAt.isNotNull(),
          ],
        ),
      );

      expect(
        transport.lastSelectMany?.filters
            .map((filter) => [filter.field, filter.operator, filter.value])
            .toList(),
        equals([
          ['name', 'eq', 'one'],
          ['name', 'neq', 'two'],
          ['value', 'gt', 1],
          ['value', 'gte', 2],
          ['value', 'lt', 3],
          ['value', 'lte', 4],
          ['name', 'ilike', '%needle%'],
          ['name', 'ilike', 'prefix%'],
          ['name', 'ilike', '%suffix'],
          [
            'name',
            'in',
            ['a', 'b'],
          ],
          [
            'name',
            'not.in',
            ['c', 'd'],
          ],
          ['deleted_at', 'is', null],
          ['deleted_at', 'not.is', null],
        ]),
      );
    });

    test(
      'escapes ilike wildcards for contains, startsWith, and endsWith',
      () async {
        final transport = QueryTransport();
        final adapter = QueryAdapter(transport);

        await adapter.findAll(
          queryParams: QueryParams(
            filters: [
              name.contains(r'a%b_c\d'),
              name.startsWith(r'100%'),
              name.endsWith(r'_x'),
              name.contains(r'\'),
              name.startsWith('%'),
              name.endsWith('_'),
              name.contains(r'%_\'),
            ],
          ),
        );

        expect(
          transport.lastSelectMany?.filters
              .map((filter) => filter.value)
              .toList(),
          equals([
            r'%a\%b\_c\\d%',
            r'100\%%',
            r'%\_x',
            r'%\\%',
            r'\%%',
            r'%\_',
            r'%\%\_\\%',
          ]),
        );
      },
    );

    test('maps multi-sort and limit-only pagination', () async {
      final transport = QueryTransport();
      final adapter = QueryAdapter(transport);

      await adapter.findAll(
        queryParams: const QueryParams(
          sorts: [
            SortCondition.ascending(name),
            SortCondition.descending(value),
          ],
          pagination: PaginationParams.limit(25),
        ),
      );

      expect(
        transport.lastSelectMany?.sorts
            .map((sort) => [sort.field, sort.ascending])
            .toList(),
        equals([
          ['name', true],
          ['value', false],
        ]),
      );
      expect(transport.lastSelectMany?.limit, equals(25));
      expect(transport.lastSelectMany?.rangeFrom, isNull);
      expect(transport.lastSelectMany?.rangeTo, isNull);
    });

    test('maps offset pagination to an inclusive Supabase range', () async {
      final transport = QueryTransport();
      final adapter = QueryAdapter(transport);

      await adapter.findAll(
        queryParams: const QueryParams(
          pagination: PaginationParams(limit: 10, offset: 20),
        ),
      );

      expect(transport.lastSelectMany?.limit, isNull);
      expect(transport.lastSelectMany?.rangeFrom, equals(20));
      expect(transport.lastSelectMany?.rangeTo, equals(29));
    });

    test('passes query filters into findOne requests', () async {
      final transport = QueryTransport();
      final adapter = QueryAdapter(transport);

      await adapter.findOne(
        'model-1',
        queryParams: QueryParams(filters: [name.equals('active')]),
      );

      expect(transport.lastSelectOne?.id, equals('model-1'));
      expect(
        transport.lastSelectOne?.filters
            .map((filter) => [filter.field, filter.operator, filter.value])
            .toList(),
        equals([
          ['name', 'eq', 'active'],
        ]),
      );
    });

    test('rejects offset pagination without a limit', () {
      final adapter = QueryAdapter(QueryTransport());

      expect(
        () => adapter.findAll(
          queryParams: const QueryParams(
            pagination: PaginationParams(offset: 20),
          ),
        ),
        throwsA(isA<ApiException>()),
      );
    });

    test('short-circuits empty inList and drops empty notInList', () async {
      final transport = QueryTransport();
      final adapter = QueryAdapter(transport);

      final many = await adapter.findAll(
        queryParams: QueryParams(filters: [name.inList(const [])]),
      );
      expect(many, isEmpty);
      expect(transport.lastSelectMany, isNull);

      final one = await adapter.findOne(
        'model-1',
        queryParams: QueryParams(filters: [name.inList(const [])]),
      );
      expect(one, isNull);
      expect(transport.lastSelectOne, isNull);

      await adapter.findAll(
        queryParams: QueryParams(filters: [name.notInList(const [])]),
      );
      expect(transport.lastSelectMany, isNotNull);
      expect(transport.lastSelectMany!.filters, isEmpty);
    });

    test('canonicalizes equals(null) and notEquals(null)', () async {
      final transport = QueryTransport();
      final adapter = QueryAdapter(transport);
      const nullableName = FieldSelector<String?>('name', String);
      const nullableValue = FieldSelector<int?>('value', int);

      await adapter.findAll(
        queryParams: QueryParams(
          filters: [
            nullableName.equals(null),
            nullableValue.notEquals(null),
          ],
        ),
      );

      expect(
        transport.lastSelectMany?.filters
            .map((filter) => [filter.field, filter.operator, filter.value])
            .toList(),
        equals([
          ['name', 'is', null],
          ['value', 'not.is', null],
        ]),
      );
    });

    test('rejects non-positive pagination bounds with ApiException(400)', () {
      final adapter = QueryAdapter(QueryTransport());

      expect(
        () => adapter.findAll(
          queryParams: const QueryParams(pagination: PaginationParams.limit(0)),
        ),
        throwsA(
          isA<ApiException>().having((e) => e.statusCode, 'statusCode', 400),
        ),
      );
      expect(
        () => adapter.findAll(
          queryParams: const QueryParams(
            pagination: PaginationParams(limit: 10, offset: -1),
          ),
        ),
        throwsA(
          isA<ApiException>().having((e) => e.statusCode, 'statusCode', 400),
        ),
      );
    });
  });

  group('SupabaseApiAdapter error mapping', () {
    test('maps transport errors to Synquill exceptions', () async {
      final cases = <(SupabaseTransportException, Matcher)>[
        (
          SupabaseTransportException('auth', statusCode: 401),
          isA<AuthenticationException>(),
        ),
        (
          SupabaseTransportException('forbidden', statusCode: 403),
          isA<AuthorizationException>(),
        ),
        (
          SupabaseTransportException('missing', statusCode: 404),
          isA<ApiExceptionNotFound>(),
        ),
        (
          SupabaseTransportException('gone', statusCode: 410),
          isA<ApiExceptionGone>(),
        ),
        (
          SupabaseTransportException('conflict', statusCode: 409),
          isA<ConflictException>(),
        ),
        (
          SupabaseTransportException(
            'bad input',
            statusCode: 400,
            fieldErrors: {
              'name': ['is required'],
            },
          ),
          isA<ValidationException>().having(
            (error) => error.fieldErrors,
            'fieldErrors',
            {
              'name': ['is required'],
            },
          ),
        ),
        (
          SupabaseTransportException(
            'constraint violated',
            statusCode: 400,
            isValidationError: true,
          ),
          isA<ValidationException>(),
        ),
        (
          SupabaseTransportException('server', statusCode: 500),
          isA<ServerException>(),
        ),
        (
          SupabaseTransportException('offline', isNetworkError: true),
          isA<NetworkException>(),
        ),
        (
          SupabaseTransportException('timeout', isTimeout: true),
          isA<NetworkException>(),
        ),
        (
          SupabaseTransportException('unknown', statusCode: 418),
          isA<ApiException>().having(
            (error) => error.statusCode,
            'statusCode',
            418,
          ),
        ),
      ];

      for (final (exception, matcher) in cases) {
        final transport = QueryTransport()..error = exception;
        final adapter = QueryAdapter(transport);

        await expectLater(adapter.findAll(), throwsA(matcher));
      }
    });

    test('maps a plain 400 without validation flags to ApiException', () async {
      final transport = QueryTransport()
        ..error = const SupabaseTransportException(
          'undefined column',
          statusCode: 400,
        );
      final adapter = QueryAdapter(transport);

      await expectLater(
        adapter.findAll(),
        throwsA(
          allOf(
            isA<ApiException>(),
            isNot(isA<ValidationException>()),
            isNot(isA<ApiExceptionNotFound>()),
          ),
        ),
      );
    });
  });

  group('SupabaseSdkTransport error mapping', () {
    final apiException400 = isA<ApiException>()
        .having((error) => error.statusCode, 'statusCode', 400)
        .having((error) => error.runtimeType, 'runtimeType', ApiException);

    test('maps explicit PostgREST and PostgreSQL error codes', () async {
      final cases = <(String, Matcher)>[
        ('PGRST301', isA<AuthenticationException>()),
        ('PGRST302', isA<AuthenticationException>()),
        ('PGRST303', isA<AuthenticationException>()),
        ('42501', isA<AuthorizationException>()),
        ('23505', isA<ConflictException>()),
        ('23P01', isA<ConflictException>()),
        ('23503', isA<ValidationException>()),
        ('23502', isA<ValidationException>()),
        ('23514', isA<ValidationException>()),
        ('22P02', isA<ValidationException>()),
        ('22001', isA<ValidationException>()),
        ('22003', isA<ValidationException>()),
        ('22007', isA<ValidationException>()),
        ('PGRST204', apiException400),
        ('PGRST205', apiException400),
        ('42P01', apiException400),
        ('42703', apiException400),
        ('42P10', apiException400),
        ('40001', isA<ServerException>()),
        ('40P01', isA<ServerException>()),
        ('57014', isA<ServerException>()),
        ('57P01', isA<ServerException>()),
        ('53300', isA<ServerException>()),
        ('PGRST000', isA<ServerException>()),
        ('PGRST001', isA<ServerException>()),
        ('PGRST003', isA<ServerException>()),
      ];

      for (final (code, matcher) in cases) {
        harness.scriptError(code);
        expect(
          await harness.mappedError(),
          matcher,
          reason: 'PostgREST code $code',
        );
      }
    });

    test('falls back to SQLSTATE class prefixes for unknown codes', () async {
      final cases = <(String, Matcher)>[
        ('08999', isA<ServerException>()),
        ('40999', isA<ServerException>()),
        ('53999', isA<ServerException>()),
        ('57999', isA<ServerException>()),
        ('22999', isA<ValidationException>()),
        ('23999', isA<ValidationException>()),
        ('42999', apiException400),
      ];

      for (final (code, matcher) in cases) {
        harness.scriptError(code);
        expect(await harness.mappedError(), matcher, reason: 'SQLSTATE $code');
      }
    });

    test('keeps explicit codes ahead of the SQLSTATE class fallback', () async {
      harness.scriptError('23505', statusCode: 409);
      final error = await harness.mappedError();

      expect(error, isA<ConflictException>());
      expect(error, isNot(isA<ValidationException>()));
    });

    test('preserves PostgREST message, code, details, and hint', () async {
      harness.scriptError(
        '23505',
        statusCode: 409,
        message: 'duplicate key value violates unique constraint',
        details: 'Key (id)=(1) already exists.',
        hint: 'try another id',
      );

      await expectLater(
        harness.transport.selectMany(_selectRequest()),
        throwsA(
          isA<SupabaseTransportException>()
              .having(
                (error) => error.message,
                'message',
                'duplicate key value violates unique constraint',
              )
              .having((error) => error.code, 'code', '23505')
              .having((error) => error.statusCode, 'statusCode', 409)
              .having(
                (error) => error.details,
                'details',
                'Key (id)=(1) already exists.',
              )
              .having((error) => error.hint, 'hint', 'try another id')
              .having(
                (error) => error.isValidationError,
                'isValidationError',
                isFalse,
              ),
        ),
      );
    });

    test(
      'maps AuthRetryableFetchException to a retryable NetworkException',
      () async {
        harness.scriptTokenError(
          AuthRetryableFetchException(message: 'token refresh failed'),
        );

        expect(
          await harness.mappedError(),
          isA<NetworkException>().having(
            (error) => error.message,
            'message',
            contains('token refresh failed'),
          ),
        );
      },
    );

    test('maps AuthException statuses to Synquill exceptions', () async {
      final cases = <(String?, Matcher)>[
        ('401', isA<AuthenticationException>()),
        ('403', isA<AuthorizationException>()),
        ('503', isA<ServerException>()),
        (null, isA<AuthenticationException>()),
      ];

      for (final (statusCode, matcher) in cases) {
        harness.scriptTokenError(
          AuthException('auth failure', statusCode: statusCode),
        );
        expect(
          await harness.mappedError(),
          matcher,
          reason: 'AuthException statusCode=$statusCode',
        );
      }
    });

    test(
      'maps AuthUnknownException network originals to NetworkException',
      () async {
        final cases = <Object>[
          TimeoutException('auth timed out'),
          const SocketException('auth socket closed'),
          http.ClientException('auth connection closed'),
        ];

        for (final originalError in cases) {
          harness.scriptTokenError(
            AuthUnknownException(
              message: 'unknown auth failure',
              originalError: originalError,
            ),
          );
          expect(
            await harness.mappedError(),
            isA<NetworkException>(),
            reason: '$originalError',
          );
        }
      },
    );

    test('maps real SDK network errors to NetworkException', () async {
      final cases = <(Object, String)>[
        (TimeoutException('request timed out'), 'request timed out'),
        (const SocketException('connection refused'), 'connection refused'),
        (http.ClientException('connection closed'), 'connection closed'),
      ];

      for (final (error, messagePart) in cases) {
        harness.scriptRawError(error);
        expect(
          await harness.mappedError(),
          isA<NetworkException>().having(
            (error) => error.message,
            'message',
            contains(messagePart),
          ),
          reason: '$error',
        );
      }
    });
  });

  group('SupabaseSdkTransport retry policy classification', () {
    test(
      'marks table and column configuration errors dead, never discarded',
      () async {
        for (final code in [
          'PGRST205',
          '42P01',
          'PGRST204',
          '42703',
          '42P10',
        ]) {
          harness.scriptError(code);
          final decision = RetryPolicy.evaluate(
            await harness.mappedError(),
            operation: SyncOperation.delete,
          );

          expect(
            decision.action,
            RetryDecisionAction.markDead,
            reason: '$code must not discard a pending delete',
          );
        }
      },
    );

    test('marks terminal auth, permission, conflict, and validation failures '
        'dead', () async {
      final cases = <(String, int)>[
        ('PGRST301', 401),
        ('42501', 403),
        ('23505', 409),
        ('23503', 400),
        ('23514', 400),
        ('22P02', 400),
        ('42999', 400),
      ];

      for (final (code, statusCode) in cases) {
        harness.scriptError(code, statusCode: statusCode);
        expect(
          RetryPolicy.evaluate(await harness.mappedError()).action,
          RetryDecisionAction.markDead,
          reason: code,
        );
      }
    });

    test('retries transient server and network failures', () async {
      for (final code in [
        '40001',
        '40P01',
        '57014',
        '57P01',
        '53300',
        'PGRST000',
        'PGRST001',
        'PGRST003',
        '08999',
        '40999',
        '53999',
        '57999',
      ]) {
        harness.scriptError(code);
        expect(
          RetryPolicy.evaluate(await harness.mappedError()).action,
          RetryDecisionAction.retry,
          reason: code,
        );
      }

      harness.scriptTokenError(AuthRetryableFetchException());
      expect(
        RetryPolicy.evaluate(await harness.mappedError()).action,
        RetryDecisionAction.retry,
      );
    });

    test('discards delete tasks only when the row is already gone', () async {
      harness.scriptError('404', statusCode: 404);
      final goneError = await harness.mappedError();
      expect(goneError, isA<ApiExceptionNotFound>());
      expect(
        RetryPolicy.evaluate(goneError, operation: SyncOperation.delete).action,
        RetryDecisionAction.discard,
      );

      harness.scriptError('PGRST116', statusCode: 406);
      // A PGRST116 without "0 rows" is a 406 (multiple rows returned), so it
      // is a configuration error rather than "the row is already gone".
      expect(
        RetryPolicy.evaluate(
          await harness.mappedError(),
          operation: SyncOperation.delete,
        ).action,
        RetryDecisionAction.markDead,
      );
    });
  });

  group('SupabaseSdkTransport PGRST116 guard', () {
    const message = 'JSON object requested, multiple (or no) rows returned';

    test(
      'maps PGRST116 with "0 rows" details to ApiExceptionNotFound',
      () async {
        harness.scriptError(
          'PGRST116',
          statusCode: 406,
          message: message,
          details: 'The result contains 0 rows',
        );

        expect(await harness.mappedError(), isA<ApiExceptionNotFound>());
      },
    );

    test(
      'maps PGRST116 without "0 rows" details to ApiException(406)',
      () async {
        harness.scriptError(
          'PGRST116',
          statusCode: 406,
          message: message,
          details: 'The result contains 2 rows',
        );

        expect(
          await harness.mappedError(),
          isA<ApiException>()
              .having((error) => error.statusCode, 'statusCode', 406)
              .having(
                (error) => error.runtimeType,
                'runtimeType',
                ApiException,
              ),
        );
      },
    );

    test('maps HTTP 406 multiple-row responses to ApiException(406)', () async {
      harness.scriptError('PGRST116', statusCode: 406, message: message);

      expect(
        await harness.mappedError(),
        isA<ApiException>()
            .having((error) => error.statusCode, 'statusCode', 406)
            .having((error) => error.runtimeType, 'runtimeType', ApiException),
      );
    });
  });

  group('SupabaseSdkTransport mutation row shapes', () {
    Future<void> expectSingleRowShape(
      Future<Map<String, dynamic>?> Function(SupabaseSdkTransport) call,
    ) async {
      harness.scriptRows(const []);
      expect(await call(harness.transport), isNull);

      for (final statusCode in [200, 201]) {
        harness.scriptRows(const [
          {'id': '1', 'name': 'Written', 'value': 2},
        ], statusCode: statusCode);
        expect(
          await call(harness.transport),
          equals({'id': '1', 'name': 'Written', 'value': 2}),
          reason: 'HTTP $statusCode with one row',
        );
      }

      harness.scriptRows(const [
        {'id': '1', 'name': 'One', 'value': 1},
        {'id': '2', 'name': 'Two', 'value': 2},
      ]);
      await expectLater(
        call(harness.transport),
        throwsA(
          isA<SupabaseTransportException>().having(
            (error) => error.statusCode,
            'statusCode',
            406,
          ),
        ),
      );
    }

    test('insert returns null, one row, or rejects multiple rows', () async {
      await expectSingleRowShape((transport) => transport.insert(_mutation()));
    });

    test('upsert returns null, one row, or rejects multiple rows', () async {
      await expectSingleRowShape(
        (transport) => transport.upsert(_mutation(), ignoreDuplicates: true),
      );
    });

    test('update returns null, one row, or rejects multiple rows', () async {
      await expectSingleRowShape((transport) => transport.update(_mutation()));
    });

    test(
      'updateOne maps an empty representation to ApiExceptionNotFound',
      () async {
        harness.scriptRows(const []);

        await expectLater(
          harness.adapter.updateOne(
            TestModel(id: '1', name: 'Missing', value: 1),
          ),
          throwsA(isA<ApiExceptionNotFound>()),
        );
      },
    );

    test('maps multiple mutation rows to ApiException(406)', () async {
      harness.scriptRows(const [
        {'id': '1', 'name': 'One', 'value': 1},
        {'id': '2', 'name': 'Two', 'value': 2},
      ]);

      final matcher = isA<ApiException>()
          .having((error) => error.statusCode, 'statusCode', 406)
          .having((error) => error.runtimeType, 'runtimeType', ApiException);

      await expectLater(
        harness.adapter.updateOne(TestModel(id: '1', name: 'One', value: 1)),
        throwsA(matcher),
      );
      await expectLater(
        harness.adapter.createOne(TestModel(id: '1', name: 'One', value: 1)),
        throwsA(matcher),
      );
    });
  });

  group('SupabaseSdkTransport headers', () {
    test(
      'filters Accept, Content-Type, and Prefer but keeps Prefer '
      'representation, custom headers, on_conflict, and ignore-duplicates',
      () async {
        harness.scriptRowsByMethod();

        await harness.transport.selectMany(
          _selectRequest(
            headers: {
              'Accept': 'text/csv',
              'accept': 'text/csv',
              'X-Synquill-Request': 'select',
            },
          ),
        );
        await harness.transport.selectOne(
          _selectRequest(
            id: '1',
            headers: {
              'Accept': 'text/csv',
              'accept': 'text/csv',
              'X-Synquill-Request': 'selectOne',
            },
          ),
        );
        await harness.transport.upsert(
          _mutation(
            headers: {
              'Content-Type': 'text/plain',
              'content-type': 'text/plain',
              'Prefer': 'return=minimal',
              'prefer': 'return=minimal',
              'X-Synquill-Request': 'upsert',
            },
          ),
          ignoreDuplicates: true,
        );

        final requests = harness.httpClient.requests;
        final select = requests[0];
        expect(select.method, equals('GET'));
        expect(
          _headerValue(select.headers, 'accept'),
          isNull,
          reason: 'the injected text/csv Accept must be ignored',
        );
        expect(_headerValue(select.headers, 'X-Synquill-Request'), 'select');

        final selectOne = requests[1];
        expect(
          _headerValue(selectOne.headers, 'accept'),
          equals('application/json'),
          reason: 'maybeSingle() owns the Accept header on GET',
        );
        expect(
          _headerValue(selectOne.headers, 'X-Synquill-Request'),
          equals('selectOne'),
        );

        final upsert = requests[2];
        expect(upsert.method, equals('POST'));
        expect(upsert.url.queryParameters['on_conflict'], equals('id'));
        expect(
          _headerValue(upsert.headers, 'content-type'),
          equals('application/json'),
        );
        expect(
          _headerValue(upsert.headers, 'X-Synquill-Request'),
          equals('upsert'),
        );

        final prefer = _headerValue(upsert.headers, 'prefer') ?? '';
        expect(prefer, contains('resolution=ignore-duplicates'));
        expect(prefer, contains('return=representation'));
        expect(prefer, isNot(contains('return=minimal')));
      },
    );

    test('forwards custom headers on insert, update, and delete', () async {
      harness.scriptRowsByMethod();

      await harness.transport.insert(
        _mutation(headers: {'X-Synquill-Request': 'insert'}),
      );
      await harness.transport.update(
        _mutation(headers: {'X-Synquill-Request': 'update'}),
      );
      await harness.transport.delete(
        const SupabaseDeleteRequest(
          schema: 'public',
          table: 'test_models',
          idColumn: 'id',
          id: '1',
          headers: {'X-Synquill-Request': 'delete'},
        ),
      );

      final requests = harness.httpClient.requests;
      expect(
        requests
            .map(
              (request) => _headerValue(request.headers, 'X-Synquill-Request'),
            )
            .toList(),
        equals(['insert', 'update', 'delete']),
      );
      expect(
        _headerValue(requests[0].headers, 'prefer'),
        contains('return=representation'),
      );
      expect(
        _headerValue(requests[1].headers, 'prefer'),
        contains('return=representation'),
      );
      expect(
        _headerValue(requests[2].headers, 'prefer'),
        contains('return=representation'),
      );
    });
  });

  group('SupabaseSdkTransport delete', () {
    test('succeeds in one request when a deleted row is returned', () async {
      harness.scriptRows(const [
        {'id': '1'},
      ]);

      await harness.transport.delete(
        const SupabaseDeleteRequest(
          schema: 'public',
          table: 'test_models',
          idColumn: 'id',
          id: '1',
        ),
      );

      expect(harness.httpClient.requests, hasLength(1));
      final deleteRequest = harness.httpClient.requests.single;
      expect(deleteRequest.method, equals('DELETE'));
      expect(deleteRequest.url.queryParameters['select'], equals('id'));
    });

    test(
      'succeeds idempotently when zero rows are deleted and row is gone',
      () async {
        harness.script(
          (request) => _jsonResponse(request, 200, const <Object?>[]),
        );

        await harness.adapter.deleteOne('1');

        expect(
          harness.httpClient.requests.map((r) => r.method).toList(),
          equals(['DELETE', 'GET']),
        );
      },
    );

    test('throws AuthorizationException when zero rows are deleted but row is '
        'still readable (RLS denied)', () async {
      harness.script(
        (request) => _jsonResponse(request, 200, switch (request.method) {
          'DELETE' => const <Object?>[],
          'GET' => const [
            {'id': '1'},
          ],
          _ => const <Object?>[],
        }),
      );

      await expectLater(
        harness.transport.delete(
          const SupabaseDeleteRequest(
            schema: 'public',
            table: 'test_models',
            idColumn: 'id',
            id: '1',
          ),
        ),
        throwsA(
          isA<SupabaseTransportException>().having(
            (error) => error.statusCode,
            'statusCode',
            403,
          ),
        ),
      );

      await expectLater(
        harness.adapter.deleteOne('1'),
        throwsA(isA<AuthorizationException>()),
      );
    });

    test('maps PGRST116 with 10 rows to 406 and 0 rows to 404', () async {
      harness.script(
        (request) => _jsonResponse(request, 406, const {
          'code': 'PGRST116',
          'message': 'JSON object requested, multiple (or no) rows returned',
          'details': 'The result contains 10 rows',
        }),
      );

      await expectLater(
        harness.transport.selectMany(_selectRequest()),
        throwsA(
          isA<SupabaseTransportException>().having(
            (e) => e.statusCode,
            'statusCode',
            406,
          ),
        ),
      );

      harness.script(
        (request) => _jsonResponse(request, 406, const {
          'code': 'PGRST116',
          'message': 'JSON object requested, multiple (or no) rows returned',
          'details': 'The result contains 0 rows',
        }),
      );

      await expectLater(
        harness.transport.selectMany(_selectRequest()),
        throwsA(
          isA<SupabaseTransportException>().having(
            (e) => e.statusCode,
            'statusCode',
            404,
          ),
        ),
      );
    });

    test('maps PGRST002 to retryable 503 ServerException', () async {
      harness.script(
        (request) => _jsonResponse(request, 503, const {
          'code': 'PGRST002',
          'message': 'Could not query the database for the schema cache.',
        }),
      );

      await expectLater(
        harness.transport.selectMany(_selectRequest()),
        throwsA(
          isA<SupabaseTransportException>().having(
            (e) => e.statusCode,
            'statusCode',
            503,
          ),
        ),
      );

      await expectLater(
        harness.adapter.findAll(),
        throwsA(isA<ServerException>()),
      );
    });

    test('throws 406 when insert returns multiple rows', () async {
      harness.script(
        (request) => _jsonResponse(request, 201, const [
          {'id': '1', 'name': 'One', 'value': 1},
          {'id': '2', 'name': 'Two', 'value': 2},
        ]),
      );

      await expectLater(
        harness.transport.insert(_mutation()),
        throwsA(
          isA<SupabaseTransportException>().having(
            (e) => e.statusCode,
            'statusCode',
            406,
          ),
        ),
      );
    });

    test('strips Accept-Profile and Content-Profile managed headers', () async {
      harness.script(
        (request) => _jsonResponse(request, 200, const <Object?>[]),
      );

      await harness.transport.selectMany(
        _selectRequest(
          headers: const {
            'Accept-Profile': 'evil_schema',
            'Content-Profile': 'evil_schema',
            'X-Custom': 'kept',
          },
        ),
      );

      final sent = harness.httpClient.requests.single;
      expect(_headerValue(sent.headers, 'accept-profile'), isNot('evil_schema'));
      expect(
        _headerValue(sent.headers, 'content-profile'),
        isNot('evil_schema'),
      );
      expect(_headerValue(sent.headers, 'x-custom'), equals('kept'));
    });

    test(
      'rejects invalid realtime filter values asynchronously without leaking channels',
      () async {
        final invalidRequests = <SupabaseRealtimeRequest>[
          const SupabaseRealtimeRequest(
            schema: 'public',
            table: 'test_models',
            idColumn: 'id',
            filters: [SupabaseFilter(field: 'name', operator: 'eq', value: null)],
          ),
          const SupabaseRealtimeRequest(
            schema: 'public',
            table: 'test_models',
            idColumn: 'id',
            filters: [
              SupabaseFilter(field: 'name', operator: 'eq', value: {'a': 1}),
            ],
          ),
          const SupabaseRealtimeRequest(
            schema: 'public',
            table: 'test_models',
            idColumn: 'id',
            filters: [
              SupabaseFilter(field: 'name', operator: 'in', value: <Object?>[]),
            ],
          ),
          const SupabaseRealtimeRequest(
            schema: 'public',
            table: 'test_models',
            idColumn: 'id',
            filters: [
              SupabaseFilter(
                field: 'name',
                operator: 'in',
                value: <Object?>['ok', null],
              ),
            ],
          ),
        ];

        for (final req in invalidRequests) {
          final errors = <Object>[];
          final sub = harness.transport
              .subscribeEvents(req)
              .listen((_) {}, onError: errors.add);
          await pumpEventQueue();
          expect(
            errors,
            contains(
              isA<SupabaseTransportException>().having(
                (e) => e.statusCode,
                'statusCode',
                400,
              ),
            ),
          );
          expect(harness.client.getChannels(), isEmpty);
          await sub.cancel();
        }
      },
    );
  });
}

SupabaseSelectRequest _selectRequest({
  String? id,
  Map<String, String> headers = const {},
}) {
  return SupabaseSelectRequest(
    schema: 'public',
    table: 'test_models',
    selectColumns: '*',
    idColumn: 'id',
    id: id,
    headers: headers,
  );
}

SupabaseMutationRequest _mutation({Map<String, String> headers = const {}}) {
  return SupabaseMutationRequest(
    schema: 'public',
    table: 'test_models',
    selectColumns: '*',
    idColumn: 'id',
    id: '1',
    values: const {'id': '1', 'name': 'Written', 'value': 2},
    headers: headers,
  );
}

http.StreamedResponse _jsonResponse(
  http.BaseRequest request,
  int statusCode,
  Object? body, {
  String? reasonPhrase,
}) {
  return http.StreamedResponse(
    Stream<List<int>>.value(utf8.encode(jsonEncode(body))),
    statusCode,
    request: request,
    headers: {'content-type': 'application/json'},
    reasonPhrase: reasonPhrase,
  );
}

class _MockClient extends http.BaseClient {
  _MockClient(this.handler);

  FutureOr<http.StreamedResponse> Function(http.BaseRequest) handler;
  final requests = <http.BaseRequest>[];

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    requests.add(request);
    return handler(request);
  }
}

String? _headerValue(Map<String, String> headers, String name) {
  final expected = name.toLowerCase();
  for (final entry in headers.entries) {
    if (entry.key.toLowerCase() == expected) {
      return entry.value;
    }
  }
  return null;
}
