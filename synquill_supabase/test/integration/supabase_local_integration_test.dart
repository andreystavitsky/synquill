@TestOn('vm')
library;

/// End-to-end integration tests against a **local** Supabase stack.
///
/// The suite is opt-in: it is skipped unless `SYNQUILL_SUPABASE_ANON_KEY` and
/// `SYNQUILL_SUPABASE_SERVICE_ROLE_KEY` are exported in the environment.
/// `SYNQUILL_SUPABASE_URL` defaults to the local gateway
/// (`http://127.0.0.1:54321`). See `supabase/README.md` next to the schema for
/// the exact `supabase start` / schema / environment commands.
///
/// Everything runs against real Postgres, PostgREST, GoTrue and Realtime, so
/// this file intentionally avoids mocks: RLS decisions, `ON CONFLICT`
/// behaviour, PostgREST error codes (`PGRST*`, SQLSTATE) and WebSocket
/// delivery are all produced by the stack itself.
import 'dart:async';
import 'dart:io';

import 'package:supabase/supabase.dart' hide SortDirection;
import 'package:synquill/synquill_contracts.dart';
import 'package:synquill_supabase/synquill_supabase.dart';
import 'package:test/test.dart';

// ---------------------------------------------------------------------------
// Opt-in configuration
// ---------------------------------------------------------------------------

const String _urlVariable = 'SYNQUILL_SUPABASE_URL';
const String _anonKeyVariable = 'SYNQUILL_SUPABASE_ANON_KEY';
const String _serviceRoleKeyVariable = 'SYNQUILL_SUPABASE_SERVICE_ROLE_KEY';

const String _defaultLocalUrl = 'http://127.0.0.1:54321';
const String _testPassword = 'synquill-integration-password';

final Map<String, String> _environment = Platform.environment;
final String _supabaseUrl = _environment[_urlVariable] ?? _defaultLocalUrl;
final String? _anonKey = _environment[_anonKeyVariable];
final String? _serviceRoleKey = _environment[_serviceRoleKeyVariable];

/// Whether [_supabaseUrl] points at a loopback host.
///
/// The suite creates and deletes auth users and rows, so it refuses to run
/// against a remote/shared project by accident.
bool get _isLoopbackEndpoint {
  final host = Uri.tryParse(_supabaseUrl)?.host;
  return host == '127.0.0.1' || host == 'localhost' || host == '::1';
}

String? _skipReason() {
  final anonKey = _anonKey;
  final serviceRoleKey = _serviceRoleKey;
  final missingKeys = <String>[
    if (anonKey == null || anonKey.isEmpty) _anonKeyVariable,
    if (serviceRoleKey == null || serviceRoleKey.isEmpty)
      _serviceRoleKeyVariable,
  ];
  if (missingKeys.isNotEmpty) {
    return 'Local Supabase integration tests are opt-in. Missing '
        '${missingKeys.join(' and ')}. Start a local stack with '
        '`supabase start`, apply test/integration/supabase/schema.sql and '
        'export the anon key, the service-role key (and optionally '
        '$_urlVariable). See test/integration/supabase/README.md.';
  }
  if (!_isLoopbackEndpoint) {
    return 'This suite creates and deletes auth users and rows, so it only '
        'runs against a loopback Supabase endpoint. $_urlVariable points at '
        '"$_supabaseUrl"; use http://127.0.0.1:54321 from `supabase start`.';
  }
  return null;
}

// ---------------------------------------------------------------------------
// Fixture models
//
// Every model mirrors a Synquill model: `toJson()` carries both the remote
// columns and the local-only sync metadata (`syncStatus`, `lastSyncedAt`,
// `createdAt`, `updatedAt`). The adapter must strip the local metadata from
// every write payload, otherwise PostgREST answers `PGRST204` for the
// `sync_status` / `last_synced_at` columns, which do not exist.
// ---------------------------------------------------------------------------

/// Local-only metadata shared by every fixture model.
///
/// Both spellings are emitted on purpose: the adapter's default exclusion set
/// must cover the camelCase and the snake_case variants.
Map<String, dynamic> _localMetadataJson({
  required SyncStatus? syncStatus,
  required DateTime? lastSyncedAt,
  required DateTime? createdAt,
  required DateTime? updatedAt,
}) {
  return <String, dynamic>{
    'syncStatus': syncStatus?.name,
    'lastSyncedAt': lastSyncedAt?.toIso8601String(),
    'createdAt': createdAt?.toIso8601String(),
    'updatedAt': updatedAt?.toIso8601String(),
    'sync_status': syncStatus?.name,
    'last_synced_at': lastSyncedAt?.toIso8601String(),
    'created_at': createdAt?.toIso8601String(),
    'updated_at': updatedAt?.toIso8601String(),
  };
}

DateTime? _parseTimestamp(Object? value) {
  if (value is! String || value.isEmpty) return null;
  return DateTime.tryParse(value);
}

/// Row of `public.synquill_items` (owner-scoped RLS, FK, unique code, check).
class ItemModel extends SynquillDataModel<ItemModel> {
  ItemModel({
    required this.id,
    required this.ownerId,
    this.parentId,
    this.code,
    required this.title,
    required this.priority,
    SyncStatus? syncStatus,
    DateTime? lastSyncedAt,
    DateTime? createdAt,
    DateTime? updatedAt,
  }) {
    this.syncStatus = syncStatus;
    this.lastSyncedAt = lastSyncedAt;
    this.createdAt = createdAt;
    this.updatedAt = updatedAt;
  }

  factory ItemModel.fromJsonData(Map<String, dynamic> json) {
    final id = json['id'];
    final ownerId = json['owner_id'];
    final title = json['title'];
    final priority = json['priority'];
    if (id is! String ||
        ownerId is! String ||
        title is! String ||
        priority is! num) {
      throw ArgumentError('Invalid ItemModel JSON: $json');
    }
    return ItemModel(
      id: id,
      ownerId: ownerId,
      parentId: json['parent_id'] as String?,
      code: json['code'] as String?,
      title: title,
      priority: priority.toInt(),
      createdAt: _parseTimestamp(json['created_at']),
      updatedAt: _parseTimestamp(json['updated_at']),
    );
  }

