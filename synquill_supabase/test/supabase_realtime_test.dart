import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:stream_channel/stream_channel.dart';
import 'package:supabase/supabase.dart' hide SortDirection;
import 'package:synquill/synquill.dart' show RetryDecisionAction, RetryPolicy;
import 'package:synquill/synquill_contracts.dart';
import 'package:synquill_supabase/synquill_supabase.dart';
import 'package:test/test.dart';
import 'package:web_socket_channel/web_socket_channel.dart';
// ignore: depend_on_referenced_packages
import 'package:yet_another_json_isolate/yet_another_json_isolate.dart';

import 'helpers/test_model.dart';

class RealtimeAdapter extends SupabaseApiAdapter<TestModel> {
  RealtimeAdapter(this.transport);

  @override
  final RealtimeTransport transport;

  @override
  SupabaseClient get supabaseClient =>
      throw UnimplementedError('client is not used by realtime tests');

  @override
  TestModel fromJson(Map<String, dynamic> json) => TestModel.fromJsonData(json);

  @override
  Map<String, dynamic> toJson(TestModel model) => model.toJson();
}

/// Adapter backed by the real [SupabaseSdkTransport].
class SdkRealtimeAdapter extends SupabaseApiAdapter<TestModel> {
  SdkRealtimeAdapter(this.supabaseClient);

  @override
  final SupabaseClient supabaseClient;

  @override
  TestModel fromJson(Map<String, dynamic> json) => TestModel.fromJsonData(json);

  @override
  Map<String, dynamic> toJson(TestModel model) => model.toJson();
}

class RealtimeTransport implements SupabaseTransport {
  final controllers = <StreamController<SupabaseRealtimePayload>>[];
  SupabaseRealtimeRequest? lastRealtimeRequest;
  var cancelCount = 0;

  void emit(SupabaseRealtimePayload payload) {
    for (final controller in controllers.toList()) {
      controller.add(payload);
    }
  }

  @override
  Future<Map<String, dynamic>?> selectOne(SupabaseSelectRequest request) async {
    return null;
  }

  @override
  Future<List<Map<String, dynamic>>> selectMany(
    SupabaseSelectRequest request,
  ) async {
    return const [];
  }

  @override
  Future<Map<String, dynamic>?> insert(SupabaseMutationRequest request) async {
    return null;
  }

  @override
  Future<Map<String, dynamic>?> upsert(
    SupabaseMutationRequest request, {
    bool ignoreDuplicates = false,
  }) async {
    return null;
  }

  @override
  Future<Map<String, dynamic>?> update(SupabaseMutationRequest request) async {
    return null;
  }

  @override
  Future<void> delete(SupabaseDeleteRequest request) async {}

  @override
  Stream<SupabaseRealtimePayload> subscribeEvents(
    SupabaseRealtimeRequest request,
  ) {
    lastRealtimeRequest = request;
    late final StreamController<SupabaseRealtimePayload> controller;
    controller = StreamController<SupabaseRealtimePayload>(
      onCancel: () {
        cancelCount++;
        controllers.remove(controller);
      },
    );
    controllers.add(controller);
    return controller.stream;
  }
}

