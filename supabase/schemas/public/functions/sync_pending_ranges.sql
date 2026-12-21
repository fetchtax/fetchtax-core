-- The parts of [p_start, p_end) that the entity hasn't covered yet, cut into
-- pieces of at most p_max_hours (0 or null: not cut), in order. The sync
-- workflows store each piece completely and then mark it covered.
CREATE OR REPLACE FUNCTION public.sync_pending_ranges (
  p_connection_id uuid,
  p_entity        text,
  p_start         timestamp with time zone,
  p_end           timestamp with time zone,
  p_max_hours     integer                  DEFAULT 24
)
  RETURNS TABLE (
    range_start timestamp with time zone,
    range_end   timestamp with time zone
  )
  LANGUAGE plpgsql
  STABLE
  SET search_path TO ''
  AS $function$
declare
  v_gaps tstzmultirange;
  v_step interval;
begin
  if p_start is null or p_end is null or p_end < p_start then
    raise exception using errcode = 'FT104', message = 'a sync period needs a start before its end';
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
$function$;

REVOKE ALL ON FUNCTION "public"."sync_pending_ranges"(uuid, text, timestamp WITH time zone, timestamp WITH time zone, integer) FROM PUBLIC, "anon";

GRANT EXECUTE ON FUNCTION "public"."sync_pending_ranges"(uuid, text, timestamp WITH time zone, timestamp WITH time zone, integer) TO "authenticated";
