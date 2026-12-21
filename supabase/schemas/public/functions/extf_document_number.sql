-- Belegfeld 1: at most 36 characters of A-Z a-z 0-9 _ $ & % * + / -, umlauts
-- and accents folded, anything else as -.
CREATE OR REPLACE FUNCTION public.extf_document_number (
  p_value text
)
  RETURNS text
  LANGUAGE sql
  IMMUTABLE
  PARALLEL SAFE
  SET search_path TO ''
  AS $function$
  select '"' || left(regexp_replace(
           translate(coalesce(p_value, ''),
                     'äöüÄÖÜßáàâéèêíìîóòôúùûñçÁÀÂÉÈÊÍÌÎÓÒÔÚÙÛÑÇ',
                     'aouAOUsaaaeeeiiiooouuuncAAAEEEIIIOOOUUUNC'),
           '[^A-Za-z0-9_$&%*+/-]', '-', 'g'), 36) || '"';
$function$;

REVOKE ALL ON FUNCTION "public"."extf_document_number"(text) FROM PUBLIC, "anon";

GRANT EXECUTE ON FUNCTION "public"."extf_document_number"(text) TO "authenticated";
