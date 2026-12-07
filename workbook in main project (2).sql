-- ============================================================================
-- Recovery Workbook — tables in the MAIN Thrive project (12/7/26)
-- Run once in the SQL editor of brandonb@thrivepeersupport.com's Project
-- (fussjixekyhwuromauff). Safe to re-run.
--
-- The Workbook moves out of its own project (thrive-recovery-workbook-2) into
-- the main project, so staff use one login everywhere. It starts fresh: the
-- old project only held test records.
--
-- Rules:
--   - only signed-in Thrive staff (@thrivepeersupport.com) can use it
--   - a provider sees a client only if they added the client or were given access
--   - every save goes through a checked function and records who saved it
--   - clients don't sign in (no client logins for now)
--   - the public key gets nothing
-- Tables are prefixed wb_ so they can't clash with anything else here.
-- ============================================================================

create extension if not exists pgcrypto;

create table if not exists public.wb_clients (
  id          uuid primary key default gen_random_uuid(),
  full_name   text not null check (length(full_name) between 1 and 160),
  county      text check (county is null or length(county) <= 60),
  archived    boolean not null default false,
  created_by  uuid references auth.users(id) default auth.uid(),
  created_at  timestamptz not null default now()
);

create table if not exists public.wb_client_access (
  id              uuid primary key default gen_random_uuid(),
  client_id       uuid not null references public.wb_clients(id) on delete cascade,
  provider_email  text not null,
  added_by        uuid references auth.users(id),
  added_at        timestamptz not null default now(),
  unique (client_id, provider_email)
);

create table if not exists public.wb_progress (
  id                 uuid primary key default gen_random_uuid(),
  client_id          uuid not null references public.wb_clients(id) on delete cascade,
  track              text not null check (track in ('sud','mh','comorbid','resources','careteam','checkin','visitprep','toolbox','exposure')),
  data               jsonb not null default '{}'::jsonb,
  total_prompts      integer not null default 0,
  completed_prompts  integer not null default 0,
  updated_at         timestamptz not null default now(),
  updated_by         uuid references auth.users(id),
  unique (client_id, track)
);
create index if not exists wb_progress_client_idx on public.wb_progress (client_id);
create index if not exists wb_client_access_client_idx on public.wb_client_access (client_id);

-- ── Checks ────────────────────────────────────────────────────────────────
create or replace function public.wb_is_staff()
returns boolean language sql stable security definer set search_path = public as $$
  select auth.uid() is not null
     and lower(coalesce(auth.jwt() ->> 'email', '')) like '%@thrivepeersupport.com';
$$;

create or replace function public.wb_has_client_access(cid uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select public.wb_is_staff() and exists (
    select 1 from public.wb_clients c
    where c.id = cid
      and ( c.created_by = auth.uid()
            or exists (select 1 from public.wb_client_access a
                       where a.client_id = c.id
                         and lower(a.provider_email) = lower(coalesce(auth.jwt() ->> 'email', ''))) )
  );
$$;

-- ── Writes (each checks first, then writes) ──────────────────────────────
create or replace function public.wb_create_client(p_full_name text, p_county text default null)
returns public.wb_clients language plpgsql security definer set search_path = public as $$
declare r public.wb_clients;
begin
  if not public.wb_is_staff() then raise exception 'Only Thrive staff can add clients'; end if;
  insert into public.wb_clients (full_name, county, created_by)
  values (trim(p_full_name), nullif(trim(coalesce(p_county,'')), ''), auth.uid())
  returning * into r;
  return r;
end $$;

create or replace function public.wb_save_progress(p_client_id uuid, p_track text, p_data jsonb, p_total int, p_completed int)
returns public.wb_progress language plpgsql security definer set search_path = public as $$
declare r public.wb_progress;
begin
  if not public.wb_has_client_access(p_client_id) then raise exception 'No access to this client'; end if;
  insert into public.wb_progress (client_id, track, data, total_prompts, completed_prompts, updated_at, updated_by)
  values (p_client_id, p_track, coalesce(p_data,'{}'::jsonb), coalesce(p_total,0), coalesce(p_completed,0), now(), auth.uid())
  on conflict (client_id, track) do update
    set data = excluded.data, total_prompts = excluded.total_prompts,
        completed_prompts = excluded.completed_prompts, updated_at = now(), updated_by = auth.uid()
  returning * into r;
  return r;
end $$;

create or replace function public.wb_add_provider_access(p_client_id uuid, p_email text)
returns public.wb_client_access language plpgsql security definer set search_path = public as $$
declare r public.wb_client_access; e text := lower(trim(coalesce(p_email,'')));
begin
  if not public.wb_has_client_access(p_client_id) then raise exception 'No access to this client'; end if;
  if e not like '%@thrivepeersupport.com' then raise exception 'Only Thrive staff emails can be given access'; end if;
  insert into public.wb_client_access (client_id, provider_email, added_by)
  values (p_client_id, e, auth.uid())
  on conflict (client_id, provider_email) do update set added_by = excluded.added_by
  returning * into r;
  return r;
end $$;

-- ── Row rules ────────────────────────────────────────────────────────────
alter table public.wb_clients       enable row level security;
alter table public.wb_client_access enable row level security;
alter table public.wb_progress      enable row level security;

revoke all on public.wb_clients, public.wb_client_access, public.wb_progress from anon, authenticated;
grant select on public.wb_clients to authenticated;
grant update (full_name, county, archived) on public.wb_clients to authenticated;
grant select, delete on public.wb_client_access to authenticated;
grant select on public.wb_progress to authenticated;

drop policy if exists wb_clients_select on public.wb_clients;
create policy wb_clients_select on public.wb_clients for select to authenticated using (public.wb_has_client_access(id));
drop policy if exists wb_clients_update on public.wb_clients;
create policy wb_clients_update on public.wb_clients for update to authenticated
  using (public.wb_has_client_access(id)) with check (public.wb_has_client_access(id));

drop policy if exists wb_access_select on public.wb_client_access;
create policy wb_access_select on public.wb_client_access for select to authenticated using (public.wb_has_client_access(client_id));
drop policy if exists wb_access_delete on public.wb_client_access;
create policy wb_access_delete on public.wb_client_access for delete to authenticated using (public.wb_has_client_access(client_id));

drop policy if exists wb_progress_select on public.wb_progress;
create policy wb_progress_select on public.wb_progress for select to authenticated using (public.wb_has_client_access(client_id));

revoke all on function public.wb_is_staff(), public.wb_has_client_access(uuid),
  public.wb_create_client(text, text), public.wb_save_progress(uuid, text, jsonb, int, int),
  public.wb_add_provider_access(uuid, text) from public, anon;
grant execute on function public.wb_is_staff(), public.wb_has_client_access(uuid),
  public.wb_create_client(text, text), public.wb_save_progress(uuid, text, jsonb, int, int),
  public.wb_add_provider_access(uuid, text) to authenticated;

-- Check: should show 3 tables with row protection on.
select relname as table_name, relrowsecurity as row_protection_on
from pg_class where relname in ('wb_clients','wb_client_access','wb_progress') order by relname;
