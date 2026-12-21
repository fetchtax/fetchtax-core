-- Shopify's timestamps are ISO 8601 (2026-01-31T23:59:59Z), the same shape
-- paypal_timestamp parses by hand, because a text to timestamptz cast is not
-- immutable and generated columns need an immutable expression.
CREATE OR REPLACE FUNCTION public.shopify_timestamp (
  p_value text
)
  RETURNS timestamp WITH time zone
  LANGUAGE sql
  IMMUTABLE
  PARALLEL SAFE
  STRICT
  SET search_path TO ''
  AS $function$
  select public.paypal_timestamp(p_value)
$function$;

REVOKE ALL ON FUNCTION "public"."shopify_timestamp"(text) FROM PUBLIC, "anon";

GRANT EXECUTE ON FUNCTION "public"."shopify_timestamp"(text) TO "authenticated";
