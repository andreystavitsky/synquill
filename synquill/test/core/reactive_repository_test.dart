import 'dart:async';

import 'package:synquill/synquill.dart';
import 'package:synquill/synquill_drift.dart';

import 'package:test/test.dart';

// Mock model for testing
class TestModel extends SynquillDataModel<TestModel> {
  @override
  final String id;
  final String name;

  TestModel({required this.id, required this.name});

  @override
  TestModel fromJson(Map<String, dynamic> json) =>
      TestModel(id: json['id'], name: json['name']);

  @override
  Map<String, dynamic> toJson() => {'id': id, 'name': name};

  @override
  String toString() => 'TestModel(id: $id, name: $name)';
}

// Simple test database
class _TestDatabase extends GeneratedDatabase {
  _TestDatabase(super.e);

  @override
  Iterable<TableInfo<Table, DataClass>> get allTables => [];

  @override
  int get schemaVersion => 1;

  @override
  MigrationStrategy get migration => MigrationStrategy(
        onCreate: (m) async {
          // Not needed for this test
        },
      );
}

// Repository implementation backed by in-memory local storage so tests
// exercise SynquillRepositoryBase.watchOne / watchAll / save / delete.
class TestReactiveRepository extends SynquillRepositoryBase<TestModel> {
  final Map<String, TestModel> _store = {};
  final StreamController<Map<String, TestModel>> _storeController =
      StreamController<Map<String, TestModel>>.broadcast();

  TestReactiveRepository(super.db);

  @override
  Future<TestModel?> fetchFromLocal(
    String id, {
    QueryParams? queryParams,
  }) async {
    return _store[id];
  }

  @override
  Future<List<TestModel>> fetchAllFromLocal({QueryParams? queryParams}) async {
    return _store.values.toList();
  }

  @override
  Stream<TestModel?> watchFromLocal(String id, {QueryParams? queryParams}) {
    return _storeController.stream.map((map) => map[id]);
  }

  @override
  Stream<List<TestModel>> watchAllFromLocal({QueryParams? queryParams}) {
    return _storeController.stream.map((map) => map.values.toList());
  }

  @override
  Future<void> saveToLocal(
    TestModel item, {
    Map<String, dynamic>? extra,
  }) async {
    _store[item.id] = item;
    _storeController.add(Map<String, TestModel>.from(_store));
  }

  @override
  Future<void> removeFromLocalIfExists(String id) async {
    _store.remove(id);
    _storeController.add(Map<String, TestModel>.from(_store));
  }

  @override
  bool get localOnly => true;

  Future<void> closeControllers() async {
    await _storeController.close();
  }
}

void main() {
  group('SyncedRepository Reactive Data Tests', () {
    late _TestDatabase db;
    late TestReactiveRepository repository;

    setUp(() async {
      db = _TestDatabase(NativeDatabase.memory());
      await SynquillStorage.init(
        database: db,
        initializeFn: (_) {},
        enableInternetMonitoring: false,
      );
      repository = TestReactiveRepository(db);
    });

    tearDown(() async {
      await repository.closeControllers();
      repository.dispose();
      await SynquillStorage.close();
    });

    test('watchOne() should emit updated values when model changes', () async {
      const String testId = 'test-123';

      final expectations = expectLater(
        repository.watchOne(testId),
        emitsInOrder([
          predicate<TestModel?>((m) => m?.name == 'Initial'),
          predicate<TestModel?>((m) => m?.name == 'Updated'),
        ]),
      );

      await repository.save(TestModel(id: testId, name: 'Initial'));
      await repository.save(TestModel(id: testId, name: 'Updated'));

      await expectations;
    });

    test(
      'watchAll() should emit updated collections when models change',
      () async {
        final expectations = expectLater(
          repository.watchAll(),
          emitsInOrder([
            predicate<List<TestModel>>((l) => l.length == 1),
            predicate<List<TestModel>>(
              (l) => l.length == 2 && l[1].name == 'Second',
            ),
          ]),
        );

        await repository.save(TestModel(id: '1', name: 'First'));
        await repository.save(TestModel(id: '2', name: 'Second'));

        await expectations;
      },
    );

    test('repository changes should update all watchers', () async {
      const String testId = 'test-123';

      final expectedOrder = emitsInOrder([
        predicate<TestModel?>((m) => m?.name == 'First Update'),
        predicate<TestModel?>((m) => m?.name == 'Second Update'),
        isNull,
      ]);

      final f1 = expectLater(repository.watchOne(testId), expectedOrder);
      final f2 = expectLater(repository.watchOne(testId), expectedOrder);

      await repository.save(TestModel(id: testId, name: 'First Update'));
      await repository.save(TestModel(id: testId, name: 'Second Update'));
      await repository.delete(testId);

      await Future.wait([f1, f2]);
    });
  });
}
