-- PayPal normaliser: balance transactions from PayPal transactions, the rate
-- of a currency conversion, fees, and journal runs over a PayPal connection.
begin;
create extension if not exists pgtap with schema extensions;
select plan(12);

insert into auth.users (id, aud, role, email, instance_id)
values
  ('00000000-0000-4000-8000-00000000000a', 'authenticated', 'authenticated', 'a@example.test', '00000000-0000-0000-0000-000000000000');

insert into public.connections (id, owner_id, source, settings) values
  ('00000000-0000-4000-8000-0000000000d1', '00000000-0000-4000-8000-00000000000a', 'paypal', '{}'),
  ('00000000-0000-4000-8000-0000000000d2', '00000000-0000-4000-8000-00000000000a', 'paypal', '{}');

create function pg_temp.act_as() returns void language plpgsql as $$
begin
  perform set_config('role', 'authenticated', true);
  perform set_config('request.jwt.claims',
    json_build_object('sub', '00000000-0000-4000-8000-00000000000a', 'role', 'authenticated')::text, true);
end;
$$;
grant execute on function pg_temp.act_as() to authenticated;
select pg_temp.act_as();

-- A PayPal transaction as Transaction Search returns it.
create function pg_temp.tx(p_id text, p_code text, p_at text, p_currency text, p_value text,
                           p_fee text default null, p_ref text default null, p_extra jsonb default '{}')
returns jsonb language sql as $$
  select jsonb_build_object(
    'transaction_info', jsonb_strip_nulls(jsonb_build_object(
      'transaction_id', p_id, 'transaction_event_code', p_code,
      'transaction_initiation_date', p_at,
      'transaction_amount', jsonb_build_object('currency_code', p_currency, 'value', p_value),
      'fee_amount', case when p_fee is not null then jsonb_build_object('currency_code', p_currency, 'value', p_fee) end,
      'paypal_reference_id', p_ref,
      'invoice_id', p_extra ->> 'invoice_id')),
    'payer_info', coalesce(p_extra -> 'payer_info', '{}'),
    'shipping_info', coalesce(p_extra -> 'shipping_info', '{}'));
$$;
grant execute on function pg_temp.tx(text, text, text, text, text, text, text, jsonb) to authenticated;

-- Helpers ----------------------------------------------------------------------

select is(public.paypal_money_minor('{"currency_code":"EUR","value":"-12.34"}'), -1234::bigint, 'money in minor units');
select is(array[public.paypal_balance_transaction_kind('T0006'), public.paypal_balance_transaction_kind('t1107'),
                public.paypal_balance_transaction_kind('T0108'), public.paypal_balance_transaction_kind('T0400'),
                public.paypal_balance_transaction_kind('T0300'), public.paypal_balance_transaction_kind('T1503'),
                public.paypal_balance_transaction_kind('T9999')],
  array['receivable_settlement', 'receivable_settlement', 'fee', 'payout_transfer', 'topup_transfer', 'reserved_funds', 'unclassified'],
  'event codes classify as the live system did');
select is(array[public.paypal_base_amount(1000, 0.5), public.paypal_base_amount(-1, 0.4), public.paypal_base_amount(5, null)],
  array[500::bigint, -1::bigint, null::bigint], 'a non-zero amount keeps its sign in the base currency');

-- Data ---------------------------------------------------------------------------

