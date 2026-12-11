import 'package:synquill/synquill_drift.dart';
import 'package:test/test.dart';
import 'dart:convert' as convert;

// Minimal test database that manually creates the sync queue table
class _TestDatabase extends GeneratedDatabase {
  _TestDatabase(super.e);

  @override
  Iterable<TableInfo<Table, DataClass>> get allTables => [];

  @override
  int get schemaVersion => 1;

  @override
  MigrationStrategy get migration {
    return MigrationStrategy(
      onCreate: (m) async {
        // Manually create the sync_queue_items table for testing
        await customStatement('''
          CREATE TABLE sync_queue_items (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            model_type TEXT NOT NULL,
            model_id TEXT NOT NULL,
            temporary_client_id TEXT,
            id_negotiation_status TEXT NOT NULL DEFAULT 'completed',
            payload TEXT NOT NULL,
            op TEXT NOT NULL,
            attempt_count INTEGER NOT NULL DEFAULT 0,
            last_error TEXT,
            next_retry_at INTEGER,
            idempotency_key TEXT,
            headers TEXT,
            extra TEXT,
            status TEXT NOT NULL DEFAULT 'pending',
            created_at INTEGER NOT NULL DEFAULT (strftime('%s', 'now')),
            lease_expires_at INTEGER,
            revision INTEGER NOT NULL DEFAULT 1
          )
        ''');
        await customStatement(
          'CREATE UNIQUE INDEX IF NOT EXISTS idx_sync_queue_active_op '
          'ON sync_queue_items (model_type, model_id, op) '
          "WHERE status != 'dead'",
        );
        await customStatement(
          'CREATE UNIQUE INDEX IF NOT EXISTS idx_temporary_client_id '
          'ON sync_queue_items (temporary_client_id) '
          "WHERE temporary_client_id IS NOT NULL AND status != 'dead'",
        );
      },
    );
  }
}

// For testing, we'll create a working database by using a simpler approach
// that directly provides the sync queue functionality without dealing with
// complex Drift type requirements

