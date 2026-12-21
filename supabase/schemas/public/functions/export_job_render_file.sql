-- Renders the job's next unstored file (EXTF, PRAP or README) and records its
-- size and checksum. Returns { file_name, bucket, path, content_type, text };
-- the caller uploads text as UTF-8 and then calls export_job_file_stored.
CREATE OR REPLACE FUNCTION public.export_job_render_file (
  p_job_id    uuid,
  p_file_name text
)
  RETURNS jsonb
  LANGUAGE plpgsql
  SET search_path TO ''
  AS $function$
declare
  v_file  public.export_job_files;
  v_text  text;
  v_bytes bytea;
begin
  perform public.export_job_check_step(p_job_id, 'write_file');
  select * into v_file from public.export_job_files f
   where f.job_id = p_job_id and f.file_name = p_file_name and f.stored_at is null;
  if not found then
    raise exception using errcode = 'FT149', message = 'export_job_step_invalid: no such file to write';
  end if;

  -- UTF-8 with a byte order mark: DATEV reads files without one as
  -- Windows-1252.
  v_text := case v_file.kind
              when 'extf' then E'\uFEFF' || public.extf_file_text(p_job_id, v_file.period)
              when 'prap' then E'\uFEFF' || public.prap_file_text(p_job_id)
              else E'\uFEFF' || public.export_readme_text(p_job_id) end;
  v_bytes := convert_to(v_text, 'UTF8');

  update public.export_job_files f
     set byte_size = octet_length(v_bytes), sha256 = encode(sha256(v_bytes), 'hex'), rendered_at = now()
   where f.job_id = p_job_id and f.file_name = p_file_name;

  return jsonb_build_object(
    'file_name', v_file.file_name, 'bucket', v_file.bucket, 'path', v_file.path,
    'content_type', case when v_file.kind in ('extf', 'prap') then 'text/csv' else 'text/plain' end,
    'text', v_text);
end;
$function$;

REVOKE ALL ON FUNCTION "public"."export_job_render_file"(uuid, text) FROM PUBLIC, "anon";

GRANT EXECUTE ON FUNCTION "public"."export_job_render_file"(uuid, text) TO "authenticated";
