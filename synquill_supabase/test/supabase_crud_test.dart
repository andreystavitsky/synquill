import 'dart:async';

import 'package:logging/logging.dart';
import 'package:supabase/supabase.dart' hide SortDirection;
import 'package:synquill/synquill_contracts.dart';
import 'package:synquill_supabase/synquill_supabase.dart';
import 'package:test/test.dart';

import 'helpers/test_model.dart';

/// Configurable adapter used by the CRUD tests.
class CrudAdapter<T extends SynquillDataModel<T>>
    extends SupabaseApiAdapter<T> {
  CrudAdapter(
    this.transport,
    this.fromJsonFn,
    this.toJsonFn, {
    this.appendOnly = false,
    this.upsertForCreate = true,
  });

  @override
  final SupabaseTransport transport;

  final T Function(Map<String, dynamic>) fromJsonFn;
  final Map<String, dynamic> Function(T) toJsonFn;

  /// Whether the adapted table behaves as append-only.
  final bool appendOnly;

  /// Whether creates use an idempotent upsert.
  final bool upsertForCreate;

  @override
  SupabaseClient get supabaseClient =>
      throw UnimplementedError('client is not used by CRUD tests');

  @override
  T fromJson(Map<String, dynamic> json) => fromJsonFn(json);

  @override
  Map<String, dynamic> toJson(T model) => toJsonFn(model);

  @override
  bool get isAppendOnly => appendOnly;

  @override
  bool get useUpsertForCreate => upsertForCreate;
}

class CrudTransport implements SupabaseTransport {
  Map<String, dynamic>? selectOneResult;
  List<Map<String, dynamic>> selectManyResult = const [];
  Map<String, dynamic>? insertResult;
  Map<String, dynamic>? upsertResult;
  Map<String, dynamic>? updateResult;

  SupabaseSelectRequest? lastSelectOne;
  SupabaseSelectRequest? lastSelectMany;
  SupabaseMutationRequest? lastInsert;
  SupabaseMutationRequest? lastUpsert;
  bool? lastUpsertIgnoreDuplicates;
  SupabaseMutationRequest? lastUpdate;
  SupabaseDeleteRequest? lastDelete;

  int selectOneCalls = 0;
  int insertCalls = 0;
  int upsertCalls = 0;
  int updateCalls = 0;
  int deleteCalls = 0;

  @override
  Future<Map<String, dynamic>?> selectOne(SupabaseSelectRequest request) async {
    selectOneCalls += 1;
    lastSelectOne = request;
    return selectOneResult;
  }

  @override
  Future<List<Map<String, dynamic>>> selectMany(
    SupabaseSelectRequest request,
  ) async {
    lastSelectMany = request;
    return selectManyResult;
  }

  @override
  Future<Map<String, dynamic>?> insert(SupabaseMutationRequest request) async {
    insertCalls += 1;
    lastInsert = request;
    return insertResult;
  }

  @override
  Future<Map<String, dynamic>?> upsert(
    SupabaseMutationRequest request, {
    bool ignoreDuplicates = false,
  }) async {
    upsertCalls += 1;
    lastUpsert = request;
    lastUpsertIgnoreDuplicates = ignoreDuplicates;
    return upsertResult;
  }

  @override
  Future<Map<String, dynamic>?> update(SupabaseMutationRequest request) async {
    updateCalls += 1;
    lastUpdate = request;
    return updateResult;
  }

  @override
  Future<void> delete(SupabaseDeleteRequest request) async {
    deleteCalls += 1;
    lastDelete = request;
  }

  @override
  Stream<SupabaseRealtimePayload> subscribeEvents(
    SupabaseRealtimeRequest request,
  ) {
    return const Stream<SupabaseRealtimePayload>.empty();
  }
}

/// Model whose `toJson` carries Synquill local metadata in both camelCase and
/// snake_case form, as produced by real generated models.
class MetadataModel extends SynquillDataModel<MetadataModel> {
  MetadataModel({required this.id, required this.name});

  factory MetadataModel.fromJsonData(Map<String, dynamic> json) {
    final id = json['id'];
    final name = json['name'];
    if (id is! String || name is! String) {
      throw ArgumentError('Invalid MetadataModel JSON: $json');
    }
    return MetadataModel(id: id, name: name);
  }

  @override
  final String id;

  final String name;

