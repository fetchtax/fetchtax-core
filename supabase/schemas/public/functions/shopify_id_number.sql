-- The number of a Shopify id: 123 of gid://shopify/OrderTransaction/123 (also
-- with a query string) or of a bare 123.
CREATE OR REPLACE FUNCTION public.shopify_id_number (
  p_value text
)
  RETURNS bigint
  LANGUAGE sql
  IMMUTABLE
  PARALLEL SAFE
  SET search_path TO ''
  AS $function$
  select (substring(p_value from '(\d{1,18})(?:\?.*)?$'))::bigint
$function$;

REVOKE ALL ON FUNCTION "public"."shopify_id_number"(text) FROM PUBLIC, "anon";

GRANT EXECUTE ON FUNCTION "public"."shopify_id_number"(text) TO "authenticated";
