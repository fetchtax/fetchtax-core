-- The rows of the PRAP file: entries of the run, including the 12 months of
-- documents before the period, whose service period ends after the last day
-- of the period (UTC dates), with a net amount.
CREATE OR REPLACE FUNCTION public.export_prap_entries (
  p_job_id uuid
)
  RETURNS SETOF public.journal_entries
  LANGUAGE sql
  STABLE
  SET search_path TO ''
  AS $function$
  select e.*
    from public.export_jobs j
    join public.journal_entries e on e.run_id = j.journal_run_id
   where j.id = p_job_id
     and e.service_period_end is not null
     and (e.service_period_end at time zone 'UTC')::date > (j.period_end at time zone 'UTC')::date
     and e.presentment_net_amount <> 0;
$function$;

REVOKE ALL ON FUNCTION "public"."export_prap_entries"(uuid) FROM PUBLIC, "anon";

GRANT EXECUTE ON FUNCTION "public"."export_prap_entries"(uuid) TO "authenticated";
