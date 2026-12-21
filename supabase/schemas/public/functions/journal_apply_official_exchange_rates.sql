-- Prices every entry of one connection that still has no base currency
-- amount: entries in the base currency at their own amount, the rest at the
-- latest cached rate on or before their day (no rates are published on
-- weekends and holidays). Fails if any entry of the connection is left
-- unpriced. Returns {"priced": n}.
--
-- Nested loop and merge joins are off for this function, so its joins are
-- hash joins. A run's entries are written just before this step and have no
-- planner statistics yet, so the planner expects one row per run and joins
-- the entries to themselves in a way that grows with the square of their
-- number: 11 months of Stripe took over 8 s and hit the statement timeout.
-- A hash join on the full key stays linear.
CREATE OR REPLACE FUNCTION public.journal_apply_official_exchange_rates (
  p_run_id        uuid,
  p_connection_id uuid
)
  RETURNS jsonb
  LANGUAGE plpgsql
  SET search_path TO ''
  SET enable_nestloop TO 'off'
  SET enable_mergejoin TO 'off'
  AS $function$
declare
  v_base    text;
  v_same    integer;
  v_priced  integer;
  v_missing integer;
begin
  select r.base_currency into v_base from public.journal_runs r where r.id = p_run_id;
  if not found then
    raise exception using errcode = 'FT105', message = 'journal run not found';
  end if;

  update public.journal_entries e
     set base_currency_amount = e.presentment_amount
   where e.run_id = p_run_id and e.connection_id = p_connection_id
     and e.base_currency_amount is null
     and e.presentment_currency = v_base;
  get diagnostics v_same = row_count;

  with priced as (
    select e.per_connection_sequence_number, e.presentment_amount, e.presentment_currency, src.rate, src.source
      from public.journal_entries e
     cross join lateral (
       select x.rate, x.source
         from public.exchange_rates x
        where x.owner_id = (select auth.uid())
          and x.base_currency = v_base
          and x.quote_currency = e.presentment_currency
          and x.rate_date <= (e.occurred_at at time zone 'UTC')::date
        order by x.rate_date desc
        limit 1
     ) src
     where e.run_id = p_run_id and e.connection_id = p_connection_id
       and e.base_currency_amount is null
  )
  update public.journal_entries e
     set exchange_rate        = p.rate,
         base_currency_amount = public.exchange_rate_convert(p.presentment_amount, p.rate, p.presentment_currency, v_base),
         exchange_rate_source = p.source
    from priced p
   where e.run_id = p_run_id and e.connection_id = p_connection_id
     and e.per_connection_sequence_number = p.per_connection_sequence_number;
  get diagnostics v_priced = row_count;

  -- Either every entry has a base amount or the step fails: an incomplete
  -- export would only surface much later, in the ledger.
  select count(*) into v_missing
    from public.journal_entries e
   where e.run_id = p_run_id and e.connection_id = p_connection_id
     and e.base_currency_amount is null;
  if v_missing > 0 then
    raise exception using errcode = 'FT137',
      message = format('journal_exchange_rate_missing: connection %s: %s journal entries have no exchange rate on or before their day',
                       p_connection_id, v_missing);
  end if;

  return jsonb_build_object('priced', v_same + v_priced);
end;
$function$;

REVOKE ALL ON FUNCTION "public"."journal_apply_official_exchange_rates"(uuid, uuid) FROM PUBLIC, "anon";

GRANT EXECUTE ON FUNCTION "public"."journal_apply_official_exchange_rates"(uuid, uuid) TO "authenticated";
