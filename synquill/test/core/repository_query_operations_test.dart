import 'dart:async';

import 'package:synquill/synquill.dart';
import 'package:synquill/synquill_drift.dart';
import 'package:test/test.dart';

import '../common/mock_test_user_api_adapter.dart';
import '../common/test_models.dart';

void main() {
  test('exported findOneOrFail mixin forwards query arguments', () async {
    final db = TestDatabase(NativeDatabase.memory());
    final repository = _MixinQueryRepository(db, MockApiAdapter());
    const queryParams = QueryParams(
      pagination: PaginationParams(limit: 1, offset: 2),
    );
    const headers = {'Authorization': 'Bearer query'};
    const extra = {'traceId': 'query-forwarding'};

    try {
      final result = await repository.findOneOrFail(
        'query-user',
        loadPolicy: DataLoadPolicy.remoteFirst,
        queryParams: queryParams,
        headers: headers,
        extra: extra,
      );

      expect(result.id, 'query-user');
      expect(repository.capturedLoadPolicy, DataLoadPolicy.remoteFirst);
      expect(repository.capturedQueryParams, same(queryParams));
      expect(repository.capturedHeaders, same(headers));
      expect(repository.capturedExtra, same(extra));
    } finally {
      await repository.close();
      await db.close();
    }
  });

  test('RepositoryQueryOperations.findOne executes localOnly lookup', () async {
    final db = TestDatabase(NativeDatabase.memory());
    final repository = _RealMixinQueryRepository(db, MockApiAdapter());
    final seeded = TestUser(
      id: 'local-user-1',
      name: 'Local User',
      email: 'local@example.test',
    );
    repository.localStore[seeded.id] = seeded;

    try {
      final found = await repository.findOne(
        'local-user-1',
        loadPolicy: DataLoadPolicy.localOnly,
      );
      expect(found?.id, equals('local-user-1'));
      expect(found?.name, equals('Local User'));

      final missing = await repository.findOne(
        'missing-user',
        loadPolicy: DataLoadPolicy.localOnly,
      );
      expect(missing, isNull);

      await expectLater(
        repository.findOneOrFail(
          'missing-user',
          loadPolicy: DataLoadPolicy.localOnly,
        ),
        throwsA(isA<NotFoundException>()),
      );
    } finally {
      await repository.close();
      await db.close();
    }
  });

  test('findAll(remoteFirst) rethrows ApiExceptionNotFound without wiping '
      'local cache', () async {
    final db = TestDatabase(NativeDatabase.memory());
    final repository = _RealMixinQueryRepository(
      db,
      MockApiAdapter(),
      failFindAllWith404: true,
    );
    final seeded = TestUser(
      id: 'cached-user-1',
      name: 'Cached User',
      email: 'cached@example.test',
    );
    repository.localStore[seeded.id] = seeded;

    await SynquillStorage.init(
      database: db,
      config: const SynquillStorageConfig(
        foregroundQueueConcurrency: 1,
        backgroundQueueConcurrency: 1,
      ),
      connectivityChecker: () async => true,
    );

    try {
      await expectLater(
        repository.findAll(loadPolicy: DataLoadPolicy.remoteFirst),
        throwsA(isA<ApiExceptionNotFound>()),
      );
      expect(repository.localStore.containsKey('cached-user-1'), isTrue);
    } finally {
      await repository.close();
      await SynquillStorage.close();
    }
  });
}

class _MixinQueryRepository
    with
        RepositoryLocalOperations<TestUser>,
        RepositoryRemoteOperations<TestUser>,
        RepositorySyncOperations<TestUser>,
        RepositoryDeleteOperations<TestUser>,
        RepositoryRealtimeOperations<TestUser>,
        RepositoryQueryOperations<TestUser> {
  _MixinQueryRepository(this.db, this.apiAdapter);

  @override
  final GeneratedDatabase db;

  @override
  final ApiAdapterBase<TestUser> apiAdapter;

  @override
  final Logger log = Logger('MixinQueryRepositoryTest');

  @override
  final StreamController<RepositoryChange<TestUser>> changeController =
      StreamController<RepositoryChange<TestUser>>.broadcast();

  @override
  final RequestQueueManager queueManager = RequestQueueManager();

  @override
  DataLoadPolicy get defaultLoadPolicy => DataLoadPolicy.localOnly;

  @override
  DataSavePolicy get defaultSavePolicy => DataSavePolicy.localFirst;

  @override
  bool get localOnly => false;

  DataLoadPolicy? capturedLoadPolicy;
  QueryParams? capturedQueryParams;
  Map<String, String>? capturedHeaders;
  Map<String, dynamic>? capturedExtra;

  @override
  Future<TestUser?> findOne(
    String id, {
    DataLoadPolicy? loadPolicy,
    QueryParams? queryParams,
    Map<String, dynamic>? extra,
    Map<String, String>? headers,
  }) async {
    capturedLoadPolicy = loadPolicy;
    capturedQueryParams = queryParams;
    capturedHeaders = headers;
    capturedExtra = extra;

    return TestUser(
      id: id,
      name: 'Query User',
      email: 'query@example.test',
    );
  }

  Future<void> close() async {
    await changeController.close();
    await queueManager.dispose();
  }
}

class _RealMixinQueryRepository
    with
        RepositoryLocalOperations<TestUser>,
        RepositoryRemoteOperations<TestUser>,
        RepositorySyncOperations<TestUser>,
        RepositoryDeleteOperations<TestUser>,
        RepositoryRealtimeOperations<TestUser>,
        RepositoryQueryOperations<TestUser> {
  _RealMixinQueryRepository(
    this.db,
    this.apiAdapter, {
    this.failFindAllWith404 = false,
  });

  final Map<String, TestUser> localStore = {};
  final bool failFindAllWith404;

  @override
  final GeneratedDatabase db;

  @override
  final ApiAdapterBase<TestUser> apiAdapter;

  @override
  final Logger log = Logger('RealMixinQueryRepositoryTest');

  @override
  final StreamController<RepositoryChange<TestUser>> changeController =
      StreamController<RepositoryChange<TestUser>>.broadcast();

  @override
  final RequestQueueManager queueManager = RequestQueueManager();

  @override
  DataLoadPolicy get defaultLoadPolicy => DataLoadPolicy.localOnly;

  @override
  DataSavePolicy get defaultSavePolicy => DataSavePolicy.localFirst;

  @override
  bool get localOnly => false;

  @override
  Future<TestUser?> fetchFromLocal(
    String id, {
    QueryParams? queryParams,
  }) async {
    return localStore[id];
  }

  @override
  Future<List<TestUser>> fetchAllFromRemote({
    QueryParams? queryParams,
    Map<String, dynamic>? extra,
    Map<String, String>? headers,
  }) async {
    if (failFindAllWith404) {
      throw ApiExceptionNotFound('Collection endpoint not found');
    }
    return [];
  }

  @override
  Future<void> removeFromLocalIfExists(String id) async {
    localStore.remove(id);
  }

  Future<void> close() async {
    await changeController.close();
    await queueManager.dispose();
  }
}
