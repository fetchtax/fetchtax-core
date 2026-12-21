-- Creates a run for the caller's connections. Billing documents are collected
-- from 12 months before period_end (or period_start, if earlier), so the PRAP
-- file sees every document whose service period can still be open at the end
-- of the period.
CREATE OR REPLACE FUNCTION public.journal_run_create (
  p_period_start   timestamp with time zone,
  p_period_end     timestamp with time zone,
  p_connection_ids uuid[],
  p_base_currency  text                     DEFAULT 'EUR'::text
)
  RETURNS jsonb
  LANGUAGE plpgsql
  SET search_path TO ''
  AS $function$
declare
  v_run     public.journal_runs;
  v_ids     uuid[];
  v_missing uuid;
begin
  if p_period_start is null or p_period_end is null or p_period_end <= p_period_start then
    raise exception using errcode = 'FT104', message = 'the period must end after it starts';
  end if;

  select array_agg(x.id order by x.ord) into v_ids
    from (select distinct on (u.id) u.id, u.ord
            from unnest(p_connection_ids) with ordinality as u(id, ord)
           where u.id is not null
           order by u.id, u.ord) x;

  select u.id into v_missing
    from unnest(coalesce(v_ids, '{}')) as u(id)
   where not exists (select 1 from public.connections c where c.id = u.id)
   limit 1;
  if v_missing is not null or v_ids is null then
    raise exception using errcode = 'FT105', message = 'connection not found';
  end if;

  insert into public.journal_runs (period_start, period_end, documents_start, base_currency)
  values (
    p_period_start, p_period_end,
    least(p_period_start, ((p_period_end at time zone 'UTC') - interval '12 months') at time zone 'UTC'),
    upper(coalesce(p_base_currency, 'EUR')))
  returning * into v_run;

  insert into public.journal_run_connections (run_id, connection_id, position, source, next_month, expires_at)
  select v_run.id, c.id, u.ord - 1, c.source,
         date_trunc('month', v_run.documents_start at time zone 'UTC')::date, v_run.expires_at
    from unnest(v_ids) with ordinality as u(id, ord)
    join public.connections c on c.id = u.id;

  return public.journal_run_summary(v_run.id);
end;
$function$;

REVOKE ALL ON FUNCTION "public"."journal_run_create"(timestamp WITH time zone, timestamp WITH time zone, uuid[], text) FROM PUBLIC, "anon";

GRANT EXECUTE ON FUNCTION "public"."journal_run_create"(timestamp WITH time zone, timestamp WITH time zone, uuid[], text) TO "authenticated";
