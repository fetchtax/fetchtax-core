-- A Shopify MoneyV2 object ({amount, currencyCode}) in minor units.
CREATE OR REPLACE FUNCTION public.shopify_money_minor (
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
    when nullif(p_money ->> 'amount', '') is null then null
    else round((p_money ->> 'amount')::numeric * public.currency_minor_unit_scale(p_money ->> 'currencyCode'))::bigint
  end;
$function$;

REVOKE ALL ON FUNCTION "public"."shopify_money_minor"(jsonb) FROM PUBLIC, "anon";

GRANT EXECUTE ON FUNCTION "public"."shopify_money_minor"(jsonb) TO "authenticated";
