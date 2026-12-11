# Local Supabase integration tests

Opt-in integration test suite for `synquill_supabase`. It runs the real
Supabase client against a **local** Supabase stack (PostgREST + GoTrue +
Realtime in Docker), so it covers everything the unit tests mock away: real
RLS, real PostgREST error codes, real `ON CONFLICT` behaviour and a real
WebSocket.

The suite lives in [`../supabase_local_integration_test.dart`](../supabase_local_integration_test.dart)
and is skipped automatically unless the environment variables below are set,
so a plain `dart test` stays fast and Docker-free.

---

## 1. Prerequisites

| Tool | Check | Notes |
| --- | --- | --- |
| Docker | `docker --version` | Docker Desktop must be **running**. |
| Supabase CLI | `supabase --version` (or `npx supabase --version`) | Run without installing via `npx supabase`, install on Windows with Scoop (`scoop bucket add supabase https://github.com/supabase/scoop-bucket.git` then `scoop install supabase`), or download from <https://github.com/supabase/cli/releases>. |
| Dart | `dart --version` | SDK `>=3.10.0` (see `pubspec.yaml`). |

All commands start in the `synquill_supabase` package directory:

```powershell
cd synquill_supabase
dart pub get
```

---

## 2. Start the local stack

```powershell
# Only once per checkout: creates ./supabase/config.toml
supabase init

# Starts Postgres (:54322), PostgREST/GoTrue/Realtime (:54321) and Studio
supabase start
```

`supabase start` must not report errors; `supabase status` shows the running
services and the credentials used below.

---

## 3. Apply `schema.sql`

The script creates the four fixture tables, their RLS policies, grants,
`REPLICA IDENTITY FULL` and the `supabase_realtime` publication membership.
It starts with `drop table if exists ... cascade`, so it is safe to re-run.

### Option A — as a local migration (recommended, CLI only)

```powershell
New-Item -ItemType Directory -Force supabase\migrations | Out-Null
Copy-Item test\integration\supabase\schema.sql `
          supabase\migrations\20990101000000_synquill_integration_schema.sql

# Recreates the local database and applies every migration in order
supabase db reset
```

### Option B — with `psql` (if it is on your `PATH`)

```powershell
psql "postgresql://postgres:postgres@127.0.0.1:54322/postgres" `
     -v ON_ERROR_STOP=1 `
     -f test\integration\supabase\schema.sql
```

> [!NOTE]
> `supabase/config.toml`, `supabase/.gitignore` and the copied migration are
> throw-away scaffolding for the local stack. Do not commit them:
> `test/integration/supabase/schema.sql` is the single source of truth.

### Sanity check

```powershell
psql "postgresql://postgres:postgres@127.0.0.1:54322/postgres" -c "\d+ public.synquill_items"
```

Expected: `id` primary key, the `parent_id` foreign key, the unique `code`
constraint, the `priority >= 0` check constraint, and
`Replica Identity: FULL` in the table footer.

---

## 4. Export the environment variables

`supabase status -o env` prints the credentials. Copy them into the three
variables the suite reads:

| Variable | Meaning | Default |
| --- | --- | --- |
| `SYNQUILL_SUPABASE_URL` | API gateway URL | `http://127.0.0.1:54321` |
| `SYNQUILL_SUPABASE_ANON_KEY` | `anon` (publishable) key | **required** |
| `SYNQUILL_SUPABASE_SERVICE_ROLE_KEY` | `service_role` key, used only to create/delete the two test users and to clean rows | **required** |

PowerShell (reads the values straight from the CLI):

```powershell
$status = supabase status -o env

function Read-SupabaseEnv([string] $name) {
  ($status | Where-Object { $_ -match "^$name=" }) -replace "^$name=", '' -replace '"', ''
}

$env:SYNQUILL_SUPABASE_URL              = Read-SupabaseEnv 'API_URL'
$env:SYNQUILL_SUPABASE_ANON_KEY         = Read-SupabaseEnv 'ANON_KEY'
$env:SYNQUILL_SUPABASE_SERVICE_ROLE_KEY = Read-SupabaseEnv 'SERVICE_ROLE_KEY'

# Older/newer CLI versions may only print the new key names:
if (-not $env:SYNQUILL_SUPABASE_ANON_KEY)         { $env:SYNQUILL_SUPABASE_ANON_KEY = Read-SupabaseEnv 'PUBLISHABLE_KEY' }
if (-not $env:SYNQUILL_SUPABASE_SERVICE_ROLE_KEY) { $env:SYNQUILL_SUPABASE_SERVICE_ROLE_KEY = Read-SupabaseEnv 'SECRET_KEY' }
```

Bash/zsh:

```bash
export SYNQUILL_SUPABASE_URL="http://127.0.0.1:54321"
export SYNQUILL_SUPABASE_ANON_KEY="<ANON_KEY from `supabase status -o env`>"
export SYNQUILL_SUPABASE_SERVICE_ROLE_KEY="<SERVICE_ROLE_KEY from `supabase status -o env`>"
```

> [!IMPORTANT]
> The service-role key bypasses RLS. It is used **only** by the test harness
> (Admin API user setup and table cleanup) and never by an adapter under test.
>
> The suite is destructive by nature (it creates and deletes auth users and
> rows), so it refuses to run unless `SYNQUILL_SUPABASE_URL` points at a
> loopback host (`127.0.0.1`, `localhost` or `::1`); anything else is skipped
> with an explicit reason. Cleanup is also scoped: every fixture id is prefixed
> with a per-run id, and the harness only deletes `"<run id>-%"` rows, so data
> created by anyone else is never touched.

