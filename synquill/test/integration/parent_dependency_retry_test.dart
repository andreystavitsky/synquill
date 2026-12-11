// ignore_for_file: avoid_relative_lib_imports

import 'dart:convert';

import 'package:test/test.dart';

import '../support/synquill.generated.dart';
import '../support/test_models/index.dart';

class _ControlledAdapter<T extends SynquillDataModel<T>>
    extends BasicApiAdapter<T> {
  final String modelName;
  final T Function(Map<String, dynamic>) _fromJson;
  final List<String> callLog;
  final Set<String> remoteExistingIds;
  final Future<T?> Function(T model)? onCreate;
  final Future<T?> Function(T model)? onUpdate;
  final Future<void> Function(String id)? onDelete;

  _ControlledAdapter({
    required this.modelName,
    required T Function(Map<String, dynamic>) fromJson,
    required this.callLog,
    required this.remoteExistingIds,
    this.onCreate,
    this.onUpdate,
    this.onDelete,
  }) : _fromJson = fromJson;

  @override
  Uri get baseUrl => Uri.parse('https://test.example.com/api/v1/');

  @override
  T fromJson(Map<String, dynamic> json) => _fromJson(json);

  @override
  Map<String, dynamic> toJson(T model) => model.toJson();

  @override
  Future<T?> createOne(
    T model, {
    Map<String, String>? headers,
    Map<String, dynamic>? extra,
  }) async {
    if (onCreate != null) {
      return onCreate!(model);
    }
    remoteExistingIds.add('$modelName::${model.id}');
    callLog.add('create:$modelName:${model.id}:201');
    return model;
  }

  @override
  Future<T?> updateOne(
    T model, {
    Map<String, String>? headers,
    Map<String, dynamic>? extra,
  }) async {
    if (onUpdate != null) {
      return onUpdate!(model);
    }
    remoteExistingIds.add('$modelName::${model.id}');
    callLog.add('update:$modelName:${model.id}:200');
    return model;
  }

  @override
  Future<void> deleteOne(
    String id, {
    Map<String, String>? headers,
    Map<String, dynamic>? extra,
  }) async {
    if (onDelete != null) {
      return onDelete!(id);
    }
    remoteExistingIds.remove('$modelName::$id');
    callLog.add('delete:$modelName:$id:200');
  }
}

class _TestUserRepo extends UserRepository {
  @override
  final ApiAdapterBase<User> apiAdapter;

  _TestUserRepo(super.db, this.apiAdapter);
}

class _TestTodoRepo extends TodoRepository {
  @override
  final ApiAdapterBase<Todo> apiAdapter;

  _TestTodoRepo(super.db, this.apiAdapter);
}

class _TestCategoryRepo extends CategoryRepository {
  @override
  final ApiAdapterBase<Category> apiAdapter;

  _TestCategoryRepo(super.db, this.apiAdapter);
}

class _TestProjectRepo extends ProjectRepository {
  @override
  final ApiAdapterBase<Project> apiAdapter;

  _TestProjectRepo(super.db, this.apiAdapter);
}

