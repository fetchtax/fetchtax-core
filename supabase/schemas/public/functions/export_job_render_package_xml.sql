-- Renders the document.xml of a package and records its size. Returns
-- { package_index, bucket, path, content_type, text }; export-run uploads text
-- as UTF-8 and then calls export_job_package_xml_stored.
CREATE OR REPLACE FUNCTION public.export_job_render_package_xml (
  p_job_id        uuid,
  p_package_index integer
)
  RETURNS jsonb
  LANGUAGE plpgsql
  SET search_path TO ''
  AS $function$
declare
  v_pkg  public.export_job_packages;
  v_text text;
begin
  perform public.export_job_check_step(p_job_id, 'write_package_xml');
  select * into v_pkg from public.export_job_packages p
   where p.job_id = p_job_id and p.package_index = p_package_index and p.xml_stored_at is null;
  if not found then
    raise exception using errcode = 'FT149', message = 'export_job_step_invalid: no such package to write';
  end if;
  v_text := public.export_package_xml_text(p_job_id, p_package_index);
  update public.export_job_packages p set xml_byte_size = octet_length(convert_to(v_text, 'UTF8'))
   where p.job_id = p_job_id and p.package_index = p_package_index;
  return jsonb_build_object('package_index', p_package_index, 'bucket', v_pkg.xml_bucket, 'path', v_pkg.xml_path,
                            'content_type', 'application/xml', 'text', v_text);
end;
$function$;

REVOKE ALL ON FUNCTION "public"."export_job_render_package_xml"(uuid, integer) FROM PUBLIC, "anon";

GRANT EXECUTE ON FUNCTION "public"."export_job_render_package_xml"(uuid, integer) TO "authenticated";
