-- Example Postgres schema for `synquill_supabase/example/main.dart`.
--
-- It defines the `todos` table the example adapter reads and writes, with the
-- pieces Supabase needs for RLS and Realtime. The script is idempotent, so it
-- can be re-applied without dropping data.
--
-- Apply it to a local Supabase instance:
--
--   supabase start
--   psql postgresql://postgres:postgres@127.0.0.1:54322/postgres \
--     -f example/schema.sql
--
-- Or paste it into the SQL editor of a hosted project.

create table if not exists public.todos (
  -- `PRIMARY KEY` is required: `createOne` relies on
  -- `upsert(onConflict: idColumn)` and Postgres rejects `ON CONFLICT` on a
  -- column without `PRIMARY KEY`/`UNIQUE` with SQLSTATE 42P10.
  id text primary key,
  -- Filled from the JWT so the model never has to send it, and so the RLS
  -- policies below can scope rows per user.
  owner_id uuid not null default auth.uid(),
  title text not null,
  completed boolean not null default false,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create index if not exists todos_owner_id_idx on public.todos (owner_id);

-- Keep `updated_at` authoritative on the server.
create or replace function public.synquill_touch_updated_at()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  new.updated_at = now();
  return new;
end;
$$;

drop trigger if exists todos_touch_updated_at on public.todos;
create trigger todos_touch_updated_at
  before update on public.todos
  for each row
  execute function public.synquill_touch_updated_at();

-- Realtime: `FULL` replica identity preserves full old row values on UPDATE
-- (and on DELETE when RLS is disabled; with RLS enabled below, Realtime still
-- scrubs DELETE `old_record` down to primary key columns only).
alter table public.todos replica identity full;

do $$
begin
  if not exists (
    select 1
    from pg_publication_tables
    where pubname = 'supabase_realtime'
      and schemaname = 'public'
      and tablename = 'todos'
  ) then
    alter publication supabase_realtime add table public.todos;
  end if;
end;
$$;

-- Row level security: every authenticated user only sees and mutates own rows.
--
-- These policies require a signed-in JWT. Run the example with
-- `--define=SUPABASE_EMAIL=... --define=SUPABASE_PASSWORD=...` (see the header
-- of `example/main.dart`); anonymous requests have no `auth.uid()` and are
-- rejected.
--
-- `synquill_supabase` needs a `SELECT` policy because writes return affected
-- rows via `.select()`, an `UPDATE` policy for `updateOne`/`replaceOne` and
-- `createOne` duplicate recovery, and a `DELETE` policy for `deleteOne` (which
-- also uses `.select()` to detect RLS-denied deletes). See
-- `synquill/doc/supabase-adapter.md` ("Create, Update, Replace & Delete
-- Semantics") for append-only and custom-transport setups.
alter table public.todos enable row level security;

drop policy if exists "todos_select_own" on public.todos;
create policy "todos_select_own"
  on public.todos
  for select
  to authenticated
  using (owner_id = auth.uid());

drop policy if exists "todos_insert_own" on public.todos;
create policy "todos_insert_own"
  on public.todos
  for insert
  to authenticated
  with check (owner_id = auth.uid());

drop policy if exists "todos_update_own" on public.todos;
create policy "todos_update_own"
  on public.todos
  for update
  to authenticated
  using (owner_id = auth.uid())
  with check (owner_id = auth.uid());

drop policy if exists "todos_delete_own" on public.todos;
create policy "todos_delete_own"
  on public.todos
  for delete
  to authenticated
  using (owner_id = auth.uid());

revoke all on public.todos from anon;
grant select, insert, update, delete on public.todos to authenticated;
grant all on public.todos to service_role;
