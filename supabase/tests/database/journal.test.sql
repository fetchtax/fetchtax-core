-- Journal runs and the Stripe normaliser: creating a run, building it month by
-- month, the postings, the checks that refuse unrepresentable data, cleanup.
begin;
create extension if not exists pgtap with schema extensions;
select plan(24);

insert into auth.users (id, aud, role, email, instance_id)
values
  ('00000000-0000-4000-8000-00000000000a', 'authenticated', 'authenticated', 'a@example.test', '00000000-0000-0000-0000-000000000000'),
  ('00000000-0000-4000-8000-00000000000b', 'authenticated', 'authenticated', 'b@example.test', '00000000-0000-0000-0000-000000000000');

insert into public.connections (id, owner_id, source, settings) values
  ('00000000-0000-4000-8000-0000000000c1', '00000000-0000-4000-8000-00000000000a', 'stripe', '{"account_id":"acct_a","mode":"live"}'),
  ('00000000-0000-4000-8000-0000000000c2', '00000000-0000-4000-8000-00000000000b', 'stripe', '{"account_id":"acct_b","mode":"live"}'),
  ('00000000-0000-4000-8000-0000000000c3', '00000000-0000-4000-8000-00000000000a', 'mollie', '{}'),
  ('00000000-0000-4000-8000-0000000000c4', '00000000-0000-4000-8000-00000000000a', 'stripe', '{"account_id":"acct_c","mode":"live"}');

create function pg_temp.act_as(p_user text) returns void language plpgsql as $$
begin
  perform set_config('role', 'authenticated', true);
  perform set_config('request.jwt.claims',
    json_build_object('sub', case p_user when 'a' then '00000000-0000-4000-8000-00000000000a'
                                         else '00000000-0000-4000-8000-00000000000b' end,
                      'role', 'authenticated')::text, true);
end;
$$;
grant execute on function pg_temp.act_as(text) to authenticated;

select pg_temp.act_as('a');

-- Stripe data of connection c1. Epochs: 2026-02-20 1771545600, 2026-03-05 10:00
-- 1772704800, 03-06 1772755200, 03-10 1773100800, 03-12 1773273600, 03-15
-- 1773532800, 03-20 1773964800, 03-25 1774396800, 03-31 1774915200, 02-15
-- 1771113600; service period March 1772323200 .. 1775001600.
insert into public.stripe_tax_rates (connection_id, data) values
  ('00000000-0000-4000-8000-0000000000c1', '{"id":"txr_19","object":"tax_rate","percentage":19,"country":"DE"}');

insert into public.stripe_invoices (connection_id, data, pdf_path) values
  -- A plain sale with exclusive tax and a service period.
  ('00000000-0000-4000-8000-0000000000c1', '{"id":"in_1","object":"invoice","number":"INV-1","created":1772700000,
     "status":"paid","currency":"eur","customer_name":"Kunde A","customer_address":{"country":"DE"},
     "status_transitions":{"finalized_at":1772704800},"total":11900,"total_excluding_tax":10000,
     "lines":{"data":[{"id":"il_1_0","amount":10000,"period":{"start":1772323200,"end":1775001600},
       "taxes":[{"amount":1900,"tax_behavior":"exclusive","taxable_amount":10000,"tax_rate_details":{"tax_rate":"txr_19"}}]}],
       "has_more":false}}', '00000000-0000-4000-8000-00000000000a/00000000-0000-4000-8000-0000000000c1/in_1.pdf'),
  -- Inclusive tax, a discount and taxed shipping, to an Austrian business.
  ('00000000-0000-4000-8000-0000000000c1', '{"id":"in_2","object":"invoice","number":"INV-2","created":1773100000,
     "status":"paid","currency":"eur","customer_name":"Firma B","customer_address":{"country":"AT"},
     "customer_tax_ids":[{"type":"eu_vat","value":"DE999999999"},{"type":"eu_vat","value":"ATU12345678"}],
     "status_transitions":{"finalized_at":1773100800},"total":11305,"total_excluding_tax":9500,
     "shipping_cost":{"amount_total":595,"amount_tax":95,"taxes":[{"amount":95,"taxable_amount":500,"rate":{"percentage":19}}]},
     "lines":{"data":[{"id":"il_2_0","amount":11900,"pretax_credit_amounts":[{"amount":1190,"type":"discount"}],
       "taxes":[{"amount":1710,"tax_behavior":"inclusive","taxable_amount":9000,"tax_rate_details":{"tax_rate":"txr_19"}}]}],
       "has_more":false}}', null),
  -- Finalised in February (inside the documents window), voided in March.
  ('00000000-0000-4000-8000-0000000000c1', '{"id":"in_3","object":"invoice","number":"INV-3","created":1771540000,
     "status":"void","currency":"eur","customer_address":{"country":"FR"},
     "status_transitions":{"finalized_at":1771545600,"voided_at":1773532800},"total":5000,"total_excluding_tax":5000,
     "lines":{"data":[{"id":"il_3_0","amount":5000,"taxes":[]}],"has_more":false}}', null),
  -- A foreign currency: no base currency amount.
  ('00000000-0000-4000-8000-0000000000c1', '{"id":"in_4","object":"invoice","number":"INV-4","created":1774390000,
     "status":"paid","currency":"usd","customer_address":{"country":"US"},
     "status_transitions":{"finalized_at":1774396800},"total":1000,"total_excluding_tax":1000,
     "lines":{"data":[{"id":"il_4_0","amount":1000,"taxes":[]}],"has_more":false}}', null);

