-- The entries an export books: those of the period (the run also holds
-- earlier billing documents, for the PRAP file) with a non-zero amount.
CREATE OR REPLACE FUNCTION public.export_job_entries (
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
     and e.occurred_at >= j.period_start and e.occurred_at < j.period_end
     and e.presentment_amount <> 0;
$function$;

REVOKE ALL ON FUNCTION "public"."export_job_entries"(uuid) FROM PUBLIC, "anon";

GRANT EXECUTE ON FUNCTION "public"."export_job_entries"(uuid) TO "authenticated";
