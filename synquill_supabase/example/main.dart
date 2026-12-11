// Standalone `synquill_supabase` example.
//
// This example is deliberately written by hand: it does not need
// `build_runner`, `synquill_gen`, or a generated `.g.dart` file, so it stays a
// single file that `dart analyze` can check inside this package.
//
// Run it against a local Supabase instance (see `example/schema.sql`):
//
// ```console
// supabase start
// psql postgresql://postgres:postgres@127.0.0.1:54322/postgres -f example/schema.sql
// dart run \
//   -DSUPABASE_URL=http://127.0.0.1:54321 \
//   -DSUPABASE_ANON_KEY=<anon key> \
//   -DSUPABASE_EMAIL=demo@example.com \
//   -DSUPABASE_PASSWORD=<password> \
//   example/main.dart
// ```
//
// The `-D` defines must come *before* `example/main.dart`, because
// `String.fromEnvironment` only sees compile-time defines.
//
// The example schema enables row level security with `owner_id = auth.uid()`,
// so the client must hold a signed-in session; create the user once in Studio
// (http://127.0.0.1:54323 → Authentication → Add user) or with
// `POST $SUPABASE_URL/auth/v1/signup`.

import 'dart:async';
import 'dart:io';

import 'package:supabase/supabase.dart' hide SortDirection, toJson;
import 'package:synquill/synquill_contracts.dart';
import 'package:synquill_supabase/synquill_supabase.dart';

/// Local Supabase API URL, overridable with `--define=SUPABASE_URL=...`.
const String supabaseUrl = String.fromEnvironment(
  'SUPABASE_URL',
  defaultValue: 'http://127.0.0.1:54321',
);

/// Local Supabase anon key, overridable with `--define=SUPABASE_ANON_KEY=...`.
const String supabaseAnonKey = String.fromEnvironment('SUPABASE_ANON_KEY');

/// Email of the test user the example signs in with.
///
/// The schema in `example/schema.sql` enables RLS with
/// `owner_id = auth.uid()`, so every request needs a signed-in session.
const String supabaseEmail = String.fromEnvironment('SUPABASE_EMAIL');

/// Password of the test user the example signs in with.
const String supabasePassword = String.fromEnvironment('SUPABASE_PASSWORD');

/// `todos.completed` as a typed filter/sort selector.
const FieldSelector<bool> todoCompletedField = FieldSelector<bool>(
  'completed',
  bool,
);

/// `todos.title` as a typed filter/sort selector.
const FieldSelector<String> todoTitleField = FieldSelector<String>(
  'title',
  String,
);

/// A minimal model that extends [SynquillDataModel] without code generation.
///
/// `toJson()` keeps Synquill's local bookkeeping fields (`syncStatus`,
/// `lastSyncedAt`, `createdAt`, `updatedAt`) so the example can show that
/// `SupabaseApiAdapter` strips them from every Supabase write payload.
class Todo extends SynquillDataModel<Todo> {
  /// Creates a todo, generating a CUID when [id] is omitted.
  Todo({String? id, required this.title, this.completed = false})
    : id = id ?? generateCuid();

  /// Creates a todo from a PostgREST row.
  ///
  /// Generated models usually expose this as `fromJson`; the hand-written
  /// example uses a named factory so it can coexist with
  /// [SynquillDataModel.fromJson].
  factory Todo.fromJsonData(Map<String, dynamic> json) {
    final id = json['id'];
    final title = json['title'];
    if (id is! String || title is! String) {
      throw ArgumentError('Invalid Todo JSON: $json');
    }
    return Todo(
      id: id,
      title: title,
      completed: json['completed'] as bool? ?? false,
    );
  }

  @override
  final String id;

  /// Short human readable description.
  final String title;

  /// Whether the todo is done.
  final bool completed;

  /// Returns a copy with the given fields replaced.
  Todo copyWith({String? title, bool? completed}) => Todo(
    id: id,
    title: title ?? this.title,
    completed: completed ?? this.completed,
  );