  @override
  final String id;

  final String ownerId;
  final String? parentId;
  final String? code;
  final String title;
  final int priority;

  @override
  ItemModel fromJson(Map<String, dynamic> json) => ItemModel.fromJsonData(json);

  @override
  Map<String, dynamic> toJson() => <String, dynamic>{
    'id': id,
    'owner_id': ownerId,
    'parent_id': parentId,
    'code': code,
    'title': title,
    'priority': priority,
    ..._localMetadataJson(
      syncStatus: syncStatus,
      lastSyncedAt: lastSyncedAt,
      createdAt: createdAt,
      updatedAt: updatedAt,
    ),
  };

  @override
  String toString() => 'ItemModel(id: $id, title: $title, priority: $priority)';
}

/// Row of `public.synquill_append_only` (RLS: SELECT + INSERT only).
class AppendOnlyModel extends SynquillDataModel<AppendOnlyModel> {
  AppendOnlyModel({
    required this.id,
    required this.ownerId,
    required this.body,
    SyncStatus? syncStatus,
    DateTime? lastSyncedAt,
    DateTime? createdAt,
    DateTime? updatedAt,
  }) {
    this.syncStatus = syncStatus;
    this.lastSyncedAt = lastSyncedAt;
    this.createdAt = createdAt;
    this.updatedAt = updatedAt;
  }

  factory AppendOnlyModel.fromJsonData(Map<String, dynamic> json) {
    final id = json['id'];
    final ownerId = json['owner_id'];
    final body = json['body'];
    if (id is! String || ownerId is! String || body is! String) {
      throw ArgumentError('Invalid AppendOnlyModel JSON: $json');
    }
    return AppendOnlyModel(id: id, ownerId: ownerId, body: body);
  }

  @override
  final String id;

  final String ownerId;
  final String body;

  @override
  AppendOnlyModel fromJson(Map<String, dynamic> json) =>
      AppendOnlyModel.fromJsonData(json);

  @override
  Map<String, dynamic> toJson() => <String, dynamic>{
    'id': id,
    'owner_id': ownerId,
    'body': body,
    ..._localMetadataJson(
      syncStatus: syncStatus,
      lastSyncedAt: lastSyncedAt,
      createdAt: createdAt,
      updatedAt: updatedAt,
    ),
  };

  @override
  String toString() => 'AppendOnlyModel(id: $id, body: $body)';
}

/// Row of `public.synquill_shared_items` (readable by every authenticated
/// user, writable only by the owner).
class SharedItemModel extends SynquillDataModel<SharedItemModel> {
  SharedItemModel({
    required this.id,
    required this.ownerId,
    required this.title,
    SyncStatus? syncStatus,
    DateTime? lastSyncedAt,
    DateTime? createdAt,
    DateTime? updatedAt,
  }) {
    this.syncStatus = syncStatus;
    this.lastSyncedAt = lastSyncedAt;
    this.createdAt = createdAt;
    this.updatedAt = updatedAt;
  }

  factory SharedItemModel.fromJsonData(Map<String, dynamic> json) {
    final id = json['id'];
    final ownerId = json['owner_id'];
    final title = json['title'];
    if (id is! String || ownerId is! String || title is! String) {
      throw ArgumentError('Invalid SharedItemModel JSON: $json');
    }
    return SharedItemModel(id: id, ownerId: ownerId, title: title);
  }

  @override
  final String id;

  final String ownerId;
  final String title;

  @override
  SharedItemModel fromJson(Map<String, dynamic> json) =>
      SharedItemModel.fromJsonData(json);

  @override
  Map<String, dynamic> toJson() => <String, dynamic>{
    'id': id,
    'owner_id': ownerId,
    'title': title,
    ..._localMetadataJson(
      syncStatus: syncStatus,
      lastSyncedAt: lastSyncedAt,
      createdAt: createdAt,
      updatedAt: updatedAt,
    ),
  };

  @override
  String toString() => 'SharedItemModel(id: $id, title: $title)';
}

// ---------------------------------------------------------------------------
// Fixture adapters
// ---------------------------------------------------------------------------

/// Default adapter for `public.synquill_items`.
///
/// The overrides make it usable for the configuration-error scenarios too:
/// point it at a missing table (`tableOverride`) or select a missing column
/// (`selectColumnsOverride`).
class ItemsAdapter extends SupabaseApiAdapter<ItemModel> {
  ItemsAdapter(
    this.supabaseClient, {
    String? tableOverride,
    String? selectColumnsOverride,
  }) : _tableOverride = tableOverride,
       _selectColumnsOverride = selectColumnsOverride;

  @override
  final SupabaseClient supabaseClient;

  final String? _tableOverride;
  final String? _selectColumnsOverride;

  @override
  String get tableName => _tableOverride ?? 'synquill_items';

  @override
  String get selectColumns => _selectColumnsOverride ?? '*';

  @override
  ItemModel fromJson(Map<String, dynamic> json) => ItemModel.fromJsonData(json);

  @override
  Map<String, dynamic> toJson(ItemModel model) => model.toJson();
}

/// Adapter that sends a string for the integer `priority` column so Postgres
/// raises `22P02` (invalid input syntax for type integer).
class InvalidPriorityAdapter extends ItemsAdapter {
  InvalidPriorityAdapter(super.supabaseClient);

  @override
  Map<String, dynamic> toSupabaseInsertJson(ItemModel model) {
    return <String, dynamic>{
      ...super.toSupabaseInsertJson(model),
      'priority': 'not-an-integer',
    };
  }
}

/// Adapter for the append-only table (`SELECT` + `INSERT` RLS only).
class AppendOnlyAdapter extends SupabaseApiAdapter<AppendOnlyModel> {
  AppendOnlyAdapter(this.supabaseClient);

  @override
  final SupabaseClient supabaseClient;

