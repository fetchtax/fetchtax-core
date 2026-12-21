CREATE OR REPLACE FUNCTION public.export_job_summary (
  p_job_id uuid
)
  RETURNS jsonb
  LANGUAGE sql
  STABLE
  SET search_path TO ''
  AS $function$
  select jsonb_build_object(
    'export_job_id', j.id,
    'status', j.status,
    'done', j.status = 'complete',
    'step', case when j.status = 'complete' then 'done' else public.export_job_current_step(j.id) end,
    'period_start', j.period_start,
    'period_end', j.period_end,
    'base_currency', j.base_currency,
    'journal_run_id', j.journal_run_id,
    'zip_job_id', j.zip_job_id,
    'archive_bucket', j.archive_bucket,
    'archive_path', j.archive_path,
    'files', coalesce((
      select jsonb_agg(jsonb_build_object(
               'file_name', f.file_name, 'kind', f.kind, 'period', f.period,
               'entry_count', f.entry_count, 'byte_size', f.byte_size, 'stored', f.stored_at is not null)
             order by f.position)
        from public.export_job_files f where f.job_id = j.id), '[]'::jsonb)
      || coalesce((
      select jsonb_agg(jsonb_build_object(
               'file_name', p.file_name, 'kind', 'dxso', 'period', null,
               'entry_count', p.document_count, 'byte_size', z.archive_size,
               'stored', z.status is not distinct from 'complete')
             order by p.package_index)
        from public.export_job_packages p
        left join public.zip_jobs z on z.id = p.zip_job_id
       where p.job_id = j.id), '[]'::jsonb),
    'documents', (select count(*) from public.export_job_documents d where d.job_id = j.id),
    'created_at', j.created_at,
    'completed_at', j.completed_at,
    'expires_at', j.expires_at)
  from public.export_jobs j
  where j.id = p_job_id;
$function$;

REVOKE ALL ON FUNCTION "public"."export_job_summary"(uuid) FROM PUBLIC, "anon";

GRANT EXECUTE ON FUNCTION "public"."export_job_summary"(uuid) TO "authenticated";
