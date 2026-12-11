import 'dart:math' as math;

import 'package:drift/drift.dart';
import 'package:logging/logging.dart';

import 'package:synquill/src/drift/sqlite_error_helper_stub.dart'
    if (dart.library.io) 'package:synquill/src/drift/sqlite_error_helper_io.dart';

/// Idempotent schema migration helper for Synquill internal tables and
/// generated user-table indexes.
class SynquillMigrations {
  const SynquillMigrations._();

  static final Logger _log = Logger('SynquillMigrations');
  static final RegExp _createIndexTablePattern = RegExp(
    r'\bON\s+(?:"([^"]+)"|([A-Za-z_][A-Za-z0-9_]*))\s*\(',
    caseSensitive: false,
  );

  /// Migrates Synquill internal tables (`sync_queue_items`) to the D1 schema
  /// and applies any generated [indexStatements] whose target tables exist.
  ///
  /// Safe to call repeatedly (idempotent), safe on read-only databases (logs a
  /// warning and returns without throwing), and safe across concurrent
  /// isolates (`PRAGMA busy_timeout`, `BEGIN IMMEDIATE` with bounded retry).
  static Future<void> migrateInternalTables(
    GeneratedDatabase db, {
    List<String> indexStatements = const [],
  }) async {
    try {
      if (await _isReadOnly(db)) {
        _log.warning(
          'Database is in read-only mode (PRAGMA query_only); skipping '
          'Synquill internal table migration.',
        );
        return;
      }

      await _ensureBusyTimeout(db);

      await db.exclusively(() async {
        final began = await _beginImmediateWithRetry(db);
        if (!began) return;

        var committed = false;
        try {
          await _migrateSyncQueueTableInsideTx(db);
          await db.customStatement('COMMIT');
          committed = true;
        } finally {
          if (!committed) {
            try {
              await db.customStatement('ROLLBACK');
            } catch (_) {
              // Ignore rollback errors if transaction was already aborted.
            }
          }
        }
      });

      // Execute user-table index statements separately after commit so a
      // missing user table can never roll back the sync_queue_items migration.
      await _applyUserIndexStatements(db, indexStatements);
    } catch (e, st) {
      if (isSqliteReadOnlyError(e)) {
        _log.warning(
          'Database is read-only (SQLITE_READONLY); skipping Synquill '
          'internal table migration.',
          e,
          st,
        );
        return;
      }
      rethrow;
    }
  }

  static Future<bool> _isReadOnly(GeneratedDatabase db) async {
    try {
      final rows = await db.customSelect('PRAGMA query_only').get();
      if (rows.isEmpty) return false;
      final value = rows.first.data.values.first;
      return value == 1 || value == true || value == '1';
    } catch (_) {
      return false;
    }
  }

  static Future<void> _ensureBusyTimeout(GeneratedDatabase db) async {
    try {
      final rows = await db.customSelect('PRAGMA busy_timeout').get();
      final current = rows.isNotEmpty ? rows.first.data.values.first : 0;
      if (current == 0 || current == null) {
        await db.customStatement('PRAGMA busy_timeout = 5000');
      }
    } catch (_) {
      // Best-effort; some custom/web executors may not support busy_timeout.
    }
  }

  static Future<bool> _beginImmediateWithRetry(GeneratedDatabase db) async {
    const maxAttempts = 5;
    final rng = math.Random();
    for (var attempt = 0; attempt < maxAttempts; attempt++) {
      try {
        await db.customStatement('BEGIN IMMEDIATE');
        return true;
      } catch (e) {
        if (isSqliteReadOnlyError(e)) {
          _log.warning(
            'Database is read-only during BEGIN IMMEDIATE; skipping migration.',
          );
          return false;
        }
        if (isSqliteBusyError(e) && attempt < maxAttempts - 1) {
          final delayMs = 25 * (1 << attempt) + rng.nextInt(30);
          await Future<void>.delayed(Duration(milliseconds: delayMs));
          continue;
        }
        rethrow;
      }
    }
    return false;
  }

