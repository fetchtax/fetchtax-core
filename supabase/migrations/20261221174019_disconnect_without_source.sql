SET local check_function_bodies = off;

DROP FUNCTION "public"."connection_disconnect"(uuid, uuid, text, integer);

CREATE OR REPLACE FUNCTION public.connection_disconnect (
  p_connection_id uuid,
  p_owner_id      uuid,
  p_limit         integer DEFAULT 20000
)
  RETURNS jsonb
  LANGUAGE plpgsql
  SET search_path TO ''
  AS $function$
declare
  v_left  integer := least(greatest(coalesce(p_limit, 20000), 1), 50000);
  v_count integer;
  v_total integer := 0;
  t       record;
begin
  perform set_config('fetchtax.include_expired', 'on', true);
  if not exists (select 1 from public.connections c
                  where c.id = p_connection_id and c.owner_id = p_owner_id) then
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
$function$;

REVOKE ALL ON FUNCTION "public"."connection_disconnect"(uuid, uuid, integer) FROM PUBLIC, "anon";

COMMENT ON TABLE "public"."connections" IS 'category: persistent. One account a user connected at a data source (source). settings: what the adapter needs in clear, such as the account id under a platform key. secrets: the user''s key, encrypted by source-connect. Users read and delete their rows; only source-connect and source-disconnect write them, with the secret key (ground rules 2.14, 3.10).';

GRANT EXECUTE ON FUNCTION "public"."connection_disconnect"(uuid, uuid, integer) TO "authenticated";

REVOKE ALL ON FUNCTION "public"."connection_disconnect"(uuid, uuid, integer) FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."connection_disconnect"(uuid, uuid, integer) TO "postgres";

GRANT EXECUTE ON FUNCTION "public"."connection_disconnect"(uuid, uuid, integer) TO "service_role";