insert into public.paypal_transactions (connection_id, data) values
  ('00000000-0000-4000-8000-0000000000d1', pg_temp.tx('P1', 'T0006', '2026-03-02T10:00:00+0000', 'EUR', '100.00', '-2.84', null,
     '{"invoice_id":"INV-1","payer_info":{"payer_name":{"alternate_full_name":"Buyer A"},"country_code":"AT"},
       "shipping_info":{"address":{"country_code":"de"}}}')),
  -- A USD payment and its conversion into EUR.
  ('00000000-0000-4000-8000-0000000000d1', pg_temp.tx('P2', 'T0006', '2026-03-05T12:00:00+0000', 'USD', '50.00', '-1.60', null,
     '{"payer_info":{"payer_name":{"given_name":"Jo","surname":"Doe"},"country_code":"US"}}')),
  ('00000000-0000-4000-8000-0000000000d1', pg_temp.tx('C2a', 'T0200', '2026-03-05T12:00:00+0000', 'USD', '-48.40', null, 'P2')),
  ('00000000-0000-4000-8000-0000000000d1', pg_temp.tx('C2b', 'T0200', '2026-03-05T12:00:00+0000', 'EUR', '44.53', null, 'P2')),
  ('00000000-0000-4000-8000-0000000000d1', pg_temp.tx('P3', 'T1107', '2026-03-10T09:00:00+0000', 'EUR', '-20.00', '0.30')),
  ('00000000-0000-4000-8000-0000000000d1', pg_temp.tx('P4', 'T0400', '2026-03-15T08:00:00+0000', 'EUR', '-50.00')),
  ('00000000-0000-4000-8000-0000000000d1', pg_temp.tx('P5', 'T9999', '2026-03-20T08:00:00+0000', 'EUR', '1.00')),
  -- A small GBP payment: its conversion is too small to give a rate.
  ('00000000-0000-4000-8000-0000000000d1', pg_temp.tx('P6', 'T0006', '2026-03-25T08:00:00+0000', 'GBP', '0.50', '-0.20')),
  ('00000000-0000-4000-8000-0000000000d1', pg_temp.tx('C6a', 'T0200', '2026-03-25T08:00:00+0000', 'GBP', '-0.30', null, 'P6')),
  ('00000000-0000-4000-8000-0000000000d1', pg_temp.tx('C6b', 'T0200', '2026-03-25T08:00:00+0000', 'EUR', '0.35', null, 'P6')),
  -- After the period.
  ('00000000-0000-4000-8000-0000000000d1', pg_temp.tx('P7', 'T0006', '2026-04-02T08:00:00+0000', 'EUR', '5.00')),
  -- Connection d2: a transaction without an amount.
  ('00000000-0000-4000-8000-0000000000d2', '{"transaction_info":{"transaction_id":"X1","transaction_event_code":"T0006",
     "transaction_initiation_date":"2026-03-03T10:00:00+0000"}}');

-- Building a run ----------------------------------------------------------------

create temporary table run as
select (public.journal_run_create('2026-03-01', '2026-04-01', array['00000000-0000-4000-8000-0000000000d1']::uuid[]) ->> 'journal_run_id')::uuid as id;
grant select on run to authenticated;

do $$
begin
  for i in 1..14 loop
    perform public.journal_run_step((select id from run));
  end loop;
end;
$$;

select is((select status from public.journal_runs where id = (select id from run)), 'complete', 'a PayPal connection builds');
select is((select count(*)::integer from public.billing_documents where run_id = (select id from run)), 0, 'PayPal has no documents');

select results_eq(
  $$ select source_entity_id, line_index, transaction_kind, source_transaction_type, presentment_currency, presentment_amount,
            base_currency_amount, exchange_rate, exchange_rate_source, receivable_id, business_partner_name,
            business_partner_country, event_description
       from public.balance_transactions where run_id = (select id from run) order by occurred_at, line_index $$,
  $$ values
       ('P1', 0, 'receivable_settlement', 'T0006', 'EUR', 10000::bigint, 10000::bigint, null::numeric, null::text,
        'INV-1', 'Buyer A', 'DE', 'PayPal Zahlungseingang'),
       ('P1', 1, 'fee', 'T0006', 'EUR', -284::bigint, -284::bigint, null, null, null, null, null, 'PayPal Gebühr'),
       ('P2', 0, 'receivable_settlement', 'T0006', 'USD', 5000::bigint, 4600::bigint, 4453::numeric / 4840, 'paypal',
        null, 'Jo Doe', 'US', 'PayPal Zahlungseingang'),
       ('P2', 1, 'fee', 'T0006', 'USD', -160::bigint, -147::bigint, 4453::numeric / 4840, 'paypal', null, null, null, 'PayPal Gebühr'),
       ('P3', 0, 'receivable_settlement', 'T1107', 'EUR', -2000::bigint, -2000::bigint, null, null, null, null, null, 'PayPal Erstattung'),
       ('P3', 1, 'fee', 'T1107', 'EUR', 30::bigint, 30::bigint, null, null, null, null, null, 'PayPal Gebühr'),
       ('P4', 0, 'payout_transfer', 'T0400', 'EUR', -5000::bigint, -5000::bigint, null, null, null, null, null, 'PayPal Auszahlung'),
       ('P5', 0, 'unclassified', 'T9999', 'EUR', 100::bigint, 100::bigint, null, null, null, null, null, 'PayPal Vorgang T9999'),
       ('P6', 0, 'receivable_settlement', 'T0006', 'GBP', 50::bigint, null::bigint, null, null, null, null, null, 'PayPal Zahlungseingang'),
       ('P6', 1, 'fee', 'T0006', 'GBP', -20::bigint, null::bigint, null, null, null, null, null, 'PayPal Gebühr') $$,
  'transactions of the period with their fees; conversions give the rate and aren''t booked');