  @override
  Map<String, dynamic> toJson() => <String, dynamic>{
    'id': id,
    'title': title,
    'completed': completed,
    // Synquill local metadata: excluded from Supabase write payloads.
    'syncStatus': syncStatus?.name,
    'lastSyncedAt': lastSyncedAt?.toIso8601String(),
    'createdAt': createdAt?.toIso8601String(),
    'updatedAt': updatedAt?.toIso8601String(),
  };

  @override
  String toString() => 'Todo(id: $id, title: $title, completed: $completed)';
}

/// Hand-written Supabase adapter for [Todo].
///
/// In an application that uses `synquill_gen` the same code is expressed as a
/// mixin on the model plus a `@SynquillRepository` annotation, and
/// `dart run build_runner build` generates the repository that talks to this
/// adapter:
///
/// ```dart
/// import 'package:supabase/supabase.dart' hide SortDirection, toJson;
/// import 'package:synquill/synquill.dart';
/// import 'package:synquill_supabase/synquill_supabase.dart';
///
/// mixin TodoSupabaseAdapter on SupabaseApiAdapter<Todo> {
///   @override
///   SupabaseClient get supabaseClient => appSupabaseClient;
///
///   @override
///   String get tableName => 'todos';
/// }
///
/// @SynquillRepository(adapters: [TodoSupabaseAdapter])
/// class Todo extends SynquillDataModel<Todo> {
///   // id, fields, fromJson, toJson, fromDb...
/// }
/// ```
///
/// Configuration overrides that matter for real projects:
///
/// ```dart
/// class TodoSupabaseAdapter extends SupabaseApiAdapter<Todo> {
///   // Append-only table: RLS allows INSERT + SELECT but no UPDATE.
///   @override
///   bool get isAppendOnly => true;
///
///   // Tables/views without PRIMARY KEY or UNIQUE on `idColumn`: skip the
///   // idempotent upsert so `ON CONFLICT` (SQLSTATE 42P10) is not attempted.
///   // Writes still read the written row back, so the returned columns need
///   // a SELECT policy.
///   @override
///   bool get useUpsertForCreate => false;
///
///   // Exclude additional local-only columns from write payloads.
///   @override
///   Set<String> get excludedWriteFields => {
///         ...SupabaseApiAdapter.defaultExcludedWriteFields,
///         'localOnlyNote',
///       };
///
///   // Opt-in upsert semantics for `replaceOne` (default is a PATCH).
///   @override
///   Future<Todo?> replaceOne(
///     Todo model, {
///     Map<String, String>? headers,
///     Map<String, dynamic>? extra,
///   }) async {
///     try {
///       final row = await transport.upsert(
///         SupabaseMutationRequest(
///           schema: schema,
///           table: tableName,
///           selectColumns: selectColumns,
///           idColumn: idColumn,
///           values: toSupabaseReplaceJson(model),
///           headers: await mergeHeaders(headers, extra: extra),
///         ),
///       );
///       return row == null ? null : fromJson(row);
///     } on SupabaseTransportException catch (error) {
///       throw mapSupabaseErrorToSynquillException(error);
///     }
///   }
/// }
/// ```
class TodoSupabaseAdapter extends SupabaseApiAdapter<Todo> {
  /// Creates an adapter that sends requests through [client].
  TodoSupabaseAdapter(this._client);

  final SupabaseClient _client;

  @override
  SupabaseClient get supabaseClient => _client;

  @override
  String get tableName => 'todos';

  /// Only request columns that exist in `example/schema.sql`.
  @override
  String get selectColumns => 'id,title,completed,created_at,updated_at';

  @override
  Todo fromJson(Map<String, dynamic> json) => Todo.fromJsonData(json);

  @override
  Map<String, dynamic> toJson(Todo model) => model.toJson();
}

