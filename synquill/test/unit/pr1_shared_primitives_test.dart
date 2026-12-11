import 'dart:math' as math;

import 'package:drift/drift.dart' hide isNotNull, isNull;
import 'package:synquill/synquill.dart';
import 'package:synquill/src/core/date_time_utils.dart';
import 'package:synquill/src/core/sensitive_headers.dart';
import 'package:synquill/src/drift/drift_table_schema_helper.dart';
import 'package:test/test.dart';

class _EmptySchemaDb extends GeneratedDatabase {
  _EmptySchemaDb(super.e);

  @override
  int get schemaVersion => 1;

  @override
  Iterable<TableInfo<Table, dynamic>> get allTables => const [];
}

void main() {
  group('parseDriftDateTime', () {
    test('returns null for null, empty, and unparseable values', () {
      expect(parseDriftDateTime(null), isNull);
      expect(parseDriftDateTime(''), isNull);
      expect(parseDriftDateTime('   '), isNull);
      expect(parseDriftDateTime('not-a-date'), isNull);
      expect(parseDriftDateTime(Object()), isNull);
    });

    test('returns DateTime as-is', () {
      final now = DateTime.utc(2026, 5, 1, 12, 30, 0);
      expect(parseDriftDateTime(now), equals(now));
    });

    test('distinguishes Unix epoch seconds and milliseconds', () {
      const seconds = 1700000000; // 2023-11-14T22:13:20Z
      const millis = 1700000000000;
      final expected = DateTime.fromMillisecondsSinceEpoch(millis, isUtc: true);

      expect(parseDriftDateTime(seconds), equals(expected));
      expect(parseDriftDateTime(millis), equals(expected));
      expect(parseDriftDateTime('$seconds'), equals(expected));
      expect(parseDriftDateTime('$millis'), equals(expected));
    });

    test('parses ISO-8601 strings', () {
      const iso = '2026-06-15T08:00:00.000Z';
      expect(parseDriftDateTime(iso), equals(DateTime.utc(2026, 6, 15, 8)));
    });
  });

  group('sensitive_headers', () {
    test('stripSensitiveHeaders removes sensitive keys case-insensitively', () {
      expect(stripSensitiveHeaders(null), isNull);

      final stripped = stripSensitiveHeaders({
        'Authorization': 'Bearer secret',
        'X-API-Key': 'k123',
        'Cookie': 'sid=abc',
        'Accept': 'application/json',
        'X-Custom': 'keep-me',
      });

      expect(
        stripped,
        equals({'Accept': 'application/json', 'X-Custom': 'keep-me'}),
      );
    });

    test('redactHeadersForLog redacts sensitive values', () {
      expect(redactHeadersForLog(null), isNull);

      final redacted = redactHeadersForLog({
        'authorization': 'Bearer secret',
        'Set-Cookie': 'a=b',
        'Accept': 'application/json',
      });

      expect(
        redacted,
        equals({
          'authorization': '[REDACTED]',
          'Set-Cookie': '[REDACTED]',
          'Accept': 'application/json',
        }),
      );
    });
  });

  group('PaginationParams.page & FilterValue equality', () {
    test('PaginationParams.page returns 1 for invalid limit/offset', () {
      expect(const PaginationParams().page, equals(1));
      expect(const PaginationParams(limit: 0, offset: 10).page, equals(1));
      expect(const PaginationParams(limit: -5, offset: 10).page, equals(1));
      expect(const PaginationParams(limit: 10, offset: -1).page, equals(1));
      expect(const PaginationParams(limit: 10, offset: 0).page, equals(1));
      expect(const PaginationParams(limit: 10, offset: 20).page, equals(3));
    });

    test(
        'FilterValue equality is symmetric and ListValue hashCode is '
        'order-sensitive', () {
      const a = SingleValue<int>(1);
      const b = SingleValue<num>(1);
      expect(a == b, isFalse);
      expect(b == a, isFalse);

      const l1 = ListValue<String>(['a', 'b']);
      const l2 = ListValue<String>(['b', 'a']);
      expect(l1 == l2, isFalse);
      expect(l1.hashCode, isNot(equals(l2.hashCode)));

      const qp = QueryParams(pagination: PaginationParams(limit: 10));
      expect(qp.copyWith().pagination?.limit, equals(10));
      expect(qp.copyWith(clearPagination: true).pagination, isNull);
    });
  });

  group('QueryNormalizer.normalize', () {
    const nameField = FieldSelector<String?>('name', String);
    const ageField = FieldSelector<int?>('age', int);

    test('handles null queryParams', () {
      final result = QueryNormalizer.normalize(null);
      expect(result.filters, isEmpty);
      expect(result.sorts, isEmpty);
      expect(result.pagination, isNull);
      expect(result.isUnsatisfiable, isFalse);
    });

    test('validates pagination bounds', () {
      expect(
        () => QueryNormalizer.normalize(
          const QueryParams(pagination: PaginationParams(limit: 0)),
        ),
        throwsArgumentError,
      );
      expect(
        () => QueryNormalizer.normalize(
          const QueryParams(pagination: PaginationParams(offset: -1)),
        ),
        throwsArgumentError,
      );
      final valid = QueryNormalizer.normalize(
        const QueryParams(pagination: PaginationParams(limit: 10, offset: 0)),
      );
      expect(valid.pagination?.limit, equals(10));
    });

    test('canonicalizes equals(null) and notEquals(null)', () {
      final normalized = QueryNormalizer.normalize(
        QueryParams(filters: [
          nameField.equals(null),
          ageField.notEquals(null),
        ]),
      );

      expect(normalized.filters, hasLength(2));
      expect(normalized.filters[0].operator, equals(FilterOperator.isNull));
      expect(normalized.filters[0].value, isA<NoValue>());
      expect(normalized.filters[1].operator, equals(FilterOperator.isNotNull));
      expect(normalized.filters[1].value, isA<NoValue>());
    });

    test('rejects null in substring, range, and list filters', () {
      expect(
        () => QueryNormalizer.normalize(
          QueryParams(filters: [nameField.contains(null)]),
        ),
        throwsArgumentError,
      );
      expect(
        () => QueryNormalizer.normalize(
          QueryParams(filters: [ageField.greaterThan(null)]),
        ),
        throwsArgumentError,
      );
      expect(
        () => QueryNormalizer.normalize(
          QueryParams(filters: [nameField.inList(['a', null])]),
        ),
        throwsArgumentError,
      );
      expect(
        () => QueryNormalizer.normalize(
          QueryParams(filters: [nameField.notInList([null])]),
        ),
        throwsArgumentError,
      );
    });

    test('drops notInList([]) and marks inList([]) as unsatisfiable', () {
      final dropped = QueryNormalizer.normalize(
        QueryParams(filters: [nameField.notInList([])]),
      );
      expect(dropped.filters, isEmpty);
      expect(dropped.isUnsatisfiable, isFalse);

      final unsatisfiable = QueryNormalizer.normalize(
        QueryParams(filters: [nameField.inList([])]),
      );
      expect(unsatisfiable.filters, isEmpty);
      expect(unsatisfiable.isUnsatisfiable, isTrue);
    });
  });

  group('DriftTableSchemaHelper', () {
    late _EmptySchemaDb db;

    setUp(() async {
      db = _EmptySchemaDb(NativeDatabase.memory());
      await db.customStatement(
        'CREATE TABLE custom_items (id TEXT PRIMARY KEY, sync_status TEXT)',
      );
    });

    tearDown(() async {
      await db.close();
    });

    test('resolves table via sqlite_master fallback and returns null if absent',
        () async {
      final schema = await DriftTableSchemaHelper.resolveTable(
        db,
        'custom_items',
      );
      expect(schema, isNotNull);
      expect(schema!.tableName, equals('custom_items'));
      expect(schema.hasColumn('id'), isTrue);
      expect(schema.hasColumn('sync_status'), isTrue);
      expect(schema.hasColumn('nonexistent'), isFalse);

      final missing = await DriftTableSchemaHelper.resolveTable(
        db,
        'does_not_exist',
      );
      expect(missing, isNull);
    });

    test('requireTableAndColumns throws StateError when missing', () async {
      await expectLater(
        DriftTableSchemaHelper.requireTableAndColumns(
          db,
          'does_not_exist',
          ['id'],
        ),
        throwsStateError,
      );
      await expectLater(
        DriftTableSchemaHelper.requireTableAndColumns(
          db,
          'custom_items',
          ['missing_col'],
        ),
        throwsStateError,
      );
    });

    test('quoteIdentifier escapes embedded double quotes', () {
      expect(
        DriftTableSchemaHelper.quoteIdentifier('weird"name'),
        equals('"weird""name"'),
      );
    });
  });

  group('Exceptions & SyncDetails & RetryPolicy', () {
    test('const IdConflictException extends SynquillStorageException', () {
      const ex = IdConflictException(
        'conflict',
        temporaryId: 'tmp-1',
        proposedServerId: 'srv-1',
        modelType: 'Todo',
      );
      expect(ex, isA<SynquillStorageException>());
      expect(ex.message, equals('conflict'));

      final gone = ApiExceptionGone('gone');
      expect(gone.statusCode, equals(410));

      final notFound = ApiExceptionNotFound('not found');
      expect(notFound.statusCode, equals(404));
    });

    test('SyncDetails.fromSyncQueueTask decodes processing and timestamps', () {
      final processing = SyncDetails.fromSyncQueueTask({
        'status': 'processing',
        'next_retry_at': 1700000000,
        'attempt_count': 2,
        'op': 'update',
      });
      expect(processing.status, equals(SyncStatus.processing));
      expect(processing.hasPendingSync, isTrue);
      expect(
        processing.nextRetryAt,
        equals(DateTime.fromMillisecondsSinceEpoch(1700000000000, isUtc: true)),
      );
    });

    test('RetryPolicy.calculateBackoffDelay clamps attempts and bounds jitter',
        () {
      final zeroJitter = RetryPolicy.calculateBackoffDelay(
        attempt: 2,
        initialDelay: const Duration(seconds: 2),
        maxDelay: const Duration(minutes: 5),
        minDelay: const Duration(seconds: 1),
        backoffMultiplier: 2.0,
        jitterPercent: 0.0,
      );
      expect(zeroJitter, equals(const Duration(seconds: 8)));

      final hugeAttempt = RetryPolicy.calculateBackoffDelay(
        attempt: 9999,
        initialDelay: const Duration(seconds: 2),
        maxDelay: const Duration(minutes: 5),
        minDelay: const Duration(seconds: 1),
        backoffMultiplier: 2.0,
        jitterPercent: 0.2,
        random: math.Random(42),
      );
      expect(hugeAttempt, lessThanOrEqualTo(const Duration(minutes: 5)));
      expect(hugeAttempt, greaterThanOrEqualTo(const Duration(seconds: 1)));
    });

    test('RetryPolicy.isAuthenticationFailure and delete 404/410 discard', () {
      expect(
        RetryPolicy.isAuthenticationFailure(AuthenticationException('401')),
        isTrue,
      );
      expect(
        RetryPolicy.isAuthenticationFailure(
          ApiException('unauth', statusCode: 401),
        ),
        isTrue,
      );
      expect(
        RetryPolicy.isAuthenticationFailure(
          DioException(
            requestOptions: RequestOptions(path: '/test'),
            response: Response(
              requestOptions: RequestOptions(path: '/test'),
              statusCode: 401,
            ),
          ),
        ),
        isTrue,
      );
      expect(
        RetryPolicy.isAuthenticationFailure(
          ApiException('err', statusCode: 403),
        ),
        isFalse,
      );

      final delete404 = RetryPolicy.evaluate(
        ApiException('not found', statusCode: 404),
        operation: SyncOperation.delete,
      );
      expect(delete404.action, equals(RetryDecisionAction.discard));

      final deleteDio410 = RetryPolicy.evaluate(
        DioException(
          requestOptions: RequestOptions(path: '/items/1'),
          response: Response(
            requestOptions: RequestOptions(path: '/items/1'),
            statusCode: 410,
          ),
          type: DioExceptionType.badResponse,
        ),
        operation: SyncOperation.delete,
      );
      expect(deleteDio410.action, equals(RetryDecisionAction.discard));
    });
  });
}
