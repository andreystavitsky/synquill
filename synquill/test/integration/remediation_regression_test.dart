// ignore_for_file: avoid_relative_lib_imports

import 'dart:convert';

import 'package:synquill/src/runtime/server_id_coordinator.dart';
import 'package:synquill/synquill_drift.dart';
import 'package:test/test.dart';

import '../common/mock_plain_model_api_adapter.dart';
import '../support/synquill.generated.dart';
import '../support/test_models/index.dart';

void main() {
  group('Remediation regression tests (H-2, H-8, H-9, H-10, M-1)', () {
    late SynquillDatabase database;
    late MockPlainModelApiAdapter mockApiAdapter;
    late _PlainModelRepo repo;

    setUp(() async {
      database = SynquillDatabase(NativeDatabase.memory());
      DatabaseProvider.setInstance(database);
      mockApiAdapter = MockPlainModelApiAdapter();

      await SynquillStorage.init(
        database: database,
        config: const SynquillStorageConfig(
          defaultSavePolicy: DataSavePolicy.localFirst,
          defaultLoadPolicy: DataLoadPolicy.localOnly,
          foregroundQueueConcurrency: 1,
          backgroundQueueConcurrency: 1,
          foregroundPollInterval: Duration(minutes: 10),
        ),
        initializeFn: initializeSynquillStorage,
        enableInternetMonitoring: false,
      );

      repo = _PlainModelRepo(database, mockApiAdapter);
      SynquillRepositoryProvider.register<PlainModel>(
        (db) => _PlainModelRepo(db as SynquillDatabase, mockApiAdapter),
      );
    });

    tearDown(() async {
      mockApiAdapter.clearRemote();
      mockApiAdapter.clearLog();
      await SynquillStorage.close();
      await database.close();
      SynquillRepositoryProvider.reset();
      DatabaseProvider.reset();
    });

    test(
      'H-8: delete(X) -> save(X) coalesces pending DELETE into update',
      () async {
        final model = PlainModel(id: 'coalesce-del-1', name: 'V1', value: 1);
        await repo.saveToLocal(model);

        final syncQueueDao = SyncQueueDao(database);
        await syncQueueDao.insertItem(
          modelId: model.id,
          modelType: 'PlainModel',
          payload: '{}',
          operation: 'delete',
          idempotencyKey: 'del-key-1',
        );

        await repo.save(
          PlainModel(id: model.id, name: 'V2', value: 2),
          savePolicy: DataSavePolicy.localFirst,
        );

        final items = (await syncQueueDao.getItemsByModelType('PlainModel'))
            .where((row) => row['model_id'] == model.id)
            .toList();
        expect(items, hasLength(1));
        expect(items.first['op'], equals('update'));
        expect(items.first['status'], equals('pending'));
      },
    );

    test(
      'M-1: save(V2) clears headers/extra when omitted and keeps pending status',
      () async {
        final v1 = PlainModel(id: 'm1-hdr-1', name: 'V1', value: 1);
        await repo.save(
          v1,
          savePolicy: DataSavePolicy.localFirst,
          headers: const {'X-Custom': 'secret'},
          extra: const {'traceId': 'abc'},
        );

        final syncQueueDao = SyncQueueDao(database);
        var items = (await syncQueueDao.getItemsByModelType('PlainModel'))
            .where((row) => row['model_id'] == v1.id)
            .toList();
        expect(items, hasLength(1));
        expect(items.first['headers'], isNotNull);
        expect(items.first['extra'], isNotNull);

        await repo.save(
          PlainModel(id: v1.id, name: 'V2', value: 2),
          savePolicy: DataSavePolicy.localFirst,
        );

        items = (await syncQueueDao.getItemsByModelType('PlainModel'))
            .where((row) => row['model_id'] == v1.id)
            .toList();
        expect(items, hasLength(1));
        expect(items.first['headers'], isNull);
        expect(items.first['extra'], isNull);
      },
    );

    test(
      'H-2: outbox error inside save() rolls back local DB write atomically',
      () async {
        // Trigger a SQLite error during outbox insert by adding a failing
        // BEFORE INSERT trigger on sync_queue_items.
        await database.customStatement('''
          CREATE TRIGGER fail_outbox_insert
          BEFORE INSERT ON sync_queue_items
          BEGIN
            SELECT RAISE(ABORT, 'simulated outbox failure');
          END;
        ''');

        final model = PlainModel(id: 'rollback-1', name: 'Ghost', value: 42);
        await expectLater(
          repo.save(model, savePolicy: DataSavePolicy.localFirst),
          throwsA(anything),
        );

        // Local row must NOT have been committed.
        final local = await repo.fetchFromLocal('rollback-1');
        expect(local, isNull);
      },
    );

    test(
      'H-9: IdNegotiationService marks metadata completed even when server '
      'accepts the same temporaryId',
      () {
        final service = IdNegotiationService<PlainModel>(
          usesServerGeneratedId: true,
        );
        final model = PlainModel(id: 'same-temp-id', name: 'Same', value: 1);
        service.markAsTemporary(model, model.id);
        expect(service.hasTemporaryId(model), isTrue);

        service.completeIdNegotiation(model.id, model.id);
        expect(service.hasTemporaryId(model), isFalse);
      },
    );

    test(
      'H-10: handleCascadeDeleteAfterGone completes with scoped '
      'deletionContext',
      () async {
        final model = PlainModel(id: 'gone-1', name: 'Gone', value: 1);
        await repo.saveToLocal(model);

        await expectLater(
          repo.handleCascadeDeleteAfterGone(model.id),
          completes,
        );
      },
    );

    test(
      'M-R2-1: ServerIdCoordinator Branch 2 clears temporary_client_id so '
      'subsequent CREATE with same tempId does not hit UNIQUE 2067',
      () async {
        final syncQueueDao = SyncQueueDao(database);
        final tempModel = PlainModel(id: 'temp-b2', name: 'V2', value: 2);
        await repo.saveToLocal(tempModel);

        final taskId = await syncQueueDao.insertItemWithIdNegotiation(
          modelType: 'PlainModel',
          modelId: 'temp-b2',
          payload: jsonEncode(tempModel.toJson()),
          operation: SyncOperation.create.name,
          temporaryClientId: 'temp-b2',
          idNegotiationStatus: IdNegotiationStatus.pending.name,
        );

        final claimed = await syncQueueDao.claimTaskForProcessing(
          taskId,
          leaseDuration: const Duration(seconds: 30),
        );
        expect(claimed, isNotNull);
        final expectedRev = claimed!['revision'] as int;
        final expectedLeaseMs = claimed['lease_expires_at'] as int;

        // Simulate concurrent save(V2) bumping revision while POST is in flight
        await syncQueueDao.updateItem(
          id: taskId,
          payload: jsonEncode(tempModel.toJson()),
          incrementRevision: true,
        );

        final coordinator = ServerIdCoordinator(
          database,
          syncQueueDao: syncQueueDao,
        );
        final result = await coordinator.completeQueuedCreate(
          repository: repo,
          taskId: taskId,
          temporaryId: 'temp-b2',
          serverItem: PlainModel(id: 'srv-b2', name: 'V1', value: 1),
          modelType: 'PlainModel',
          expectedRevision: expectedRev,
          expectedLeaseExpiresAtMs: expectedLeaseMs,
        );

        expect(result.applied, isTrue);
        expect(result.needsRerun, isTrue);
        expect(result.resolvedServerId, equals('srv-b2'));

        final updatedRow = await syncQueueDao.getTaskById(taskId);
        expect(updatedRow, isNotNull);
        expect(updatedRow!['op'], equals(SyncOperation.update.name));
        expect(updatedRow['model_id'], equals('srv-b2'));
        expect(updatedRow['temporary_client_id'], isNull);

        // Must NOT throw SqliteException(2067) on idx_temporary_client_id
        final nextId = await syncQueueDao.insertItemWithIdNegotiation(
          modelType: 'PlainModel',
          modelId: 'temp-b2',
          payload: jsonEncode(tempModel.toJson()),
          operation: SyncOperation.create.name,
          temporaryClientId: 'temp-b2',
          idNegotiationStatus: IdNegotiationStatus.pending.name,
        );
        expect(nextId, greaterThan(0));
      },
    );

    test(
      'M-R2-2: save(X) coalesces pending DELETE when a conflicting non-dead '
      'UPDATE already exists without UNIQUE 2067',
      () async {
        final model = PlainModel(id: 'coalesce-dup-1', name: 'V1', value: 1);
        await repo.saveToLocal(model);

        final syncQueueDao = SyncQueueDao(database);
        await syncQueueDao.insertItem(
          modelId: model.id,
          modelType: 'PlainModel',
          payload: jsonEncode(model.toJson()),
          operation: SyncOperation.update.name,
          idempotencyKey: 'upd-key-1',
        );
        await syncQueueDao.insertItem(
          modelId: model.id,
          modelType: 'PlainModel',
          payload: '{}',
          operation: SyncOperation.delete.name,
          idempotencyKey: 'del-key-2',
        );

        await repo.save(
          PlainModel(id: model.id, name: 'V3', value: 3),
          savePolicy: DataSavePolicy.localFirst,
        );

        final items = (await syncQueueDao.getItemsByModelType('PlainModel'))
            .where((row) => row['model_id'] == model.id)
            .toList();
        expect(items, hasLength(1));
        expect(items.first['op'], equals(SyncOperation.update.name));
        expect(items.first['status'], equals(SyncStatus.pending.name));
        final payload = jsonDecode(items.first['payload'] as String)
            as Map<String, dynamic>;
        expect(payload['name'], equals('V3'));
      },
    );
  });
}

class _PlainModelRepo extends SynquillRepositoryBase<PlainModel>
    with RepositoryHelpersMixin<PlainModel> {
  final MockPlainModelApiAdapter _mockAdapter;
  late final PlainModelDao _dao;

  _PlainModelRepo(super.db, this._mockAdapter) {
    _dao = PlainModelDao(db as SynquillDatabase);
  }

  @override
  ApiAdapterBase<PlainModel> get apiAdapter => _mockAdapter;

  @override
  DatabaseAccessor<GeneratedDatabase> get dao => _dao;

  @override
  bool get localOnly => false;

  @override
  Future<PlainModel?> fetchFromRemote(
    String id, {
    QueryParams? queryParams,
    Map<String, String>? headers,
    Map<String, dynamic>? extra,
  }) async =>
      _mockAdapter.findOne(id, queryParams: queryParams);

  @override
  Future<List<PlainModel>> fetchAllFromRemote({
    QueryParams? queryParams,
    Map<String, String>? headers,
    Map<String, dynamic>? extra,
  }) async =>
      _mockAdapter.findAll(queryParams: queryParams);
}
