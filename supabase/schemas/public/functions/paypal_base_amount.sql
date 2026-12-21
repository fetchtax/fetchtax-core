-- An amount in minor units at a rate, in base currency minor units; a
-- non-zero amount never rounds away to zero (it keeps its sign). Null without
-- a rate.
CREATE OR REPLACE FUNCTION public.paypal_base_amount (
  p_amount bigint,
  p_rate   numeric
)
  RETURNS bigint
  LANGUAGE sql
  IMMUTABLE
  PARALLEL SAFE
  SET search_path TO ''
  AS $function$
  select case
    when p_rate is null then null
    when round(p_amount * p_rate) = 0 and p_amount <> 0 then sign(p_amount)::bigint
    else round(p_amount * p_rate)::bigint
  end;
$function$;

REVOKE ALL ON FUNCTION "public"."paypal_base_amount"(bigint, numeric) FROM PUBLIC, "anon";

GRANT EXECUTE ON FUNCTION "public"."paypal_base_amount"(bigint, numeric) TO "authenticated";
