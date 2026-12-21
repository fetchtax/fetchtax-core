-- Replaces the balance transactions of one connection in [p_from, p_to) of a
-- journal run (only inside the run's period) with those of its PayPal
-- transactions. Returns the number of rows written.
CREATE OR REPLACE FUNCTION public.normalize_paypal (
  p_run_id        uuid,
  p_connection_id uuid,
  p_from          timestamp with time zone,
  p_to            timestamp with time zone
)
  RETURNS integer
  LANGUAGE plpgsql
  SET search_path TO ''
  AS $function$
declare
  v_run     public.journal_runs;
  v_from    timestamptz;
  v_to      timestamptz;
  v_bad     integer;
  v_count   integer;
begin
  select * into v_run from public.journal_runs r where r.id = p_run_id;
  if not found then
    raise exception using errcode = 'FT105', message = 'journal run not found';
  end if;
  v_from := greatest(p_from, v_run.period_start);
  v_to := least(p_to, v_run.period_end);

  delete from public.balance_transactions b
   where b.run_id = p_run_id and b.connection_id = p_connection_id
     and b.occurred_at >= p_from and b.occurred_at < p_to;
  if v_from >= v_to then
    return 0;
  end if;

  -- A transaction without a readable amount would post nothing faithful.
  select count(*) into v_bad
    from public.paypal_transactions t
   where t.connection_id = p_connection_id
     and t.initiated_at >= v_from and t.initiated_at < v_to
     and t.event_code not in ('T0200', 'T0201', 'T0202')
     and (public.paypal_money_minor(t.data -> 'transaction_info' -> 'transaction_amount') is null
       or upper(t.data -> 'transaction_info' -> 'transaction_amount' ->> 'currency_code') !~ '^[A-Z]{3}$');
  if v_bad > 0 then
    raise exception using errcode = 'FT164',
      message = format('paypal_amount_unreadable: connection %s: %s transactions carry no readable transaction_amount',
                       p_connection_id, v_bad);
  end if;

  insert into public.balance_transactions (
    run_id, connection_id, owner_id, source, source_entity_id, line_index,
    transaction_kind, source_transaction_type, occurred_at, entity_rank, tie_break,
    presentment_currency, presentment_amount, base_currency_amount,
    exchange_rate, exchange_rate_source,
    receivable_id, business_partner_name, business_partner_country, business_partner_vat_id,
    event_description, expires_at
  )
  select
    p_run_id, t.connection_id, t.owner_id, 'paypal', t.transaction_id, 0,
    k.kind, t.event_code, t.initiated_at, 3,
    -- Oldest first, then by PayPal's id within a second (the live system kept
    -- the list order, which this table doesn't store).
    lpad(extract(epoch from t.initiated_at)::bigint::text, 12, '0') || t.transaction_id,
    m.currency, m.amount_minor,
    case when m.currency = v_run.base_currency then m.amount_minor
         else public.paypal_base_amount(m.amount_minor, fx.rate) end,
    case when m.currency <> v_run.base_currency then fx.rate end,
    case when m.currency <> v_run.base_currency and fx.rate is not null then 'paypal' end,
    -- The merchant's own reference, passed to PayPal at checkout.
    nullif(t.data -> 'transaction_info' ->> 'invoice_id', ''),
    nullif(btrim(coalesce(
      nullif(t.data -> 'payer_info' -> 'payer_name' ->> 'alternate_full_name', ''),
      nullif(concat_ws(' ',
        nullif(t.data -> 'payer_info' -> 'payer_name' ->> 'given_name', ''),
        nullif(t.data -> 'payer_info' -> 'payer_name' ->> 'surname', '')), ''),
      '')), ''),
    -- The shipping country before the payer's own, as for Stripe and Shopify.
    coalesce(
      case when t.data -> 'shipping_info' -> 'address' ->> 'country_code' ~ '^[A-Za-z]{2}$'
           then upper(t.data -> 'shipping_info' -> 'address' ->> 'country_code') end,
      case when t.data -> 'payer_info' ->> 'country_code' ~ '^[A-Za-z]{2}$'
           then upper(t.data -> 'payer_info' ->> 'country_code') end),
    null::text,
    case
      when k.kind = 'fee'             then 'PayPal Gebühr'
      when k.kind = 'payout_transfer' then 'PayPal Auszahlung'
      when k.kind = 'topup_transfer'  then 'PayPal Einzahlung'
      when k.kind = 'reserved_funds'  then 'PayPal Reserve'
      when t.event_code in ('T1106', 'T1107') then 'PayPal Erstattung'
      when t.event_code in ('T1201', 'T1202', 'T1205') then 'PayPal Rückbelastung'
      when k.kind = 'receivable_settlement' then 'PayPal Zahlungseingang'
      else 'PayPal Vorgang ' || t.event_code
    end,
    v_run.expires_at
  from public.paypal_transactions t
  cross join lateral (select public.paypal_balance_transaction_kind(t.event_code) as kind) k
  cross join lateral (
    select upper(t.data -> 'transaction_info' -> 'transaction_amount' ->> 'currency_code') as currency,
           public.paypal_money_minor(t.data -> 'transaction_info' -> 'transaction_amount') as amount_minor
  ) m
  -- A payment in another currency arrives with a pair of conversion legs
  -- (T0200-T0202) at the same instant: the net out in its own currency, the
  -- converted amount in. The pair isn't booked (at this rate its legs cancel
  -- in the base currency); it only gives the rate PayPal states nowhere else.
  -- The legs are looked up over the whole connection, so a pair split by a
  -- period boundary still resolves. Under 100 minor units in either currency
  -- the rounding dominates, and the official rate prices the entry instead.
  cross join lateral (
    select case
             when p.out_legs = 1 and p.in_legs = 1
              and p.source_currency = m.currency and p.target_currency = v_run.base_currency
              and abs(p.source_minor) >= 100 and abs(p.target_minor) >= 100
             then abs(p.target_minor)::numeric / abs(p.source_minor)::numeric
           end as rate
      from (
        select count(*) filter (where l.amount_minor < 0) as out_legs,
               count(*) filter (where l.amount_minor > 0) as in_legs,
               max(l.currency) filter (where l.amount_minor < 0) as source_currency,
               max(l.amount_minor) filter (where l.amount_minor < 0) as source_minor,
               max(l.currency) filter (where l.amount_minor > 0) as target_currency,
               max(l.amount_minor) filter (where l.amount_minor > 0) as target_minor
          from (
            select upper(c.data -> 'transaction_info' -> 'transaction_amount' ->> 'currency_code') as currency,
                   public.paypal_money_minor(c.data -> 'transaction_info' -> 'transaction_amount') as amount_minor
              from public.paypal_transactions c
             where c.connection_id = t.connection_id
               and c.event_code in ('T0200', 'T0201', 'T0202')
               and (c.data -> 'transaction_info' ->> 'paypal_reference_id') = t.transaction_id
          ) l
      ) p
  ) fx
  where t.connection_id = p_connection_id
    and t.initiated_at >= v_from and t.initiated_at < v_to
    and t.event_code not in ('T0200', 'T0201', 'T0202');

  -- PayPal puts the fee on the transaction itself, signed already, so there
  -- is one fee row, at line 1, priced at the transaction's own rate.
  insert into public.balance_transactions (
    run_id, connection_id, owner_id, source, source_entity_id, line_index,
    transaction_kind, source_transaction_type, occurred_at, entity_rank, tie_break,
    presentment_currency, presentment_amount, base_currency_amount,
    exchange_rate, exchange_rate_source, event_description, expires_at
  )
  select
    b.run_id, b.connection_id, b.owner_id, 'paypal', b.source_entity_id, 1,
    'fee', b.source_transaction_type, b.occurred_at, b.entity_rank, b.tie_break,
    f.currency, f.amount_minor,
    case when f.currency = v_run.base_currency then f.amount_minor
         when f.currency = b.presentment_currency then public.paypal_base_amount(f.amount_minor, b.exchange_rate) end,
    case when f.currency <> v_run.base_currency and f.currency = b.presentment_currency then b.exchange_rate end,
    case when f.currency <> v_run.base_currency and f.currency = b.presentment_currency then b.exchange_rate_source end,
    'PayPal Gebühr',
    v_run.expires_at
  from public.balance_transactions b
  join public.paypal_transactions t
    on t.connection_id = b.connection_id and t.transaction_id = b.source_entity_id
   and t.event_code = b.source_transaction_type
  cross join lateral (
    select upper(t.data -> 'transaction_info' -> 'fee_amount' ->> 'currency_code') as currency,
           public.paypal_money_minor(t.data -> 'transaction_info' -> 'fee_amount') as amount_minor
  ) f
  where b.run_id = p_run_id and b.connection_id = p_connection_id
    and b.source = 'paypal' and b.line_index = 0
    and b.occurred_at >= v_from and b.occurred_at < v_to
    and f.currency ~ '^[A-Z]{3}$'
    and coalesce(f.amount_minor, 0) <> 0;

  select count(*) into v_count
    from public.balance_transactions b
   where b.run_id = p_run_id and b.connection_id = p_connection_id
     and b.occurred_at >= v_from and b.occurred_at < v_to;
  return v_count;
end;
$function$;

REVOKE ALL ON FUNCTION "public"."normalize_paypal"(uuid, uuid, timestamp WITH time zone, timestamp WITH time zone) FROM PUBLIC, "anon";

GRANT EXECUTE ON FUNCTION "public"."normalize_paypal"(uuid, uuid, timestamp WITH time zone, timestamp WITH time zone) TO "authenticated";
