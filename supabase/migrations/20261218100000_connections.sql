-- Connections and sync coverage: the parts every adapter shares.
--
-- See docs/adapters.md and ground rules 2.14 to 2.19.
--
-- connections    One row per account a user connected at a data source.
--                Users read and delete their own rows but never write them:
--                only an adapter's `connect` route writes them, with the
--                Supabase secret key the integration sends (rules 2.16, 3.3,
--                3.11). `secrets` is encrypted by the edge function with a
--                key only the edge functions hold; the database never sees
--                it in clear.
-- sync_coverage  Which periods of which entity of a connection are already
--                synchronised. Written by the sync workflows with the user's
--                token, through sync_mark_covered.
--
-- Data categories (ground rules 4):
--   connections    persistent
--   sync_coverage  persistent
--
-- Limits (ground rules 4.5-4.7), each with its own name:
--   connections_settings_size_limit  settings is at most 4 KiB as text
--   connections_secrets_size_limit   secrets is at most 8 KiB as text
--   connections_per_user_limit       a user has at most 100 connections (FT101)
--   sync_period_limit                a sync period is at most 6 years (FT102)

-- ---------------------------------------------------------------------------
-- connections
-- ---------------------------------------------------------------------------

create table public.connections (
  id         uuid primary key default gen_random_uuid(),
  owner_id   uuid not null references auth.users (id) on delete cascade,
  source     text not null,
  settings   jsonb not null default '{}'::jsonb,
  secrets    jsonb,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),

  constraint connections_id_owner_unique unique (id, owner_id),
  constraint connections_source_valid check (source ~ '^[a-z][a-z0-9_]{1,30}$'),
  constraint connections_settings_valid check (jsonb_typeof(settings) = 'object'),
  constraint connections_secrets_valid check (secrets is null or jsonb_typeof(secrets) = 'object'),
  constraint connections_settings_size_limit check (octet_length(settings::text) <= 4096),
  constraint connections_secrets_size_limit check (secrets is null or octet_length(secrets::text) <= 8192)
);

comment on table public.connections is
  'category: persistent. One account a user connected at a data source (source). '
  'settings: what the adapter needs in clear, such as the account id under a platform key. '
  'secrets: the user''s key, encrypted by the adapter edge function. '
  'Users read and delete their rows; only an adapter''s connect route writes them, '
  'with the secret key (ground rules 2.16).';

create index connections_owner_idx on public.connections (owner_id);

-- At most 100 connections per user. The connect route inserts as service_role,
-- so the count can't rely on row level security.
create function public.connections_limit()
returns trigger
language plpgsql
security invoker
set search_path = ''
as $$
begin
  if (select count(*) from public.connections c where c.owner_id = new.owner_id) >= 100 then
    raise exception using errcode = 'FT101',
      message = 'connections_per_user_limit: a user has at most 100 connections';
  end if;
  return new;
end;
$$;

create trigger connections_limit
  before insert on public.connections
  for each row execute function public.connections_limit();

-- A connection's id, owner and source never change; updated_at follows edits.
create function public.connections_guard()
returns trigger
language plpgsql
security invoker
set search_path = ''
as $$
begin
  if new.id <> old.id or new.owner_id <> old.owner_id or new.source <> old.source then
    raise exception using errcode = 'FT103', message = 'a connection''s id, owner and source cannot change';
  end if;
  new.updated_at := now();
  return new;
end;
$$;

create trigger connections_guard
  before update on public.connections
  for each row execute function public.connections_guard();

alter table public.connections enable row level security;

create policy connections_select on public.connections
  for select to authenticated
  using (owner_id = (select auth.uid()));

create policy connections_delete on public.connections
  for delete to authenticated
  using (owner_id = (select auth.uid()));

-- No insert or update for users (ground rules 2.16). The adapters' connect
-- routes write with the secret key, as service_role, which bypasses row level
-- security but still needs these privileges (ground rules 3.5).
revoke all on public.connections from anon, authenticated, service_role;
grant select, delete on public.connections to authenticated;
grant select, insert, update on public.connections to service_role;

-- ---------------------------------------------------------------------------
-- sync_coverage
-- ---------------------------------------------------------------------------

create table public.sync_coverage (
  owner_id      uuid not null default auth.uid() references auth.users (id) on delete cascade,
  connection_id uuid not null,
  entity        text not null,
  covered       tstzmultirange not null default '{}'::tstzmultirange,
  updated_at    timestamptz not null default now(),

  primary key (connection_id, entity),
  constraint sync_coverage_connection_fk foreign key (connection_id, owner_id)
    references public.connections (id, owner_id) on delete cascade,
  constraint sync_coverage_entity_valid check (entity ~ '^[a-z][a-z0-9_]{1,40}$')
);

comment on table public.sync_coverage is
  'category: persistent. The periods of one entity of a connection that are completely '
  'synchronised. A period is added only after its last page is stored, so an interrupted '
  'sync repeats it.';

create index sync_coverage_owner_idx on public.sync_coverage (owner_id);

alter table public.sync_coverage enable row level security;

create policy sync_coverage_select on public.sync_coverage
  for select to authenticated
  using (owner_id = (select auth.uid()));

