-- Disconnecting a connection (docs/connections.md, "Removing a connection"):
-- POST adapter-<source>/disconnect deletes a connection with everything the
-- engine synchronised or derived from it, in bounded batches (ground rules
-- 4, statement timeout), files first.
--
--   connection_files(connection_id, owner_id)       the connection's files:
--       every object under <owner>/<connection>/ in any bucket (the archived
--       invoice PDFs today)
--   connection_disconnect(connection_id, owner_id, source, limit)
--       deletes up to limit rows of the tables that carry the connection,
--       leaves first, then the connection itself once nothing is left.
--       Returns { rows_deleted, done }.
--
-- Both are security invoker and filter on the connection and its owner, so
-- row level security still applies to a user's token.

-- The disconnect route deletes with the secret key, as service_role, like
-- connect writes (ground rules 3.5, 3.11).
grant delete on public.connections to service_role;

create function public.connection_files(p_connection_id uuid, p_owner_id uuid)
returns table (bucket text, path text)
language sql
stable
security invoker
set search_path = ''
as $$
  select o.bucket_id, o.name
    from storage.objects o
   where o.name like p_owner_id::text || '/' || p_connection_id::text || '/%'
     and exists (select 1 from public.connections c where c.id = p_connection_id and c.owner_id = p_owner_id)
   order by o.bucket_id, o.name;
$$;

create function public.connection_disconnect(p_connection_id uuid, p_owner_id uuid, p_source text, p_limit integer default 20000)
returns jsonb
language plpgsql
security invoker
set search_path = ''
as $$
declare
  v_left  integer := least(greatest(coalesce(p_limit, 20000), 1), 50000);
  v_count integer;
  v_total integer := 0;
  t       record;
begin
  perform set_config('fetchtax.include_expired', 'on', true);
  if not exists (select 1 from public.connections c
                  where c.id = p_connection_id and c.owner_id = p_owner_id and c.source = p_source) then
    raise exception using errcode = 'FT105', message = 'connection not found';
  end if;

  -- Every table with connection_id and owner_id, those that other such
  -- tables reference last, so no delete cascades into a big batch.
  for t in
    with recursive tabs as (
      select c.oid, c.relname
        from pg_class c join pg_namespace n on n.oid = c.relnamespace
       where n.nspname = 'public' and c.relkind = 'r' and c.relname <> 'connections'
         and exists (select 1 from pg_attribute a where a.attrelid = c.oid and a.attname = 'connection_id' and not a.attisdropped)
         and exists (select 1 from pg_attribute a where a.attrelid = c.oid and a.attname = 'owner_id' and not a.attisdropped)
    ),
    refs as (
      select k.conrelid as child, k.confrelid as parent
        from pg_constraint k
       where k.contype = 'f' and k.conrelid <> k.confrelid
         and k.conrelid in (select oid from tabs) and k.confrelid in (select oid from tabs)
    ),
    depth (oid, d) as (
      select oid, 0 from tabs
      union all
      select r.parent, depth.d + 1 from depth join refs r on r.child = depth.oid
    )
    select tabs.relname
      from tabs join (select oid, max(d) as d from depth group by oid) x on x.oid = tabs.oid
     order by x.d, tabs.relname
  loop
    exit when v_left <= 0;
    execute format(
      'delete from public.%1$I t where t.ctid in (select p.ctid from public.%1$I p
         where p.connection_id = $1 and p.owner_id = $2 limit $3)', t.relname)
      using p_connection_id, p_owner_id, v_left;
    get diagnostics v_count = row_count;
    v_total := v_total + v_count;
    v_left := v_left - v_count;
  end loop;

  if v_left > 0 then
    delete from public.connections c where c.id = p_connection_id and c.owner_id = p_owner_id;
    return jsonb_build_object('rows_deleted', v_total + 1, 'done', true);
  end if;
  return jsonb_build_object('rows_deleted', v_total, 'done', false);
end;
$$;

revoke execute on function
  public.connection_files(uuid, uuid),
  public.connection_disconnect(uuid, uuid, text, integer)
from public, anon;

grant execute on function
  public.connection_files(uuid, uuid),
  public.connection_disconnect(uuid, uuid, text, integer)
to authenticated;
