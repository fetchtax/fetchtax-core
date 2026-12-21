-- How long to wait between status checks of a running bulk operation, by its
-- age: Shopify can take hours on a busy shop, so checks back off.
CREATE OR REPLACE FUNCTION public.shopify_bulk_check_interval (
  p_age interval
)
  RETURNS interval
  LANGUAGE sql
  IMMUTABLE
  SET search_path TO ''
  AS $function$
  select case
    when p_age < interval '1 hour'   then interval '5 seconds'
    when p_age < interval '10 hours' then interval '1 minute'
    else interval '5 minutes'
  end;
$function$;

REVOKE ALL ON FUNCTION "public"."shopify_bulk_check_interval"(interval) FROM PUBLIC, "anon";

GRANT EXECUTE ON FUNCTION "public"."shopify_bulk_check_interval"(interval) TO "authenticated";
