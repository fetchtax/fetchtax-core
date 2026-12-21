-- The step a job is at, without its details.
CREATE OR REPLACE FUNCTION public.export_job_current_step (
  p_job_id uuid
)
  RETURNS text
  LANGUAGE sql
  STABLE
  SET search_path TO ''
  AS $function$
  select case
    when j.status = 'complete' then 'done'
    when exists (select 1 from public.export_job_syncs s where s.job_id = j.id and not s.done) then 'sync'
    when (select r.status from public.journal_runs r where r.id = j.journal_run_id) is distinct from 'complete' then 'build_journal'
    when not j.rates_done then 'exchange_rates'
    when j.accounts_mapped < (select count(*) from public.journal_run_connections c where c.run_id = j.journal_run_id) then 'map_accounts'
    when not j.files_planned then 'plan_files'
    when not j.documents_planned then 'plan_documents'
    when exists (select 1 from public.export_job_files f where f.job_id = j.id and f.stored_at is null) then 'write_file'
    when exists (select 1 from public.export_job_packages p where p.job_id = j.id and p.xml_stored_at is null) then 'write_package_xml'
    when exists (select 1 from public.export_job_packages p where p.job_id = j.id and p.zip_job_id is null) then 'package_zip_create'
    when exists (select 1 from public.export_job_packages p
                   join public.zip_jobs z on z.id = p.zip_job_id
                  where p.job_id = j.id and z.status <> 'complete') then 'package_zip_build'
    when j.zip_job_id is null then 'zip_create'
    else 'zip_build'
  end
  from public.export_jobs j
  where j.id = p_job_id;
$function$;

REVOKE ALL ON FUNCTION "public"."export_job_current_step"(uuid) FROM PUBLIC, "anon";

GRANT EXECUTE ON FUNCTION "public"."export_job_current_step"(uuid) TO "authenticated";
