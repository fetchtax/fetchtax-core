-- The currencies of a run that the cached rates can't price yet, each with
-- the window of days to fetch. Covered means a rate on or up to ten days
-- before the entry's day (no publisher closes longer).
CREATE OR REPLACE FUNCTION public.journal_exchange_rate_gaps (
  p_run_id uuid
)
  RETURNS TABLE (
    base_currency  text,
    quote_currency text,
    from_date      date,
    to_date        date
  )
  LANGUAGE sql
  STABLE
  SET search_path TO ''
  AS $function$
  with needed as (
    select distinct r.base_currency, e.presentment_currency as quote_currency,
           (e.occurred_at at time zone 'UTC')::date as rate_date
      from public.journal_entries e
      join public.journal_runs r on r.id = e.run_id
     where e.run_id = p_run_id
       and e.base_currency_amount is null
       and e.presentment_currency <> r.base_currency
  ),
  uncovered as (
    select n.*
      from needed n
     where not exists (
       select 1 from public.exchange_rates x
        where x.owner_id = (select auth.uid())
          and x.base_currency = n.base_currency
          and x.quote_currency = n.quote_currency
          and x.rate_date <= n.rate_date
          and x.rate_date > n.rate_date - 10)
  )
  select u.base_currency, u.quote_currency, min(u.rate_date) - 10, max(u.rate_date)
    from uncovered u
   group by u.base_currency, u.quote_currency
   order by u.quote_currency;
$function$;

REVOKE ALL ON FUNCTION "public"."journal_exchange_rate_gaps"(uuid) FROM PUBLIC, "anon";

GRANT EXECUTE ON FUNCTION "public"."journal_exchange_rate_gaps"(uuid) TO "authenticated";