  @override
  String get tableName => 'synquill_append_only';

  @override
  bool get isAppendOnly => true;

  @override
  AppendOnlyModel fromJson(Map<String, dynamic> json) =>
      AppendOnlyModel.fromJsonData(json);

  @override
  Map<String, dynamic> toJson(AppendOnlyModel model) => model.toJson();
}

/// Adapter for the shared table (read for everyone, write for the owner).
class SharedItemsAdapter extends SupabaseApiAdapter<SharedItemModel> {
  SharedItemsAdapter(this.supabaseClient);

  @override
  final SupabaseClient supabaseClient;

  @override
  String get tableName => 'synquill_shared_items';

  @override
  SharedItemModel fromJson(Map<String, dynamic> json) =>
      SharedItemModel.fromJsonData(json);

  @override
  Map<String, dynamic> toJson(SharedItemModel model) => model.toJson();
}

// ---------------------------------------------------------------------------
// Field selectors used by the query scenarios
// ---------------------------------------------------------------------------

const FieldSelector<String> _idField = FieldSelector<String>('id', String);
const FieldSelector<String> _codeField = FieldSelector<String>('code', String);
const FieldSelector<String> _titleField = FieldSelector<String>(
  'title',
  String,
);
const FieldSelector<int> _priorityField = FieldSelector<int>('priority', int);

// ---------------------------------------------------------------------------
// Shared state
// ---------------------------------------------------------------------------

/// Service-role client, created in `setUpAll` and released in `tearDownAll`.
///
/// It is nullable on purpose: a lazily-initialised top-level `final` would
/// evaluate `_serviceRoleKey!` the first time it is touched, which couples the
/// suite to the environment even on the skip path.
SupabaseClient? _adminClientInstance;

/// The service-role client, available between `setUpAll` and `tearDownAll`.
SupabaseClient get _adminClient {
  final client = _adminClientInstance;
  if (client == null) {
    throw StateError(
      '_adminClient is only available between setUpAll and tearDownAll.',
    );
  }
  return client;
}

late final SupabaseClient _clientA;
late final SupabaseClient _clientB;

late final ItemsAdapter _itemsA;
late final ItemsAdapter _itemsB;
late final AppendOnlyAdapter _appendOnlyA;
late final SharedItemsAdapter _sharedA;
late final SharedItemsAdapter _sharedB;

String _runId = '';
String? _userAId;
String? _userBId;

String _emailFor(String role) => 'synquill-$role-$_runId@example.test';

// ---------------------------------------------------------------------------
// Assertions
// ---------------------------------------------------------------------------

Future<void> _expectThrows<T extends Object>(
  Future<Object?> Function() action, {
  String? reason,
}) async {
  await expectLater(
    Future<Object?>.sync(action),
    throwsA(isA<T>()),
    reason: reason,
  );
}

/// Asserts a configuration error was mapped to `ApiException(statusCode: 400)`
/// and specifically **not** to `ApiExceptionNotFound`.
Future<void> _expectApiException400(Future<Object?> future) async {
  await expectLater(
    future,
    throwsA(
      isA<ApiException>()
          .having((error) => error.statusCode, 'statusCode', 400)
          .having(
            (error) => error is ApiExceptionNotFound,
            'is ApiExceptionNotFound',
            isFalse,
          ),
    ),
  );
}

List<String> _sortedIds(Iterable<ItemModel> items) =>
    items.map((item) => item.id).toList()..sort();

// ---------------------------------------------------------------------------
// Harness helpers
// ---------------------------------------------------------------------------

Future<String> _createUser(String role) async {
  final response = await _adminClient.auth.admin.createUser(
    AdminUserAttributes(
      email: _emailFor(role),
      password: _testPassword,
      emailConfirm: true,
    ),
  );
  final userId = response.user?.id;
  if (userId == null) {
    throw StateError('The Admin API did not return an id for $role.');
  }
  return userId;
}

Future<SupabaseClient> _signIn(String role) async {
  final client = SupabaseClient(_supabaseUrl, _anonKey!);
  try {
    final response = await client.auth.signInWithPassword(
      email: _emailFor(role),
      password: _testPassword,
    );
    final accessToken = response.session?.accessToken;
    if (accessToken == null) {
      throw StateError('Sign-in for $role did not return a session.');
    }
    // SupabaseClient forwards the session to Realtime asynchronously through
    // its auth-state listener; setting the token explicitly removes the race
    // with the first channel join.
    await client.realtime.setAuth(accessToken);
    return client;
  } catch (_) {
    await client.dispose();
    rethrow;
  }
}

/// Deletes the fixture rows created by **this** test run, through the
/// service-role client (which bypasses RLS).
///
/// Every fixture id is prefixed with the per-run [_runId], and the DELETE is
/// filtered on that prefix on purpose: even if `SYNQUILL_SUPABASE_URL` points
/// at a database with other data, this suite never removes a row it did not
/// create.
Future<void> _deleteFixtureRows() async {
  if (_runId.isEmpty) {
    throw StateError(
      'Refusing to clean up before the per-run id was initialised.',
    );
  }
  final pattern = '$_runId-%';

  // Children first: `synquill_items.parent_id` references `synquill_parents`.
  const tables = <String>[
    'synquill_items',
    'synquill_append_only',
    'synquill_shared_items',
    'synquill_parents',
  ];
  for (final table in tables) {
    await _adminClient.from(table).delete().like('id', pattern);
  }
}

/// Reads a row through the service-role client, bypassing RLS.
Future<Map<String, dynamic>> _adminRow(String table, String id) async {
  final rows = await _adminClient.from(table).select().eq('id', id);
  expect(
    rows,
    hasLength(1),
    reason: 'expected exactly one $table row with id "$id"',
  );
  return rows.single;
}

