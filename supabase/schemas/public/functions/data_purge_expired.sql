-- Delete the caller's expiring rows past expires_at.
-- Returns the number of jobs deleted (export jobs, ZIP jobs and journal runs);
-- their child rows go with them.
CREATE OR REPLACE FUNCTION public.data_purge_expired()
  RETURNS integer
  LANGUAGE plpgsql
  SET search_path TO ''
  AS $function$
declare
  v_count integer;
  v_more  integer;
begin
  perform set_config('fetchtax.include_expired', 'on', true);
  delete from public.source_requests r where r.expires_at <= now();
  delete from public.engine_calls c where c.expires_at <= now();
  delete from public.export_job_documents d where d.expires_at <= now();
  delete from public.export_job_packages p where p.expires_at <= now();
  delete from public.export_job_files f where f.expires_at <= now();
  delete from public.export_job_account_rules r where r.expires_at <= now();
  delete from public.export_job_syncs s where s.expires_at <= now();
  delete from public.export_jobs j where j.expires_at <= now();
  get diagnostics v_count = row_count;
  delete from public.zip_job_members m where m.expires_at <= now();
  delete from public.zip_jobs j where j.expires_at <= now();
  get diagnostics v_more = row_count;
  v_count := v_count + v_more;
  delete from public.journal_runs r where r.expires_at <= now();
  get diagnostics v_more = row_count;
  return v_count + v_more;
end;
$function$;

REVOKE ALL ON FUNCTION "public"."data_purge_expired"() FROM PUBLIC, "anon";

GRANT EXECUTE ON FUNCTION "public"."data_purge_expired"() TO "authenticated";
