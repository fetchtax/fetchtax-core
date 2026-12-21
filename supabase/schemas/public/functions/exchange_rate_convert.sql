-- A presentment amount priced at a rate (base units per presentment unit), in
-- the base currency's minor units. A non-zero amount never rounds to zero,
-- because the base amount must keep the presentment amount's sign.
CREATE OR REPLACE FUNCTION public.exchange_rate_convert (
  p_amount        bigint,
  p_rate          numeric,
  p_currency      text,
  p_base_currency text
)
  RETURNS bigint
  LANGUAGE sql
  IMMUTABLE
  PARALLEL SAFE
  SET search_path TO ''
  AS $function$
  select case
           when v.amount = 0 and p_amount <> 0 then sign(p_amount)::bigint
           else v.amount
         end
    from (select round(p_amount / public.currency_minor_unit_scale(p_currency) * p_rate
                       * public.currency_minor_unit_scale(p_base_currency))::bigint as amount) v;
$function$;

REVOKE ALL ON FUNCTION "public"."exchange_rate_convert"(bigint, numeric, text, text) FROM PUBLIC, "anon";

GRANT EXECUTE ON FUNCTION "public"."exchange_rate_convert"(bigint, numeric, text, text) TO "authenticated";