create policy sync_coverage_insert on public.sync_coverage
  for insert to authenticated
  with check (owner_id = (select auth.uid()));

create policy sync_coverage_update on public.sync_coverage
  for update to authenticated
  using (owner_id = (select auth.uid()))
  with check (owner_id = (select auth.uid()));

create policy sync_coverage_delete on public.sync_coverage
  for delete to authenticated
  using (owner_id = (select auth.uid()));

revoke all on public.sync_coverage from anon, authenticated;
grant select, insert, update, delete on public.sync_coverage to authenticated;

-- The parts of [p_start, p_end) that the entity hasn't covered yet, cut into
-- pieces of at most p_max_hours (0 or null: not cut), in order. The sync
-- workflows store each piece completely and then mark it covered.
create function public.sync_pending_ranges(
  p_connection_id uuid,
  p_entity        text,
  p_start         timestamptz,
  p_end           timestamptz,
  p_max_hours     integer default 24
)
returns table (range_start timestamptz, range_end timestamptz)
language plpgsql
stable
security invoker
set search_path = ''
as $$
declare
  v_gaps tstzmultirange;
  v_step interval;
begin
  if p_start is null or p_end is null or p_end < p_start then
    raise exception using errcode = 'FT104', message = 'a sync period needs a start before its end';
  end if;
  if p_end - p_start > interval '6 years' then
    raise exception using errcode = 'FT102', message = 'sync_period_limit: a sync period is at most 6 years';
  end if;
  if not exists (select 1 from public.connections c where c.id = p_connection_id) then
    raise exception using errcode = 'FT105', message = 'connection not found';
  end if;

  v_gaps := tstzmultirange(tstzrange(p_start, p_end, '[)'))
    - coalesce((select s.covered from public.sync_coverage s
                 where s.connection_id = p_connection_id and s.entity = p_entity),
               '{}'::tstzmultirange);

  if coalesce(p_max_hours, 0) <= 0 then
    return query
      select lower(r), upper(r) from unnest(v_gaps) r where not isempty(r) order by lower(r);
    return;
  end if;

  v_step := make_interval(hours => p_max_hours);
  return query
    select s, least(s + v_step, upper(r))
      from unnest(v_gaps) r,
           lateral generate_series(lower(r), upper(r) - interval '1 microsecond', v_step) s
     where not isempty(r)
     order by s;
end;
$$;

-- Record [p_start, p_end) as completely synchronised. The end is clamped to
-- now(), so a period reaching into the future is never covered beyond the
-- moment it was read. Returns the entity's coverage.
create function public.sync_mark_covered(
  p_connection_id uuid,
  p_entity        text,
  p_start         timestamptz,
  p_end           timestamptz
)
returns jsonb
language plpgsql
security invoker
set search_path = ''
as $$
declare
  v_end     timestamptz := least(p_end, now());
  v_covered tstzmultirange;
begin
  if not exists (select 1 from public.connections c where c.id = p_connection_id) then
    raise exception using errcode = 'FT105', message = 'connection not found';
  end if;

  if p_start is null or v_end is null or v_end <= p_start then
    select s.covered into v_covered from public.sync_coverage s
     where s.connection_id = p_connection_id and s.entity = p_entity;
    return jsonb_build_object('covered', coalesce(v_covered, '{}'::tstzmultirange)::text);
  end if;

  insert into public.sync_coverage as s (connection_id, entity, covered)
  values (p_connection_id, p_entity, tstzmultirange(tstzrange(p_start, v_end, '[)')))
  on conflict (connection_id, entity) do update
    set covered    = s.covered + excluded.covered,
        updated_at = now()
  returning s.covered into v_covered;

  return jsonb_build_object('covered', v_covered::text);
end;
$$;

-- ---------------------------------------------------------------------------
-- Clean-up (ground rules 5). Connections are persistent: Purge Expired leaves
-- them alone, Delete All deletes them, and their coverage goes with them.
-- ---------------------------------------------------------------------------

create or replace function public.data_delete_all()
returns integer
language plpgsql
security invoker
set search_path = ''
as $$
declare
  v_count integer;
begin
  perform set_config('fetchtax.include_expired', 'on', true);
  delete from public.zip_job_members m where m.owner_id = (select auth.uid());
  delete from public.zip_jobs j where j.owner_id = (select auth.uid());
  get diagnostics v_count = row_count;
  delete from public.sync_coverage s where s.owner_id = (select auth.uid());
  delete from public.connections c where c.owner_id = (select auth.uid());
  return v_count;
end;
$$;

-- ---------------------------------------------------------------------------
-- Privileges
-- ---------------------------------------------------------------------------

revoke execute on function
  public.connections_limit(),
  public.connections_guard(),
  public.sync_pending_ranges(uuid, text, timestamptz, timestamptz, integer),
  public.sync_mark_covered(uuid, text, timestamptz, timestamptz)
from public, anon;

grant execute on function
  public.sync_pending_ranges(uuid, text, timestamptz, timestamptz, integer),
  public.sync_mark_covered(uuid, text, timestamptz, timestamptz)
to authenticated;