insert into public.stripe_credit_notes (connection_id, data) values
  ('00000000-0000-4000-8000-0000000000c1', '{"id":"cn_1","object":"credit_note","number":"CN-1","created":1773964800,
     "invoice":"in_1","currency":"eur","total":5950,"total_excluding_tax":5000,"memo":"Teilgutschrift",
     "lines":{"data":[{"id":"cnli_1","amount":5000,"invoice_line_item":"il_1_0",
       "taxes":[{"amount":950,"tax_behavior":"exclusive","taxable_amount":5000,"tax_rate_details":{"tax_rate":"txr_19"}}]}],
       "has_more":false}}');

insert into public.stripe_invoice_payments (connection_id, data) values
  ('00000000-0000-4000-8000-0000000000c1', '{"id":"inpay_1","created":1772755000,"invoice":"in_1","payment":{"type":"payment_intent","payment_intent":"pi_1"}}');

insert into public.stripe_balance_transactions (connection_id, data) values
  ('00000000-0000-4000-8000-0000000000c1', '{"id":"txn_1","created":1772755200,"type":"charge","reporting_category":"charge",
     "amount":11900,"currency":"eur","fee_details":[{"amount":200,"currency":"eur","description":"Stripe processing fees"}],
     "source":{"object":"charge","id":"ch_1","payment_intent":"pi_1","currency":"eur","amount":11900}}'),
  ('00000000-0000-4000-8000-0000000000c1', '{"id":"txn_2","created":1774915200,"type":"payout","reporting_category":"payout",
     "amount":-11700,"currency":"eur","fee_details":[],"source":{"object":"payout","id":"po_1"}}'),
  ('00000000-0000-4000-8000-0000000000c1', '{"id":"txn_3","created":1771113600,"type":"charge","reporting_category":"charge",
     "amount":100,"currency":"eur","fee_details":[]}'),
  ('00000000-0000-4000-8000-0000000000c1', '{"id":"txn_4","created":1773273600,"type":"charge","reporting_category":"charge",
     "amount":900,"currency":"eur","exchange_rate":0.9,"fee_details":[],
     "source":{"object":"charge","id":"ch_4","payment_intent":"pi_9","currency":"usd","amount":1000,
               "billing_details":{"name":"Payer Nine","address":{"country":"US"}}}}');

-- Creating runs ---------------------------------------------------------------

select throws_ok(
  $$ select public.journal_run_create('2026-04-01', '2026-03-01', array['00000000-0000-4000-8000-0000000000c1']::uuid[]) $$,
  'FT104', null, 'a period must end after it starts');
select throws_ok(
  $$ select public.journal_run_create('2026-03-01', '2026-04-01', array['00000000-0000-4000-8000-0000000000c2']::uuid[]) $$,
  'FT105', null, 'another user''s connection is not found');
select throws_ok(
  $$ select public.journal_run_create('2026-01-01', '2027-01-02', array['00000000-0000-4000-8000-0000000000c1']::uuid[]) $$,
  '23514', null, 'a period is at most 12 months (journal_runs_period_limit)');
select throws_ok(
  $$ select public.journal_run_create('2026-03-01', '2026-04-01', array['00000000-0000-4000-8000-0000000000c3']::uuid[]) $$,
  '23514', null, 'only sources with a normaliser (journal_run_connections_source_valid)');

