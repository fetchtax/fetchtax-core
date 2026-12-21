-- A text field: quoted, control characters as spaces, at most p_max characters.
CREATE OR REPLACE FUNCTION public.extf_text (
  p_value text,
  p_max   integer
)
  RETURNS text
  LANGUAGE sql
  IMMUTABLE
  PARALLEL SAFE
  SET search_path TO ''
  AS $function$
  select '"' || replace(left(btrim(regexp_replace(coalesce(p_value, ''), '[[:cntrl:]]+', ' ', 'g')), p_max),
                        '"', '""') || '"';
$function$;

REVOKE ALL ON FUNCTION "public"."extf_text"(text, integer) FROM PUBLIC, "anon";

GRANT EXECUTE ON FUNCTION "public"."extf_text"(text, integer) TO "authenticated";
