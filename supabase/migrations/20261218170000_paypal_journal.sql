-- PayPal normaliser (docs/journal.md, "PayPal"): turns the synchronised PayPal
-- transactions of a connection into balance transactions, and lets journal
-- runs and export jobs use PayPal connections.
--
-- PayPal writes no billing documents: every transaction is a balance
-- movement, with its fee as a second line.
--
-- Error codes:
--   FT164  paypal_amount_unreadable  a transaction without a readable amount

-- A PayPal Money object ({currency_code, value}) in minor units.
create function public.paypal_money_minor(p_money jsonb)
returns bigint
language sql
immutable
parallel safe
set search_path = ''
as $$
  select case
    when p_money is null or jsonb_typeof(p_money) <> 'object' then null
    when nullif(p_money ->> 'value', '') is null then null
    when (p_money ->> 'value') !~ '^-?[0-9]+(\.[0-9]+)?$' then null
    else round((p_money ->> 'value')::numeric * public.currency_minor_unit_scale(p_money ->> 'currency_code'))::bigint
  end;
$$;

-- What a PayPal transaction event code means for the balance, as the live
-- system classified it. Anything else is 'unclassified' and posts to
-- needs_clarification.
create function public.paypal_balance_transaction_kind(p_code text)
returns text
language sql
immutable
parallel safe
set search_path = ''
as $$
  select (case
    -- Payments received, every channel PayPal distinguishes; money going back
    -- to the buyer and chargebacks are the same receivable, signed the other
    -- way.
    when upper(coalesce(p_code, '')) in (
      'T0000', 'T0001', 'T0002', 'T0003', 'T0004', 'T0005', 'T0006', 'T0007',
      'T0008', 'T0009', 'T0010', 'T0011', 'T0012', 'T0013',
      'T1106', 'T1107', 'T1201', 'T1202', 'T1205') then 'receivable_settlement'
    -- Fees PayPal charged, and their reversals.
    when upper(coalesce(p_code, '')) in (
      'T0100', 'T0101', 'T0102', 'T0103', 'T0104', 'T0105', 'T0106', 'T0107',
      'T0108', 'T0109', 'T0110', 'T0111', 'T0112', 'T0113', 'T1108') then 'fee'
    -- Money moved into the PayPal balance from the merchant's own funds.
    when upper(coalesce(p_code, '')) in ('T0300', 'T0301', 'T0302', 'T0303') then 'topup_transfer'
    -- Money withdrawn from the PayPal balance to the merchant's own account.
    when upper(coalesce(p_code, '')) in ('T0400', 'T0401', 'T1700', 'T1701') then 'payout_transfer'
    -- Balance PayPal holds back rather than releasing.
    when upper(coalesce(p_code, '')) in (
      'T1500', 'T1501', 'T1502', 'T1503', 'T2101', 'T2102', 'T2103', 'T2104',
      'T2105', 'T2106', 'T2107', 'T2108', 'T2111', 'T2112') then 'reserved_funds'
    else 'unclassified'
  end)::text;
$$;

-- An amount in minor units at a rate, in base currency minor units; a
-- non-zero amount never rounds away to zero (it keeps its sign). Null without
-- a rate.
create function public.paypal_base_amount(p_amount bigint, p_rate numeric)
returns bigint
language sql
immutable
parallel safe
set search_path = ''
as $$
  select case
    when p_rate is null then null
    when round(p_amount * p_rate) = 0 and p_amount <> 0 then sign(p_amount)::bigint
    else round(p_amount * p_rate)::bigint
  end;
$$;

-- The currency conversion legs (T0200-T0202) of a payment are looked up by
-- the payment they refer to.
create index paypal_transactions_reference_idx on public.paypal_transactions
  (connection_id, (data -> 'transaction_info' ->> 'paypal_reference_id'))
  where event_code in ('T0200', 'T0201', 'T0202');

