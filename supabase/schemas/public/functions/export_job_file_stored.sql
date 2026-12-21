-- Records a file as stored once Storage holds it with the rendered size.
CREATE OR REPLACE FUNCTION public.export_job_file_stored (
  p_job_id    uuid,
  p_file_name text
)
  RETURNS jsonb
  LANGUAGE plpgsql
  SET search_path TO ''
  AS $function$
declare
  v_file public.export_job_files;
  v_size bigint;
begin
  perform public.export_job_check_step(p_job_id, 'write_file');
  select * into v_file from public.export_job_files f
   where f.job_id = p_job_id and f.file_name = p_file_name and f.rendered_at is not null;
  if not found then
    raise exception using errcode = 'FT149', message = 'export_job_step_invalid: the file was not rendered';
  end if;
  select (o.metadata ->> 'size')::bigint into v_size
    from storage.objects o where o.bucket_id = v_file.bucket and o.name = v_file.path;
  if v_size is distinct from v_file.byte_size then
    raise exception using errcode = 'FT148',
      message = format('export_file_not_stored: %s holds %s bytes, %s were rendered', v_file.path, v_size, v_file.byte_size);
  end if;
  update public.export_job_files f set stored_at = now()
   where f.job_id = p_job_id and f.file_name = p_file_name;
  return jsonb_build_object('export_job_id', p_job_id, 'file_name', p_file_name, 'byte_size', v_size);
end;
$function$;

REVOKE ALL ON FUNCTION "public"."export_job_file_stored"(uuid, text) FROM PUBLIC, "anon";

GRANT EXECUTE ON FUNCTION "public"."export_job_file_stored"(uuid, text) TO "authenticated";