  static Future<void> _migrateSyncQueueTableInsideTx(
    GeneratedDatabase db,
  ) async {
    final tableRows = await db.customSelect(
      'SELECT name FROM sqlite_master '
      "WHERE type = 'table' AND name = 'sync_queue_items'",
    ).get();
    if (tableRows.isEmpty) {
      return;
    }

    // Double-checked locking inside BEGIN IMMEDIATE.
    final colRows =
        await db.customSelect("PRAGMA table_info('sync_queue_items')").get();
    final cols = colRows.map((r) => r.read<String>('name')).toSet();

    final indexRows =
        await db.customSelect("PRAGMA index_list('sync_queue_items')").get();

    final hasLeaseCol = cols.contains('lease_expires_at');
    final hasRevisionCol = cols.contains('revision');
    final hasActiveOpIdx = indexRows.any(
      (r) =>
          r.read<String>('name') == 'idx_sync_queue_active_op' &&
          r.read<int>('partial') == 1,
    );
    final hasTempIdIdx = indexRows.any(
      (r) =>
          r.read<String>('name') == 'idx_temporary_client_id' &&
          r.read<int>('partial') == 1,
    );

    // Check if an auto-index from obsolete UNIQUE(model_id, op) exists.
    // Ignore valid UNIQUE(idempotency_key) auto-indexes.
    var hasObsoleteModelIdOpUnique = false;
    for (final row in indexRows) {
      if (row.read<String>('origin') != 'u') continue;
      final idxName = row.read<String>('name').replaceAll("'", "''");
      final infoRows =
          await db.customSelect("PRAGMA index_info('$idxName')").get();
      final idxCols = infoRows.map((r) => r.read<String>('name')).toSet();
      if (idxCols.length == 2 &&
          idxCols.contains('model_id') &&
          idxCols.contains('op')) {
        hasObsoleteModelIdOpUnique = true;
        break;
      }
    }

    if (hasLeaseCol &&
        hasRevisionCol &&
        hasActiveOpIdx &&
        hasTempIdIdx &&
        !hasObsoleteModelIdOpUnique) {
      return;
    }

    // Normalize legacy status and id_negotiation_status values before dedup.
    await db.customStatement(
      'UPDATE sync_queue_items '
      "SET id_negotiation_status = 'completed' "
      "WHERE id_negotiation_status = 'complete'",
    );
    await db.customStatement(
      'UPDATE sync_queue_items '
      "SET status = 'pending' "
      "WHERE status = 'synced'",
    );

    // Deduplicate non-'dead' rows by (model_type, model_id, op), keeping
    // the newest row (MAX(id)).
    await db.customStatement('''
      DELETE FROM sync_queue_items
      WHERE status != 'dead'
        AND id NOT IN (
          SELECT MAX(id)
          FROM sync_queue_items
          WHERE status != 'dead'
          GROUP BY model_type, model_id, op
        )
    ''');

    // Deduplicate non-'dead' rows by temporary_client_id, keeping MAX(id).
    await db.customStatement('''
      DELETE FROM sync_queue_items
      WHERE status != 'dead'
        AND temporary_client_id IS NOT NULL
        AND id NOT IN (
          SELECT MAX(id)
          FROM sync_queue_items
          WHERE status != 'dead' AND temporary_client_id IS NOT NULL
          GROUP BY temporary_client_id
        )
    ''');

    // Atomic rebuild of sync_queue_items with D1 schema.
    await db.customStatement('DROP TABLE IF EXISTS sync_queue_items_new');
    await db.customStatement('''
      CREATE TABLE sync_queue_items_new (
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
        idempotency_key TEXT UNIQUE,
        temporary_client_id TEXT,
        id_negotiation_status TEXT NOT NULL DEFAULT 'completed',
        status TEXT NOT NULL DEFAULT 'pending',
        lease_expires_at INTEGER,
        revision INTEGER NOT NULL DEFAULT 1
      )
    ''');

    final leaseExpr = hasLeaseCol ? 'lease_expires_at' : 'NULL';
    final revisionExpr = hasRevisionCol ? 'COALESCE(revision, 1)' : '1';
    final headersExpr = cols.contains('headers') ? 'headers' : 'NULL';
    final extraExpr = cols.contains('extra') ? 'extra' : 'NULL';
    final idempotencyExpr =
        cols.contains('idempotency_key') ? 'idempotency_key' : 'NULL';
    final tempIdExpr =
        cols.contains('temporary_client_id') ? 'temporary_client_id' : 'NULL';
    final idNegExpr = cols.contains('id_negotiation_status')
        ? "COALESCE(id_negotiation_status, 'completed')"
        : "'completed'";
    final statusExpr =
        cols.contains('status') ? "COALESCE(status, 'pending')" : "'pending'";

    await db.customStatement('''
      INSERT INTO sync_queue_items_new (
        id, model_type, model_id, payload, op, attempt_count, last_error,
        next_retry_at, created_at, headers, extra, idempotency_key,
        temporary_client_id, id_negotiation_status, status,
        lease_expires_at, revision
      )
      SELECT
        id, model_type, model_id, payload, op, attempt_count, last_error,
        next_retry_at, created_at, $headersExpr, $extraExpr, $idempotencyExpr,
        $tempIdExpr, $idNegExpr, $statusExpr,
        $leaseExpr, $revisionExpr
      FROM sync_queue_items
    ''');

    await db.customStatement('DROP TABLE sync_queue_items');
    await db.customStatement(
      'ALTER TABLE sync_queue_items_new RENAME TO sync_queue_items',
    );

    await db.customStatement(
      'CREATE UNIQUE INDEX IF NOT EXISTS idx_sync_queue_active_op '
      'ON sync_queue_items (model_type, model_id, op) '
      "WHERE status != 'dead'",
    );
    await db.customStatement(
      'CREATE UNIQUE INDEX IF NOT EXISTS idx_temporary_client_id '
      'ON sync_queue_items (temporary_client_id) '
      "WHERE temporary_client_id IS NOT NULL AND status != 'dead'",
    );
    await db.customStatement(
      'CREATE INDEX IF NOT EXISTS idx_model_id '
      'ON sync_queue_items (model_id)',
    );
    await db.customStatement(
      'CREATE INDEX IF NOT EXISTS idx_model_type '
      'ON sync_queue_items (model_type)',
    );
    await db.customStatement(
      'CREATE INDEX IF NOT EXISTS idx_operation '
      'ON sync_queue_items (op)',
    );
    await db.customStatement(
      'CREATE INDEX IF NOT EXISTS idx_status '
      'ON sync_queue_items (status)',
    );
    await db.customStatement(
      'CREATE INDEX IF NOT EXISTS idx_next_retry_at '
      'ON sync_queue_items (next_retry_at)',
    );
    await db.customStatement(
      'CREATE INDEX IF NOT EXISTS idx_created_at '
      'ON sync_queue_items (created_at)',
    );
    await db.customStatement(
      'CREATE INDEX IF NOT EXISTS idx_id_negotiation_status '
      'ON sync_queue_items (id_negotiation_status)',
    );
  }

  static Future<void> _applyUserIndexStatements(
    GeneratedDatabase db,
    List<String> indexStatements,
  ) async {
    if (indexStatements.isEmpty) return;

    final existingTablesRows = await db.customSelect(
      "SELECT name FROM sqlite_master WHERE type = 'table'",
    ).get();
    final existingTables =
        existingTablesRows.map((r) => r.read<String>('name')).toSet();

    for (final stmt in indexStatements) {
      final trimmed = stmt.trim();
      if (trimmed.isEmpty) continue;
      final match = _createIndexTablePattern.firstMatch(trimmed);
      final targetTable = match?.group(1) ?? match?.group(2);
      if (targetTable != null && !existingTables.contains(targetTable)) {
        _log.fine(
          'Skipping index statement because table "$targetTable" does not '
          'exist yet.',
        );
        continue;
      }
      await db.customStatement(trimmed);
    }
  }
}
