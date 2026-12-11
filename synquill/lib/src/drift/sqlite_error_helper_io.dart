import 'package:drift/native.dart';

/// Detects SQLite read-only errors (`SQLITE_READONLY` = 8,
/// `SQLITE_READONLY_DBMOVED` = 1032) on VM/IO platforms.
bool isSqliteReadOnlyError(Object error) {
  if (error is SqliteException) {
    return error.resultCode == 8 || error.extendedResultCode == 1032;
  }
  final msg = error.toString().toLowerCase();
  return msg.contains('sqlite_readonly') ||
      msg.contains('readonly database') ||
      msg.contains('attempt to write a readonly database');
}

/// Detects SQLite busy/locked errors (`SQLITE_BUSY` = 5, `SQLITE_LOCKED` = 6)
/// on VM/IO platforms.
bool isSqliteBusyError(Object error) {
  if (error is SqliteException) {
    return error.resultCode == 5 || error.resultCode == 6;
  }
  final msg = error.toString().toLowerCase();
  return msg.contains('sqlite_busy') ||
      msg.contains('sqlite_locked') ||
      msg.contains('database is locked') ||
      msg.contains('database table is locked');
}