  @override
  Map<String, dynamic> toJson() => {
    'id': id,
    'name': name,
    'syncStatus': 'pending',
    'lastSyncedAt': '2024-01-01T00:00:00.000Z',
    'createdAt': '2024-01-01T00:00:00.000Z',
    'updatedAt': '2024-01-02T00:00:00.000Z',
    'sync_status': 'pending',
    'last_synced_at': '2024-01-01T00:00:00.000Z',
    'created_at': '2024-01-01T00:00:00.000Z',
    'updated_at': '2024-01-02T00:00:00.000Z',
  };
}

/// Model whose `toJson` returns an unmodifiable map.
class FrozenJsonModel extends SynquillDataModel<FrozenJsonModel> {
  FrozenJsonModel({required this.id, required Map<String, dynamic> sourceJson})
    : sourceJson = Map<String, dynamic>.of(sourceJson);

  factory FrozenJsonModel.fromJsonData(Map<String, dynamic> json) {
    final id = json['id'];
    if (id is! String) {
      throw ArgumentError('Invalid FrozenJsonModel JSON: $json');
    }
    return FrozenJsonModel(id: id, sourceJson: json);
  }

  @override
  final String id;

  /// The unmodifiable source map returned by [toJson].
  final Map<String, dynamic> sourceJson;

  @override
  Map<String, dynamic> toJson() =>
      Map<String, dynamic>.unmodifiable(sourceJson);
}

/// Model whose payload has no id column, as with server-generated ids.
class ServerIdModel extends SynquillDataModel<ServerIdModel> {
  ServerIdModel({required this.id, required this.name});

  factory ServerIdModel.fromJsonData(Map<String, dynamic> json) {
    final id = json['id'];
    final name = json['name'];
    if (id is! String || name is! String) {
      throw ArgumentError('Invalid ServerIdModel JSON: $json');
    }
    return ServerIdModel(id: id, name: name);
  }

  @override
  final String id;

  final String name;

  @override
  Map<String, dynamic> toJson() => {'name': name};
}

