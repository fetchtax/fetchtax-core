-- Records the ZIP job that the zip-create-job step made for a package.
CREATE OR REPLACE FUNCTION public.export_job_package_zip_created (
  p_job_id        uuid,
  p_package_index integer,
  p_zip_job_id    uuid
)
  RETURNS jsonb
  LANGUAGE plpgsql
  SET search_path TO ''
  AS $function$
begin
  perform public.export_job_check_step(p_job_id, 'package_zip_create');
  if not exists (select 1 from public.zip_jobs z where z.id = p_zip_job_id) then
    raise exception using errcode = 'FT105', message = 'ZIP job not found';
  end if;
  update public.export_job_packages p set zip_job_id = p_zip_job_id
   where p.job_id = p_job_id and p.package_index = p_package_index and p.zip_job_id is null;
  if not found then
    raise exception using errcode = 'FT149', message = 'export_job_step_invalid: the package already has a ZIP job';
  end if;
  return jsonb_build_object('export_job_id', p_job_id, 'package_index', p_package_index, 'zip_job_id', p_zip_job_id);
end;
$function$;

REVOKE ALL ON FUNCTION "public"."export_job_package_zip_created"(uuid, integer, uuid) FROM PUBLIC, "anon";

GRANT EXECUTE ON FUNCTION "public"."export_job_package_zip_created"(uuid, integer, uuid) TO "authenticated";
