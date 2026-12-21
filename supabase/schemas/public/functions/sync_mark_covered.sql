-- Record [p_start, p_end) as completely synchronised. The end is clamped to
-- now(), so a period reaching into the future is never covered beyond the
-- moment it was read. Returns the entity's coverage.
CREATE OR REPLACE FUNCTION public.sync_mark_covered (
  p_connection_id uuid,
  p_entity        text,
  p_start         timestamp with time zone,
  p_end           timestamp with time zone
)
  RETURNS jsonb
  LANGUAGE plpgsql
  SET search_path TO ''
  AS $function$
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
$function$;

REVOKE ALL ON FUNCTION "public"."sync_mark_covered"(uuid, text, timestamp WITH time zone, timestamp WITH time zone) FROM PUBLIC, "anon";

GRANT EXECUTE ON FUNCTION "public"."sync_mark_covered"(uuid, text, timestamp WITH time zone, timestamp WITH time zone) TO "authenticated";