void main() {
  group('SupabaseApiAdapter realtime', () {
    test(
      'maps insert, update, and delete payloads to realtime events',
      () async {
        final transport = RealtimeTransport();
        final adapter = RealtimeAdapter(transport);
        final events = <RealtimeEvent<TestModel>>[];
        final subscription = adapter.subscribeEvents().listen(events.add);

        transport.emit(
          const SupabaseRealtimePayload(
            eventType: 'INSERT',
            newRecord: {'id': '1', 'name': 'Created', 'value': 10},
          ),
        );
        transport.emit(
          const SupabaseRealtimePayload(
            eventType: 'UPDATE',
            newRecord: {'id': '1', 'name': 'Updated', 'value': 11},
            oldRecord: {'id': '1', 'name': 'Created', 'value': 10},
          ),
        );
        transport.emit(
          const SupabaseRealtimePayload(
            eventType: 'DELETE',
            oldRecord: {'id': '1', 'name': 'Updated', 'value': 11},
          ),
        );
        await pumpEventQueue();

        expect(events.map((event) => event.type), [
          RealtimeEventType.created,
          RealtimeEventType.updated,
          RealtimeEventType.deleted,
        ]);
        expect(
          events[0].item,
          equals(TestModel(id: '1', name: 'Created', value: 10)),
        );
        expect(
          events[1].item,
          equals(TestModel(id: '1', name: 'Updated', value: 11)),
        );
        expect(events[2].id, equals('1'));
        expect(events[2].item, isNull);

        await subscription.cancel();
      },
    );

    test(
      'maps SDK payloads from PostgresChangePayload to realtime events',
      () async {
        final transport = RealtimeTransport();
        final adapter = RealtimeAdapter(transport);
        final events = <RealtimeEvent<TestModel>>[];
        final subscription = adapter.subscribeEvents().listen(events.add);

        transport.emit(
          SupabaseRealtimePayload.fromSdk(
            _postgresChangePayload(
              PostgresChangeEvent.insert,
              newRecord: const {'id': '1', 'name': 'Created', 'value': 10},
            ),
          ),
        );
        transport.emit(
          SupabaseRealtimePayload.fromSdk(
            _postgresChangePayload(
              PostgresChangeEvent.update,
              newRecord: const {'id': '1', 'name': 'Updated', 'value': 11},
              oldRecord: const {'id': '1', 'name': 'Created', 'value': 10},
            ),
          ),
        );
        transport.emit(
          SupabaseRealtimePayload.fromSdk(
            _postgresChangePayload(
              PostgresChangeEvent.delete,
              oldRecord: const {'id': '1', 'name': 'Updated', 'value': 11},
            ),
          ),
        );
        await pumpEventQueue();

        expect(events.map((event) => event.type), [
          RealtimeEventType.created,
          RealtimeEventType.updated,
          RealtimeEventType.deleted,
        ]);
        expect(
          events[0].item,
          equals(TestModel(id: '1', name: 'Created', value: 10)),
        );
        expect(
          events[1].item,
          equals(TestModel(id: '1', name: 'Updated', value: 11)),
        );
        expect(events[2].id, equals('1'));

        await subscription.cancel();
      },
    );

    test('maps a supported query filter to realtime request data', () async {
      const name = FieldSelector<String>('name', String);
      final transport = RealtimeTransport();
      final adapter = RealtimeAdapter(transport);

      final subscription = adapter
          .subscribeEvents(
            queryParams: QueryParams(
              filters: [
                name.inList(['active', 'pending']),
              ],
            ),
          )
          .listen((_) {});
      await pumpEventQueue();

      expect(transport.lastRealtimeRequest?.schema, equals('public'));
      expect(transport.lastRealtimeRequest?.table, equals('test_models'));
      expect(transport.lastRealtimeRequest?.idColumn, equals('id'));
      expect(transport.lastRealtimeRequest?.id, isNull);
      expect(
        transport.lastRealtimeRequest?.filters
            .map((filter) => [filter.field, filter.operator, filter.value])
            .toList(),
        equals([
          [
            'name',
            'in',
            ['active', 'pending'],
          ],
        ]),
      );

      await subscription.cancel();
    });

    test(
      'rejects realtime id subscriptions with extra query filters',
      () async {
        const name = FieldSelector<String>('name', String);
        final transport = RealtimeTransport();
        final adapter = RealtimeAdapter(transport);
        final errors = <Object>[];

        final subscription = adapter
            .subscribeEvents(
              id: '1',
              queryParams: QueryParams(filters: [name.equals('active')]),
            )
            .listen((_) {}, onError: errors.add);
        await pumpEventQueue();

        expect(errors, contains(isA<ApiException>()));
        expect(transport.lastRealtimeRequest, isNull);

        await subscription.cancel();
      },
    );

    test('rejects multiple or unsupported realtime query filters', () async {
      const name = FieldSelector<String>('name', String);
      const value = FieldSelector<int>('value', int);
      final transport = RealtimeTransport();
      final adapter = RealtimeAdapter(transport);

      final multipleErrors = <Object>[];
      final multiple = adapter
          .subscribeEvents(
            queryParams: QueryParams(
              filters: [name.equals('active'), value.greaterThan(1)],
            ),
          )
          .listen((_) {}, onError: multipleErrors.add);
      await pumpEventQueue();
      expect(multipleErrors, contains(isA<ApiException>()));
      expect(transport.lastRealtimeRequest, isNull);
      await multiple.cancel();

      final unsupportedErrors = <Object>[];
      final unsupported = adapter
          .subscribeEvents(
            queryParams: QueryParams(filters: [name.contains('needle')]),
          )
          .listen((_) {}, onError: unsupportedErrors.add);
      await pumpEventQueue();
      expect(unsupportedErrors, contains(isA<ApiException>()));
      expect(transport.lastRealtimeRequest, isNull);
      await unsupported.cancel();
    });

    test(
      'logs warning and continues on missing ids, malformed rows, and unknown events',
      () async {
        final transport = RealtimeTransport();
        final adapter = RealtimeAdapter(transport);
        final events = <RealtimeEvent<TestModel>>[];
        final errors = <Object>[];
        final subscription = adapter.subscribeEvents().listen(
          events.add,
          onError: errors.add,
        );

        transport.emit(
          const SupabaseRealtimePayload(eventType: 'DELETE', oldRecord: {}),
        );
        transport.emit(
          const SupabaseRealtimePayload(
            eventType: 'INSERT',
            newRecord: {'id': '1', 'name': 'Broken'},
          ),
        );
        transport.emit(const SupabaseRealtimePayload(eventType: 'TRUNCATE'));
        transport.emit(
          const SupabaseRealtimePayload(
            eventType: 'INSERT',
            newRecord: {'id': '2', 'name': 'Valid', 'value': 42},
          ),
        );
        await pumpEventQueue();

        expect(errors, isEmpty);
        expect(events, hasLength(1));
        expect(events.single.id, equals('2'));

        await subscription.cancel();
      },
    );

    test(
      'cancels upstream subscriptions and dispose closes active streams',
      () async {
        final transport = RealtimeTransport();
        final adapter = RealtimeAdapter(transport);
        final errors = <Object>[];

        final first = adapter.subscribeEvents().listen((_) {});
        await first.cancel();
        expect(transport.cancelCount, equals(1));

        final second = adapter.subscribeEvents().listen(
          (_) {},
          onError: errors.add,
        );
        adapter.dispose();
        await pumpEventQueue();

        expect(errors, contains(isA<ApiException>()));
        await second.cancel();
      },
    );
  });

  group('SupabaseRealtimePayload.fromSdk', () {
    test('converts INSERT payloads and keeps the raw SDK payload', () {
      final sdkPayload = _postgresChangePayload(
        PostgresChangeEvent.insert,
        newRecord: const {'id': '1', 'name': 'Created', 'value': 10},
      );

      final payload = SupabaseRealtimePayload.fromSdk(sdkPayload);

      expect(payload.eventType, equals('INSERT'));
      expect(
        payload.newRecord,
        equals({'id': '1', 'name': 'Created', 'value': 10}),
      );
      expect(payload.oldRecord, isNull);
      expect(payload.raw, same(sdkPayload));
    });

    test('converts UPDATE payloads with new and old records', () {
      final payload = SupabaseRealtimePayload.fromSdk(
        _postgresChangePayload(
          PostgresChangeEvent.update,
          newRecord: const {'id': '1', 'name': 'Updated', 'value': 11},
          oldRecord: const {'id': '1', 'name': 'Created', 'value': 10},
        ),
      );

      expect(payload.eventType, equals('UPDATE'));
      expect(
        payload.newRecord,
        equals({'id': '1', 'name': 'Updated', 'value': 11}),
      );
      expect(
        payload.oldRecord,
        equals({'id': '1', 'name': 'Created', 'value': 10}),
      );
    });

    test('converts DELETE payloads and maps empty records to null', () {
      final payload = SupabaseRealtimePayload.fromSdk(
        _postgresChangePayload(
          PostgresChangeEvent.delete,
          oldRecord: const {'id': '1', 'name': 'Removed', 'value': 12},
        ),
      );

      expect(payload.eventType, equals('DELETE'));
      expect(payload.newRecord, isNull);
      expect(
        payload.oldRecord,
        equals({'id': '1', 'name': 'Removed', 'value': 12}),
      );

      final empty = SupabaseRealtimePayload.fromSdk(
        _postgresChangePayload(PostgresChangeEvent.delete),
      );
      expect(empty.eventType, equals('DELETE'));
      expect(empty.newRecord, isNull);
      expect(empty.oldRecord, isNull);
    });

    test('maps empty records to null for every event type', () {
      for (final event in PostgresChangeEvent.values) {
        final payload = SupabaseRealtimePayload.fromSdk(
          _postgresChangePayload(event),
        );

        expect(payload.eventType, equals(event.name.toUpperCase()));
        expect(payload.newRecord, isNull, reason: event.name);
        expect(payload.oldRecord, isNull, reason: event.name);
      }
    });
  });

  group('SupabaseSdkTransport channelError classification', () {
    late YAJsonIsolate sharedIsolate;

    setUpAll(() async {
      sharedIsolate = YAJsonIsolate();
      await sharedIsolate.initialize();
    });

    tearDownAll(() async {
      await sharedIsolate.dispose();
    });

    Future<Object> adapterError({
      bool autoJoin = true,
      bool joinError = false,
      required Future<void> Function(_ScriptedWebSocketChannel channel) trigger,
    }) async {
      final factory = _ScriptedWebSocketFactory(
        autoJoin: autoJoin,
        joinError: joinError,
      );
      final client = _clientWithRealtimeTransport(
        factory,
        isolate: sharedIsolate,
      );
      final adapter = SdkRealtimeAdapter(client);
      final errors = <Object>[];
      final subscription = adapter
          .subscribeEvents(id: '1')
          .listen((_) {}, onError: errors.add);

      try {
        await _waitFor(
          () => factory.channels.isNotEmpty && factory.latest.joinSent,
        );
        await trigger(factory.latest);
        await _waitFor(() => errors.isNotEmpty);
      } finally {
        await subscription.cancel();
        await client.dispose();
      }

      return errors.first;
    }

    test('treats network channel errors as retryable NetworkException', () async {
      final cases =
          <(String, Future<void> Function(_ScriptedWebSocketChannel))>[
            (
              'phx_error with a null payload',
              (channel) => channel.emitChannelError(null),
            ),
            (
              'phx_error with a plain message',
              (channel) => channel.emitChannelError('connection lost'),
            ),
            (
              'phx_error with an object payload',
              (channel) => channel.emitChannelError({
                'code': 'socket_error',
                'message': 'websocket connection closed unexpectedly',
              }),
            ),
            (
              'system error with urls',
              (channel) => channel.emitSystemError(
                'transport error connecting to urls: wss://example.supabase.co',
              ),
            ),
            (
              'system error with 5401',
              (channel) => channel.emitSystemError('channel error 5401'),
            ),
            (
              'system error with 4030',
              (channel) => channel.emitSystemError('channel error 4030'),
            ),
          ];

      for (final (name, trigger) in cases) {
        final error = await adapterError(trigger: trigger);

        expect(error, isA<NetworkException>(), reason: name);
        expect(
          RetryPolicy.evaluate(error).action,
          RetryDecisionAction.retry,
          reason: name,
        );
      }
    });

    test(
      'classifies authentication channel errors as AuthenticationException',
      () async {
        final cases =
            <(String, Future<void> Function(_ScriptedWebSocketChannel))>[
              (
                'phx_error jwt expired',
                (channel) => channel.emitChannelError('jwt expired'),
              ),
              (
                'system unauthorized',
                (channel) =>
                    channel.emitSystemError('unauthorized: missing token'),
              ),
              (
                'system invalid token',
                (channel) => channel.emitSystemError('invalid token supplied'),
              ),
            ];

        for (final (name, trigger) in cases) {
          final error = await adapterError(trigger: trigger);

          expect(error, isA<AuthenticationException>(), reason: name);
          expect(
            RetryPolicy.evaluate(error).action,
            RetryDecisionAction.markDead,
            reason: name,
          );
        }
      },
    );

    test(
      'classifies authorization channel errors as AuthorizationException',
      () async {
        final cases = <(String, Future<void> Function(_ScriptedWebSocketChannel))>[
          (
            'permission denied',
            (channel) => channel.emitChannelError({
              'message': 'permission denied for table test_models',
            }),
          ),
          ('forbidden', (channel) => channel.emitSystemError('forbidden')),
          (
            'rls policy',
            (channel) => channel.emitSystemError(
              'new row violates row-level security policy for table "test_models"',
            ),
          ),
          (
            'unauthorized permissions',
            (channel) => channel.emitSystemError(
              'Unauthorized: You do not have permissions to read from this '
              'Channel topic',
            ),
          ),
        ];

        for (final (name, trigger) in cases) {
          final error = await adapterError(trigger: trigger);

          expect(error, isA<AuthorizationException>(), reason: name);
          expect(
            RetryPolicy.evaluate(error).action,
            RetryDecisionAction.markDead,
            reason: name,
          );
        }
      },
    );

    test('classifies configuration channel errors as ApiException(400)', () async {
      final cases = <(String, Future<void> Function(_ScriptedWebSocketChannel))>[
        (
          'server/client binding mismatch',
          (channel) => channel.emitChannelError(
            'mismatch between server and client bindings for postgres changes',
          ),
        ),
        (
          'realtime disabled',
          (channel) => channel.emitSystemError(
            'Unable to subscribe to changes. Please check Realtime is enabled',
          ),
        ),
      ];

      for (final (name, trigger) in cases) {
        final error = await adapterError(trigger: trigger);

        expect(
          error,
          isA<ApiException>()
              .having((error) => error.statusCode, 'statusCode', 400)
              .having(
                (error) => error.runtimeType,
                'runtimeType',
                ApiException,
              ),
          reason: name,
        );
        expect(
          RetryPolicy.evaluate(error).action,
          RetryDecisionAction.markDead,
          reason: name,
        );
      }
    });

    test('classifies join reply errors as channel errors', () async {
      final error = await adapterError(joinError: true, trigger: (_) async {});

      expect(error, isA<AuthorizationException>());
      expect(RetryPolicy.evaluate(error).action, RetryDecisionAction.markDead);
    });

    /// Injects a typed SDK exception into the channel's `phx_error` binding.
    ///
    /// WebSocket text frames can only carry JSON, so the realtime client never
    /// forwards `AuthException`/`AuthRetryableFetchException` instances through
    /// its own frames; `RealtimeChannel.trigger` is the same entry point the
    /// socket uses and lets the transport classify a typed SDK error.
    Future<Object> typedChannelError(Object error) async {
      final factory = _ScriptedWebSocketFactory();
      final client = _clientWithRealtimeTransport(factory, isolate: sharedIsolate);
      final adapter = SdkRealtimeAdapter(client);
      final errors = <Object>[];
      final subscription = adapter
          .subscribeEvents(id: '1')
          .listen((_) {}, onError: errors.add);

      try {
        await _waitFor(
          () => factory.channels.isNotEmpty && factory.latest.joinSent,
        );
        await _waitFor(() => client.getChannels().isNotEmpty);
        client.getChannels().single.trigger('phx_error', error);
        await _waitFor(() => errors.isNotEmpty);
      } finally {
        await subscription.cancel();
        await client.dispose();
      }

      return errors.first;
    }

    test(
      'classifies a typed AuthRetryableFetchException channel error',
      () async {
        final error = await typedChannelError(
          AuthRetryableFetchException(message: 'token refresh failed'),
        );

        expect(error, isA<NetworkException>());
        expect(RetryPolicy.evaluate(error).action, RetryDecisionAction.retry);
      },
    );

    test('classifies typed AuthException channel errors', () async {
      final cases = <(String?, String, Matcher, RetryDecisionAction)>[
        (
          null,
          'jwt expired',
          isA<AuthenticationException>(),
          RetryDecisionAction.markDead,
        ),
        (
          '401',
          'invalid claim',
          isA<AuthenticationException>(),
          RetryDecisionAction.markDead,
        ),
        (
          '403',
          'forbidden',
          isA<AuthorizationException>(),
          RetryDecisionAction.markDead,
        ),
        (
          '503',
          'auth service unavailable',
          isA<NetworkException>(),
          RetryDecisionAction.retry,
        ),
      ];

      for (final (statusCode, message, matcher, action) in cases) {
        final error = await typedChannelError(
          AuthException(message, statusCode: statusCode),
        );

        expect(error, matcher, reason: 'statusCode=$statusCode');
        expect(
          RetryPolicy.evaluate(error).action,
          action,
          reason: 'statusCode=$statusCode',
        );
      }
    });

    test(
      'classifies AuthUnknownException network failures as retryable',
      () async {
        final cases = <(String, Object)>[
          ('timeout', TimeoutException('timed out')),
          ('client exception', http.ClientException('connection reset')),
          ('socket exception', SocketException('connection reset by peer')),
        ];

        for (final (name, originalError) in cases) {
          final error = await typedChannelError(
            AuthUnknownException(
              // Auth-looking wording must not win over the wrapped network
              // failure: this would map to 401 without the early check.
              message: 'unauthorized: token expired ($name)',
              originalError: originalError,
            ),
          );

          expect(error, isA<NetworkException>(), reason: name);
          expect(
            RetryPolicy.evaluate(error).action,
            RetryDecisionAction.retry,
            reason: name,
          );
        }
      },
    );

    test('classifies a non-network AuthUnknownException by its status, not its '
        'message', () async {
      final cases = <(String, AuthUnknownException, Matcher)>[
        (
          'state error',
          AuthUnknownException(
            message: 'token refresh failed',
            originalError: StateError('bad token'),
          ),
          isA<AuthenticationException>(),
        ),
        (
          'authorization wording',
          AuthUnknownException(
            message: 'permission denied',
            originalError: StateError('bad token'),
          ),
          isA<AuthenticationException>(),
        ),
        (
          '403 response',
          AuthUnknownException(
            message: 'forbidden',
            originalError: http.Response('forbidden', 403),
          ),
          isA<AuthorizationException>(),
        ),
      ];

      for (final (name, error, matcher) in cases) {
        final classified = await typedChannelError(error);

        expect(classified, matcher, reason: name);
        expect(
          RetryPolicy.evaluate(classified).action,
          RetryDecisionAction.markDead,
          reason: name,
        );
      }
    });

    test(
      'prefers a retryable auth status over authentication message patterns',
      () async {
        final cases = <(String, String)>[
          ('503', 'unauthorized upstream'),
          ('429', 'token expired proxy'),
          ('408', 'unauthorized timeout'),
        ];

        for (final (statusCode, message) in cases) {
          final error = await typedChannelError(
            AuthException(message, statusCode: statusCode),
          );

          expect(
            error,
            isA<NetworkException>(),
            reason:
                'statusCode=$statusCode must not become an authentication '
                'error: $message',
          );
          expect(
            RetryPolicy.evaluate(error).action,
            RetryDecisionAction.retry,
            reason: 'statusCode=$statusCode',
          );
        }
      },
    );
  });

  group('SupabaseSdkTransport realtime', () {
    late YAJsonIsolate sharedIsolate;

    setUpAll(() async {
      sharedIsolate = YAJsonIsolate();
      await sharedIsolate.initialize();
    });

    tearDownAll(() async {
      await sharedIsolate.dispose();
    });

    test('keeps identical subscriptions as separate channels', () async {
      final factory = _ScriptedWebSocketFactory();
      final client = _clientWithRealtimeTransport(
        factory,
        isolate: sharedIsolate,
      );
      final transport = SupabaseSdkTransport(client);

      try {
        final first = transport
            .subscribeEvents(_testRealtimeRequest(id: '1'))
            .listen((_) {});
        final second = transport
            .subscribeEvents(_testRealtimeRequest(id: '1'))
            .listen((_) {});
        await pumpEventQueue();

        expect(client.getChannels(), hasLength(2));

        await first.cancel();
        await second.cancel();
      } finally {
        await client.dispose();
      }
    });

    test('emits a retryable timeout error when subscribe times out', () async {
      final factory = _ScriptedWebSocketFactory(autoJoin: false);
      final client = _clientWithRealtimeTransport(
        factory,
        timeout: const Duration(milliseconds: 1),
        isolate: sharedIsolate,
      );
      final transport = SupabaseSdkTransport(client);
      final errors = <Object>[];

      try {
        final subscription = transport
            .subscribeEvents(_testRealtimeRequest(id: '1'))
            .listen((_) {}, onError: errors.add);

        await _waitFor(() => errors.isNotEmpty);

        expect(
          errors,
          contains(
            isA<SupabaseTransportException>()
                .having((error) => error.isTimeout, 'isTimeout', isTrue)
                .having(
                  (error) => error.isNetworkError,
                  'isNetworkError',
                  isTrue,
                ),
          ),
        );

        await subscription.cancel();
      } finally {
        await client.dispose();
      }
    });

    test(
      'surfaces binding mismatch phx_reply error as 400 configuration error',
      () async {
        final factory = _ScriptedWebSocketFactory(
          joinError: true,
          joinErrorMessage:
              'Unable to subscribe to changes with given parameters: '
              'mismatch between server and client bindings',
        );
        final client = _clientWithRealtimeTransport(factory, isolate: sharedIsolate);
        final transport = SupabaseSdkTransport(client);
        final errors = <Object>[];

        try {
          final subscription = transport
              .subscribeEvents(_testRealtimeRequest(id: '1'))
              .listen((_) {}, onError: errors.add);

          await _waitFor(() => errors.isNotEmpty);

          expect(
            errors,
            contains(
              isA<SupabaseTransportException>().having(
                (error) => error.statusCode,
                'statusCode',
                400,
              ),
            ),
          );

          await subscription.cancel();
        } finally {
          await client.dispose();
        }
      },
    );

    test('does not emit a closed error for normal cancellation', () async {
      final factory = _ScriptedWebSocketFactory();
      final client = _clientWithRealtimeTransport(factory, isolate: sharedIsolate);
      final transport = SupabaseSdkTransport(client);
      final errors = <Object>[];

      try {
        final subscription = transport
            .subscribeEvents(_testRealtimeRequest(id: '1'))
            .listen((_) {}, onError: errors.add);
        await _waitFor(
          () => factory.channels.isNotEmpty && factory.latest.joinSent,
        );

        await subscription.cancel();
        await pumpEventQueue();

        expect(errors, isEmpty);
      } finally {
        await client.dispose();
      }
    });
  });
}

