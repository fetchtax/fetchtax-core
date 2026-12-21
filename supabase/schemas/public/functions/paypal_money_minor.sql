-- A PayPal Money object ({currency_code, value}) in minor units.
CREATE OR REPLACE FUNCTION public.paypal_money_minor (
  p_money jsonb
)
  RETURNS bigint
  LANGUAGE sql
  IMMUTABLE
  PARALLEL SAFE
  SET search_path TO ''
  AS $function$
  select case
    when p_money is null or jsonb_typeof(p_money) <> 'object' then null
    when nullif(p_money ->> 'value', '') is null then null
    when (p_money ->> 'value') !~ '^-?[0-9]+(\.[0-9]+)?$' then null
    else round((p_money ->> 'value')::numeric * public.currency_minor_unit_scale(p_money ->> 'currency_code'))::bigint
  end;
$function$;

REVOKE ALL ON FUNCTION "public"."paypal_money_minor"(jsonb) FROM PUBLIC, "anon";

GRANT EXECUTE ON FUNCTION "public"."paypal_money_minor"(jsonb) TO "authenticated";
