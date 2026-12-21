-- Records the ZIP job ZIP - Create Job made for the job's files.
CREATE OR REPLACE FUNCTION public.export_job_zip_created (
  p_job_id     uuid,
  p_zip_job_id uuid
)
  RETURNS jsonb
  LANGUAGE plpgsql
  SET search_path TO ''
  AS $function$
begin
  perform public.export_job_check_step(p_job_id, 'zip_create');
  if not exists (select 1 from public.zip_jobs z where z.id = p_zip_job_id) then
    raise exception using errcode = 'FT105', message = 'ZIP job not found';
  end if;
  update public.export_jobs j set zip_job_id = p_zip_job_id where j.id = p_job_id;
  return jsonb_build_object('export_job_id', p_job_id, 'zip_job_id', p_zip_job_id);
end;
$function$;

REVOKE ALL ON FUNCTION "public"."export_job_zip_created"(uuid, uuid) FROM PUBLIC, "anon";

GRANT EXECUTE ON FUNCTION "public"."export_job_zip_created"(uuid, uuid) TO "authenticated";