create temporary table run as
select (public.journal_run_create('2026-03-01', '2026-04-01',
          array['00000000-0000-4000-8000-0000000000c1', '00000000-0000-4000-8000-0000000000c1']::uuid[]) ->> 'journal_run_id')::uuid as id;
grant select on run to authenticated;

select results_eq(
  $$ select r.documents_start, r.base_currency, r.status, c.next_month, c.position
       from public.journal_runs r join public.journal_run_connections c on c.run_id = r.id
      where r.id = (select id from run) $$,
  $$ values ('2025-04-01 00:00+00'::timestamptz, 'EUR', 'building', '2025-04-01'::date, 0) $$,
  'documents are collected from 12 months before the end; a repeated connection is taken once');

-- Building ---------------------------------------------------------------------

select is((public.journal_run_step((select id from run)) ->> 'done')::boolean, false, 'the first step builds one month');
select is((select next_month from public.journal_run_connections where run_id = (select id from run)), '2025-05-01'::date,
  'and moves on to the next');

do $$
begin
  for i in 1..11 loop
    perform public.journal_run_step((select id from run));
  end loop;
end;
$$;

select results_eq(
  $$ select status, (public.journal_run_summary(id) ->> 'entry_count')::int from public.journal_runs where id = (select id from run) $$,
  $$ values ('complete', 10) $$,
  'twelve steps build the twelve months of the window');

select results_eq(
  $$ select per_connection_sequence_number, occurred_at, event_type, connection_entity_id, presentment_amount, presentment_currency,
            base_currency_amount, vat_rate, receivable_id, debit_account, credit_account
       from public.journal_entries where run_id = (select id from run) order by 1 $$,
  $$ values
    (1, '2026-02-20 00:00+00'::timestamptz, 'invoice.finalized', 'in_3', 5000::bigint, 'EUR', 5000::bigint, 0::numeric, 'INV-3', 'accounts_receivable', 'revenue'),
    (2, '2026-03-05 10:00+00', 'invoice.finalized', 'in_1', 11900, 'EUR', 11900, 19, 'INV-1', 'accounts_receivable', 'revenue'),
    (3, '2026-03-06 00:00+00', 'balance_transaction.charge', 'txn_1', 11900, 'EUR', 11900, null, 'INV-1', 'stripe_balance', 'accounts_receivable'),
    (4, '2026-03-06 00:00+00', 'balance_transaction.fee', 'txn_1', -200, 'EUR', -200, null, null, 'stripe_balance', 'stripe_fees'),
    (5, '2026-03-10 00:00+00', 'invoice.finalized', 'in_2', 11305, 'EUR', 11305, 19, 'INV-2', 'accounts_receivable', 'revenue'),
    (6, '2026-03-12 00:00+00', 'balance_transaction.charge', 'txn_4', 1000, 'USD', 900, null, null, 'stripe_balance', 'needs_clarification'),
    (7, '2026-03-15 00:00+00', 'invoice.voided', 'in_3', -5000, 'EUR', -5000, 0, 'INV-3', 'accounts_receivable', 'voided_revenue'),
    (8, '2026-03-20 00:00+00', 'credit_note.issued', 'cn_1', -5950, 'EUR', -5950, 19, 'INV-1', 'accounts_receivable', 'credit_notes'),
    (9, '2026-03-25 00:00+00', 'invoice.finalized', 'in_4', 1000, 'USD', null, 0, 'INV-4', 'accounts_receivable', 'revenue'),
    (10, '2026-03-31 00:00+00', 'balance_transaction.payout', 'txn_2', -11700, 'EUR', -11700, null, null, 'stripe_balance', 'transfer_stripe_payouts') $$,
  'the postings of the run, in order of occurrence');

select results_eq(
  $$ select presentment_net_amount, service_period_start, service_period_end, pdf_path is not null
       from public.journal_entries where run_id = (select id from run) and connection_entity_id in ('in_1', 'cn_1') order by per_connection_sequence_number $$,
  $$ values (10000::bigint, '2026-03-01 00:00+00'::timestamptz, '2026-04-01 00:00+00'::timestamptz, true),
            (-5000, '2026-03-01 00:00+00', '2026-04-01 00:00+00', false) $$,
  'net amounts and service periods; a credit note takes the period of the line it credits; only the sale links its PDF');

select results_eq(
  $$ select presentment_net_amount, business_partner_name, business_partner_country, business_partner_vat_id
       from public.journal_entries where run_id = (select id from run) and connection_entity_id = 'in_2' $$,
  $$ values (9500::bigint, 'Firma B', 'AT', 'ATU12345678') $$,
  'discount, inclusive tax and shipping net out; the VAT id matching the country wins');

