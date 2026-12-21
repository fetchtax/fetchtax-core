-- Exchange rates: merged numbering, the one-hour rule, gaps, the cache and
-- official rates, in minor units of each currency.
begin;
create extension if not exists pgtap with schema extensions;
select plan(12);

insert into auth.users (id, aud, role, email, instance_id)
values ('00000000-0000-4000-8000-00000000000a', 'authenticated', 'authenticated', 'a@example.test', '00000000-0000-0000-0000-000000000000');

insert into public.connections (id, owner_id, source, settings) values
  ('00000000-0000-4000-8000-0000000000c1', '00000000-0000-4000-8000-00000000000a', 'stripe', '{"account_id":"acct_a","mode":"live"}');

set local role authenticated;
set local request.jwt.claims = '{"sub":"00000000-0000-4000-8000-00000000000a","role":"authenticated"}';

-- 2026-03-22 (a Sunday) 1774137600, 03-25 10:00 1774432800 (+30 min 1774434600),
-- 03-26 1774483200.
insert into public.stripe_invoices (connection_id, data)
select '00000000-0000-4000-8000-0000000000c1',
       jsonb_build_object('id', id, 'object', 'invoice', 'number', upper(id), 'created', t - 60, 'status', 'paid',
         'currency', cur, 'status_transitions', jsonb_build_object('finalized_at', t), 'total', amount,
         'total_excluding_tax', amount, 'lines', jsonb_build_object('has_more', false,
           'data', jsonb_build_array(jsonb_build_object('id', 'il_' || id, 'amount', amount, 'taxes', '[]'::jsonb))))
  from (values ('in_usd_paid', 1774432800, 'usd', 1000),
               ('in_usd', 1774137600, 'usd', 1000),
               ('in_jpy', 1774137600, 'jpy', 10000),
               ('in_eur', 1774483200, 'eur', 500)) v(id, t, cur, amount);

insert into public.stripe_invoice_payments (connection_id, data) values
  ('00000000-0000-4000-8000-0000000000c1', '{"id":"inpay_1","created":1774434000,"invoice":"in_usd_paid","payment":{"payment_intent":"pi_1"}}');
insert into public.stripe_balance_transactions (connection_id, data) values
  ('00000000-0000-4000-8000-0000000000c1', '{"id":"txn_1","created":1774434600,"type":"charge","reporting_category":"charge",
     "amount":900,"currency":"eur","exchange_rate":0.9,"fee_details":[],
     "source":{"object":"charge","payment_intent":"pi_1","currency":"usd","amount":1000}}');

create temporary table run as
select (public.journal_run_create('2026-03-01', '2026-04-01', array['00000000-0000-4000-8000-0000000000c1']::uuid[]) ->> 'journal_run_id')::uuid as id;

select throws_ok($$ select public.journal_merge_sequence_numbers((select id from run)) $$, 'FT138', null,
  'rates wait until the run is built');

do $$ begin
  while not (public.journal_run_step((select id from run)) ->> 'done')::boolean loop end loop;
end $$;

select is(public.journal_merge_sequence_numbers((select id from run))->>'entries', '5', 'every entry gets its place in the merged order');
select is(public.journal_merge_implied_exchange_rates((select id from run), '00000000-0000-4000-8000-0000000000c1')->>'implied', '1',
  'the one-hour rule prices the invoice its payment priced half an hour later');

select results_eq(
  $$ select base_currency, quote_currency, from_date, to_date from public.journal_exchange_rate_gaps((select id from run)) $$,
  $$ values ('EUR', 'JPY', '2026-03-12'::date, '2026-03-22'::date), ('EUR', 'USD', '2026-03-12', '2026-03-22') $$,
  'gaps: the currencies still unpriced, with ten days before the first day');

select is(public.exchange_rates_upsert($$[
    {"base_currency":"eur","quote_currency":"usd","rate_date":"2026-03-20","rate":0.92,"source":"ecb"},
    {"base_currency":"EUR","quote_currency":"JPY","rate_date":"2026-03-20","rate":0.006,"source":"ecb"},
    {"base_currency":"EUR","quote_currency":"JPY","rate_date":"2026-03-19","rate":0,"source":"ecb"}
  ]$$::jsonb)->>'stored', '2', 'rates are cached, invalid ones skipped');
select is(public.exchange_rates_upsert('[{"base_currency":"EUR","quote_currency":"USD","rate_date":"2026-03-20","rate":5,"source":"frankfurter_dev"}]')->>'stored', '0',
  'a cached day keeps its rate');
select is((select count(*)::int from public.journal_exchange_rate_gaps((select id from run))), 0, 'no gaps once cached');

select is(public.journal_apply_official_exchange_rates((select id from run), '00000000-0000-4000-8000-0000000000c1')->>'priced', '2',
  'the rest is priced at the official rates');

select results_eq(
  $$ select connection_entity_id, presentment_amount, base_currency_amount, exchange_rate::numeric, exchange_rate_source, sequence_number
       from public.journal_entries where run_id = (select id from run) order by sequence_number $$,
  $$ values ('in_jpy', 10000::bigint, 6000::bigint, 0.006::numeric, 'ecb', 1),
            ('in_usd', 1000, 920, 0.92, 'ecb', 2),
            ('in_usd_paid', 1000, 900, 0.9, 'implied_by_later_journal_entry', 3),
            ('txn_1', 1000, 900, 0.9, 'stripe', 4),
            ('in_eur', 500, 500, null, null, 5) $$,
  'Sunday takes Friday''s rate; yen have no minor unit; base currency entries keep their amount');

select is(public.exchange_rate_convert(1, 0.001, 'USD', 'EUR'), 1::bigint, 'a non-zero amount never rounds to zero');

insert into public.stripe_invoices (connection_id, data) values
  ('00000000-0000-4000-8000-0000000000c1', '{"id":"in_gbp","object":"invoice","number":"IN_GBP","created":1774483000,"status":"paid",
     "currency":"gbp","status_transitions":{"finalized_at":1774483200},"total":700,"total_excluding_tax":700,
     "lines":{"has_more":false,"data":[{"id":"il_gbp","amount":700,"taxes":[]}]}}');
select public.normalize_stripe((select id from run), '00000000-0000-4000-8000-0000000000c1', '2026-03-01', '2026-04-01');
select public.journal_write_entries((select id from run), '00000000-0000-4000-8000-0000000000c1', '2026-03-01', '2026-04-01');
select throws_ok($$ select public.journal_apply_official_exchange_rates((select id from run), '00000000-0000-4000-8000-0000000000c1') $$,
  'FT137', null, 'an entry without any rate fails the step');

select public.data_delete_all();
select is((select count(*)::int from public.exchange_rates), 0, 'Delete All removes the cached rates');

select * from finish();
rollback;
