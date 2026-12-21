-- The document.xml of one package (DATEV XML interface, Document v06.0), as
-- the live system wrote it: one document of type 2 per PDF, named by its
-- guid in upper case.
CREATE OR REPLACE FUNCTION public.export_package_xml_text (
  p_job_id        uuid,
  p_package_index integer
)
  RETURNS text
  LANGUAGE plpgsql
  STABLE
  SET search_path TO ''
  AS $function$
declare
  v_job  public.export_jobs;
  v_body text;
begin
  select * into v_job from public.export_jobs j where j.id = p_job_id;
  select string_agg(
           '    <document guid="' || upper(d.guid::text) || '" type="2" processID="1">'
           || E'\n      <extension xsi:type="File" name="' || upper(d.guid::text) || '.pdf"/>'
           || E'\n    </document>', E'\n' order by d.guid)
    into v_body
    from public.export_job_documents d
   where d.job_id = p_job_id and d.package_index = p_package_index;

  return '<?xml version="1.0" encoding="utf-8"?>' || E'\n'
      || '<archive xmlns="http://xml.datev.de/bedi/tps/document/v06.0"' || E'\n'
      || '         xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"' || E'\n'
      || '         xsi:schemaLocation="http://xml.datev.de/bedi/tps/document/v06.0 Document_v060.xsd"' || E'\n'
      || '         version="6.0" generatingSystem="fetch.tax">' || E'\n'
      || '  <header>' || E'\n'
      || '    <date>' || to_char(v_job.created_at at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS') || '</date>' || E'\n'
      || '  </header>' || E'\n'
      || '  <content>' || E'\n'
      || coalesce(v_body, '') || E'\n'
      || '  </content>' || E'\n'
      || '</archive>' || E'\n';
end;
$function$;

REVOKE ALL ON FUNCTION "public"."export_package_xml_text"(uuid, integer) FROM PUBLIC, "anon";

GRANT EXECUTE ON FUNCTION "public"."export_package_xml_text"(uuid, integer) TO "authenticated";