void main() {
  late GeneratedDatabase db;
  late SyncQueueDao dao;

  setUp(() {
    // Create a minimal in-memory database for testing
    db = _TestDatabase(NativeDatabase.memory());
    dao = SyncQueueDao(db);
  });

  tearDown(() async {
    await db.close();
  });

  group('SyncQueueTable schema', () {
    test('create table and verify columns', () async {
      // Execute a query that returns table info
      final tableInfo =
          await db.customSelect("PRAGMA table_info('sync_queue_items')").get();

      // Verify the table exists with correct columns
      expect(tableInfo.length, greaterThan(0));

      // Get column names
      final columns =
          tableInfo.map((row) => row.data['name'] as String).toList();

      // Verify required columns from spec
      expect(columns, contains('id'));
      expect(columns, contains('model_type'));
      expect(columns, contains('payload'));
      expect(columns, contains('op'));
      expect(columns, contains('attempt_count'));
      expect(columns, contains('last_error'));
      expect(columns, contains('next_retry_at'));
      expect(columns, contains('idempotency_key'));
    });
  });

  group('SyncQueueDao CRUD operations', () {
    test('insert and retrieve item', () async {
      // Insert test item
      final itemId = await dao.insertItem(
        modelId: '123',
        modelType: 'TestModel',
        payload: '{"id": "123", "name": "Test Item"}',
        operation: 'create',
      );

      expect(itemId, isA<int>());
      expect(itemId, greaterThan(0));

      // Retrieve all items
      final items = await dao.getAllItems();
      expect(items.length, equals(1));
      expect(items.first['model_type'], equals('TestModel'));
      expect(
        items.first['payload'],
        equals('{"id": "123", "name": "Test Item"}'),
      );
      expect(items.first['op'], equals('create'));
      expect(items.first['attempt_count'], equals(0));

      // Retrieve by ID
      final item = await dao.getItemById(itemId);
      expect(item?['id'], equals(itemId));
    });

    test('update item', () async {
      // Insert test item
      final itemId = await dao.insertItem(
        modelId: '321',
        modelType: 'TestModel',
        payload: '{"id": "123", "name": "Test Item"}',
        operation: 'create',
      );

      // Update the item
      final updateCount = await dao.updateItem(
        id: itemId,
        payload: '{"updated": true}',
        operation: 'update',
        attemptCount: 1,
        lastError: 'Test error',
        nextRetryAt: DateTime.now().add(const Duration(minutes: 5)),
      );

      expect(updateCount, equals(1));

      // Retrieve updated item
      final retrievedItem = await dao.getItemById(itemId);
      expect(retrievedItem?['payload'], equals('{"updated": true}'));
      expect(retrievedItem?['op'], equals('update'));
      expect(retrievedItem?['attempt_count'], equals(1));
      expect(retrievedItem?['last_error'], equals('Test error'));
      expect(retrievedItem?['next_retry_at'] != null, isTrue);
    });

    test('update item can explicitly clear retry delay', () async {
      final itemId = await dao.insertItem(
        modelId: 'retry-reset',
        modelType: 'TestModel',
        payload: '{"id": "retry-reset"}',
        operation: 'update',
        nextRetryAt: DateTime.now().add(const Duration(minutes: 5)),
      );

      expect(await dao.getDueTasks(), isEmpty);

      await dao.updateItem(id: itemId, clearNextRetryAt: true);

      final item = await dao.getItemById(itemId);
      expect(item?['next_retry_at'], isNull);
      expect(
        (await dao.getDueTasks()).map((task) => task['id']),
        contains(itemId),
      );
    });

    test('delete item', () async {
      // Insert test item
      final itemId = await dao.insertItem(
        modelId: '2225',
        modelType: 'TestModel',
        payload: '{"id": "123", "name": "Test Item"}',
        operation: 'create',
      );

      // Verify item exists
      final item = await dao.getItemById(itemId);
      expect(item != null, isTrue);

      // Delete it
      final deleted = await dao.deleteTask(itemId);
      expect(deleted, equals(1));

      // Verify it's gone
      final deletedItem = await dao.getItemById(itemId);
      expect(deletedItem == null, isTrue);
    });
  });

  group('SyncQueueDao specialized queries', () {
    test(
      'getItemsReadyForProcessing returns items with no retry delay',
      () async {
        // Insert item with no retry delay
        final readyItemId = await dao.insertItem(
          modelId: '5787',
          modelType: 'TestModel',
          payload: '{"ready": true}',
          operation: 'create',
        );

        // Insert item with future retry delay
        await dao.insertItem(
          modelId: '5432',
          modelType: 'TestModel',
          payload: '{"delayed": true}',
          operation: 'create',
          nextRetryAt: DateTime.now().add(const Duration(hours: 1)),
        );

        final readyItems = await dao.getDueTasks();
        expect(readyItems.length, equals(1));
        expect(readyItems.first['id'], equals(readyItemId));
      },
    );

    test('getItemsByModelType filters by model type', () async {
      // Insert items of different types
      await dao.insertItem(
        modelId: '123445',
        modelType: 'UserModel',
        payload: '{"type": "user"}',
        operation: 'create',
      );

      await dao.insertItem(
        modelId: '45545',
        modelType: 'ProductModel',
        payload: '{"type": "product"}',
        operation: 'create',
      );

      final userItems = await dao.getItemsByModelType('UserModel');
      expect(userItems.length, equals(1));
      expect(userItems.first['model_type'], equals('UserModel'));
    });
  });

  group('SyncQueueDao headers and extra persistence', () {
    test('headers and extra persist between retries', () async {
      // Test data for headers and extra
      final headers = {
        'Authorization': 'Bearer token123',
        'X-Client-Version': '1.0.0',
      };
      final extra = {
        'retryCount': 0,
        'priority': 'high',
        'userContext': {'userId': '12345'},
      };

      // Insert test item with headers and extra
      final itemId = await dao.insertItem(
        modelId: 'test-item-with-headers',
        modelType: 'TestModel',
        payload: '{"id": "test-item-with-headers", "name": "Test Item"}',
        operation: 'create',
        headers: convert.jsonEncode(headers),
        extra: convert.jsonEncode(extra),
      );

      expect(itemId, isA<int>());
      expect(itemId, greaterThan(0));

      // Retrieve the item and verify headers and extra are stored
      final retrievedItem = await dao.getItemById(itemId);
      expect(retrievedItem, isNotNull);
      expect(retrievedItem!['headers'], equals(convert.jsonEncode(headers)));
      expect(retrievedItem['extra'], equals(convert.jsonEncode(extra)));

      // Parse and verify the stored JSON
      final storedHeaders =
          convert.jsonDecode(retrievedItem['headers']) as Map<String, dynamic>;
      final storedExtra =
          convert.jsonDecode(retrievedItem['extra']) as Map<String, dynamic>;

      expect(storedHeaders['Authorization'], equals('Bearer token123'));
      expect(storedHeaders['X-Client-Version'], equals('1.0.0'));
      expect(storedExtra['retryCount'], equals(0));
      expect(storedExtra['priority'], equals('high'));
      expect(storedExtra['userContext']['userId'], equals('12345'));

      // Simulate a retry scenario - update attempt count and retry time
      final updateCount = await dao.updateItem(
        id: itemId,
        attemptCount: 1,
        lastError: 'Network timeout - will retry',
        nextRetryAt: DateTime.now().add(const Duration(minutes: 5)),
      );

      expect(updateCount, equals(1));

      // Retrieve updated item and verify headers/extra are preserved
      final updatedItem = await dao.getItemById(itemId);
      expect(updatedItem, isNotNull);
      expect(updatedItem!['attempt_count'], equals(1));
      expect(updatedItem['last_error'], equals('Network timeout - will retry'));
      expect(updatedItem['next_retry_at'] != null, isTrue);

      // Most importantly: verify headers and extra are still there unchanged
      expect(updatedItem['headers'], equals(convert.jsonEncode(headers)));
      expect(updatedItem['extra'], equals(convert.jsonEncode(extra)));

      // Parse again to double-check
      final persistedHeaders =
          convert.jsonDecode(updatedItem['headers']) as Map<String, dynamic>;
      final persistedExtra =
          convert.jsonDecode(updatedItem['extra']) as Map<String, dynamic>;

      expect(persistedHeaders['Authorization'], equals('Bearer token123'));
      expect(persistedHeaders['X-Client-Version'], equals('1.0.0'));
      expect(persistedExtra['retryCount'], equals(0));
      expect(persistedExtra['priority'], equals('high'));
      expect(persistedExtra['userContext']['userId'], equals('12345'));
    });

    test(
      'headers and extra can be updated independently during retries',
      () async {
        // Initial headers and extra
        final initialHeaders = {'Authorization': 'Bearer initial-token'};
        final initialExtra = {'attempt': 1};

        // Insert test item
        final itemId = await dao.insertItem(
          modelId: 'test-item-updates',
          modelType: 'TestModel',
          payload: '{"id": "test-item-updates", "name": "Test Item"}',
          operation: 'create',
          headers: convert.jsonEncode(initialHeaders),
          extra: convert.jsonEncode(initialExtra),
        );

        // Update headers and extra independently
        final updatedHeaders = {
          'Authorization': 'Bearer refreshed-token',
          'X-Retry-Count': '1',
        };
        final updatedExtra = {'attempt': 2, 'lastError': 'timeout'};

        final updateCount = await dao.updateItem(
          id: itemId,
          attemptCount: 1,
          headers: convert.jsonEncode(updatedHeaders),
          extra: convert.jsonEncode(updatedExtra),
        );

        expect(updateCount, equals(1));

        // Verify the updates
        final updatedItem = await dao.getItemById(itemId);
        expect(updatedItem, isNotNull);

        final persistedHeaders =
            convert.jsonDecode(updatedItem!['headers']) as Map<String, dynamic>;
        final persistedExtra =
            convert.jsonDecode(updatedItem['extra']) as Map<String, dynamic>;

        expect(
          persistedHeaders['Authorization'],
          equals('Bearer refreshed-token'),
        );
        expect(persistedHeaders['X-Retry-Count'], equals('1'));
        expect(persistedExtra['attempt'], equals(2));
        expect(persistedExtra['lastError'], equals('timeout'));
      },
    );

    test('null headers and extra are handled correctly', () async {
      // Insert item without headers and extra
      final itemId = await dao.insertItem(
        modelId: 'test-item-null',
        modelType: 'TestModel',
        payload: '{"id": "test-item-null", "name": "Test Item"}',
        operation: 'create',
        // headers and extra are null (default)
      );

      // Retrieve and verify null values
      final retrievedItem = await dao.getItemById(itemId);
      expect(retrievedItem, isNotNull);
      expect(retrievedItem!['headers'], isNull);
      expect(retrievedItem['extra'], isNull);

      // Update with actual headers and extra
      final headers = {'Authorization': 'Bearer new-token'};
      final extra = {'added': 'later'};

      final updateCount = await dao.updateItem(
        id: itemId,
        headers: convert.jsonEncode(headers),
        extra: convert.jsonEncode(extra),
      );

      expect(updateCount, equals(1));

      // Verify the addition
      final updatedItem = await dao.getItemById(itemId);
      expect(updatedItem, isNotNull);
      expect(updatedItem!['headers'], equals(convert.jsonEncode(headers)));
      expect(updatedItem['extra'], equals(convert.jsonEncode(extra)));
    });

    test('empty headers and extra objects are preserved', () async {
      // Test with empty but valid JSON objects
      final emptyHeaders = <String, String>{};
      final emptyExtra = <String, dynamic>{};

      final itemId = await dao.insertItem(
        modelId: 'test-item-empty',
        modelType: 'TestModel',
        payload: '{"id": "test-item-empty", "name": "Test Item"}',
        operation: 'create',
        headers: convert.jsonEncode(emptyHeaders),
        extra: convert.jsonEncode(emptyExtra),
      );

      // Retrieve and verify empty objects are preserved
      final retrievedItem = await dao.getItemById(itemId);
      expect(retrievedItem, isNotNull);
      expect(retrievedItem!['headers'], equals('{}'));
      expect(retrievedItem['extra'], equals('{}'));

      // Parse and verify they're valid empty objects
      final parsedHeaders =
          convert.jsonDecode(retrievedItem['headers']) as Map<String, dynamic>;
      final parsedExtra =
          convert.jsonDecode(retrievedItem['extra']) as Map<String, dynamic>;

      expect(parsedHeaders, isEmpty);
      expect(parsedExtra, isEmpty);
    });

    test('claimTaskForProcessing claims once and fences stale workers',
        () async {
      final itemId = await dao.insertItem(
        modelId: 'lease-1',
        modelType: 'TestModel',
        payload: '{"id":"lease-1","name":"v1"}',
        operation: 'create',
      );

      final claimed = await dao.claimTaskForProcessing(
        itemId,
        leaseDuration: const Duration(seconds: 30),
      );
      expect(claimed, isNotNull);
      expect(claimed!['status'], equals('processing'));
      expect(claimed['lease_expires_at'], isNotNull);

      // Second claim while leased returns null.
      final secondClaim = await dao.claimTaskForProcessing(
        itemId,
        leaseDuration: const Duration(seconds: 30),
      );
      expect(secondClaim, isNull);

      // Stale worker with wrong lease_expires_at cannot complete the task.
      final staleResult = await dao.completeTaskIfRevisionMatches(
        itemId,
        claimed['revision'] as int,
        (claimed['lease_expires_at'] as int) - 1,
        isCreate: true,
      );
      expect(staleResult, isFalse);
      expect(await dao.getTaskById(itemId), isNotNull);

      // Valid worker completes and deletes the task.
      final validResult = await dao.completeTaskIfRevisionMatches(
        itemId,
        claimed['revision'] as int,
        claimed['lease_expires_at'] as int,
        isCreate: true,
      );
      expect(validResult, isFalse);
      expect(await dao.getTaskById(itemId), isNull);
    });

    test('rapid save during active CREATE lease converts to UPDATE on complete',
        () async {
      final itemId = await dao.insertItem(
        modelId: 'rapid-1',
        modelType: 'TestModel',
        payload: '{"id":"rapid-1","name":"v1"}',
        operation: 'create',
      );

      final claimed = await dao.claimTaskForProcessing(
        itemId,
        leaseDuration: const Duration(seconds: 30),
      );
      final leaseMs = claimed!['lease_expires_at'] as int;
      final rev1 = claimed['revision'] as int;

      // Simulate rapid save(V2) preserving active lease and incrementing rev.
      await dao.updateItem(
        id: itemId,
        payload: '{"id":"rapid-1","name":"v2"}',
        incrementRevision: true,
      );

      final needsRerun = await dao.completeTaskIfRevisionMatches(
        itemId,
        rev1,
        leaseMs,
        isCreate: true,
        assignedServerId: 'srv-1',
      );
      expect(needsRerun, isTrue);

      final updated = await dao.getTaskById(itemId);
      expect(updated, isNotNull);
      expect(updated!['op'], equals('update'));
      expect(updated['status'], equals('pending'));
      expect(updated['lease_expires_at'], isNull);
      expect(updated['model_id'], equals('srv-1'));
      final payload = convert.jsonDecode(updated['payload'] as String)
          as Map<String, dynamic>;
      expect(payload['id'], equals('srv-1'));
      expect(payload['name'], equals('v2'));
    });

    test('DELETE during active processing CREATE converts in-place to delete',
        () async {
      final itemId = await dao.insertItem(
        modelId: 'del-race-1',
        modelType: 'TestModel',
        payload: '{"id":"del-race-1","name":"v1"}',
        operation: 'create',
      );

      final claimed = await dao.claimTaskForProcessing(
        itemId,
        leaseDuration: const Duration(seconds: 30),
      );
      final leaseMs = claimed!['lease_expires_at'] as int;
      final rev1 = claimed['revision'] as int;

      final res = await dao.handleModelDeletion(
        modelType: 'TestModel',
        modelId: 'del-race-1',
        payload: '{"id":"del-race-1"}',
        scheduleDelete: true,
      );
      expect(res['action'], equals('converted_processing_create_to_delete'));

      final midFlight = await dao.getTaskById(itemId);
      expect(midFlight!['op'], equals('delete'));
      expect(midFlight['status'], equals('processing'));
      expect(midFlight['lease_expires_at'], equals(leaseMs));

      final needsRerun = await dao.completeTaskIfRevisionMatches(
        itemId,
        rev1,
        leaseMs,
        isCreate: true,
        assignedServerId: 'srv-del-1',
      );
      expect(needsRerun, isTrue);

      final afterComplete = await dao.getTaskById(itemId);
      expect(afterComplete!['op'], equals('delete'));
      expect(afterComplete['status'], equals('pending'));
      expect(afterComplete['model_id'], equals('srv-del-1'));
    });

    test(
        'recomputeModelSyncStatus enforces '
        'dead > processing > pending > synced', () async {
      await db.customStatement(
        'CREATE TABLE test_models (id TEXT PRIMARY KEY, sync_status TEXT)',
      );
      await db.customStatement(
        "INSERT INTO test_models (id, sync_status) VALUES ('m1', 'synced')",
      );

      Future<String?> readStatus() async {
        final rows = await db
            .customSelect("SELECT sync_status FROM test_models WHERE id = 'm1'")
            .get();
        return rows.first.readNullable<String>('sync_status');
      }

      final t1 = await dao.insertItem(
        modelId: 'm1',
        modelType: 'TestModel',
        payload: '{"id":"m1"}',
        operation: 'create',
      );
      expect(await readStatus(), equals('pending'));

      final claimed = await dao.claimTaskForProcessing(
        t1,
        leaseDuration: const Duration(seconds: 30),
      );
      expect(await readStatus(), equals('processing'));

      // Insert a dead task alongside processing -> dead takes priority.
      final t2 = await dao.insertItem(
        modelId: 'm1',
        modelType: 'TestModel',
        payload: '{"id":"m1"}',
        operation: 'update',
        status: 'dead',
      );
      expect(await readStatus(), equals('dead'));

      // Remove dead task -> falls back to processing.
      await dao.deleteTask(t2);
      expect(await readStatus(), equals('processing'));

      // Complete processing task -> falls back to synced.
      await dao.completeTaskIfRevisionMatches(
        t1,
        claimed!['revision'] as int,
        claimed['lease_expires_at'] as int,
        isCreate: true,
      );
      expect(await readStatus(), equals('synced'));
    });

    test(
      'reclaimExpiredLeases reclaims processing rows with NULL '
      'lease_expires_at and recomputes sync_status (L-1, M-12)',
      () async {
        await db.customStatement(
          'CREATE TABLE test_models (id TEXT PRIMARY KEY, sync_status TEXT)',
        );
        await db.customStatement(
          'INSERT INTO test_models (id, sync_status) '
          "VALUES ('m-null', 'processing')",
        );

        final taskId = await dao.insertItem(
          modelId: 'm-null',
          modelType: 'TestModel',
          payload: '{"id":"m-null"}',
          operation: 'create',
        );
        await db.customStatement(
          "UPDATE sync_queue_items SET status = 'processing', "
          'lease_expires_at = NULL WHERE id = ?',
          [taskId],
        );

        final reclaimed = await dao.reclaimExpiredLeases(
          DateTime.now().millisecondsSinceEpoch,
        );
        expect(reclaimed, equals(1));

        final row = await dao.getTaskById(taskId);
        expect(row!['status'], equals('pending'));
        expect(row['lease_expires_at'], isNull);

        final statusRows = await db
            .customSelect(
              "SELECT sync_status FROM test_models WHERE id = 'm-null'",
            )
            .get();
        expect(statusRows.first.read<String>('sync_status'), equals('pending'));
      },
    );

    test(
      'converting processing CREATE to delete clears temporary_client_id so '
      're-inserting a CREATE does not hit SqliteException(2067) (H-7)',
      () async {
        final taskId = await dao.insertItemWithIdNegotiation(
          modelId: 'temp-reuse-1',
          modelType: 'TestModel',
          payload: '{"id":"temp-reuse-1"}',
          operation: 'create',
          temporaryClientId: 'temp-reuse-1',
          idNegotiationStatus: 'pending',
        );

        final claimed = await dao.claimTaskForProcessing(
          taskId,
          leaseDuration: const Duration(seconds: 30),
        );
        expect(claimed, isNotNull);

        // Delete while CREATE is processing -> converts to op='delete' and
        // must clear temporary_client_id.
        await dao.handleModelDeletion(
          modelType: 'TestModel',
          modelId: 'temp-reuse-1',
          payload: '{}',
        );

        final afterDelete = await dao.getTaskById(taskId);
        expect(afterDelete!['op'], equals('delete'));
        expect(afterDelete['temporary_client_id'], isNull);
        expect(afterDelete['attempt_count'], equals(0));
        expect(afterDelete['next_retry_at'], isNull);
        expect(afterDelete['last_error'], isNull);

        // Re-inserting a new CREATE with the same temporary_client_id must
        // succeed without UNIQUE constraint violation (2067).
        final newTaskId = await dao.insertItemWithIdNegotiation(
          modelId: 'temp-reuse-1',
          modelType: 'TestModel',
          payload: '{"id":"temp-reuse-1","v":2}',
          operation: 'create',
          temporaryClientId: 'temp-reuse-1',
          idNegotiationStatus: 'pending',
        );
        expect(newTaskId, isPositive);
      },
    );

    test('updateItem supports clearHeaders and clearExtra (M-1)', () async {
      final taskId = await dao.insertItem(
        modelId: 'm-hdr',
        modelType: 'TestModel',
        payload: '{"id":"m-hdr"}',
        operation: 'update',
        headers: '{"Authorization":"Bearer x"}',
        extra: '{"trace":"1"}',
      );

      await dao.updateItem(
        id: taskId,
        payload: '{"id":"m-hdr","v":2}',
        clearHeaders: true,
        clearExtra: true,
      );

      final updated = await dao.getTaskById(taskId);
      expect(updated!['headers'], isNull);
      expect(updated['extra'], isNull);
    });
  });
}
