-- Caches rates: [{ base_currency, quote_currency, rate_date, rate, source }].
-- Inserts only, so a day already cached keeps its rate. Returns
-- {"stored": n}, the number of rates added.
CREATE OR REPLACE FUNCTION public.exchange_rates_upsert (
  p_rows jsonb
)
  RETURNS jsonb
  LANGUAGE plpgsql
  SET search_path TO ''
  AS $function$
declare
  v_count integer;
begin
  insert into public.exchange_rates (base_currency, quote_currency, rate_date, rate, source)
  select distinct on (base_currency, quote_currency, rate_date) base_currency, quote_currency, rate_date, rate, source
    from (
      select upper(r ->> 'base_currency') as base_currency,
             upper(r ->> 'quote_currency') as quote_currency,
             (r ->> 'rate_date')::date as rate_date,
             (r ->> 'rate')::numeric as rate,
             r ->> 'source' as source
        from jsonb_array_elements(case when jsonb_typeof(p_rows) = 'array' then p_rows else '[]'::jsonb end) r
    ) parsed
   where parsed.rate > 0
   order by base_currency, quote_currency, rate_date, source
  on conflict (owner_id, base_currency, quote_currency, rate_date) do nothing;

  get diagnostics v_count = row_count;
  return jsonb_build_object('stored', v_count);
end;
$function$;

REVOKE ALL ON FUNCTION "public"."exchange_rates_upsert"(jsonb) FROM PUBLIC, "anon";

GRANT EXECUTE ON FUNCTION "public"."exchange_rates_upsert"(jsonb) TO "authenticated";