PostgresChangePayload _postgresChangePayload(
  PostgresChangeEvent event, {
  Map<String, dynamic> newRecord = const {},
  Map<String, dynamic> oldRecord = const {},
}) {
  return PostgresChangePayload(
    schema: 'public',
    table: 'test_models',
    commitTimestamp: DateTime.utc(2024, 1, 1),
    eventType: event,
    newRecord: newRecord,
    oldRecord: oldRecord,
    errors: null,
  );
}

SupabaseRealtimeRequest _testRealtimeRequest({String? id}) {
  return SupabaseRealtimeRequest(
    schema: 'public',
    table: 'test_models',
    idColumn: 'id',
    id: id,
  );
}

SupabaseClient _clientWithRealtimeTransport(
  _ScriptedWebSocketFactory socketFactory, {
  Duration timeout = const Duration(seconds: 30),
  YAJsonIsolate? isolate,
}) {
  return SupabaseClient(
    'https://example.supabase.co',
    'test-key',
    accessToken: () async => 'test-key',
    isolate: isolate,
    realtimeClientOptions: RealtimeClientOptions(
      timeout: timeout,
      transport: socketFactory.call,
    ),
  );
}

Future<void> _waitFor(
  bool Function() condition, {
  Duration timeout = const Duration(seconds: 3),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('Timed out waiting for realtime test condition');
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

class _ScriptedWebSocketFactory {
  _ScriptedWebSocketFactory({
    this.autoJoin = true,
    this.joinError = false,
    this.joinErrorMessage = 'permission denied for table test_models',
  });

  /// Whether the fake server replies to `phx_join` with a success reply.
  final bool autoJoin;

  /// Whether the fake server replies to `phx_join` with an error reply.
  final bool joinError;

  /// Error message returned when [joinError] is `true`.
  final String joinErrorMessage;

  final channels = <_ScriptedWebSocketChannel>[];

  _ScriptedWebSocketChannel get latest => channels.last;

  WebSocketChannel call(String url, Map<String, String> headers) {
    final channel = _ScriptedWebSocketChannel(this);
    channels.add(channel);
    return channel;
  }
}

class _ScriptedWebSocketChannel extends StreamChannelMixin<dynamic>
    implements WebSocketChannel {
  _ScriptedWebSocketChannel(this._factory);

  final _ScriptedWebSocketFactory _factory;
  final _incoming = StreamController<dynamic>();
  late final _ScriptedWebSocketSink _sink = _ScriptedWebSocketSink(
    onMessage: _handleOutgoing,
    onClose: () {
      if (!_incoming.isClosed) {
        unawaited(_incoming.close());
      }
    },
  );

  String? topic;
  String? _joinRef;
  bool joinSent = false;

  @override
  int? get closeCode => _sink.closeCode;

  @override
  String? get closeReason => _sink.closeReason;

  @override
  String? get protocol => null;

  @override
  Future<void> get ready => Future<void>.value();

  @override
  WebSocketSink get sink => _sink;

  @override
  Stream<dynamic> get stream => _incoming.stream;

  void _handleOutgoing(Object? data) {
    if (data is! String) return;
    Object? decoded;
    try {
      decoded = jsonDecode(data);
    } on FormatException {
      return;
    }
    // Realtime protocol 2.0.0 text frames are positional arrays:
    // [join_ref, ref, topic, event, payload].
    if (decoded is! List || decoded.length < 5) return;
    final joinRef = decoded[0] as String?;
    final ref = decoded[1] as String?;
    final messageTopic = decoded[2];
    final event = decoded[3];
    if (event != 'phx_join') return;

    topic = messageTopic as String?;
    _joinRef = joinRef;
    joinSent = true;

    if (!_factory.autoJoin) return;

    scheduleMicrotask(() {
      if (_factory.joinError) {
        _deliver(
          event: 'phx_reply',
          payload: {
            'status': 'error',
            'response': {'message': _factory.joinErrorMessage},
          },
          ref: ref,
          joinRef: joinRef,
        );
        return;
      }
      _deliver(
        event: 'phx_reply',
        payload: {'status': 'ok', 'response': <String, dynamic>{}},
        ref: ref,
        joinRef: joinRef,
      );
    });
  }

  void _deliver({
    required String event,
    Object? payload,
    String? ref,
    String? joinRef,
  }) {
    if (_incoming.isClosed) return;
    _incoming.add(
      jsonEncode([joinRef ?? _joinRef, ref, topic, event, payload]),
    );
  }

  /// Sends a `phx_error` event, which the realtime client forwards as
  /// [RealtimeSubscribeStatus.channelError] with [payload] as the error.
  Future<void> emitChannelError(Object? payload) async {
    _deliver(event: 'phx_error', payload: payload);
    await pumpEventQueue();
  }

  /// Sends a `system` event with `status: error`, the realtime client's path
  /// for failed `postgres_changes` replication setup.
  Future<void> emitSystemError(String message) async {
    _deliver(
      event: 'system',
      payload: {
        'status': 'error',
        'message': message,
        'extension': 'postgres_changes',
      },
    );
    await pumpEventQueue();
  }
}

class _ScriptedWebSocketSink implements WebSocketSink {
  _ScriptedWebSocketSink({required this.onMessage, required this.onClose});

  final void Function(Object? data) onMessage;
  final FutureOr<void> Function() onClose;
  final _done = Completer<void>();
  int? closeCode;
  String? closeReason;

  @override
  Future<void> get done => _done.future;

  @override
  void add(Object? data) {
    onMessage(data);
  }

  @override
  void addError(Object error, [StackTrace? stackTrace]) {
    if (!_done.isCompleted) {
      _done.completeError(error, stackTrace);
    }
  }

  @override
  Future<void> addStream(Stream<dynamic> stream) async {
    await for (final message in stream) {
      add(message);
    }
  }

  @override
  Future<void> close([int? closeCode, String? closeReason]) async {
    this.closeCode = closeCode;
    this.closeReason = closeReason;
    if (!_done.isCompleted) {
      _done.complete();
    }
    await onClose();
  }
}
