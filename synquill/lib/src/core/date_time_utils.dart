/// Utilities for decoding DateTime values stored by Drift/SQLite.
///
/// Drift may store timestamps as [DateTime], Unix epoch [int] (seconds or
/// milliseconds depending on configuration), or ISO-8601 [String].
library;

/// Threshold separating Unix epoch seconds from Unix epoch milliseconds.
///
/// `10^11` in seconds is year 5138; in milliseconds it is March 1973.
/// Any absolute integer timestamp `>= 100000000000` is treated as milliseconds,
/// and smaller values as seconds.
const int _epochMillisThreshold = 100000000000;

/// Parses a Drift/SQLite timestamp value into a [DateTime], or returns `null`
/// if [value] is `null` or cannot be decoded.
///
/// Supports:
/// - [DateTime]: returned as-is.
/// - [int]: values with `abs() >= 10^11` are decoded as UTC milliseconds since
///   epoch; smaller values are decoded as UTC seconds since epoch.
/// - [String]: parsed via [DateTime.tryParse] (trimmed); numeric strings are
///   also decoded as epoch integers.
DateTime? parseDriftDateTime(Object? value) {
  if (value == null) return null;
  if (value is DateTime) return value;
  if (value is int) {
    final millis = value.abs() >= _epochMillisThreshold ? value : value * 1000;
    return DateTime.fromMillisecondsSinceEpoch(millis, isUtc: true);
  }
  if (value is String) {
    final trimmed = value.trim();
    if (trimmed.isEmpty) return null;
    final asInt = int.tryParse(trimmed);
    if (asInt != null) {
      return parseDriftDateTime(asInt);
    }
    return DateTime.tryParse(trimmed);
  }
  return null;
}
