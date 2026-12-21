-- The guid of a document in an export job: stable for the job and the PDF, so
-- the Beleglink and the package agree without storing anything.
CREATE OR REPLACE FUNCTION public.export_document_guid (
  p_job_id   uuid,
  p_pdf_path text
)
  RETURNS uuid
  LANGUAGE sql
  IMMUTABLE
  PARALLEL SAFE
  SET search_path TO ''
  AS $function$
  select case when p_job_id is null or nullif(btrim(p_pdf_path), '') is null then null
              else extensions.uuid_generate_v5('f3f1b2c4-6a1e-5d7b-9c2f-8e4a1d0b5c63'::uuid, p_job_id::text || '/' || p_pdf_path)
         end;
$function$;

REVOKE ALL ON FUNCTION "public"."export_document_guid"(uuid, text) FROM PUBLIC, "anon";

GRANT EXECUTE ON FUNCTION "public"."export_document_guid"(uuid, text) TO "authenticated";
