-- An amount in DATEV's format: absolute, two decimals, decimal comma.
CREATE OR REPLACE FUNCTION public.extf_amount (
  p_minor    bigint,
  p_currency text
)
  RETURNS text
  LANGUAGE sql
  IMMUTABLE
  PARALLEL SAFE
  SET search_path TO ''
  AS $function$
  select replace(to_char(round(abs(p_minor)::numeric / public.currency_minor_unit_scale(p_currency), 2),
                         'FM9999999990.00'), '.', ',');
$function$;

REVOKE ALL ON FUNCTION "public"."extf_amount"(bigint, text) FROM PUBLIC, "anon";

GRANT EXECUTE ON FUNCTION "public"."extf_amount"(bigint, text) TO "authenticated";