select results_eq(
  $$ select credit_note_number, event_description from public.journal_entries
      where run_id = (select id from run) and connection_entity_id = 'cn_1' $$,
  $$ values ('CN-1', 'Teilgutschrift') $$,
  'credit notes carry their number and memo');

select results_eq(
  $$ select business_partner_name, business_partner_country, exchange_rate, exchange_rate_source
       from public.journal_entries where run_id = (select id from run) and connection_entity_id = 'txn_4' $$,
  $$ values ('Payer Nine', 'US', 0.9::numeric(18,10), 'stripe') $$,
  'a charge without an invoice names its payer and keeps Stripe''s exchange rate');

select is((select count(*)::int from public.journal_entries where run_id = (select id from run) and connection_entity_id = 'txn_3'), 0,
  'balance transactions before the period are left out');

select is((public.journal_run_step((select id from run)) ->> 'entry_count')::int, 10, 'a step on a complete run changes nothing');

-- Repeating a month replaces what it wrote.
select lives_ok(
  $$ select public.normalize_stripe((select id from run), '00000000-0000-4000-8000-0000000000c1', '2026-03-01', '2026-04-01'),
            public.journal_write_entries((select id from run), '00000000-0000-4000-8000-0000000000c1', '2026-03-01', '2026-04-01') $$,
  'a month can be built again');
select is((select count(*)::int from public.journal_entries where run_id = (select id from run)), 10, 'without duplicating anything');

-- Refusing data that can't be posted -------------------------------------------

insert into public.stripe_invoices (connection_id, data) values
  ('00000000-0000-4000-8000-0000000000c4', '{"id":"in_c1","object":"invoice","created":1772700000,"status":"paid","currency":"eur",
     "status_transitions":{"finalized_at":1772704800},"total":2000,"total_excluding_tax":2000,
     "lines":{"data":[{"id":"il_c1_0","amount":1000,"taxes":[]}],"has_more":true}}');
create temporary table bad_run as
select (public.journal_run_create('2026-03-01', '2026-04-01', array['00000000-0000-4000-8000-0000000000c4']::uuid[]) ->> 'journal_run_id')::uuid as id;
grant select on bad_run to authenticated;

select throws_ok(
  $$ select public.normalize_stripe((select id from bad_run), '00000000-0000-4000-8000-0000000000c4', '2026-03-01', '2026-04-01') $$,
  'FT131', null, 'line items still to fetch stop the build');

update public.stripe_invoices set data = jsonb_set(data, '{lines,has_more}', 'false') where stripe_id = 'in_c1';
select throws_ok(
  $$ select public.normalize_stripe((select id from bad_run), '00000000-0000-4000-8000-0000000000c4', '2026-03-01', '2026-04-01') $$,
  'FT134', null, 'lines whose nets miss total_excluding_tax stop the build');

-- Other users and cleanup --------------------------------------------------------

select pg_temp.act_as('b');
select throws_ok($$ select public.journal_run_step((select id from run)) $$, 'FT105', null, 'another user''s run is not found');
select is((select count(*)::int from public.journal_entries), 0, 'another user sees no entries');

select pg_temp.act_as('a');
reset role;
update public.journal_runs set expires_at = now() - interval '1 minute' where id = (select id from run);
update public.journal_run_connections set expires_at = now() - interval '1 minute' where run_id = (select id from run);
update public.journal_entries set expires_at = now() - interval '1 minute' where run_id = (select id from run);
select pg_temp.act_as('a');
select is((select count(*)::int from public.journal_entries where run_id = (select id from run)), 0, 'expired entries are hidden at once');
select public.data_purge_expired();
reset role;
select is((select count(*)::int from public.journal_entries where run_id = (select id from run)), 0, 'Purge Expired deletes expired runs and their rows');

-- A run's entries have no planner statistics when these steps run, so they
-- must not use nested loop or merge joins: either grows with the square of
-- the entry count and hits the statement timeout on large exports.
select is(
  (select array_agg(p.proname::text order by p.proname) from pg_proc p
    where p.pronamespace = 'public'::regnamespace
      and p.proconfig @> array['enable_nestloop=off', 'enable_mergejoin=off']),
  array['export_job_map_accounts', 'journal_apply_official_exchange_rates',
        'journal_merge_implied_exchange_rates', 'journal_merge_sequence_numbers'],
  'the steps that join a fresh run''s entries use hash joins');

select * from finish();
rollback;
