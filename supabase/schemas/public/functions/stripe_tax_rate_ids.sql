-- The tax rate ids an invoice or credit note refers to.
CREATE OR REPLACE FUNCTION public.stripe_tax_rate_ids (
  p_data jsonb
)
  RETURNS text[]
  LANGUAGE sql
  IMMUTABLE
  PARALLEL SAFE
  SET search_path TO ''
  AS $function$
  select coalesce(array(
    select distinct e -> 'tax_rate_details' ->> 'tax_rate'
      from jsonb_array_elements(
             case when jsonb_typeof(p_data -> 'total_taxes') = 'array'
                  then p_data -> 'total_taxes' else '[]'::jsonb end) e
     where e -> 'tax_rate_details' ->> 'tax_rate' is not null
     order by 1
  ), '{}'::text[]);
$function$;

GRANT EXECUTE ON FUNCTION "public"."stripe_tax_rate_ids"(jsonb) TO PUBLIC, "anon", "authenticated";