void main() {
  CrudAdapter<TestModel> testAdapter(
    CrudTransport transport, {
    bool appendOnly = false,
    bool upsertForCreate = true,
  }) {
    return CrudAdapter<TestModel>(
      transport,
      TestModel.fromJsonData,
      (model) => model.toJson(),
      appendOnly: appendOnly,
      upsertForCreate: upsertForCreate,
    );
  }

  group('SupabaseApiAdapter CRUD', () {
    test(
      'findOne parses a row and returns null when Supabase has no row',
      () async {
        final transport = CrudTransport()
          ..selectOneResult = {'id': '1', 'name': 'One', 'value': 10};
        final adapter = testAdapter(transport);

        expect(
          await adapter.findOne('1'),
          equals(TestModel(id: '1', name: 'One', value: 10)),
        );
        expect(transport.lastSelectOne?.id, equals('1'));

        transport.selectOneResult = null;
        expect(await adapter.findOne('missing'), isNull);
      },
    );

    test(
      'findAll parses every row and returns an empty list for no rows',
      () async {
        final transport = CrudTransport()
          ..selectManyResult = [
            {'id': '1', 'name': 'One', 'value': 10},
            {'id': '2', 'name': 'Two', 'value': 20},
          ];
        final adapter = testAdapter(transport);

        expect(await adapter.findAll(), [
          TestModel(id: '1', name: 'One', value: 10),
          TestModel(id: '2', name: 'Two', value: 20),
        ]);

        transport.selectManyResult = const [];
        expect(await adapter.findAll(), isEmpty);
      },
    );

    test(
      'createOne upserts by id, ignores duplicates, and parses the row',
      () async {
        final transport = CrudTransport()
          ..upsertResult = {'id': 'server-1', 'name': 'Created', 'value': 11};
        final adapter = testAdapter(transport);
        final model = TestModel(id: 'client-1', name: 'Created', value: 11);

        final result = await adapter.createOne(model);

        expect(
          result,
          equals(TestModel(id: 'server-1', name: 'Created', value: 11)),
        );
        expect(transport.lastUpsert?.values, equals(model.toJson()));
        expect(transport.lastUpsert?.id, isNull);
        expect(transport.lastUpsert?.idColumn, equals('id'));
        expect(transport.lastUpsertIgnoreDuplicates, isTrue);
        expect(transport.upsertCalls, equals(1));
        expect(transport.updateCalls, isZero);
        expect(transport.insertCalls, isZero);
        expect(transport.selectOneCalls, isZero);
      },
    );

    test('createOne updates an existing row with the local payload', () async {
      final transport = CrudTransport()
        ..upsertResult = null
        ..updateResult = {'id': '1', 'name': 'Updated', 'value': 12};
      final adapter = testAdapter(transport);
      final model = TestModel(id: '1', name: 'Updated', value: 12);

      final result = await adapter.createOne(model);

      expect(result, equals(model));
      expect(transport.upsertCalls, equals(1));
      expect(transport.updateCalls, equals(1));
      expect(transport.lastUpdate?.id, equals('1'));
      expect(transport.lastUpdate?.values, equals(model.toJson()));
      expect(transport.selectOneCalls, isZero);
    });

    test(
      'createOne duplicate recovery sends the update payload, not the insert '
      'payload',
      () async {
        final transport = CrudTransport()
          ..upsertResult = null
          ..updateResult = {'id': '1', 'name': 'Updated', 'value': 12};
        final adapter = _UpdatePayloadAdapter<TestModel>(
          transport,
          TestModel.fromJsonData,
          (model) => model.toJson(),
        );
        final model = TestModel(id: '1', name: 'Updated', value: 12);

        expect(await adapter.createOne(model), equals(model));

        expect(transport.upsertCalls, equals(1));
        expect(
          transport.lastUpsert?.values,
          equals({'id': '1', 'name': 'Updated', 'value': 12}),
          reason: 'the insert payload still targets the conflict key',
        );
        expect(transport.updateCalls, equals(1));
        expect(transport.lastUpdate?.id, equals('1'));
        expect(
          transport.lastUpdate?.values,
          equals({'name': 'Updated', 'value': 12}),
          reason: 'duplicate recovery must use toSupabaseUpdateJson',
        );
        expect(
          transport.lastUpdate?.values,
          isNot(equals(transport.lastUpsert?.values)),
        );
        expect(transport.selectOneCalls, isZero);
      },
    );

    test('createOne throws AuthorizationException when the existing row is '
        'readable but not updatable', () async {
      final transport = CrudTransport()
        ..upsertResult = null
        ..updateResult = null
        ..selectOneResult = {'id': '1', 'name': 'Remote', 'value': 1};
      final adapter = testAdapter(transport);

      await expectLater(
        adapter.createOne(TestModel(id: '1', name: 'Local', value: 2)),
        throwsA(isA<AuthorizationException>()),
      );

      expect(transport.updateCalls, equals(1));
      expect(transport.selectOneCalls, equals(1));
      expect(transport.lastSelectOne?.id, equals('1'));
    });

    test('createOne on an append-only table skips update and returns the '
        'existing row with a warning', () async {
      final transport = CrudTransport()
        ..upsertResult = null
        ..selectOneResult = {'id': '1', 'name': 'Remote', 'value': 1};
      final adapter = testAdapter(transport, appendOnly: true);
      final records = <LogRecord>[];
      final subscription = adapter.logger.onRecord.listen(records.add);
      addTearDown(subscription.cancel);

      final result = await adapter.createOne(
        TestModel(id: '1', name: 'Local', value: 2),
      );

      expect(result, equals(TestModel(id: '1', name: 'Remote', value: 1)));
      expect(transport.upsertCalls, equals(1));
      expect(transport.updateCalls, isZero);
      expect(transport.selectOneCalls, equals(1));
      expect(
        records.where((record) => record.level == Level.WARNING),
        isNotEmpty,
      );
      expect(
        records.map((record) => record.message).join('\n'),
        contains('append-only'),
      );
    });

    test(
      'createOne throws ConflictException when the duplicate is unreadable',
      () async {
        for (final appendOnly in [false, true]) {
          final transport = CrudTransport()
            ..upsertResult = null
            ..updateResult = null
            ..selectOneResult = null;
          final adapter = testAdapter(transport, appendOnly: appendOnly);

          await expectLater(
            adapter.createOne(TestModel(id: '1', name: 'Local', value: 2)),
            throwsA(isA<ConflictException>()),
            reason: 'appendOnly=$appendOnly',
          );

          expect(transport.upsertCalls, equals(1));
          expect(transport.updateCalls, appendOnly ? isZero : equals(1));
          expect(transport.selectOneCalls, equals(1));
        }
      },
    );

    test('createOne inserts when the write payload has no id column', () async {
      final transport = CrudTransport()
        ..insertResult = {'id': 'server-9', 'name': 'Server'};
      final adapter = CrudAdapter<ServerIdModel>(
        transport,
        ServerIdModel.fromJsonData,
        (model) => model.toJson(),
      );

      final result = await adapter.createOne(
        ServerIdModel(id: 'local-9', name: 'Server'),
      );

      expect(result?.id, equals('server-9'));
      expect(result?.name, equals('Server'));
      expect(transport.insertCalls, equals(1));
      expect(transport.upsertCalls, isZero);
      expect(transport.lastInsert?.values, equals({'name': 'Server'}));
      expect(
        transport.lastInsert?.values.containsKey('id'),
        isFalse,
        reason: 'the id is generated by the server for this model',
      );
    });

    test('createOne inserts when useUpsertForCreate is disabled', () async {
      final transport = CrudTransport()
        ..insertResult = {'id': '1', 'name': 'Created', 'value': 1};
      final adapter = testAdapter(transport, upsertForCreate: false);

      final result = await adapter.createOne(
        TestModel(id: '1', name: 'Created', value: 1),
      );

      expect(result, equals(TestModel(id: '1', name: 'Created', value: 1)));
      expect(transport.insertCalls, equals(1));
      expect(transport.upsertCalls, isZero);
      expect(transport.lastInsert?.id, isNull);
    });

    test(
      'updateOne sends id and model JSON and parses the returned row',
      () async {
        final transport = CrudTransport()
          ..updateResult = {'id': '1', 'name': 'Updated', 'value': 12};
        final adapter = testAdapter(transport);
        final model = TestModel(id: '1', name: 'Updated', value: 12);

        expect(await adapter.updateOne(model), equals(model));
        expect(transport.lastUpdate?.id, equals('1'));
        expect(transport.lastUpdate?.values, equals(model.toJson()));
      },
    );

    test(
      'updateOne throws ApiExceptionNotFound when no row is updated',
      () async {
        final transport = CrudTransport()..updateResult = null;
        final adapter = testAdapter(transport);

        await expectLater(
          adapter.updateOne(TestModel(id: 'missing', name: 'Nope', value: 0)),
          throwsA(isA<ApiExceptionNotFound>()),
        );
        expect(transport.updateCalls, equals(1));
      },
    );

    test(
      'replaceOne uses the update transport operation and parses the row',
      () async {
        final transport = CrudTransport()
          ..updateResult = {'id': '1', 'name': 'Replaced', 'value': 13};
        final adapter = testAdapter(transport);
        final model = TestModel(id: '1', name: 'Replaced', value: 13);

        expect(await adapter.replaceOne(model), equals(model));
        expect(transport.lastUpdate?.id, equals('1'));
        expect(transport.lastUpdate?.values, equals(model.toJson()));
        expect(transport.insertCalls, isZero);
        expect(transport.upsertCalls, isZero);
      },
    );

    test(
      'replaceOne throws ApiExceptionNotFound when no row is replaced',
      () async {
        final transport = CrudTransport()..updateResult = null;
        final adapter = testAdapter(transport);

        await expectLater(
          adapter.replaceOne(TestModel(id: 'missing', name: 'Nope', value: 0)),
          throwsA(isA<ApiExceptionNotFound>()),
        );
        expect(transport.updateCalls, equals(1));
      },
    );

    test('append-only tables reject updateOne and replaceOne without any '
        'transport call', () async {
      final transport = CrudTransport()
        ..updateResult = {'id': '1', 'name': 'Updated', 'value': 2};
      final adapter = testAdapter(transport, appendOnly: true);
      final model = TestModel(id: '1', name: 'Updated', value: 2);

      await expectLater(
        adapter.updateOne(model),
        throwsA(isA<AuthorizationException>()),
      );
      await expectLater(
        adapter.replaceOne(model),
        throwsA(isA<AuthorizationException>()),
      );

      expect(transport.updateCalls, isZero);
      expect(transport.upsertCalls, isZero);
      expect(transport.insertCalls, isZero);
      expect(transport.selectOneCalls, isZero);
      expect(transport.deleteCalls, isZero);
      expect(transport.lastUpdate, isNull);
    });

    test(
      'deleteOne sends a delete request and accepts no-content responses',
      () async {
        final transport = CrudTransport();
        final adapter = testAdapter(transport);

        await adapter.deleteOne('1');

        expect(transport.lastDelete?.schema, equals('public'));
        expect(transport.lastDelete?.table, equals('test_models'));
        expect(transport.lastDelete?.idColumn, equals('id'));
        expect(transport.lastDelete?.id, equals('1'));
      },
    );

    test('malformed returned rows are reported as ApiException', () async {
      final transport = CrudTransport()
        ..selectOneResult = {'id': '1', 'name': 'Broken'};
      final adapter = testAdapter(transport);

      expect(
        () => adapter.findOne('1'),
        throwsA(
          isA<ApiException>().having(
            (error) => error.message,
            'message',
            contains('Failed to parse Supabase row'),
          ),
        ),
      );
    });

    test(
      'merges headers for insert, update, replace, and delete requests',
      () async {
        final transport = CrudTransport()
          ..upsertResult = {'id': '1', 'name': 'Created', 'value': 1}
          ..updateResult = {'id': '1', 'name': 'Updated', 'value': 2};
        final adapter = _HeaderCrudAdapter<TestModel>(
          transport,
          TestModel.fromJsonData,
          (model) => model.toJson(),
        );

        await adapter.createOne(
          TestModel(id: '1', name: 'Created', value: 1),
          headers: {'X-Base': 'request-create', 'X-Request': 'create'},
        );
        await adapter.updateOne(
          TestModel(id: '1', name: 'Updated', value: 2),
          headers: {'X-Base': 'request-update', 'X-Request': 'update'},
        );
        final updateHeaders = transport.lastUpdate?.headers;
        await adapter.replaceOne(
          TestModel(id: '1', name: 'Replaced', value: 3),
          headers: {'X-Base': 'request-replace', 'X-Request': 'replace'},
        );
        final replaceHeaders = transport.lastUpdate?.headers;
        await adapter.deleteOne(
          '1',
          headers: {'X-Base': 'request-delete', 'X-Request': 'delete'},
        );

        expect(
          transport.lastUpsert?.headers,
          equals({
            'Accept': 'application/json',
            'X-Base': 'request-create',
            'X-Request': 'create',
          }),
        );
        expect(
          updateHeaders,
          equals({
            'Accept': 'application/json',
            'X-Base': 'request-update',
            'X-Request': 'update',
          }),
        );
        expect(
          replaceHeaders,
          equals({
            'Accept': 'application/json',
            'X-Base': 'request-replace',
            'X-Request': 'replace',
          }),
        );
        expect(
          transport.lastDelete?.headers,
          equals({
            'Accept': 'application/json',
            'X-Base': 'request-delete',
            'X-Request': 'delete',
          }),
        );
      },
    );
  });

  group('SupabaseApiAdapter write payload filtering', () {
    const excludedKeys = {
      'syncStatus',
      'lastSyncedAt',
      'createdAt',
      'updatedAt',
      'sync_status',
      'last_synced_at',
      'created_at',
      'updated_at',
    };

    CrudAdapter<MetadataModel> metadataAdapter(
      CrudTransport transport, {
      bool selective = false,
    }) {
      if (selective) {
        return _SelectiveExcludedAdapter<MetadataModel>(
          transport,
          MetadataModel.fromJsonData,
          (model) => model.toJson(),
        );
      }
      return CrudAdapter<MetadataModel>(
        transport,
        MetadataModel.fromJsonData,
        (model) => model.toJson(),
      );
    }

    test(
      'strips camelCase and snake_case metadata from every write payload',
      () async {
        final transport = CrudTransport()
          ..upsertResult = {'id': '1', 'name': 'Meta'}
          ..updateResult = {'id': '1', 'name': 'Meta'};
        final adapter = metadataAdapter(transport);
        final model = MetadataModel(id: '1', name: 'Meta');

        await adapter.createOne(model);
        expect(
          transport.lastUpsert?.values,
          equals({'id': '1', 'name': 'Meta'}),
        );

        await adapter.updateOne(model);
        expect(
          transport.lastUpdate?.values,
          equals({'id': '1', 'name': 'Meta'}),
        );

        await adapter.replaceOne(model);
        expect(
          transport.lastUpdate?.values,
          equals({'id': '1', 'name': 'Meta'}),
        );

        for (final payload in [
          transport.lastUpsert!.values,
          transport.lastUpdate!.values,
        ]) {
          expect(excludedKeys.intersection(payload.keys.toSet()), isEmpty);
        }
      },
    );

    test(
      'an excludedWriteFields override keeps allowed metadata fields',
      () async {
        final transport = CrudTransport()
          ..upsertResult = {'id': '1', 'name': 'Meta'}
          ..updateResult = {'id': '1', 'name': 'Meta'};
        final adapter = metadataAdapter(transport, selective: true);
        final model = MetadataModel(id: '1', name: 'Meta');

        await adapter.createOne(model);
        final createValues = Map<String, dynamic>.of(
          transport.lastUpsert!.values,
        );
        await adapter.updateOne(model);
        final updateValues = Map<String, dynamic>.of(
          transport.lastUpdate!.values,
        );
        await adapter.replaceOne(model);
        final replaceValues = Map<String, dynamic>.of(
          transport.lastUpdate!.values,
        );

        for (final (operation, values) in [
          ('createOne (upsert)', createValues),
          ('updateOne', updateValues),
          ('replaceOne', replaceValues),
        ]) {
          expect(values.keys, contains('id'), reason: operation);
          expect(values.keys, contains('lastSyncedAt'), reason: operation);
          expect(values.keys, contains('createdAt'), reason: operation);
          expect(values.keys, contains('updatedAt'), reason: operation);
          expect(values.keys, contains('last_synced_at'), reason: operation);
          expect(values.keys, contains('created_at'), reason: operation);
          expect(values.keys, contains('updated_at'), reason: operation);
          expect(values.containsKey('syncStatus'), isFalse, reason: operation);
          expect(values.containsKey('sync_status'), isFalse, reason: operation);
        }
      },
    );

    test('does not mutate the unmodifiable map returned by toJson', () async {
      final transport = CrudTransport()
        ..upsertResult = {'id': '1', 'name': 'Frozen'}
        ..updateResult = {'id': '1', 'name': 'Frozen'};
      final model = FrozenJsonModel(
        id: '1',
        sourceJson: {
          'id': '1',
          'name': 'Frozen',
          'syncStatus': 'pending',
          'created_at': '2024-01-01T00:00:00.000Z',
        },
      );
      expect(
        () => model.toJson()['name'] = 'Mutated',
        throwsUnsupportedError,
        reason: 'the fixture must stay unmodifiable',
      );
      final adapter = CrudAdapter<FrozenJsonModel>(
        transport,
        FrozenJsonModel.fromJsonData,
        (value) => value.toJson(),
      );

      await adapter.createOne(model);
      await adapter.updateOne(model);
      await adapter.replaceOne(model);

      expect(
        model.sourceJson.keys.toSet(),
        equals({'id', 'name', 'syncStatus', 'created_at'}),
      );
      expect(model.sourceJson['name'], equals('Frozen'));
      expect(
        transport.lastUpsert?.values,
        equals({'id': '1', 'name': 'Frozen'}),
      );
      expect(
        transport.lastUpdate?.values,
        equals({'id': '1', 'name': 'Frozen'}),
      );
    });
  });
}

class _HeaderCrudAdapter<T extends SynquillDataModel<T>>
    extends CrudAdapter<T> {
  _HeaderCrudAdapter(super.transport, super.fromJsonFn, super.toJsonFn);

  @override
  Map<String, String> get baseHeaders => const {
    'Accept': 'application/json',
    'X-Base': 'base',
  };
}

class _SelectiveExcludedAdapter<T extends SynquillDataModel<T>>
    extends CrudAdapter<T> {
  _SelectiveExcludedAdapter(super.transport, super.fromJsonFn, super.toJsonFn);

  @override
  Set<String> get excludedWriteFields => const {'syncStatus', 'sync_status'};
}

/// Adapter whose update payload differs from its insert payload, as generated
/// adapters do for immutable columns.
class _UpdatePayloadAdapter<T extends SynquillDataModel<T>>
    extends CrudAdapter<T> {
  _UpdatePayloadAdapter(super.transport, super.fromJsonFn, super.toJsonFn);

  @override
  Map<String, dynamic> toSupabaseUpdateJson(T model) {
    final values = Map<String, dynamic>.of(super.toSupabaseUpdateJson(model));
    values.remove('id');
    return values;
  }
}
