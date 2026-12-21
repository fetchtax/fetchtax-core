-- The customer's EU VAT id: the eu_vat tax id whose country prefix matches the
-- billing address, else the first one.
CREATE OR REPLACE FUNCTION public.stripe_eu_vat_id (
  p_data jsonb
)
  RETURNS text
  LANGUAGE sql
  IMMUTABLE
  PARALLEL SAFE
  SET search_path TO ''
  AS $function$
  select t ->> 'value'
    from jsonb_array_elements(
           case when jsonb_typeof(p_data -> 'customer_tax_ids') = 'array'
                then p_data -> 'customer_tax_ids'
                else '[]'::jsonb end) t
   where t ->> 'type' = 'eu_vat'
     and nullif(t ->> 'value', '') is not null
   order by (upper(left(t ->> 'value', 2))
               = upper(p_data -> 'customer_address' ->> 'country')) desc nulls last,
            t ->> 'value'
   limit 1;
$function$;

REVOKE ALL ON FUNCTION "public"."stripe_eu_vat_id"(jsonb) FROM PUBLIC, "anon";

GRANT EXECUTE ON FUNCTION "public"."stripe_eu_vat_id"(jsonb) TO "authenticated";
