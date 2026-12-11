/// Canonical set of sensitive HTTP header names (lowercase) that must never
/// be persisted to SQLite or logged in plaintext.
const Set<String> sensitiveHeaderNames = {
  'authorization',
  'proxy-authorization',
  'cookie',
  'set-cookie',
  'x-api-key',
  'apikey',
  'x-auth-token',
  'x-access-token',
};

/// Returns a new map with all headers whose lowercase name is in
/// [sensitiveHeaderNames] removed.
///
/// Returns `null` when [headers] is `null`.
Map<String, String>? stripSensitiveHeaders(Map<String, String>? headers) {
  if (headers == null) return null;
  final result = <String, String>{};
  for (final entry in headers.entries) {
    if (!sensitiveHeaderNames.contains(entry.key.toLowerCase())) {
      result[entry.key] = entry.value;
    }
  }
  return result;
}

/// Returns a copy of [headers] suitable for logging, replacing values of
/// sensitive headers (matching [sensitiveHeaderNames], case-insensitive) with
/// `'[REDACTED]'`.
///
/// Returns `null` when [headers] is `null`.
Map<String, dynamic>? redactHeadersForLog(Map<String, dynamic>? headers) {
  if (headers == null) return null;
  final result = <String, dynamic>{};
  for (final entry in headers.entries) {
    if (sensitiveHeaderNames.contains(entry.key.toLowerCase())) {
      result[entry.key] = '[REDACTED]';
    } else {
      result[entry.key] = entry.value;
    }
  }
  return result;
}