-- Replaces the balance transactions of one connection in [p_from, p_to) of a
-- journal run (only inside the run's period) with those of its PayPal
-- transactions. Returns the number of rows written.
create function public.normalize_paypal(p_run_id uuid, p_connection_id uuid, p_from timestamptz, p_to timestamptz)
returns integer
language plpgsql
security invoker
set search_path = ''
as $$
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
$$;

-- ---------------------------------------------------------------------------
-- Journal runs and export jobs know PayPal
-- ---------------------------------------------------------------------------

alter table public.journal_run_connections drop constraint journal_run_connections_source_valid;
alter table public.journal_run_connections
  add constraint journal_run_connections_source_valid check (source in ('stripe', 'shopify', 'paypal'));

create or replace function public.journal_run_step(p_run_id uuid)
returns jsonb
language plpgsql
security invoker
set search_path = ''
as $$
declare
  v_run  public.journal_runs;
  v_conn public.journal_run_connections;
  v_from timestamptz;
  v_to   timestamptz;
begin
  select * into v_run from public.journal_runs r where r.id = p_run_id for update;
  if not found then
    raise exception using errcode = 'FT105', message = 'journal run not found';
  end if;

  select * into v_conn
    from public.journal_run_connections c
   where c.run_id = p_run_id and c.next_month is not null
   order by c.position
   limit 1;

  if found then
    v_from := greatest(v_run.documents_start, v_conn.next_month::timestamp at time zone 'UTC');
    v_to := least(v_run.period_end, (v_conn.next_month + interval '1 month') at time zone 'UTC');

    case v_conn.source
      when 'stripe' then perform public.normalize_stripe(p_run_id, v_conn.connection_id, v_from, v_to);
      when 'shopify' then perform public.normalize_shopify(p_run_id, v_conn.connection_id, v_from, v_to);
      when 'paypal' then perform public.normalize_paypal(p_run_id, v_conn.connection_id, v_from, v_to);
    end case;
    perform public.journal_write_entries(p_run_id, v_conn.connection_id, v_from, v_to);

    update public.journal_run_connections c
       set next_month = case when v_to >= v_run.period_end then null
                             else (v_conn.next_month + interval '1 month')::date end,
           entry_count = coalesce((select max(e.per_connection_sequence_number)
                                     from public.journal_entries e
                                    where e.run_id = p_run_id and e.connection_id = v_conn.connection_id), 0)
     where c.run_id = p_run_id and c.connection_id = v_conn.connection_id;
  end if;

  if not exists (select 1 from public.journal_run_connections c
                  where c.run_id = p_run_id and c.next_month is not null) then
    update public.journal_runs r
       set status = 'complete', completed_at = coalesce(r.completed_at, now())
     where r.id = p_run_id;
  end if;

  return public.journal_run_summary(p_run_id);
end;
$$;

alter table public.export_job_syncs drop constraint export_job_syncs_workflow_valid;
alter table public.export_job_syncs add constraint export_job_syncs_workflow_valid check (workflow in (
  'stripe_invoices', 'stripe_voided_invoices', 'stripe_credit_notes',
  'stripe_invoice_payments', 'stripe_balance_transactions', 'stripe_details',
  'shopify_orders', 'shopify_balance_transactions', 'shopify_order_transactions',
  'paypal_transactions'));

create or replace function public.export_job_create(
  p_period_start   timestamptz,
  p_period_end     timestamptz,
  p_connection_ids uuid[],
  p_datev          jsonb,
  p_account_rules  jsonb,
  p_base_currency  text default 'EUR'
)
returns jsonb
language plpgsql
security invoker
set search_path = ''
as $$
declare
  v_run_id uuid;
  v_run    public.journal_runs;
  v_job    public.export_jobs;
begin
  v_run_id := (public.journal_run_create(p_period_start, p_period_end, p_connection_ids, p_base_currency) ->> 'journal_run_id')::uuid;
  select r.* into v_run from public.journal_runs r where r.id = v_run_id;

  insert into public.export_jobs (
    journal_run_id, period_start, period_end, base_currency,
    datev_consultant_number, datev_client_number, gl_account_length, fiscal_year_start_month)
  values (
    v_run.id, v_run.period_start, v_run.period_end, v_run.base_currency,
    (p_datev ->> 'consultant_number')::integer, (p_datev ->> 'client_number')::integer,
    (p_datev ->> 'gl_account_length')::integer, (p_datev ->> 'fiscal_year_start_month')::integer)
  returning * into v_job;

  -- Per source: the documents over the journal's whole window (12 months
  -- back, for the PRAP file), the money movements over the period, then what
  -- they refer to. Stripe: lists, then Details. Shopify: orders (updated up
  -- to now), balance transactions, then their order transactions. PayPal:
  -- its transactions over the period (it has no documents).
  insert into public.export_job_syncs (job_id, position, connection_id, workflow, period_start, period_end, expires_at)
  select v_job.id, (c.position * 10 + w.ord - 1)::integer, c.connection_id, w.workflow,
         case when w.span = 'documents' then v_run.documents_start
              when w.span = 'period' then v_run.period_start end,
         case when w.span is not null then v_run.period_end end,
         v_job.expires_at
    from public.journal_run_connections c
    join (values
        ('stripe', 1, 'stripe_invoices', 'documents'),
        ('stripe', 2, 'stripe_voided_invoices', 'documents'),
        ('stripe', 3, 'stripe_credit_notes', 'documents'),
        ('stripe', 4, 'stripe_invoice_payments', 'period'),
        ('stripe', 5, 'stripe_balance_transactions', 'period'),
        ('stripe', 6, 'stripe_details', null),
        ('shopify', 1, 'shopify_orders', 'documents'),
        ('shopify', 2, 'shopify_balance_transactions', 'period'),
        ('shopify', 3, 'shopify_order_transactions', null),
        ('paypal', 1, 'paypal_transactions', 'period')) as w(source, ord, workflow, span)
      on w.source = c.source
   where c.run_id = v_run.id;

  insert into public.export_job_account_rules (
    job_id, rule_index, internal_account, external_account, vat_rate, region_scope, country_codes,
    business_partner_vat_id_provided, external_tax_code, eu_treatment, valid_from, valid_to, expires_at)
  select v_job.id, (r.ord - 1)::integer,
         r.rule ->> 'internal_account', r.rule ->> 'external_account',
         (r.rule ->> 'vat_rate')::numeric, r.rule ->> 'region_scope',
         case when jsonb_typeof(r.rule -> 'country_codes') = 'array'
              then array(select upper(x) from jsonb_array_elements_text(r.rule -> 'country_codes') x) end,
         (r.rule ->> 'business_partner_vat_id_provided')::boolean,
         r.rule ->> 'external_tax_code', r.rule ->> 'eu_treatment',
         (r.rule ->> 'valid_from')::date, (r.rule ->> 'valid_to')::date,
         v_job.expires_at
    from jsonb_array_elements(coalesce(p_account_rules, '[]'::jsonb)) with ordinality as r(rule, ord);

  return public.export_job_summary(v_job.id);
end;
$$;

-- ---------------------------------------------------------------------------
-- Privileges
-- ---------------------------------------------------------------------------

revoke execute on function
  public.paypal_money_minor(jsonb),
  public.paypal_balance_transaction_kind(text),
  public.paypal_base_amount(bigint, numeric),
  public.normalize_paypal(uuid, uuid, timestamptz, timestamptz)
from public, anon;

grant execute on function
  public.paypal_money_minor(jsonb),
  public.paypal_balance_transaction_kind(text),
  public.paypal_base_amount(bigint, numeric),
  public.normalize_paypal(uuid, uuid, timestamptz, timestamptz)
to authenticated;