---

## 5. Run the suite

```powershell
dart test test/integration/supabase_local_integration_test.dart
```

Useful variants:

```powershell
# Verbose, single-concurrency run (Realtime tests are timing sensitive)
dart test test/integration/supabase_local_integration_test.dart -r expanded

# Only the idempotent-create scenarios
dart test test/integration/supabase_local_integration_test.dart -n "scenario 3"

# Skip it explicitly (also happens automatically when the keys are unset)
$env:SYNQUILL_SUPABASE_ANON_KEY = $null
$env:SYNQUILL_SUPABASE_SERVICE_ROLE_KEY = $null
dart test
```

The suite is marked `@TestOn('vm')` and talks to `127.0.0.1`, so it does not
run on the web platform.

---

## 6. What is covered

| Scenario | Assertions |
| --- | --- |
| 1. CRUD + local metadata | A model whose `toJson()` carries `syncStatus`/`lastSyncedAt`/`createdAt`/`updatedAt` (and their `snake_case` twins) is created, read, updated, replaced and deleted. Proves the write payload is sanitised (otherwise PostgREST answers `PGRST204`) and that `Accept`/`Prefer` request headers do not clash with the SDK. |
| 2. Update not found | `updateOne`/`replaceOne` on a non-existent `id` throw `ApiExceptionNotFound` (PostgREST returns `[]`, not `PGRST116`). |
| 3a. Idempotent `createOne` | Repeating `createOne` with the same `id` and a newer local payload wins: the row is updated, not duplicated. |
| 3b. Append-only table | `isAppendOnly => true`: repeated `createOne` returns the existing row without `42501`; `updateOne`/`replaceOne` throw `AuthorizationException` without a request. |
| 3c. Shared read-only row | User B can `findOne` User A's `synquill_shared_items` row, `updateOne` → `ApiExceptionNotFound`, and `createOne` with the same `id` and `owner_id = B` → `AuthorizationException` (from the `selectOne` fallback). |
| 3d. Foreign row (plan 3г) | `synquill_items`: User B `createOne` with A's `id` and `owner_id = B` → `ConflictException`; `owner_id = A` → `42501` → `AuthorizationException`. |
| 3e. Duplicate `code` (plan 3д) | Two different `id`s with the same unique `code`: the second `createOne` maps `23505` on the `synquill_items_code_key` index to `ConflictException`, the conflicting row is not created and the first row is unchanged. |
| 4. Query serialisation | `equals`, `notEquals`, `gt`, `gte`, `lt`, `lte`, `inList`, `notInList`, `isNull`, `isNotNull`, `contains`, `startsWith`, `endsWith` (with `%`, `_` and `\` escaping), multi-column sort, `limit` and `offset + limit`. |
| 5. Postgres errors | `23503` (missing parent), `23514` (check) and `22P02` (invalid type) → `ValidationException`; missing table (`PGRST205`) and missing column (`42703`) → `ApiException(statusCode: 400)`, never `ApiExceptionNotFound`. |
| 6. RLS + JWT | Invalid JWT → `AuthenticationException`; `INSERT` with another user's `owner_id` → `AuthorizationException`; `UPDATE` of a row hidden by RLS → `ApiExceptionNotFound`. |
| 7. Realtime | Live WebSocket: `subscribeEvents()` and `subscribeEvents(id: ...)` receive `created`, `updated` and `deleted` events parsed from typed `PostgresChangePayload`s. |

---

## 7. Cleanup and troubleshooting

```powershell
# Remove the local Supabase scaffolding if you applied Option A
Remove-Item supabase\migrations\20990101000000_synquill_integration_schema.sql
Remove-Item supabase -Recurse -Force   # only if this stack was created just for these tests

# Stop the stack and wipe its volumes (fresh database on the next `supabase start`)
supabase stop --no-backup
```

| Symptom | Fix |
| --- | --- |
| `SocketException: Connection refused (127.0.0.1:54321)` | `supabase start` is not running, or Docker Desktop is stopped. |
| `Port 54321 is already in use` | Another Supabase project is running: `supabase stop --no-backup` in that project, or stop the container using the port. |
| Tests are skipped | `SYNQUILL_SUPABASE_ANON_KEY` / `SYNQUILL_SUPABASE_SERVICE_ROLE_KEY` are empty in the current shell, or `SYNQUILL_SUPABASE_URL` is not a loopback address (the suite refuses to touch a remote/shared project). |
| `test/integration/supabase/schema.sql` was edited after applying it | Re-apply it (Option A: re-copy + `supabase db reset`; Option B: run `psql -f` again). |
| Realtime test times out | Wait for the stack to be fully healthy (`supabase status`), then re-run; the first WebSocket join after a cold start can take a few seconds. |

Rows and users created by the suite are torn down in `tearDownAll`. Between
 tests the harness deletes only rows whose id starts with this run's unique
 prefix (`<run id>-%`), through the service-role client; rows created by any
 other run or application are left untouched. A crashed run can leave its own
 prefixed rows behind — they are invisible to every query in this suite because
 all queries are prefix-scoped too, and `supabase stop --no-backup` wipes them.

> [!NOTE]
> The suite never runs migrations itself. If you use Option A, remember that
> `supabase db reset` wipes the local database — that is expected for a
> throwaway local stack, but do not point these commands at a hosted project.