/// Polls [predicate] until it returns `true` or [timeout] elapses.
Future<void> _waitFor(
  bool Function() predicate, {
  required String description,
  List<Object>? subscriptionErrors,
  Duration timeout = const Duration(seconds: 20),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (DateTime.now().isBefore(deadline)) {
    final errors = subscriptionErrors;
    if (errors != null && errors.isNotEmpty) {
      fail(
        'Realtime subscription failed while waiting for $description: '
        '${errors.first}',
      );
    }
    if (predicate()) return;
    await Future<void>.delayed(const Duration(milliseconds: 100));
  }
  fail('Timed out waiting for $description.');
}

/// Polls [events] until an event of [type] for [id] arrives.
Future<RealtimeEvent<ItemModel>> _waitForEvent(
  List<RealtimeEvent<ItemModel>> events,
  RealtimeEventType type,
  String id, {
  List<Object>? subscriptionErrors,
}) async {
  final deadline = DateTime.now().add(const Duration(seconds: 20));
  while (DateTime.now().isBefore(deadline)) {
    final errors = subscriptionErrors;
    if (errors != null && errors.isNotEmpty) {
      fail(
        'Realtime subscription failed before ${type.name} arrived: '
        '${errors.first}',
      );
    }
    for (final event in events) {
      if (event.type == type && event.id == id) return event;
    }
    await Future<void>.delayed(const Duration(milliseconds: 100));
  }
  fail(
    'Timed out waiting for a ${type.name} realtime event for "$id". '
    'Received: '
    '${events.map((event) => '${event.type.name}:${event.id}').join(', ')}',
  );
}

// ---------------------------------------------------------------------------
// Suite
// ---------------------------------------------------------------------------

void main() {
  group('local Supabase integration', () {
    setUpAll(() async {
      _runId = DateTime.now().toUtc().microsecondsSinceEpoch.toString();

      _adminClientInstance = SupabaseClient(_supabaseUrl, _serviceRoleKey!);

      _userAId = await _createUser('user-a');
      _userBId = await _createUser('user-b');

      _clientA = await _signIn('user-a');
      _clientB = await _signIn('user-b');

      _itemsA = ItemsAdapter(_clientA);
      _itemsB = ItemsAdapter(_clientB);
      _appendOnlyA = AppendOnlyAdapter(_clientA);
      _sharedA = SharedItemsAdapter(_clientA);
      _sharedB = SharedItemsAdapter(_clientB);
    });

    tearDownAll(() async {
      final failures = <String>[];

      Future<void> attempt(
        String label,
        FutureOr<void> Function() action,
      ) async {
        try {
          await action();
        } catch (error) {
          failures.add('$label: $error');
        }
      }

      // Closing the adapters first tears down the realtime channels, so the
      // delete statements below do not produce WebSocket traffic.
      await attempt('dispose items A', () => _itemsA.dispose());
      await attempt('dispose items B', () => _itemsB.dispose());
      await attempt('dispose append-only', () => _appendOnlyA.dispose());
      await attempt('dispose shared A', () => _sharedA.dispose());
      await attempt('dispose shared B', () => _sharedB.dispose());

      await attempt('delete fixture rows', _deleteFixtureRows);

      final userAId = _userAId;
      if (userAId != null) {
        await attempt(
          'delete user A',
          () => _adminClient.auth.admin.deleteUser(userAId),
        );
      }
      final userBId = _userBId;
      if (userBId != null) {
        await attempt(
          'delete user B',
          () => _adminClient.auth.admin.deleteUser(userBId),
        );
      }

      await attempt('dispose client A', () => _clientA.dispose());
      await attempt('dispose client B', () => _clientB.dispose());
      await attempt('dispose admin client', () async {
        final adminClient = _adminClientInstance;
        _adminClientInstance = null;
        if (adminClient != null) {
          await adminClient.dispose();
        }
      });

      if (failures.isNotEmpty) {
        stderr.writeln(
          'Local Supabase integration cleanup warnings '
          '(harmless if the stack was already stopped):',
        );
        for (final failure in failures) {
          stderr.writeln('  - $failure');
        }
      }
    });

    setUp(() async {
      await _deleteFixtureRows();
    });

    // -----------------------------------------------------------------
    // Scenario 1
    // -----------------------------------------------------------------
    group('scenario 1 – CRUD with local metadata', () {
      test('creates, reads, updates, replaces and deletes a row', () async {
        final id = '$_runId-crud';
        final now = DateTime.now().toUtc();
        final model = ItemModel(
          id: id,
          ownerId: _userAId!,
          code: 'CRUD-$_runId',
          title: 'created',
          priority: 3,
          syncStatus: SyncStatus.pending,
          lastSyncedAt: now,
          createdAt: now,
          updatedAt: now,
        );

        // `Accept`, `Content-Type` and `Prefer` are SDK-managed: the transport
        // must drop them instead of letting them clash with `.select()` and
        // `return=representation`.
        //
        // The values below are deliberately lowercase and *conflict* with what
        // the SDK sends, so a successful round-trip proves on live PostgREST
        // that they were dropped: a leaked `prefer: return=minimal` would come
        // back without a representation, and a leaked `accept: text/plain`
        // would come back as non-JSON and fail to decode.
        const headers = <String, String>{
          'accept': 'text/plain',
          'content-type': 'text/plain',
          'prefer': 'return=minimal',
          'X-Synquill-Integration': 'crud',
        };

        final created = await _itemsA.createOne(model, headers: headers);
        expect(created, isNotNull);
        expect(created!.id, id);
        expect(created.title, 'created');
        expect(created.priority, 3);
        expect(created.code, 'CRUD-$_runId');
        expect(created.ownerId, _userAId);

        final fetched = await _itemsA.findOne(id);
        expect(fetched?.title, 'created');

        final updated = await _itemsA.updateOne(
          ItemModel(
            id: id,
            ownerId: _userAId!,
            code: 'CRUD-$_runId',
            title: 'updated',
            priority: 7,
            syncStatus: SyncStatus.pending,
            lastSyncedAt: now,
            createdAt: now,
            updatedAt: now,
          ),
          headers: headers,
        );
        expect(updated?.title, 'updated');
        expect(updated?.priority, 7);

        final replaced = await _itemsA.replaceOne(
          ItemModel(
            id: id,
            ownerId: _userAId!,
            code: 'CRUD-$_runId',
            title: 'replaced',
            priority: 9,
          ),
          headers: headers,
        );
        expect(replaced?.title, 'replaced');
        expect(replaced?.priority, 9);

        final all = await _itemsA.findAll(
          queryParams: QueryParams.filters([_idField.equals(id)]),
        );
        expect(all.map((item) => item.id), [id]);

        // The local metadata never reached the table; the server defaults did.
        final serverRow = await _adminRow('synquill_items', id);
        expect(serverRow['title'], 'replaced');
        expect(serverRow['priority'], 9);
        expect(serverRow['created_at'], isNotNull);
        expect(serverRow['updated_at'], isNotNull);
        expect(serverRow.keys, isNot(contains('sync_status')));
        expect(serverRow.keys, isNot(contains('last_synced_at')));

        await _itemsA.deleteOne(id, headers: headers);
        expect(await _itemsA.findOne(id), isNull);
      });
    });

    // -----------------------------------------------------------------
    // Scenario 2
    // -----------------------------------------------------------------
    group('scenario 2 – update/replace of a missing row', () {
      test('updateOne and replaceOne throw ApiExceptionNotFound', () async {
        final missingId = '$_runId-does-not-exist';
        final model = ItemModel(
          id: missingId,
          ownerId: _userAId!,
          title: 'ghost',
          priority: 1,
        );

        await _expectThrows<ApiExceptionNotFound>(
          () => _itemsA.updateOne(model),
          reason: 'an UPDATE that matches 0 rows must not look like a success',
        );
        await _expectThrows<ApiExceptionNotFound>(
          () => _itemsA.replaceOne(model),
        );

        final remaining = await _adminClient
            .from('synquill_items')
            .select()
            .eq('id', missingId);
        expect(remaining, isEmpty);
      });
    });

    // -----------------------------------------------------------------
    // Scenario 3
    // -----------------------------------------------------------------
    group('scenario 3 – idempotent createOne', () {
      test('3a. a repeated createOne keeps the newer local payload', () async {
        final id = '$_runId-dup';

        final first = await _itemsA.createOne(
          ItemModel(
            id: id,
            ownerId: _userAId!,
            code: 'DUP-$_runId',
            title: 'first',
            priority: 1,
          ),
        );
        expect(first?.title, 'first');

        // Simulates local edits merged into a `create` task after the original
        // response was lost: the payload must win over the stored row.
        final merged = await _itemsA.createOne(
          ItemModel(
            id: id,
            ownerId: _userAId!,
            code: 'DUP-$_runId',
            title: 'second-local-edit',
            priority: 8,
          ),
        );
        expect(merged?.title, 'second-local-edit');
        expect(merged?.priority, 8);

        final serverRow = await _adminRow('synquill_items', id);
        expect(serverRow['title'], 'second-local-edit');
        expect(serverRow['priority'], 8);

        final rows = await _adminClient
            .from('synquill_items')
            .select()
            .eq('id', id);
        expect(rows, hasLength(1), reason: 'createOne must not duplicate rows');
      });

      test(
        '3b. append-only table allows repeated creates and blocks updates',
        () async {
          final id = '$_runId-append';

          final created = await _appendOnlyA.createOne(
            AppendOnlyModel(id: id, ownerId: _userAId!, body: 'first body'),
          );
          expect(created?.body, 'first body');

          // `authenticated` has no SQL UPDATE grant on this table, so without
          // `isAppendOnly => true` the upsert + update fallback would surface a
          // 42501 (insufficient_privilege) or an unexpected conflict.
          final repeated = await _appendOnlyA.createOne(
            AppendOnlyModel(id: id, ownerId: _userAId!, body: 'second body'),
          );
          expect(repeated, isNotNull);
          expect(repeated!.body, 'first body');

          final serverRow = await _adminRow('synquill_append_only', id);
          expect(serverRow['body'], 'first body');

          await _expectThrows<AuthorizationException>(
            () => _appendOnlyA.updateOne(
              AppendOnlyModel(id: id, ownerId: _userAId!, body: 'third body'),
            ),
            reason: 'append-only adapters reject updates without a request',
          );
          await _expectThrows<AuthorizationException>(
            () => _appendOnlyA.replaceOne(
              AppendOnlyModel(id: id, ownerId: _userAId!, body: 'third body'),
            ),
          );

          final unchanged = await _adminRow('synquill_append_only', id);
          expect(unchanged['body'], 'first body');
        },
      );

      test(
        '3c. a shared read-only row cannot be updated or taken over',
        () async {
          final id = '$_runId-shared';

          await _sharedA.createOne(
            SharedItemModel(id: id, ownerId: _userAId!, title: 'owned by A'),
          );

          // User B is allowed to read the row...
          final readable = await _sharedB.findOne(id);
          expect(readable?.title, 'owned by A');

          // ...but the UPDATE policy hides it, so the update matches 0 rows.
          await _expectThrows<ApiExceptionNotFound>(
            () => _sharedB.updateOne(
              SharedItemModel(id: id, ownerId: _userBId!, title: 'hijacked'),
            ),
          );

          // ...and a `createOne` takeover (upsert DO NOTHING, then UPDATE
          // matching 0 rows) ends in the `selectOne` fallback, which can read the
          // row and must therefore report an authorization problem.
          await _expectThrows<AuthorizationException>(
            () => _sharedB.createOne(
              SharedItemModel(id: id, ownerId: _userBId!, title: 'takeover'),
            ),
          );

          final serverRow = await _adminRow('synquill_shared_items', id);
          expect(serverRow['owner_id'], _userAId);
          expect(serverRow['title'], 'owned by A');
        },
      );

      test(
        '3d. a foreign id yields ConflictException, a foreign owner 42501',
        () async {
          final id = '$_runId-foreign';
          await _itemsA.createOne(
            ItemModel(
              id: id,
              ownerId: _userAId!,
              code: 'FOREIGN-$_runId',
              title: 'owned by A',
              priority: 1,
            ),
          );

          // The INSERT WITH CHECK passes (owner_id is User B's), the primary key
          // conflict is skipped (DO NOTHING), the UPDATE matches 0 rows because
          // RLS hides User A's row, and `selectOne` finds nothing.
          await _expectThrows<ConflictException>(
            () => _itemsB.createOne(
              ItemModel(
                id: id,
                ownerId: _userBId!,
                code: 'FOREIGN-B-$_runId',
                title: 'owned by B',
                priority: 2,
              ),
            ),
          );

          // A foreign `owner_id` fails the INSERT WITH CHECK with 42501.
          await _expectThrows<AuthorizationException>(
            () => _itemsB.createOne(
              ItemModel(
                id: '$_runId-foreign-b',
                ownerId: _userAId!,
                code: 'FOREIGN-C-$_runId',
                title: 'not mine',
                priority: 2,
              ),
            ),
          );

          final serverRow = await _adminRow('synquill_items', id);
          expect(serverRow['owner_id'], _userAId);
          expect(serverRow['title'], 'owned by A');
        },
      );

      // Execution-plan scenario 3д: the secondary unique constraint (`code`)
      // must surface as a conflict, not as a silent duplicate or a 400.
      test(
        '3e. a duplicate code with a different id yields ConflictException',
        () async {
          final code = 'DUP-CODE-$_runId';
          final firstId = '$_runId-code-1';
          final secondId = '$_runId-code-2';

          await _itemsA.createOne(
            ItemModel(
              id: firstId,
              ownerId: _userAId!,
              code: code,
              title: 'first code owner',
              priority: 1,
            ),
          );

          // `on_conflict` targets the primary key, so the `code` unique index is
          // violated by the INSERT itself and Postgres answers 23505.
          await _expectThrows<ConflictException>(
            () => _itemsA.createOne(
              ItemModel(
                id: secondId,
                ownerId: _userAId!,
                code: code,
                title: 'second code owner',
                priority: 2,
              ),
            ),
            reason: '23505 on the unique `code` constraint must be a conflict',
          );

          expect(
            await _adminClient
                .from('synquill_items')
                .select()
                .eq('id', secondId),
            isEmpty,
            reason: 'the conflicting insert must not create a row',
          );

          final existing = await _adminRow('synquill_items', firstId);
          expect(existing['code'], code);
          expect(existing['title'], 'first code owner');
        },
      );
    });

    // -----------------------------------------------------------------
    // Scenario 4
    // -----------------------------------------------------------------
    group('scenario 4 – query serialisation', () {
      late String prefix;
      late List<ItemModel> fixtureRows;

      setUp(() async {
        prefix = '$_runId-f';
        fixtureRows = <ItemModel>[
          ItemModel(
            id: '${prefix}1',
            ownerId: _userAId!,
            code: 'C1',
            title: '50%_off',
            priority: 1,
          ),
          ItemModel(
            id: '${prefix}2',
            ownerId: _userAId!,
            title: '50aXoff',
            priority: 2,
          ),
          ItemModel(
            id: '${prefix}3',
            ownerId: _userAId!,
            code: 'C3',
            title: r'back\slash',
            priority: 3,
          ),
          ItemModel(
            id: '${prefix}4',
            ownerId: _userAId!,
            code: 'C4',
            title: 'normal',
            priority: 4,
          ),
        ];
        for (final row in fixtureRows) {
          await _itemsA.createOne(row);
        }
      });

      Future<List<ItemModel>> query(
        List<FilterCondition> filters, {
        List<SortCondition>? sorts,
        PaginationParams? pagination,
      }) {
        return _itemsA.findAll(
          queryParams: QueryParams(
            filters: <FilterCondition>[_idField.startsWith(prefix), ...filters],
            sorts: sorts ?? const <SortCondition>[],
            pagination: pagination,
          ),
        );
      }

      test('equals, notEquals, gt, gte, lt and lte', () async {
        expect(_sortedIds(await query([_priorityField.equals(2)])), [
          '${prefix}2',
        ]);
        expect(_sortedIds(await query([_priorityField.notEquals(2)])), [
          '${prefix}1',
          '${prefix}3',
          '${prefix}4',
        ]);
        expect(_sortedIds(await query([_priorityField.greaterThan(2)])), [
          '${prefix}3',
          '${prefix}4',
        ]);
        expect(
          _sortedIds(await query([_priorityField.greaterThanOrEqual(2)])),
          ['${prefix}2', '${prefix}3', '${prefix}4'],
        );
        expect(_sortedIds(await query([_priorityField.lessThan(3)])), [
          '${prefix}1',
          '${prefix}2',
        ]);
        expect(_sortedIds(await query([_priorityField.lessThanOrEqual(3)])), [
          '${prefix}1',
          '${prefix}2',
          '${prefix}3',
        ]);
      });

      test('inList, notInList, isNull and isNotNull', () async {
        expect(
          _sortedIds(
            await query([
              _codeField.inList(<String>['C1', 'C4']),
            ]),
          ),
          ['${prefix}1', '${prefix}4'],
        );
        expect(
          _sortedIds(
            await query([
              _codeField.notInList(<String>['C1', 'C4']),
            ]),
          ),
          ['${prefix}3'],
          reason: 'NULL codes are not part of a NOT IN result',
        );
        expect(_sortedIds(await query([_codeField.isNull()])), ['${prefix}2']);
        expect(_sortedIds(await query([_codeField.isNotNull()])), [
          '${prefix}1',
          '${prefix}3',
          '${prefix}4',
        ]);
      });

      test(r'contains, startsWith and endsWith escape %, _ and \', () async {
        // Without escaping, `50%` would be a wildcard and match `50aXoff` too.
        expect(_sortedIds(await query([_titleField.contains('50%')])), [
          '${prefix}1',
        ]);
        expect(_sortedIds(await query([_titleField.contains('50%_')])), [
          '${prefix}1',
        ]);
        // `_` is the single-character wildcard and must be escaped as well.
        expect(_sortedIds(await query([_titleField.contains('_')])), [
          '${prefix}1',
        ]);
        expect(_sortedIds(await query([_titleField.contains(r'\')])), [
          '${prefix}3',
        ]);
        expect(_sortedIds(await query([_titleField.contains('off')])), [
          '${prefix}1',
          '${prefix}2',
        ]);
        expect(_sortedIds(await query([_titleField.startsWith('50%')])), [
          '${prefix}1',
        ]);
        expect(_sortedIds(await query([_titleField.startsWith('50')])), [
          '${prefix}1',
          '${prefix}2',
        ]);
        expect(_sortedIds(await query([_titleField.startsWith(r'back\')])), [
          '${prefix}3',
        ]);
        expect(_sortedIds(await query([_titleField.endsWith('off')])), [
          '${prefix}1',
          '${prefix}2',
        ]);
        expect(_sortedIds(await query([_titleField.endsWith(r'slash')])), [
          '${prefix}3',
        ]);
        // `endsWith` must escape LIKE metacharacters too: unescaped, the
        // pattern would be `%%_off`, which also matches `50aXoff`.
        expect(_sortedIds(await query([_titleField.endsWith('%_off')])), [
          '${prefix}1',
        ]);
        expect(_sortedIds(await query([_titleField.endsWith(r'\slash')])), [
          '${prefix}3',
        ]);
      });

      test('multi-column sort, limit and offset + limit', () async {
        final sortPrefix = '$_runId-s';
        final sortRows = <ItemModel>[
          ItemModel(
            id: '${sortPrefix}1',
            ownerId: _userAId!,
            title: 'bravo',
            priority: 5,
          ),
          ItemModel(
            id: '${sortPrefix}2',
            ownerId: _userAId!,
            title: 'alpha',
            priority: 5,
          ),
          ItemModel(
            id: '${sortPrefix}3',
            ownerId: _userAId!,
            title: 'charlie',
            priority: 7,
          ),
          ItemModel(
            id: '${sortPrefix}4',
            ownerId: _userAId!,
            title: 'delta',
            priority: 1,
          ),
        ];
        for (final row in sortRows) {
          await _itemsA.createOne(row);
        }

        Future<List<ItemModel>> sortQuery({
          required List<SortCondition> sorts,
          PaginationParams? pagination,
        }) {
          return _itemsA.findAll(
            queryParams: QueryParams(
              filters: <FilterCondition>[_idField.startsWith(sortPrefix)],
              sorts: sorts,
              pagination: pagination,
            ),
          );
        }

        final multiSorted = await sortQuery(
          sorts: [
            const SortCondition(
              field: _priorityField,
              direction: SortDirection.descending,
            ),
            const SortCondition(
              field: _titleField,
              direction: SortDirection.ascending,
            ),
          ],
        );
        expect(
          multiSorted.map((row) => row.id),
          [
            '${sortPrefix}3',
            '${sortPrefix}2',
            '${sortPrefix}1',
            '${sortPrefix}4',
          ],
          reason: 'priority DESC, then title ASC breaks the priority 5 tie',
        );

        final limited = await sortQuery(
          sorts: [
            const SortCondition(
              field: _idField,
              direction: SortDirection.ascending,
            ),
          ],
          pagination: const PaginationParams.limit(2),
        );
        expect(limited.map((row) => row.id), [
          '${sortPrefix}1',
          '${sortPrefix}2',
        ]);

        final paged = await sortQuery(
          sorts: [
            const SortCondition(
              field: _idField,
              direction: SortDirection.ascending,
            ),
          ],
          pagination: const PaginationParams(limit: 2, offset: 1),
        );
        expect(paged.map((row) => row.id), [
          '${sortPrefix}2',
          '${sortPrefix}3',
        ]);
      });
    });

    // -----------------------------------------------------------------
    // Scenario 5
    // -----------------------------------------------------------------
    group('scenario 5 – Postgres error mapping', () {
      test('23503, 23514 and 22P02 map to ValidationException', () async {
        // Positive control for the foreign key.
        final parentId = '$_runId-parent';
        await _adminClient.from('synquill_parents').insert(<String, dynamic>{
          'id': parentId,
          'owner_id': _userAId!,
          'name': 'parent',
        });
        final withParent = await _itemsA.createOne(
          ItemModel(
            id: '$_runId-fk-ok',
            ownerId: _userAId!,
            parentId: parentId,
            title: 'has parent',
            priority: 1,
          ),
        );
        expect(withParent?.parentId, parentId);

        // 23503: foreign key violation.
        await _expectThrows<ValidationException>(
          () => _itemsA.createOne(
            ItemModel(
              id: '$_runId-fk-missing',
              ownerId: _userAId!,
              parentId: 'missing-parent-$_runId',
              title: 'orphan',
              priority: 1,
            ),
          ),
          reason: '23503 must map to a validation error',
        );

        // 23514: check constraint violation.
        await _expectThrows<ValidationException>(
          () => _itemsA.createOne(
            ItemModel(
              id: '$_runId-check',
              ownerId: _userAId!,
              title: 'negative priority',
              priority: -1,
            ),
          ),
        );

        // 22P02: invalid text representation for an integer column.
        final invalidType = InvalidPriorityAdapter(_clientA);
        await _expectThrows<ValidationException>(
          () => invalidType.createOne(
            ItemModel(
              id: '$_runId-bad-type',
              ownerId: _userAId!,
              title: 'bad type',
              priority: 1,
            ),
          ),
        );

        expect(
          await _adminClient
              .from('synquill_items')
              .select()
              .eq('id', '$_runId-fk-missing'),
          isEmpty,
        );
      });

      test(
        'a missing table or column is a 400 ApiException, not a 404',
        () async {
          final missingTable = ItemsAdapter(
            _clientA,
            tableOverride: 'synquill_missing_table',
          );
          await _expectApiException400(missingTable.findAll());

          final missingColumn = ItemsAdapter(
            _clientA,
            selectColumnsOverride: 'id, synquill_missing_column',
          );
          await _expectApiException400(missingColumn.findAll());
        },
      );
    });

    // -----------------------------------------------------------------
    // Scenario 6
    // -----------------------------------------------------------------
    group('scenario 6 – RLS and JWT', () {
      test('an invalid JWT maps to AuthenticationException', () async {
        final client = SupabaseClient(
          _supabaseUrl,
          _anonKey!,
          accessToken: () async => 'invalid.jwt.token',
        );
        addTearDown(client.dispose);
        final adapter = ItemsAdapter(client);

        await _expectThrows<AuthenticationException>(() => adapter.findAll());
        await _expectThrows<AuthenticationException>(
          () => adapter.findOne('anything'),
        );
      });

      test(
        "inserting another user's owner_id maps to AuthorizationException",
        () async {
          final id = '$_runId-rls-insert';

          await _expectThrows<AuthorizationException>(
            () => _itemsB.createOne(
              ItemModel(
                id: id,
                ownerId: _userAId!,
                title: 'not mine',
                priority: 1,
              ),
            ),
          );

          expect(
            await _adminClient.from('synquill_items').select().eq('id', id),
            isEmpty,
          );
        },
      );

      test(
        'updating a row hidden by RLS maps to ApiExceptionNotFound',
        () async {
          final id = '$_runId-rls-update';

          await _itemsA.createOne(
            ItemModel(
              id: id,
              ownerId: _userAId!,
              title: 'owned by A',
              priority: 1,
            ),
          );

          await _expectThrows<ApiExceptionNotFound>(
            () => _itemsB.updateOne(
              ItemModel(
                id: id,
                ownerId: _userBId!,
                title: 'hijacked',
                priority: 2,
              ),
            ),
          );

          final serverRow = await _adminRow('synquill_items', id);
          expect(serverRow['title'], 'owned by A');
          expect(serverRow['priority'], 1);
        },
      );
    });

    // -----------------------------------------------------------------
    // Scenario 7
    // -----------------------------------------------------------------
    group('scenario 7 – realtime', () {
      test('subscribeEvents receives created, updated and deleted', () async {
        final id = '$_runId-realtime';
        final otherId = '$_runId-realtime-other';
        final allEvents = <RealtimeEvent<ItemModel>>[];
        final filteredEvents = <RealtimeEvent<ItemModel>>[];
        final subscriptionErrors = <Object>[];

        final allSubscription = _itemsA.subscribeEvents().listen(
          allEvents.add,
          onError: (Object error) => subscriptionErrors.add(error),
        );
        final filteredSubscription = _itemsA
            .subscribeEvents(id: id)
            .listen(
              filteredEvents.add,
              onError: (Object error) => subscriptionErrors.add(error),
            );

        addTearDown(() async {
          await allSubscription.cancel();
          await filteredSubscription.cancel();
        });

        // Wait for both channels to finish the WebSocket handshake and join
        // the Postgres changes topic before mutating anything.
        await _waitFor(
          () =>
              _clientA.realtime.isConnected &&
              _clientA.realtime.channels.length >= 2,
          description: 'realtime socket to connect and register both channels',
          subscriptionErrors: subscriptionErrors,
        );

        // Mutate an unrelated row first so the filtered subscription must
        // actively exclude events for `otherId` while `allEvents` observes
        // them.
        await _itemsA.createOne(
          ItemModel(
            id: otherId,
            ownerId: _userAId!,
            title: 'other-created',
            priority: 1,
          ),
        );
        await _waitForEvent(
          allEvents,
          RealtimeEventType.created,
          otherId,
          subscriptionErrors: subscriptionErrors,
        );

        await _itemsA.updateOne(
          ItemModel(
            id: otherId,
            ownerId: _userAId!,
            title: 'other-updated',
            priority: 2,
          ),
        );
        await _waitForEvent(
          allEvents,
          RealtimeEventType.updated,
          otherId,
          subscriptionErrors: subscriptionErrors,
        );

        await _itemsA.deleteOne(otherId);
        await _waitForEvent(
          allEvents,
          RealtimeEventType.deleted,
          otherId,
          subscriptionErrors: subscriptionErrors,
        );

        final created = await _itemsA.createOne(
          ItemModel(
            id: id,
            ownerId: _userAId!,
            title: 'realtime-created',
            priority: 1,
          ),
        );
        expect(created?.title, 'realtime-created');

        final createdEvent = await _waitForEvent(
          allEvents,
          RealtimeEventType.created,
          id,
          subscriptionErrors: subscriptionErrors,
        );
        expect(createdEvent.item?.title, 'realtime-created');
        await _waitForEvent(
          filteredEvents,
          RealtimeEventType.created,
          id,
          subscriptionErrors: subscriptionErrors,
        );

        await _itemsA.updateOne(
          ItemModel(
            id: id,
            ownerId: _userAId!,
            title: 'realtime-updated',
            priority: 2,
          ),
        );

        final updatedEvent = await _waitForEvent(
          allEvents,
          RealtimeEventType.updated,
          id,
          subscriptionErrors: subscriptionErrors,
        );
        expect(updatedEvent.item?.title, 'realtime-updated');
        await _waitForEvent(
          filteredEvents,
          RealtimeEventType.updated,
          id,
          subscriptionErrors: subscriptionErrors,
        );

        await _itemsA.deleteOne(id);

        final deletedEvent = await _waitForEvent(
          allEvents,
          RealtimeEventType.deleted,
          id,
          subscriptionErrors: subscriptionErrors,
        );
        expect(deletedEvent.item, isNull);
        await _waitForEvent(
          filteredEvents,
          RealtimeEventType.deleted,
          id,
          subscriptionErrors: subscriptionErrors,
        );

        expect(
          filteredEvents.where((event) => event.id != id),
          isEmpty,
          reason: 'the id filter must only deliver events for "$id"',
        );
      });
    });
  }, skip: _skipReason());
}
