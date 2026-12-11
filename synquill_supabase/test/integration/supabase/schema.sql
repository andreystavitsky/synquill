-- Integration-test schema for `synquill_supabase`.
--
-- Apply this file against a *local* Supabase stack started with
-- `supabase start`. `README.md` next to this file contains the exact commands
-- (including how to apply this script as a local migration).
--
-- The fixture is deliberately small but exercises every guarantee the
-- connector relies on:
--
--   synquill_parents      owner-scoped RLS parent table (FK target).
--   synquill_items        owner-scoped RLS; FK -> parents (23503), unique
--                         `code` (23505), NOT NULL `title` (23502) and
--                         CHECK `priority >= 0` (23514) violations.
--                         REPLICA IDENTITY FULL + `supabase_realtime`
--                         membership for the WebSocket tests.
--   synquill_append_only  RLS with SELECT + INSERT only, no UPDATE/DELETE
--                         policy (`isAppendOnly => true`).
--   synquill_shared_items SELECT for every `authenticated` user, but
--                         INSERT/UPDATE/DELETE only for the row owner
--                         (a row that is readable but not writable).
--
-- Dropping the tables first makes the script idempotent: re-running it
-- recreates a clean fixture (dropping a table also removes it from the
-- `supabase_realtime` publication).

drop table if exists public.synquill_items cascade;
drop table if exists public.synquill_append_only cascade;
drop table if exists public.synquill_shared_items cascade;
drop table if exists public.synquill_parents cascade;

-- ---------------------------------------------------------------------------
-- Tables
-- ---------------------------------------------------------------------------

create table public.synquill_parents (
  id text primary key,
  owner_id uuid not null,
  name text not null,
  created_at timestamptz not null default now()
);

create table public.synquill_items (
  id text primary key,
  owner_id uuid not null,
  parent_id text references public.synquill_parents (id) on delete cascade,
  code text unique,
  title text not null,
  priority integer not null check (priority >= 0),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create table public.synquill_append_only (
  id text primary key,
  owner_id uuid not null,
  body text not null
);

create table public.synquill_shared_items (
  id text primary key,
  owner_id uuid not null,
  title text not null
);

-- ---------------------------------------------------------------------------
-- Privileges (least privilege: `anon` gets nothing, the tests always sign in)
-- ---------------------------------------------------------------------------

revoke all on public.synquill_parents from anon;
revoke all on public.synquill_items from anon;
revoke all on public.synquill_append_only from anon;
revoke all on public.synquill_shared_items from anon;

grant select, insert, update, delete
  on public.synquill_parents to authenticated;
grant select, insert, update, delete
  on public.synquill_items to authenticated;
-- Append-only table: intentionally write-once. `authenticated` gets no
-- UPDATE/DELETE grant, so PostgREST answers `42501` (insufficient_privilege)
-- rather than reporting "0 rows affected".
grant select, insert
  on public.synquill_append_only to authenticated;
grant select, insert, update, delete
  on public.synquill_shared_items to authenticated;

-- The service-role key used by the tests to seed and clean up data bypasses
-- RLS, but still needs table privileges.
grant all on public.synquill_parents to service_role;
grant all on public.synquill_items to service_role;
grant all on public.synquill_append_only to service_role;
grant all on public.synquill_shared_items to service_role;

-- ---------------------------------------------------------------------------
-- Row level security
-- ---------------------------------------------------------------------------

alter table public.synquill_parents enable row level security;
alter table public.synquill_items enable row level security;
alter table public.synquill_append_only enable row level security;
alter table public.synquill_shared_items enable row level security;

-- synquill_parents: full CRUD, owner only.
create policy synquill_parents_select_own
  on public.synquill_parents for select to authenticated
  using (owner_id = auth.uid());

create policy synquill_parents_insert_own
  on public.synquill_parents for insert to authenticated
  with check (owner_id = auth.uid());

create policy synquill_parents_update_own
  on public.synquill_parents for update to authenticated
  using (owner_id = auth.uid())
  with check (owner_id = auth.uid());

create policy synquill_parents_delete_own
  on public.synquill_parents for delete to authenticated
  using (owner_id = auth.uid());

-- synquill_items: full CRUD, owner only.
create policy synquill_items_select_own
  on public.synquill_items for select to authenticated
  using (owner_id = auth.uid());

create policy synquill_items_insert_own
  on public.synquill_items for insert to authenticated
  with check (owner_id = auth.uid());

create policy synquill_items_update_own
  on public.synquill_items for update to authenticated
  using (owner_id = auth.uid())
  with check (owner_id = auth.uid());

create policy synquill_items_delete_own
  on public.synquill_items for delete to authenticated
  using (owner_id = auth.uid());

-- synquill_append_only: SELECT + INSERT only. `authenticated` deliberately has
-- no SQL `UPDATE`/`DELETE` grant above (`grant select, insert`), so a write
-- attempt is rejected by Postgres with `42501` (insufficient_privilege) - it is
-- **not** silently reported as "0 rows affected". On top of the missing grant,
-- no RLS `UPDATE`/`DELETE` policies exist either, so a role holding the grant
-- would still match no rows. `isAppendOnly => true` is what lets the adapter
-- skip that rejected write path.
create policy synquill_append_only_select_own
  on public.synquill_append_only for select to authenticated
  using (owner_id = auth.uid());

create policy synquill_append_only_insert_own
  on public.synquill_append_only for insert to authenticated
  with check (owner_id = auth.uid());

-- synquill_shared_items: readable by every authenticated user, writable only
-- by the owner. User B can therefore read A's row but neither update it
-- (`ApiExceptionNotFound`) nor take it over with `createOne`
-- (`AuthorizationException` from the `selectOne` fallback).
create policy synquill_shared_items_select_authenticated
  on public.synquill_shared_items for select to authenticated
  using (true);

create policy synquill_shared_items_insert_own
  on public.synquill_shared_items for insert to authenticated
  with check (owner_id = auth.uid());

create policy synquill_shared_items_update_own
  on public.synquill_shared_items for update to authenticated
  using (owner_id = auth.uid())
  with check (owner_id = auth.uid());

create policy synquill_shared_items_delete_own
  on public.synquill_shared_items for delete to authenticated
  using (owner_id = auth.uid());

-- ---------------------------------------------------------------------------
-- Realtime: full old-row payloads for UPDATE/DELETE and publication membership
-- ---------------------------------------------------------------------------

alter table public.synquill_items replica identity full;

do $$
begin
  if not exists (
    select 1
      from pg_publication
     where pubname = 'supabase_realtime'
  ) then
    execute 'create publication supabase_realtime';
  end if;
end
$$;

do $$
begin
  if not exists (
    select 1
      from pg_publication_tables
     where pubname = 'supabase_realtime'
       and schemaname = 'public'
       and tablename = 'synquill_items'
  ) then
    execute 'alter publication supabase_realtime add table public.synquill_items';
  end if;
end
$$;
