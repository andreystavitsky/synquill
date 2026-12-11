/// Web-safe fallback for detecting SQLite readonly/busy errors without
/// importing `package:drift/native.dart`.
bool isSqliteReadOnlyError(Object error) {
  final msg = error.toString().toLowerCase();
  return msg.contains('sqlite_readonly') ||
      msg.contains('readonly database') ||
      msg.contains('attempt to write a readonly database');
}

/// Web-safe fallback for detecting SQLite busy/locked errors.
bool isSqliteBusyError(Object error) {
  final msg = error.toString().toLowerCase();
  return msg.contains('sqlite_busy') ||
      msg.contains('sqlite_locked') ||
      msg.contains('database is locked') ||
      msg.contains('database table is locked');
}
