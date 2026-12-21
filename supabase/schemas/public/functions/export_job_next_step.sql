-- The next step of a job, with what the caller needs to perform it. A job
-- whose ZIP is complete is completed here. Returns { step: 'done', ... } with
-- the summary once complete.
CREATE OR REPLACE FUNCTION public.export_job_next_step (
  p_job_id uuid
)
  RETURNS jsonb
  LANGUAGE plpgsql
  SET search_path TO ''
  AS $function$
declare
  v_job  public.export_jobs;
  v_step text;
  v_zip  public.zip_jobs;
  v_out  jsonb;
begin
  select * into v_job from public.export_jobs j where j.id = p_job_id;
  if not found then
    raise exception using errcode = 'FT105', message = 'export job not found';
  end if;
  if v_job.journal_run_id is null and v_job.status <> 'complete' then
    raise exception using errcode = 'FT105', message = 'the export job''s journal run expired';
  end if;

  v_step := public.export_job_current_step(p_job_id);

  if v_step = 'zip_build' then
    select * into v_zip from public.zip_jobs z where z.id = v_job.zip_job_id;
    if not found then
      raise exception using errcode = 'FT105', message = 'the export job''s ZIP job expired';
    end if;
    if v_zip.status = 'complete' then
      update public.export_jobs j
         set status = 'complete', completed_at = now(),
             archive_bucket = v_zip.archive_bucket, archive_path = v_zip.archive_path,
             expires_at = v_zip.expires_at
       where j.id = p_job_id;
      v_step := 'done';
    end if;
  end if;

  v_out := jsonb_build_object('step', v_step, 'export_job_id', p_job_id, 'journal_run_id', v_job.journal_run_id);

  if v_step = 'sync' then
    select v_out || jsonb_build_object(
             'position', s.position, 'workflow', s.workflow, 'connection_id', s.connection_id,
             'period_start', s.period_start, 'period_end', s.period_end)
      into v_out
      from public.export_job_syncs s
     where s.job_id = p_job_id and not s.done
     order by s.position
     limit 1;
  elsif v_step = 'map_accounts' then
    select v_out || jsonb_build_object('connection_id', c.connection_id)
      into v_out
      from public.journal_run_connections c
     where c.run_id = v_job.journal_run_id and c.position = v_job.accounts_mapped;
  elsif v_step = 'write_file' then
    select v_out || jsonb_build_object('file_name', f.file_name, 'bucket', f.bucket, 'path', f.path)
      into v_out
      from public.export_job_files f
     where f.job_id = p_job_id and f.stored_at is null
     order by f.position
     limit 1;
  elsif v_step = 'write_package_xml' then
    select v_out || jsonb_build_object('package_index', p.package_index)
      into v_out
      from public.export_job_packages p
     where p.job_id = p_job_id and p.xml_stored_at is null
     order by p.package_index
     limit 1;
  elsif v_step = 'package_zip_create' then
    -- document.xml first, then the PDFs named by their guid in upper case,
    -- exactly as document.xml names them.
    select v_out || jsonb_build_object(
             'package_index', p.package_index,
             'zip_file_name', p.file_name,
             'files', jsonb_build_array(jsonb_build_object('bucket', p.xml_bucket, 'path', p.xml_path, 'name', 'document.xml'))
                      || (select jsonb_agg(jsonb_build_object('bucket', d.pdf_bucket, 'path', d.pdf_path,
                                                              'name', upper(d.guid::text) || '.pdf') order by d.guid)
                            from public.export_job_documents d
                           where d.job_id = p.job_id and d.package_index = p.package_index))
      into v_out
      from public.export_job_packages p
     where p.job_id = p_job_id and p.zip_job_id is null
     order by p.package_index
     limit 1;
  elsif v_step = 'package_zip_build' then
    select v_out || jsonb_build_object('package_index', p.package_index, 'zip_job_id', p.zip_job_id)
      into v_out
      from public.export_job_packages p
      join public.zip_jobs z on z.id = p.zip_job_id
     where p.job_id = p_job_id and z.status <> 'complete'
     order by p.package_index
     limit 1;
  elsif v_step = 'zip_create' then
    select v_out || jsonb_build_object(
             'zip_file_name', 'fetchtax-export-' || to_char(v_job.period_start at time zone 'UTC', 'YYYYMM')
                              || '-' || to_char((v_job.period_end at time zone 'UTC') - interval '1 day', 'YYYYMM') || '.zip',
             'files', jsonb_agg(m.file order by m.ord))
      into v_out
      from (select f.position as ord, jsonb_build_object('bucket', f.bucket, 'path', f.path, 'name', f.file_name) as file
              from public.export_job_files f
             where f.job_id = p_job_id
            union all
            select 100000 + p.package_index, jsonb_build_object('bucket', z.archive_bucket, 'path', z.archive_path, 'name', p.file_name)
              from public.export_job_packages p
              join public.zip_jobs z on z.id = p.zip_job_id
             where p.job_id = p_job_id) m;
  elsif v_step = 'zip_build' then
    v_out := v_out || jsonb_build_object('zip_job_id', v_job.zip_job_id);
  elsif v_step = 'done' then
    v_out := v_out || jsonb_build_object('summary', public.export_job_summary(p_job_id));
  end if;

  return v_out;
end;
$function$;

REVOKE ALL ON FUNCTION "public"."export_job_next_step"(uuid) FROM PUBLIC, "anon";

GRANT EXECUTE ON FUNCTION "public"."export_job_next_step"(uuid) TO "authenticated";