/// Exercises CRUD, query mapping, error mapping, and Realtime against Supabase.
Future<void> main() async {
  if (supabaseAnonKey.isEmpty ||
      supabaseEmail.isEmpty ||
      supabasePassword.isEmpty) {
    stdout.writeln(
      'Missing one of -DSUPABASE_ANON_KEY / -DSUPABASE_EMAIL / '
      '-DSUPABASE_PASSWORD.\n'
      'The example schema enables RLS (`owner_id = auth.uid()`), so the client '
      'must authenticate first.\n'
      'Create the user once in Studio (http://127.0.0.1:54323 -> '
      'Authentication -> Add user) or with\n'
      '`POST $supabaseUrl/auth/v1/signup`, then run:\n'
      '  dart run \\\n'
      '    -DSUPABASE_URL=$supabaseUrl \\\n'
      '    -DSUPABASE_ANON_KEY=<anon key> \\\n'
      '    -DSUPABASE_EMAIL=<email> \\\n'
      '    -DSUPABASE_PASSWORD=<password> \\\n'
      '    example/main.dart',
    );
    return;
  }

  final client = SupabaseClient(supabaseUrl, supabaseAnonKey);

  try {
    final auth = await client.auth.signInWithPassword(
      email: supabaseEmail,
      password: supabasePassword,
    );
    stdout.writeln('signed in as ${auth.user?.email}');
    // `SupabaseClient` forwards the session to Realtime asynchronously through
    // its auth-state listener; pushing the token explicitly removes the race
    // with the first `subscribeEvents()` channel join.
    await client.realtime.setAuth(auth.session?.accessToken);
  } on AuthException catch (error) {
    stdout.writeln('sign-in failed: ${error.message}');
    await client.dispose();
    return;
  }

  final adapter = TodoSupabaseAdapter(client);

  final events = <String>[];
  final subscription = adapter.subscribeEvents().listen(
    (event) => events.add('${event.type.name}:${event.id}'),
    onError: (Object error) => events.add('error:$error'),
  );

  try {
    // `createOne` uses an idempotent
    // `upsert(onConflict: idColumn, ignoreDuplicates: true)` under the hood, so
    // retrying the same payload does not raise a 23505 conflict.
    final todo = Todo(title: 'Ship synquill_supabase 0.10.0')
      ..syncStatus = SyncStatus.pending
      ..createdAt = DateTime.now().toUtc();
    final created = await adapter.createOne(todo);
    stdout.writeln('createOne: $created');

    final fetched = await adapter.findOne(todo.id);
    stdout.writeln('findOne: ${fetched ?? 'not found'}');

    final todos = await adapter.findAll(
      queryParams: QueryParams(
        filters: <FilterCondition>[todoCompletedField.equals(false)],
        sorts: <SortCondition>[
          const SortCondition<String>(
            field: todoTitleField,
            direction: SortDirection.ascending,
          ),
        ],
        pagination: const PaginationParams(limit: 20),
      ),
    );
    stdout.writeln('findAll: ${todos.length} open todo(s)');

    final updated = await adapter.updateOne(
      (fetched ?? todo).copyWith(completed: true),
    );
    stdout.writeln('updateOne: $updated');

    // `replaceOne` is a PostgREST PATCH: columns missing from the payload are
    // left untouched, and a missing row raises [ApiExceptionNotFound].
    final replaced = await adapter.replaceOne(
      (updated ?? todo).copyWith(title: 'Ship synquill_supabase 0.10.0 (done)'),
    );
    stdout.writeln('replaceOne: $replaced');

    try {
      await adapter.updateOne(Todo(id: 'missing-todo', title: 'ghost'));
    } on ApiExceptionNotFound catch (error) {
      stdout.writeln('updateOne on a missing row: ${error.message}');
    }

    await adapter.deleteOne(todo.id);
    stdout.writeln('deleteOne: ${todo.id}');

    // Give Realtime a moment to deliver created/updated/deleted events.
    await Future<void>.delayed(const Duration(seconds: 2));
    stdout.writeln('realtime events: $events');
  } on SynquillStorageException catch (error) {
    stdout.writeln('synquill error (${error.runtimeType}): ${error.message}');
  } finally {
    await subscription.cancel();
    adapter.dispose();
    await client.dispose();
  }
}
