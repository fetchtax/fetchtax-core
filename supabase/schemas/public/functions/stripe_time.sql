-- A Unix timestamp field of a Stripe object, or null.
CREATE OR REPLACE FUNCTION public.stripe_time (
  p_value text
)
  RETURNS timestamp WITH time zone
  LANGUAGE sql
  IMMUTABLE
  PARALLEL SAFE
  SET search_path TO ''
  AS $function$
  select case when p_value ~ '^[0-9]{1,12}$' then to_timestamp(p_value::double precision) end;
$function$;

REVOKE ALL ON FUNCTION "public"."stripe_time"(text) FROM PUBLIC, "anon";

GRANT EXECUTE ON FUNCTION "public"."stripe_time"(text) TO "authenticated";
