-- The one-hour rule, for the entries of one connection. An invoice is usually
-- paid within minutes of being finalised, so pricing it at the official rate
-- of the day while the payment carries the data source's own rate would
-- manufacture tiny currency gains and losses. Where a later entry of the same
-- receivable and currency, on any connection of the run, has a rate and is at
-- most an hour later, its rate is used. Returns {"implied": n}.
--
-- Nested loop and merge joins are off for this function, so its joins are
-- hash joins. A run's entries are written just before this step and have no
-- planner statistics yet, so the planner expects one row per run and joins
-- the entries to themselves in a way that grows with the square of their
-- number: 11 months of Stripe took over 8 s and hit the statement timeout.
-- A hash join on the full key stays linear.
CREATE OR REPLACE FUNCTION public.journal_merge_implied_exchange_rates (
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
  v_base  text;
  v_count integer;
begin
  select r.base_currency into v_base from public.journal_runs r where r.id = p_run_id;
  if not found then
    raise exception using errcode = 'FT105', message = 'journal run not found';
  end if;

  with implied as (
    select t.connection_id, t.per_connection_sequence_number, t.presentment_amount, t.presentment_currency, src.exchange_rate
      from public.journal_entries t
     cross join lateral (
       select s.exchange_rate
         from public.journal_entries s
        where s.run_id = t.run_id
          and s.exchange_rate is not null
          and s.receivable_id = t.receivable_id
          and s.presentment_currency = t.presentment_currency
          and s.occurred_at >= t.occurred_at
          and s.occurred_at <= t.occurred_at + interval '1 hour'
        -- Nearest first, then the merged order, so the result doesn't depend
        -- on the physical row order.
        order by s.occurred_at, s.sequence_number, s.connection_id, s.per_connection_sequence_number
        limit 1
     ) src
     where t.run_id = p_run_id
       and t.connection_id = p_connection_id
       and t.exchange_rate is null
       and t.base_currency_amount is null
       and t.receivable_id is not null
  )
  update public.journal_entries e
     set exchange_rate        = i.exchange_rate,
         base_currency_amount = public.exchange_rate_convert(i.presentment_amount, i.exchange_rate, i.presentment_currency, v_base),
         exchange_rate_source = 'implied_by_later_journal_entry'
    from implied i
   where e.run_id = p_run_id
     and e.connection_id = i.connection_id
     and e.per_connection_sequence_number = i.per_connection_sequence_number;

  get diagnostics v_count = row_count;
  return jsonb_build_object('implied', v_count);
end;
$function$;

REVOKE ALL ON FUNCTION "public"."journal_merge_implied_exchange_rates"(uuid, uuid) FROM PUBLIC, "anon";

GRANT EXECUTE ON FUNCTION "public"."journal_merge_implied_exchange_rates"(uuid, uuid) TO "authenticated";