void main() {
  group('DB-backed parent/child FK ordering across retry backoff passes', () {
    late SynquillDatabase database;
    late SyncQueueDao syncQueueDao;
    late List<String> callLog;
    late Set<String> remoteIds;

    Future<void> initStorage({
      required ApiAdapterBase<User> userAdapter,
      required ApiAdapterBase<Todo> todoAdapter,
      ApiAdapterBase<Category>? categoryAdapter,
      ApiAdapterBase<Project>? projectAdapter,
      bool isOnline = true,
      Duration initialRetryDelay = const Duration(seconds: 30),
    }) async {
      final online = isOnline;
      await SynquillStorage.init(
        database: database,
        config: SynquillStorageConfig(
          defaultSavePolicy: DataSavePolicy.localFirst,
          defaultLoadPolicy: DataLoadPolicy.localOnly,
          foregroundQueueConcurrency: 1,
          backgroundQueueConcurrency: 1,
          foregroundPollInterval: const Duration(minutes: 10),
          initialRetryDelay: initialRetryDelay,
          minRetryDelay: initialRetryDelay,
          maxRetryDelay: const Duration(minutes: 5),
        ),
        connectivityChecker: () async => online,
        initializeFn: initializeSynquillStorage,
        enableInternetMonitoring: false,
      );

      SynquillRepositoryProvider.register<User>(
        (db) => _TestUserRepo(db as SynquillDatabase, userAdapter),
      );
      SynquillRepositoryProvider.register<Todo>(
        (db) => _TestTodoRepo(db as SynquillDatabase, todoAdapter),
      );
      if (categoryAdapter != null) {
        SynquillRepositoryProvider.register<Category>(
          (db) => _TestCategoryRepo(db as SynquillDatabase, categoryAdapter),
        );
      }
      if (projectAdapter != null) {
        SynquillRepositoryProvider.register<Project>(
          (db) => _TestProjectRepo(db as SynquillDatabase, projectAdapter),
        );
      }
    }

    Future<void> expireAllBackoffs() async {
      await database.customUpdate(
        'UPDATE sync_queue_items SET next_retry_at = NULL '
        "WHERE status = 'pending'",
      );
    }

    setUp(() {
      database = SynquillDatabase(NativeDatabase.memory());
      syncQueueDao = SyncQueueDao(database);
      DatabaseProvider.setInstance(database);
      callLog = <String>[];
      remoteIds = <String>{};
    });

    tearDown(() async {
      await SynquillStorage.close();
      await database.close();
      SynquillRepositoryProvider.reset();
      ModelInfoRegistryProvider.reset();
      DependencyResolver.clearForTesting();
      DatabaseProvider.reset();
    });

    test(
      'Scenario A: online parent 500 -> child save deferred until parent '
      'succeeds (child never marked dead)',
      () async {
        var userCreateAttempts = 0;
        final userAdapter = _ControlledAdapter<User>(
          modelName: 'User',
          fromJson: User.fromJson,
          callLog: callLog,
          remoteExistingIds: remoteIds,
          onCreate: (user) async {
            userCreateAttempts++;
            if (userCreateAttempts == 1) {
              callLog.add('create:User:${user.id}:500');
              throw ServerException('Temporary 500');
            }
            remoteIds.add('User::${user.id}');
            callLog.add('create:User:${user.id}:201');
            return user;
          },
        );
        final todoAdapter = _ControlledAdapter<Todo>(
          modelName: 'Todo',
          fromJson: Todo.fromJson,
          callLog: callLog,
          remoteExistingIds: remoteIds,
          onCreate: (todo) async {
            if (!remoteIds.contains('User::${todo.userId}')) {
              callLog.add('create:Todo:${todo.id}:400');
              throw ApiException('FK missing', statusCode: 400);
            }
            remoteIds.add('Todo::${todo.id}');
            callLog.add('create:Todo:${todo.id}:201');
            return todo;
          },
        );

        await initStorage(userAdapter: userAdapter, todoAdapter: todoAdapter);

        final user = User(id: 'u-1', name: 'Alice');
        await SynquillStorage.instance.users.save(user);
        await SynquillStorage.retryExecutor.processDueTasksNow();

        // User failed with 500 and is now on backoff.
        expect(callLog, equals(['create:User:u-1:500']));

        // Save child Todo while parent User is on backoff -> triggers Pass 2.
        final todo = Todo(
          id: 't-1',
          title: 'Birthday',
          userId: user.id,
          isCompleted: false,
        );
        await SynquillStorage.instance.todos.save(todo);
        await SynquillStorage.retryExecutor.processDueTasksNow();

        // Todo must NOT have been sent to network and must NOT be dead.
        expect(callLog, equals(['create:User:u-1:500']));
        final todoRows = await syncQueueDao.getItemsByModelType('Todo');
        expect(todoRows, hasLength(1));
        expect(todoRows.first['status'], equals('pending'));

        // Simulate backoff expiration -> Pass 3 syncs User then Todo.
        await expireAllBackoffs();
        await SynquillStorage.retryExecutor.processDueTasksNow();

        expect(
          callLog,
          equals([
            'create:User:u-1:500',
            'create:User:u-1:201',
            'create:Todo:t-1:201',
          ]),
        );
        expect(await syncQueueDao.getAllItems(), isEmpty);
      },
    );

    test(
      'Scenario B: offline save + intermediate poll & unrelated save during '
      'backoff keeps child pending until parent succeeds',
      () async {
        var online = false;
        var userCreateAttempts = 0;

        final userAdapter = _ControlledAdapter<User>(
          modelName: 'User',
          fromJson: User.fromJson,
          callLog: callLog,
          remoteExistingIds: remoteIds,
          onCreate: (user) async {
            userCreateAttempts++;
            if (userCreateAttempts == 1) {
              callLog.add('create:User:${user.id}:500');
              throw ServerException('Temporary 500');
            }
            remoteIds.add('User::${user.id}');
            callLog.add('create:User:${user.id}:201');
            return user;
          },
        );
        final todoAdapter = _ControlledAdapter<Todo>(
          modelName: 'Todo',
          fromJson: Todo.fromJson,
          callLog: callLog,
          remoteExistingIds: remoteIds,
          onCreate: (todo) async {
            if (!remoteIds.contains('User::${todo.userId}')) {
              callLog.add('create:Todo:${todo.id}:400');
              throw ApiException('FK missing', statusCode: 400);
            }
            remoteIds.add('Todo::${todo.id}');
            callLog.add('create:Todo:${todo.id}:201');
            return todo;
          },
        );
        final categoryAdapter = _ControlledAdapter<Category>(
          modelName: 'Category',
          fromJson: Category.fromJson,
          callLog: callLog,
          remoteExistingIds: remoteIds,
        );

        await SynquillStorage.init(
          database: database,
          config: const SynquillStorageConfig(
            defaultSavePolicy: DataSavePolicy.localFirst,
            defaultLoadPolicy: DataLoadPolicy.localOnly,
            foregroundQueueConcurrency: 1,
            backgroundQueueConcurrency: 1,
            foregroundPollInterval: Duration(minutes: 10),
            initialRetryDelay: Duration(seconds: 30),
            minRetryDelay: Duration(seconds: 30),
          ),
          connectivityChecker: () async => online,
          initializeFn: initializeSynquillStorage,
          enableInternetMonitoring: false,
        );
        SynquillRepositoryProvider.register<User>(
          (db) => _TestUserRepo(db as SynquillDatabase, userAdapter),
        );
        SynquillRepositoryProvider.register<Todo>(
          (db) => _TestTodoRepo(db as SynquillDatabase, todoAdapter),
        );
        SynquillRepositoryProvider.register<Category>(
          (db) => _TestCategoryRepo(db as SynquillDatabase, categoryAdapter),
        );

        // Save User and Todo while offline.
        final user = User(id: 'u-off', name: 'Bob');
        final todo = Todo(
          id: 't-off',
          title: 'Offline event',
          userId: user.id,
          isCompleted: false,
        );
        await SynquillStorage.instance.users.save(user);
        await SynquillStorage.instance.todos.save(todo);
        expect(callLog, isEmpty);

        // Come online -> Pass 1: User gets 500, Todo skipped.
        online = true;
        await SynquillStorage.retryExecutor.processDueTasksNow();
        expect(callLog, equals(['create:User:u-off:500']));

        // Intermediate unrelated save + poll while User is on backoff.
        final category = Category(
          id: 'cat-unrelated',
          name: 'Work',
          color: '#fff',
        );
        await SynquillStorage.instance.categories.save(category);
        await SynquillStorage.retryExecutor.processDueTasksNow();

        // Category syncs, Todo is STILL deferred (not sent, not dead).
        expect(
          callLog,
          equals([
            'create:User:u-off:500',
            'create:Category:cat-unrelated:201',
          ]),
        );
        final todoRows = await syncQueueDao.getItemsByModelType('Todo');
        expect(todoRows, hasLength(1));
        expect(todoRows.first['status'], equals('pending'));

        // Backoff expires -> User then Todo sync cleanly.
        await expireAllBackoffs();
        await SynquillStorage.retryExecutor.processDueTasksNow();
        expect(
          callLog,
          equals([
            'create:User:u-off:500',
            'create:Category:cat-unrelated:201',
            'create:User:u-off:201',
            'create:Todo:t-off:201',
          ]),
        );
        expect(await syncQueueDao.getAllItems(), isEmpty);
      },
    );

    test(
      '3-level transitive chain (Category -> Project -> Todo) blocks '
      'grandchild while grandparent is on backoff',
      () async {
        var catAttempts = 0;
        final userAdapter = _ControlledAdapter<User>(
          modelName: 'User',
          fromJson: User.fromJson,
          callLog: callLog,
          remoteExistingIds: remoteIds,
        );
        final categoryAdapter = _ControlledAdapter<Category>(
          modelName: 'Category',
          fromJson: Category.fromJson,
          callLog: callLog,
          remoteExistingIds: remoteIds,
          onCreate: (cat) async {
            catAttempts++;
            if (catAttempts == 1) {
              callLog.add('create:Category:${cat.id}:500');
              throw ServerException('Category 500');
            }
            remoteIds.add('Category::${cat.id}');
            callLog.add('create:Category:${cat.id}:201');
            return cat;
          },
        );
        final projectAdapter = _ControlledAdapter<Project>(
          modelName: 'Project',
          fromJson: Project.fromJson,
          callLog: callLog,
          remoteExistingIds: remoteIds,
        );
        final todoAdapter = _ControlledAdapter<Todo>(
          modelName: 'Todo',
          fromJson: Todo.fromJson,
          callLog: callLog,
          remoteExistingIds: remoteIds,
        );

        await initStorage(
          userAdapter: userAdapter,
          todoAdapter: todoAdapter,
          categoryAdapter: categoryAdapter,
          projectAdapter: projectAdapter,
        );

        // Register synthetic 3rd level: Todo.userId -> Project (for chain test)
        ModelInfoRegistryProvider.registerForeignKeyRelations('Project', [
          const ForeignKeyRelation(
            fieldName: 'userId',
            targetType: 'Project',
            sourceTable: 'todos',
            sourceModelType: 'Todo',
            jsonKey: 'userId',
          ),
        ]);
        DependencyResolver.registerDependency('Todo', 'Project');

        // Put Category on backoff, while Project and Todo are due.
        final cat = Category(id: 'cat-a', name: 'Root', color: '#000');
        final proj = Project(
          id: 'proj-b',
          name: 'Mid',
          description: 'Middle',
          ownerId: 'existing-user',
          categoryId: cat.id,
        );
        final todo = Todo(
          id: 'todo-c',
          title: 'Leaf',
          userId: proj.id,
          isCompleted: false,
        );
        await SynquillStorage.instance.categories.saveToLocal(cat);
        await SynquillStorage.instance.projects.saveToLocal(proj);
        await SynquillStorage.instance.todos.saveToLocal(todo);

        await syncQueueDao.insertItem(
          modelId: cat.id,
          modelType: 'Category',
          operation: 'create',
          payload: jsonEncode(cat.toJson()),
          idempotencyKey: 'k-cat',
        );
        await syncQueueDao.insertItem(
          modelId: proj.id,
          modelType: 'Project',
          operation: 'create',
          payload: jsonEncode(proj.toJson()),
          idempotencyKey: 'k-proj',
        );
        await syncQueueDao.insertItem(
          modelId: todo.id,
          modelType: 'Todo',
          operation: 'create',
          payload: jsonEncode(todo.toJson()),
          idempotencyKey: 'k-todo',
        );

        // Pass 1: Category fails 500 -> both Project and Todo are skipped.
        await SynquillStorage.retryExecutor.processDueTasksNow();
        expect(callLog, equals(['create:Category:cat-a:500']));

        // Pass 2 while Category is on backoff -> neither Project nor Todo runs.
        await SynquillStorage.retryExecutor.processDueTasksNow();
        expect(callLog, equals(['create:Category:cat-a:500']));

        // Expire backoff -> all 3 sync in exact A -> B -> C order.
        await expireAllBackoffs();
        await SynquillStorage.retryExecutor.processDueTasksNow();
        expect(
          callLog,
          equals([
            'create:Category:cat-a:500',
            'create:Category:cat-a:201',
            'create:Project:proj-b:201',
            'create:Todo:todo-c:201',
          ]),
        );
      },
    );

    test(
      'Exact JSON FK lookup avoids substring false positives and honors '
      'custom jsonKey',
      () async {
        final userAdapter = _ControlledAdapter<User>(
          modelName: 'User',
          fromJson: User.fromJson,
          callLog: callLog,
          remoteExistingIds: remoteIds,
        );
        final todoAdapter = _ControlledAdapter<Todo>(
          modelName: 'Todo',
          fromJson: Todo.fromJson,
          callLog: callLog,
          remoteExistingIds: remoteIds,
        );
        final categoryAdapter = _ControlledAdapter<Category>(
          modelName: 'Category',
          fromJson: Category.fromJson,
          callLog: callLog,
          remoteExistingIds: remoteIds,
        );

        await initStorage(
          userAdapter: userAdapter,
          todoAdapter: todoAdapter,
          categoryAdapter: categoryAdapter,
        );

        // Parent User with short ID "1" is on backoff.
        final parentUser = User(id: '1', name: 'One');
        await SynquillStorage.instance.users.saveToLocal(parentUser);
        final parentTaskId = await syncQueueDao.insertItem(
          modelId: '1',
          modelType: 'User',
          operation: 'create',
          payload: jsonEncode(parentUser.toJson()),
          idempotencyKey: 'k-user-1',
        );
        await syncQueueDao.updateTaskRetry(
          parentTaskId,
          DateTime.now().toUtc().add(const Duration(minutes: 5)),
          1,
          '500',
        );

        // Unrelated Category and Todo whose text contains "1", but FK is NOT 1.
        final unrelatedCat = Category(
          id: 'cat-1',
          name: 'Contains 1 in name',
          color: '#111',
        );
        final unrelatedTodo = Todo(
          id: 'todo-other',
          title: 'Mentions 1 in title',
          userId: 'user-2',
          isCompleted: false,
        );
        await SynquillStorage.instance.categories.save(unrelatedCat);
        await SynquillStorage.instance.todos.save(unrelatedTodo);
        await SynquillStorage.retryExecutor.processDueTasksNow();

        expect(
          callLog,
          containsAll([
            'create:Category:cat-1:201',
            'create:Todo:todo-other:201',
          ]),
        );

        // Custom snake_case jsonKey test: payload uses "user_id": "1".
        ModelInfoRegistryProvider.registerForeignKeyRelations('User', [
          const ForeignKeyRelation(
            fieldName: 'userId',
            targetType: 'User',
            sourceTable: 'todos',
            sourceModelType: 'Todo',
            jsonKey: 'user_id',
          ),
        ]);
        final snakeTodo = Todo(
          id: 'todo-snake',
          title: 'Snake',
          userId: '1',
          isCompleted: false,
        );
        await SynquillStorage.instance.todos.saveToLocal(snakeTodo);
        await syncQueueDao.insertItem(
          modelId: snakeTodo.id,
          modelType: 'Todo',
          operation: 'create',
          payload: jsonEncode({
            'id': snakeTodo.id,
            'title': 'Snake',
            'user_id': '1',
            'isCompleted': false,
          }),
          idempotencyKey: 'k-snake',
        );

        callLog.clear();
        await SynquillStorage.retryExecutor.processDueTasksNow();
        expect(callLog, isEmpty);
      },
    );

    test(
      'Self-referencing FK blocks child on parent backoff without blocking '
      'self-reference',
      () async {
        final userAdapter = _ControlledAdapter<User>(
          modelName: 'User',
          fromJson: User.fromJson,
          callLog: callLog,
          remoteExistingIds: remoteIds,
        );
        final todoAdapter = _ControlledAdapter<Todo>(
          modelName: 'Todo',
          fromJson: Todo.fromJson,
          callLog: callLog,
          remoteExistingIds: remoteIds,
        );
        final categoryAdapter = _ControlledAdapter<Category>(
          modelName: 'Category',
          fromJson: Category.fromJson,
          callLog: callLog,
          remoteExistingIds: remoteIds,
        );

        await initStorage(
          userAdapter: userAdapter,
          todoAdapter: todoAdapter,
          categoryAdapter: categoryAdapter,
        );

        ModelInfoRegistryProvider.registerForeignKeyRelations('Category', [
          const ForeignKeyRelation(
            fieldName: 'parentId',
            targetType: 'Category',
            sourceTable: 'categories',
            sourceModelType: 'Category',
            jsonKey: 'parentId',
          ),
        ]);

        final root = Category(id: 'cat-root', name: 'Root', color: '#000');
        final child = Category(id: 'cat-child', name: 'Child', color: '#111');
        final selfRef = Category(id: 'cat-self', name: 'Self', color: '#222');
        await SynquillStorage.instance.categories.saveToLocal(root);
        await SynquillStorage.instance.categories.saveToLocal(child);
        await SynquillStorage.instance.categories.saveToLocal(selfRef);

        final rootTaskId = await syncQueueDao.insertItem(
          modelId: root.id,
          modelType: 'Category',
          operation: 'create',
          payload: jsonEncode({...root.toJson(), 'parentId': null}),
          idempotencyKey: 'k-root',
        );
        await syncQueueDao.updateTaskRetry(
          rootTaskId,
          DateTime.now().toUtc().add(const Duration(minutes: 5)),
          1,
          '500',
        );

        await syncQueueDao.insertItem(
          modelId: child.id,
          modelType: 'Category',
          operation: 'create',
          payload: jsonEncode({...child.toJson(), 'parentId': root.id}),
          idempotencyKey: 'k-child',
        );
        await syncQueueDao.insertItem(
          modelId: selfRef.id,
          modelType: 'Category',
          operation: 'create',
          payload: jsonEncode({...selfRef.toJson(), 'parentId': selfRef.id}),
          idempotencyKey: 'k-self',
        );

        // cat-self runs (never blocks itself), cat-child stays deferred.
        await SynquillStorage.retryExecutor.processDueTasksNow();
        expect(callLog, equals(['create:Category:cat-self:201']));

        // Expire root backoff -> root then child both sync.
        await expireAllBackoffs();
        await SynquillStorage.retryExecutor.processDueTasksNow();
        expect(
          callLog,
          equals([
            'create:Category:cat-self:201',
            'create:Category:cat-root:201',
            'create:Category:cat-child:201',
          ]),
        );
      },
    );

    test(
      'terminalFailure (400) on parent blocks child; fixing and re-saving '
      'parent purges stale dead create and unblocks child',
      () async {
        var rejectParent = true;
        final userAdapter = _ControlledAdapter<User>(
          modelName: 'User',
          fromJson: User.fromJson,
          callLog: callLog,
          remoteExistingIds: remoteIds,
          onCreate: (user) async {
            if (rejectParent) {
              callLog.add('create:User:${user.id}:400');
              throw ApiException('Invalid user', statusCode: 400);
            }
            remoteIds.add('User::${user.id}');
            callLog.add('create:User:${user.id}:201');
            return user;
          },
          onUpdate: (user) async {
            remoteIds.add('User::${user.id}');
            callLog.add('update:User:${user.id}:200');
            return user;
          },
        );
        final todoAdapter = _ControlledAdapter<Todo>(
          modelName: 'Todo',
          fromJson: Todo.fromJson,
          callLog: callLog,
          remoteExistingIds: remoteIds,
        );

        await initStorage(userAdapter: userAdapter, todoAdapter: todoAdapter);

        final user = User(id: 'u-dead', name: 'Bad');
        final todo = Todo(
          id: 't-wait',
          title: 'Waiting',
          userId: user.id,
          isCompleted: false,
        );
        await SynquillStorage.instance.users.saveToLocal(user);
        await SynquillStorage.instance.todos.saveToLocal(todo);
        await syncQueueDao.insertItem(
          modelId: user.id,
          modelType: 'User',
          operation: 'create',
          payload: jsonEncode(user.toJson()),
          idempotencyKey: 'k-u-dead',
        );
        await syncQueueDao.insertItem(
          modelId: todo.id,
          modelType: 'Todo',
          operation: 'create',
          payload: jsonEncode(todo.toJson()),
          idempotencyKey: 'k-t-wait',
        );

        // Pass 1: User fails with 400 -> dead; Todo must be skipped!
        await SynquillStorage.retryExecutor.processDueTasksNow();
        expect(callLog, equals(['create:User:u-dead:400']));
        final userRows = await syncQueueDao.getItemsByModelType('User');
        expect(userRows.single['status'], equals('dead'));
        final todoRows = await syncQueueDao.getItemsByModelType('Todo');
        expect(todoRows.single['status'], equals('pending'));

        // User fixes the record and saves again -> update succeeds, purges
        // stale dead create row, and Todo syncs right after.
        rejectParent = false;
        await SynquillStorage.instance.users.save(
          User(id: user.id, name: 'Fixed'),
        );
        await SynquillStorage.retryExecutor.processDueTasksNow();

        expect(
          callLog,
          equals([
            'create:User:u-dead:400',
            'update:User:u-dead:200',
            'create:Todo:t-wait:201',
          ]),
        );
        expect(await syncQueueDao.getAllItems(), isEmpty);
      },
    );

    test(
      'In-flight processing parent (another worker/isolate) blocks child',
      () async {
        final userAdapter = _ControlledAdapter<User>(
          modelName: 'User',
          fromJson: User.fromJson,
          callLog: callLog,
          remoteExistingIds: remoteIds,
        );
        final todoAdapter = _ControlledAdapter<Todo>(
          modelName: 'Todo',
          fromJson: Todo.fromJson,
          callLog: callLog,
          remoteExistingIds: remoteIds,
        );

        await initStorage(userAdapter: userAdapter, todoAdapter: todoAdapter);

        final user = User(id: 'u-proc', name: 'InFlight');
        final todo = Todo(
          id: 't-proc',
          title: 'Child',
          userId: user.id,
          isCompleted: false,
        );
        await SynquillStorage.instance.users.saveToLocal(user);
        await SynquillStorage.instance.todos.saveToLocal(todo);

        final parentTaskId = await syncQueueDao.insertItem(
          modelId: user.id,
          modelType: 'User',
          operation: 'create',
          payload: jsonEncode(user.toJson()),
          idempotencyKey: 'k-u-proc',
        );
        await syncQueueDao.claimTaskForProcessing(
          parentTaskId,
          leaseDuration: const Duration(minutes: 5),
        );

        await syncQueueDao.insertItem(
          modelId: todo.id,
          modelType: 'Todo',
          operation: 'create',
          payload: jsonEncode(todo.toJson()),
          idempotencyKey: 'k-t-proc',
        );

        await SynquillStorage.retryExecutor.processDueTasksNow();
        expect(callLog, isEmpty);
        final todoRows = await syncQueueDao.getItemsByModelType('Todo');
        expect(todoRows.single['status'], equals('pending'));
      },
    );

    test(
      'Mirror DELETE on backoff: parent delete deferred until child delete '
      'succeeds',
      () async {
        var todoDeleteAttempts = 0;
        final userAdapter = _ControlledAdapter<User>(
          modelName: 'User',
          fromJson: User.fromJson,
          callLog: callLog,
          remoteExistingIds: remoteIds,
        );
        final todoAdapter = _ControlledAdapter<Todo>(
          modelName: 'Todo',
          fromJson: Todo.fromJson,
          callLog: callLog,
          remoteExistingIds: remoteIds,
          onDelete: (id) async {
            todoDeleteAttempts++;
            if (todoDeleteAttempts == 1) {
              callLog.add('delete:Todo:$id:500');
              throw ServerException('Delete 500');
            }
            callLog.add('delete:Todo:$id:200');
          },
        );

        await initStorage(userAdapter: userAdapter, todoAdapter: todoAdapter);

        final user = User(id: 'u-del', name: 'ToDelete');
        final todo = Todo(
          id: 't-del',
          title: 'ChildDelete',
          userId: user.id,
          isCompleted: false,
        );

        await syncQueueDao.insertItem(
          modelId: todo.id,
          modelType: 'Todo',
          operation: 'delete',
          payload: jsonEncode(todo.toJson()),
          idempotencyKey: 'k-del-todo',
        );
        await syncQueueDao.insertItem(
          modelId: user.id,
          modelType: 'User',
          operation: 'delete',
          payload: jsonEncode(user.toJson()),
          idempotencyKey: 'k-del-user',
        );

        // Pass 1: Todo delete fails 500 -> User delete must be skipped!
        await SynquillStorage.retryExecutor.processDueTasksNow();
        expect(callLog, equals(['delete:Todo:t-del:500']));

        // Pass 2 while Todo delete is on backoff -> User delete STILL deferred!
        await SynquillStorage.retryExecutor.processDueTasksNow();
        expect(callLog, equals(['delete:Todo:t-del:500']));

        // Expire backoff -> Todo delete succeeds, then User delete succeeds.
        await expireAllBackoffs();
        await SynquillStorage.retryExecutor.processDueTasksNow();
        expect(
          callLog,
          equals([
            'delete:Todo:t-del:500',
            'delete:Todo:t-del:200',
            'delete:User:u-del:200',
          ]),
        );
      },
    );

    test(
      '_prioritizeAndOrderTasks: parent without error still runs before '
      'child with network error',
      () async {
        final userAdapter = _ControlledAdapter<User>(
          modelName: 'User',
          fromJson: User.fromJson,
          callLog: callLog,
          remoteExistingIds: remoteIds,
        );
        final todoAdapter = _ControlledAdapter<Todo>(
          modelName: 'Todo',
          fromJson: Todo.fromJson,
          callLog: callLog,
          remoteExistingIds: remoteIds,
        );

        await initStorage(userAdapter: userAdapter, todoAdapter: todoAdapter);

        final user = User(id: 'u-ord', name: 'Parent');
        final todo = Todo(
          id: 't-ord',
          title: 'ChildWithNetErr',
          userId: user.id,
          isCompleted: false,
        );
        await SynquillStorage.instance.users.saveToLocal(user);
        await SynquillStorage.instance.todos.saveToLocal(todo);

        // Insert child with network error first, parent without error second.
        final childTaskId = await syncQueueDao.insertItem(
          modelId: todo.id,
          modelType: 'Todo',
          operation: 'create',
          payload: jsonEncode(todo.toJson()),
          idempotencyKey: 'k-ord-child',
        );
        await syncQueueDao.updateTaskRetry(
          childTaskId,
          DateTime.now().toUtc().subtract(const Duration(seconds: 5)),
          1,
          'Connection timeout - network unavailable',
        );

        await syncQueueDao.insertItem(
          modelId: user.id,
          modelType: 'User',
          operation: 'create',
          payload: jsonEncode(user.toJson()),
          idempotencyKey: 'k-ord-parent',
        );

        await SynquillStorage.retryExecutor.processDueTasksNow();
        expect(
          callLog,
          equals([
            'create:User:u-ord:201',
            'create:Todo:t-ord:201',
          ]),
        );
      },
    );
  });
}
