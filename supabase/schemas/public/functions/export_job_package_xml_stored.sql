CREATE OR REPLACE FUNCTION public.export_job_package_xml_stored (
  p_job_id        uuid,
  p_package_index integer
)
  RETURNS jsonb
  LANGUAGE plpgsql
  SET search_path TO ''
  AS $function$
declare
  v_pkg  public.export_job_packages;
  v_size bigint;
begin
  perform public.export_job_check_step(p_job_id, 'write_package_xml');
  select * into v_pkg from public.export_job_packages p
   where p.job_id = p_job_id and p.package_index = p_package_index and p.xml_byte_size is not null;
  if not found then
    raise exception using errcode = 'FT149', message = 'export_job_step_invalid: the package''s document.xml was not rendered';
  end if;
  select (o.metadata ->> 'size')::bigint into v_size
    from storage.objects o where o.bucket_id = v_pkg.xml_bucket and o.name = v_pkg.xml_path;
  if v_size is distinct from v_pkg.xml_byte_size then
    raise exception using errcode = 'FT148',
      message = format('export_file_not_stored: %s holds %s bytes, %s were rendered', v_pkg.xml_path, v_size, v_pkg.xml_byte_size);
  end if;
  update public.export_job_packages p set xml_stored_at = now()
   where p.job_id = p_job_id and p.package_index = p_package_index;
  return jsonb_build_object('export_job_id', p_job_id, 'package_index', p_package_index, 'byte_size', v_size);
end;
$function$;

REVOKE ALL ON FUNCTION "public"."export_job_package_xml_stored"(uuid, integer) FROM PUBLIC, "anon";

GRANT EXECUTE ON FUNCTION "public"."export_job_package_xml_stored"(uuid, integer) TO "authenticated";
