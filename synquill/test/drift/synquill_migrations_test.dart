import 'package:drift/drift.dart' hide isNotNull, isNull;
import 'package:synquill/synquill.dart';
import 'package:test/test.dart';

class _MigrationTestDb extends GeneratedDatabase {
  _MigrationTestDb(super.e);

  @override
  int get schemaVersion => 1;

  @override
  Iterable<TableInfo<Table, dynamic>> get allTables => const [];
}

Future<void> _createLegacySyncQueueTable(_MigrationTestDb db) async {
  await db.customStatement('''
    CREATE TABLE sync_queue_items (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      model_type TEXT NOT NULL,
      model_id TEXT NOT NULL,
      payload TEXT NOT NULL,
      op TEXT NOT NULL,
      attempt_count INTEGER NOT NULL DEFAULT 0,
      last_error TEXT,
      next_retry_at INTEGER,
      created_at INTEGER NOT NULL DEFAULT (strftime('%s', 'now')),
      headers TEXT,
      extra TEXT,
      idempotency_key TEXT,
      temporary_client_id TEXT,
      id_negotiation_status TEXT DEFAULT 'complete',
      status TEXT NOT NULL DEFAULT 'pending'
    )
  ''');
}

void main() {
  group('SynquillMigrations.migrateInternalTables', () {
    late _MigrationTestDb db;

    setUp(() {
      db = _MigrationTestDb(NativeDatabase.memory());
    });

    tearDown(() async {
      await db.close();
    });

    test(
      'migrates legacy schema, normalizes legacy values, deduplicates rows, '
      'and is idempotent',
      () async {
        await _createLegacySyncQueueTable(db);

        // Insert duplicate non-dead (model_type, model_id, op) rows, legacy
        // 'complete' / 'synced' values, duplicate temporary_client_id, and a
        // dead row that must be preserved.
        await db.customStatement('''
          INSERT INTO sync_queue_items (
            model_type, model_id, payload, op,
            id_negotiation_status, status, temporary_client_id
          ) VALUES
            ('User', 'u1', '{"v":1}', 'update', 'complete', 'synced', NULL),
            ('User', 'u1', '{"v":2}', 'update', 'complete', 'pending', NULL),
            ('User', 'u1', '{"v":0}', 'update', 'completed', 'dead', NULL),
            ('Todo', 't1', '{"v":1}', 'create', 'pending', 'pending', 'tmp-1'),
            ('Todo', 't2', '{"v":2}', 'create', 'pending', 'pending', 'tmp-1')
        ''');

        await SynquillMigrations.migrateInternalTables(db);

        // Verify new columns exist.
        final cols = (await db
                .customSelect("PRAGMA table_info('sync_queue_items')")
                .get())
            .map((r) => r.read<String>('name'))
            .toSet();
        expect(cols, containsAll(['lease_expires_at', 'revision']));

        // Verify both partial unique indexes exist.
        final indexes = (await db
                .customSelect("PRAGMA index_list('sync_queue_items')")
                .get())
            .map((r) => r.read<String>('name'))
            .toSet();
        expect(
          indexes,
          containsAll([
            'idx_sync_queue_active_op',
            'idx_temporary_client_id',
          ]),
        );

        // Verify deduplication and normalization.
        final rows = await db
            .customSelect('SELECT * FROM sync_queue_items ORDER BY id ASC')
            .get();
        expect(rows, hasLength(3));

        // u1 active update kept newest payload '{"v":2}' and normalized status.
        final u1Active = rows.firstWhere(
          (r) => r.read<String>('model_id') == 'u1' &&
              r.read<String>('status') != 'dead',
        );
        expect(u1Active.read<String>('payload'), equals('{"v":2}'));
        expect(
          u1Active.read<String>('id_negotiation_status'),
          equals('completed'),
        );
        expect(u1Active.read<String>('status'), equals('pending'));
        expect(u1Active.read<int>('revision'), equals(1));
        expect(u1Active.readNullable<int>('lease_expires_at'), isNull);

        // Dead row for u1 preserved.
        final u1Dead = rows.firstWhere(
          (r) => r.read<String>('model_id') == 'u1' &&
              r.read<String>('status') == 'dead',
        );
        expect(u1Dead.read<String>('payload'), equals('{"v":0}'));

        // Duplicate temporary_client_id kept newest row (t2).
        final tempRow = rows.firstWhere(
          (r) => r.readNullable<String>('temporary_client_id') == 'tmp-1',
        );
        expect(tempRow.read<String>('model_id'), equals('t2'));

        // Re-running migration is idempotent.
        await SynquillMigrations.migrateInternalTables(db);
        final rowsAfter =
            await db.customSelect('SELECT * FROM sync_queue_items').get();
        expect(rowsAfter, hasLength(3));
      },
    );

    test(
      'skips indexStatements for missing user tables without rolling back '
      'sync_queue_items migration',
      () async {
        await _createLegacySyncQueueTable(db);
        await db.customStatement(
          'CREATE TABLE existing_items (id TEXT PRIMARY KEY, owner_id TEXT)',
        );

        await SynquillMigrations.migrateInternalTables(
          db,
          indexStatements: const [
            'CREATE INDEX IF NOT EXISTS idx_missing_owner '
                'ON missing_table (owner_id)',
            'CREATE INDEX IF NOT EXISTS idx_existing_owner '
                'ON existing_items (owner_id)',
          ],
        );

        // sync_queue_items was migrated.
        final cols = (await db
                .customSelect("PRAGMA table_info('sync_queue_items')")
                .get())
            .map((r) => r.read<String>('name'))
            .toSet();
        expect(cols, contains('lease_expires_at'));

        // existing_items index was created.
        final indexes = (await db
                .customSelect("PRAGMA index_list('existing_items')")
                .get())
            .map((r) => r.read<String>('name'))
            .toSet();
        expect(indexes, contains('idx_existing_owner'));
      },
    );

    test('read-only database (PRAGMA query_only = 1) skips without throwing',
        () async {
      await _createLegacySyncQueueTable(db);
      await db.customStatement('PRAGMA query_only = 1');

      await expectLater(
        SynquillMigrations.migrateInternalTables(db),
        completes,
      );

      // Reset query_only so tearDown closes cleanly.
      await db.customStatement('PRAGMA query_only = 0');
    });

    test(
      'fresh D1 schema skips rebuild and retains UNIQUE(idempotency_key) '
      'and all 7 secondary indexes (H-1)',
      () async {
        // Create a fresh D1 sync_queue_items table with idempotency_key UNIQUE
        // and all expected indexes.
        await db.customStatement('''
          CREATE TABLE sync_queue_items (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            model_id TEXT NOT NULL,
            model_type TEXT NOT NULL,
            op TEXT NOT NULL,
            payload TEXT NOT NULL,
            idempotency_key TEXT UNIQUE,
            headers TEXT,
            extra TEXT,
            status TEXT NOT NULL DEFAULT 'pending',
            attempt_count INTEGER NOT NULL DEFAULT 0,
            last_error TEXT,
            next_retry_at INTEGER,
            created_at INTEGER NOT NULL DEFAULT (strftime('%s', 'now')),
            temporary_client_id TEXT,
            id_negotiation_status TEXT NOT NULL DEFAULT 'completed',
            revision INTEGER NOT NULL DEFAULT 1,
            lease_expires_at INTEGER
          )
        ''');
        await db.customStatement(
          'CREATE UNIQUE INDEX idx_sync_queue_active_op '
          'ON sync_queue_items (model_type, model_id, op) '
          "WHERE status IN ('pending', 'processing')",
        );
        await db.customStatement(
          'CREATE UNIQUE INDEX idx_temporary_client_id '
          'ON sync_queue_items (temporary_client_id) '
          'WHERE temporary_client_id IS NOT NULL',
        );
        const secondaryIndexes = [
          'idx_model_id',
          'idx_model_type',
          'idx_operation',
          'idx_status',
          'idx_next_retry_at',
          'idx_created_at',
          'idx_id_negotiation_status',
        ];
        await db.customStatement(
          'CREATE INDEX idx_model_id ON sync_queue_items (model_id)',
        );
        await db.customStatement(
          'CREATE INDEX idx_model_type ON sync_queue_items (model_type)',
        );
        await db.customStatement(
          'CREATE INDEX idx_operation ON sync_queue_items (op)',
        );
        await db.customStatement(
          'CREATE INDEX idx_status ON sync_queue_items (status)',
        );
        await db.customStatement(
          'CREATE INDEX idx_next_retry_at ON sync_queue_items (next_retry_at)',
        );
        await db.customStatement(
          'CREATE INDEX idx_created_at ON sync_queue_items (created_at)',
        );
        await db.customStatement(
          'CREATE INDEX idx_id_negotiation_status '
          'ON sync_queue_items (id_negotiation_status)',
        );

        await SynquillMigrations.migrateInternalTables(db);

        final indexes = (await db
                .customSelect("PRAGMA index_list('sync_queue_items')")
                .get())
            .map((r) => r.read<String>('name'))
            .toSet();
        for (final idx in secondaryIndexes) {
          expect(indexes, contains(idx));
        }

        // Verify UNIQUE(idempotency_key) is still enforced.
        await db.customStatement(
          'INSERT INTO sync_queue_items (model_id, model_type, op, payload, '
          "idempotency_key) VALUES ('m1', 'T', 'create', '{}', 'dup-key')",
        );
        await expectLater(
          db.customStatement(
            'INSERT INTO sync_queue_items (model_id, model_type, op, payload, '
            "idempotency_key) VALUES ('m2', 'T', 'create', '{}', 'dup-key')",
          ),
          throwsA(anything),
        );
      },
    );

    test(
      'legacy rebuild preserves UNIQUE(idempotency_key) and recreates '
      'all 7 secondary indexes (H-1)',
      () async {
        await _createLegacySyncQueueTable(db);

        await SynquillMigrations.migrateInternalTables(db);

        final indexes = (await db
                .customSelect("PRAGMA index_list('sync_queue_items')")
                .get())
            .map((r) => r.read<String>('name'))
            .toSet();
        const secondaryIndexes = [
          'idx_model_id',
          'idx_model_type',
          'idx_operation',
          'idx_status',
          'idx_next_retry_at',
          'idx_created_at',
          'idx_id_negotiation_status',
        ];
        for (final idx in secondaryIndexes) {
          expect(indexes, contains(idx));
        }
        expect(indexes, contains('idx_sync_queue_active_op'));
        expect(indexes, contains('idx_temporary_client_id'));

        // Verify UNIQUE(idempotency_key) is preserved after rebuild.
        await db.customStatement(
          'INSERT INTO sync_queue_items (model_id, model_type, op, payload, '
          "idempotency_key) VALUES ('m1', 'T', 'create', '{}', 'dup-key-2')",
        );
        await expectLater(
          db.customStatement(
            'INSERT INTO sync_queue_items (model_id, model_type, op, payload, '
            "idempotency_key) VALUES ('m2', 'T', 'create', '{}', 'dup-key-2')",
          ),
          throwsA(anything),
        );
      },
    );
  });
}
