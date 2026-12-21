-- Builds one calendar month (UTC) of one connection of the run: normalises
-- the source data of that month and writes its journal entries. Months are
-- built in order, so entries are numbered in order of occurrence. Returns the
-- run's summary; done is true once every connection is built.
CREATE OR REPLACE FUNCTION public.journal_run_step (
  p_run_id uuid
)
  RETURNS jsonb
  LANGUAGE plpgsql
  SET search_path TO ''
  AS $function$
declare
  v_run  public.journal_runs;
  v_conn public.journal_run_connections;
  v_from timestamptz;
  v_to   timestamptz;
begin
  select * into v_run from public.journal_runs r where r.id = p_run_id for update;
  if not found then
    raise exception using errcode = 'FT105', message = 'journal run not found';
  end if;

  select * into v_conn
    from public.journal_run_connections c
   where c.run_id = p_run_id and c.next_month is not null
   order by c.position
   limit 1;

  if found then
    v_from := greatest(v_run.documents_start, v_conn.next_month::timestamp at time zone 'UTC');
    v_to := least(v_run.period_end, (v_conn.next_month + interval '1 month') at time zone 'UTC');

    case v_conn.source
      when 'stripe' then perform public.normalize_stripe(p_run_id, v_conn.connection_id, v_from, v_to);
      when 'shopify' then perform public.normalize_shopify(p_run_id, v_conn.connection_id, v_from, v_to);
      when 'paypal' then perform public.normalize_paypal(p_run_id, v_conn.connection_id, v_from, v_to);
    end case;
    perform public.journal_write_entries(p_run_id, v_conn.connection_id, v_from, v_to);

    update public.journal_run_connections c
       set next_month = case when v_to >= v_run.period_end then null
                             else (v_conn.next_month + interval '1 month')::date end,
           entry_count = coalesce((select max(e.per_connection_sequence_number)
                                     from public.journal_entries e
                                    where e.run_id = p_run_id and e.connection_id = v_conn.connection_id), 0)
     where c.run_id = p_run_id and c.connection_id = v_conn.connection_id;
  end if;

  if not exists (select 1 from public.journal_run_connections c
                  where c.run_id = p_run_id and c.next_month is not null) then
    update public.journal_runs r
       set status = 'complete', completed_at = coalesce(r.completed_at, now())
     where r.id = p_run_id;
  end if;

  return public.journal_run_summary(p_run_id);
end;
$function$;

REVOKE ALL ON FUNCTION "public"."journal_run_step"(uuid) FROM PUBLIC, "anon";

GRANT EXECUTE ON FUNCTION "public"."journal_run_step"(uuid) TO "authenticated";
