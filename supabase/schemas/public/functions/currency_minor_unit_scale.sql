-- Minor units per major unit of a currency (ISO 4217 zero-decimal currencies).
CREATE OR REPLACE FUNCTION public.currency_minor_unit_scale (
  p_currency text
)
  RETURNS numeric
  LANGUAGE sql
  IMMUTABLE
  PARALLEL SAFE
  SET search_path TO ''
  AS $function$
  select case upper(coalesce(p_currency, ''))
           when 'BIF' then 1 when 'CLP' then 1 when 'DJF' then 1 when 'GNF' then 1
           when 'JPY' then 1 when 'KMF' then 1 when 'KRW' then 1 when 'MGA' then 1
           when 'PYG' then 1 when 'RWF' then 1 when 'VND' then 1 when 'VUV' then 1
           when 'XAF' then 1 when 'XOF' then 1 when 'XPF' then 1
           else 100
         end::numeric;
$function$;

REVOKE ALL ON FUNCTION "public"."currency_minor_unit_scale"(text) FROM PUBLIC, "anon";

GRANT EXECUTE ON FUNCTION "public"."currency_minor_unit_scale"(text) TO "authenticated";