select results_eq(
  $$ select connection_entity_id, event_type, debit_account, credit_account, presentment_amount, base_currency_amount
       from public.journal_entries where run_id = (select id from run) order by per_connection_sequence_number $$,
  $$ values
       ('P1', 'paypal_transaction.t0006', 'paypal_balance', 'accounts_receivable', 10000::bigint, 10000::bigint),
       ('P1', 'paypal_transaction.fee', 'paypal_balance', 'paypal_fees', -284::bigint, -284::bigint),
       ('P2', 'paypal_transaction.t0006', 'paypal_balance', 'needs_clarification', 5000::bigint, 4600::bigint),
       ('P2', 'paypal_transaction.fee', 'paypal_balance', 'paypal_fees', -160::bigint, -147::bigint),
       ('P3', 'paypal_transaction.t1107', 'paypal_balance', 'needs_clarification', -2000::bigint, -2000::bigint),
       ('P3', 'paypal_transaction.fee', 'paypal_balance', 'paypal_fees', 30::bigint, 30::bigint),
       ('P4', 'paypal_transaction.t0400', 'paypal_balance', 'transfer_paypal_payouts', -5000::bigint, -5000::bigint),
       ('P5', 'paypal_transaction.t9999', 'paypal_balance', 'needs_clarification', 100::bigint, 100::bigint),
       ('P6', 'paypal_transaction.t0006', 'paypal_balance', 'needs_clarification', 50::bigint, null::bigint),
       ('P6', 'paypal_transaction.fee', 'paypal_balance', 'paypal_fees', -20::bigint, null::bigint) $$,
  'journal entries against the PayPal clearing account; a payment without an invoice id can''t be matched to a receivable');

select is(public.normalize_paypal((select id from run), '00000000-0000-4000-8000-0000000000d1', '2026-03-01', '2026-04-01'), 10,
  'normalising again replaces the rows');
select is(public.normalize_paypal((select id from run), '00000000-0000-4000-8000-0000000000d1', '2026-02-01', '2026-03-01'), 0,
  'nothing outside the period');

select throws_ok(
  $$ select public.normalize_paypal((select id from run), '00000000-0000-4000-8000-0000000000d2', '2026-03-01', '2026-04-01') $$,
  'FT164', null, 'a transaction without a readable amount is refused');

-- Export jobs synchronise PayPal over the period.
create temporary table job as
select (public.export_job_create('2026-03-01', '2026-04-01', array['00000000-0000-4000-8000-0000000000d1']::uuid[],
          '{"consultant_number":1234567,"client_number":12345,"gl_account_length":4,"fiscal_year_start_month":1}',
          '[]') ->> 'export_job_id')::uuid as id;
grant select on job to authenticated;
select is(
  (select array_agg(workflow || ' ' || to_char(period_start at time zone 'UTC', 'YYYY-MM-DD') order by position)
     from public.export_job_syncs where job_id = (select id from job)),
  array['paypal_transactions 2026-03-01'], 'an export job plans the PayPal sync over its period');

select is((select count(*)::integer from public.balance_transactions b
            where b.run_id = (select id from run) and b.source_entity_id like 'C%'), 0, 'conversion legs are never booked');

select * from finish();
rollback;
