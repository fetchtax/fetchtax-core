-- Shopify: the raw tables, the bulk operation steps of Shopify Sync - Orders,
-- the missing order transactions, the normaliser, isolation and deleting.
begin;
create extension if not exists pgtap with schema extensions;
select plan(55);

insert into auth.users (id, aud, role, email, instance_id)
values
  ('00000000-0000-4000-8000-00000000000a', 'authenticated', 'authenticated', 'a@example.test', '00000000-0000-0000-0000-000000000000'),
  ('00000000-0000-4000-8000-00000000000b', 'authenticated', 'authenticated', 'b@example.test', '00000000-0000-0000-0000-000000000000');

insert into public.connections (id, owner_id, source, settings) values
  ('00000000-0000-4000-8000-0000000000c1', '00000000-0000-4000-8000-00000000000a', 'shopify', '{"shop":"shop-a","app":"public"}'),
  ('00000000-0000-4000-8000-0000000000c2', '00000000-0000-4000-8000-00000000000a', 'shopify', '{"shop":"shop-b","app":"public"}'),
  ('00000000-0000-4000-8000-0000000000c3', '00000000-0000-4000-8000-00000000000a', 'shopify', '{"shop":"shop-c","app":"public"}');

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

-- Helpers ----------------------------------------------------------------------

select is(public.shopify_timestamp('2026-03-05T10:00:00Z'), '2026-03-05 10:00:00+00'::timestamptz, 'Shopify timestamps parse');
select is(public.shopify_money_minor('{"amount":"119.5","currencyCode":"EUR"}'), 11950::bigint, 'money in minor units');
select is(public.shopify_money_minor('{"amount":"1200","currencyCode":"JPY"}'), 1200::bigint, 'zero-decimal currencies stay whole');
select is(public.shopify_id_number('gid://shopify/OrderTransaction/501?x=1'), 501::bigint, 'the number of a Shopify id');

-- Bulk operations: submit, check, load ----------------------------------------

select throws_ok(
  $$ select public.shopify_orders_next_step('00000000-0000-4000-8000-0000000000c2', '2026-03-01', '2026-02-01') $$,
  'FT104', null, 'a period needs a start before its end');

create temporary table step1 as
select public.shopify_orders_next_step('00000000-0000-4000-8000-0000000000c2', now() - interval '40 days', now() - interval '35 days') as s;
grant select on step1 to authenticated;

select is((select s ->> 'step' from step1), 'submit', 'nothing covered: submit a bulk operation');
select is((select s ->> 'range_end' from step1)::timestamptz - (select s ->> 'range_start' from step1)::timestamptz, interval '31 days',
  'for at most 31 days of order updates');
select ok((select s ->> 'query' from step1) like '{ orders(query: "updated_at:>=''____-__-__T__:__:__Z'' AND updated_at:<''____-__-__T__:__:__Z''")%',
  'the query selects orders by update time');

select throws_ok(
  $$ select public.shopify_bulk_operation_submitted('00000000-0000-4000-8000-0000000000c2', now() - interval '40 days', now() - interval '9 days', 'q',
       '{"data":{"bulkOperationRunQuery":{"bulkOperation":null,"userErrors":[{"field":null,"message":"A bulk query operation for this app and shop is already in progress"}]}}}') $$,
  'FT163', 'shopify_bulk_submit_refused: A bulk query operation for this app and shop is already in progress',
  'Shopify''s userErrors refuse the submission');

select is(
  public.shopify_bulk_operation_submitted('00000000-0000-4000-8000-0000000000c2',
    (select s ->> 'range_start' from step1)::timestamptz, (select s ->> 'range_end' from step1)::timestamptz,
    (select s ->> 'query' from step1),
    '{"data":{"bulkOperationRunQuery":{"bulkOperation":{"id":"gid://shopify/BulkOperation/1","status":"CREATED"},"userErrors":[]}}}') ->> 'operation_id',
  'gid://shopify/BulkOperation/1', 'a submitted operation is recorded');

select is(public.shopify_orders_next_step('00000000-0000-4000-8000-0000000000c2', now() - interval '40 days', now()),
  '{"step":"check","operation_id":"gid://shopify/BulkOperation/1"}'::jsonb, 'an open operation is checked first');

select is(public.shopify_bulk_operation_checked('00000000-0000-4000-8000-0000000000c2', 'gid://shopify/BulkOperation/1',
    '{"data":{"node":{"id":"gid://shopify/BulkOperation/1","status":"RUNNING","objectCount":"10"}}}') ->> 'running',
  'true', 'a running operation is checked again');

select is(public.shopify_orders_next_step('00000000-0000-4000-8000-0000000000c2', now() - interval '40 days', now()),
  '{"step":"wait","operation_id":"gid://shopify/BulkOperation/1","retry_after_seconds":5}'::jsonb,
  'a running operation is checked again after 5 seconds in its first hour');
select is(array[public.shopify_bulk_check_interval(interval '59 minutes'), public.shopify_bulk_check_interval(interval '1 hour'),
                public.shopify_bulk_check_interval(interval '9 hours'), public.shopify_bulk_check_interval(interval '10 hours')],
  array[interval '5 seconds', interval '1 minute', interval '1 minute', interval '5 minutes'],
  'checks back off: every minute after an hour, every 5 minutes after 10 hours');
update public.shopify_bulk_operations set submitted_at = now() - interval '2 hours', checked_at = now() - interval '10 seconds'
 where connection_id = '00000000-0000-4000-8000-0000000000c2' and shopify_gid = 'gid://shopify/BulkOperation/1';
select is(public.shopify_orders_next_step('00000000-0000-4000-8000-0000000000c2', now() - interval '40 days', now()) ->> 'retry_after_seconds',
  '50', 'after two hours the next check is a minute after the last');
update public.shopify_bulk_operations set checked_at = now() - interval '1 minute'
 where connection_id = '00000000-0000-4000-8000-0000000000c2' and shopify_gid = 'gid://shopify/BulkOperation/1';
select is(public.shopify_orders_next_step('00000000-0000-4000-8000-0000000000c2', now() - interval '40 days', now()) ->> 'step',
  'check', 'and is due once that minute has passed');

select is(public.shopify_bulk_operation_checked('00000000-0000-4000-8000-0000000000c2', 'gid://shopify/BulkOperation/1',
    '{"data":{"node":{"id":"gid://shopify/BulkOperation/1","status":"COMPLETED","objectCount":"4","fileSize":"1000","url":"https://storage.example/bulk.jsonl"}}}') ->> 'running',
  'false', 'a completed operation');

select is(public.shopify_orders_next_step('00000000-0000-4000-8000-0000000000c2', now() - interval '40 days', now()),
  '{"step":"load","operation_id":"gid://shopify/BulkOperation/1","url":"https://storage.example/bulk.jsonl","offset":0,"file_size":1000}'::jsonb,
  'its file is loaded from the start');

select throws_ok(
  $$ select public.shopify_bulk_load('00000000-0000-4000-8000-0000000000c2', 'gid://shopify/BulkOperation/1', 100, 200, '[]') $$,
  'FT159', null, 'a step that skips bytes is refused');

select is(public.shopify_bulk_load('00000000-0000-4000-8000-0000000000c2', 'gid://shopify/BulkOperation/1', 0, 600, $$[
    {"id":"gid://shopify/Order/9","name":"#9","presentmentCurrencyCode":"EUR","test":false},
    {"id":"gid://shopify/OrderAgreement/91","__typename":"OrderAgreement","happenedAt":"2026-03-02T00:00:00Z","__parentId":"gid://shopify/Order/9"},
    {"id":"gid://shopify/ProductSale/911","__typename":"ProductSale","__parentId":"gid://shopify/OrderAgreement/91",
     "totalAmount":{"presentmentMoney":{"amount":"11.90","currencyCode":"EUR"}},
     "taxes":[{"id":"gid://shopify/SaleTax/9111","amount":{"presentmentMoney":{"amount":"1.90","currencyCode":"EUR"}},"taxLine":{"ratePercentage":19,"channelLiable":false}}]}
  ]$$) ->> 'rows', '4', 'lines are sorted onto orders, agreements, sales and the sales'' tax lines');

select results_eq(
  $$ select (select count(*) from public.shopify_orders where connection_id = '00000000-0000-4000-8000-0000000000c2')::int,
            (select agreement_type from public.shopify_agreements where connection_id = '00000000-0000-4000-8000-0000000000c2'),
            (select total_amount_minor from public.shopify_sales where connection_id = '00000000-0000-4000-8000-0000000000c2'),
            (select sale_gid || ' ' || tax_amount_minor from public.shopify_sale_taxes where connection_id = '00000000-0000-4000-8000-0000000000c2') $$,
  $$ values (1, 'OrderAgreement', 1190::bigint, 'gid://shopify/ProductSale/911 190') $$,
  'with their generated columns');

select is(public.shopify_bulk_load('00000000-0000-4000-8000-0000000000c2', 'gid://shopify/BulkOperation/1', 0, 600, '[]'),
  '{"rows":0,"loaded_bytes":600}'::jsonb, 'a repeated step changes nothing');

select is(public.shopify_bulk_load('00000000-0000-4000-8000-0000000000c2', 'gid://shopify/BulkOperation/1', 600, 1000, $$[
    {"id":"gid://shopify/Order/9","name":"#9 changed","presentmentCurrencyCode":"EUR"},
    {"id":"gid://shopify/SaleTax/9112","amount":{"presentmentMoney":{"amount":"0.10","currencyCode":"EUR"}},"__parentId":"gid://shopify/ProductSale/911"}
  ]$$) ->> 'loaded_bytes', '1000', 'the next step continues where the last ended');
select is((select order_name from public.shopify_orders where shopify_gid = 'gid://shopify/Order/9'), '#9 changed',
  'an order read again is updated');

create temporary table step2 as
select public.shopify_orders_next_step('00000000-0000-4000-8000-0000000000c2', now() - interval '40 days', now()) as s;
grant select on step2 to authenticated;
select results_eq(
  $$ select status, finished_at is not null from public.shopify_bulk_operations where shopify_gid = 'gid://shopify/BulkOperation/1' $$,
  $$ values ('LOADED', true) $$, 'a loaded operation is closed');
select is((select s ->> 'range_start' from step2)::timestamptz, (select s ->> 'range_end' from step1)::timestamptz,
  'its range is covered, so the next range follows');
select is((select s ->> 'range_end' from step2)::timestamptz, date_trunc('second', now()), 'up to now');

-- A range whose operation fails three times fails the sync.
insert into public.shopify_bulk_operations (connection_id, shopify_gid, range_start, range_end, query, status, error_code)
select '00000000-0000-4000-8000-0000000000c2', 'gid://shopify/BulkOperation/f' || i,
       (select s ->> 'range_start' from step2)::timestamptz, now(), 'q', 'FAILED', 'INTERNAL_SERVER_ERROR'
  from generate_series(1, 3) i;
select throws_ok(
  $$ select public.shopify_orders_next_step('00000000-0000-4000-8000-0000000000c2', now() - interval '40 days', now()) $$,
  'FT157', null, 'three failures within a day fail the sync (shopify_bulk_operation_failed)');

-- A completed operation without a file (nothing updated) covers its range.
select public.shopify_bulk_operation_submitted('00000000-0000-4000-8000-0000000000c3', date_trunc('second', now() - interval '2 days'), date_trunc('second', now() - interval '1 day'), 'q',
  '{"data":{"bulkOperationRunQuery":{"bulkOperation":{"id":"gid://shopify/BulkOperation/2","status":"CREATED"},"userErrors":[]}}}');
select public.shopify_bulk_operation_checked('00000000-0000-4000-8000-0000000000c3', 'gid://shopify/BulkOperation/2',
  '{"data":{"node":{"id":"gid://shopify/BulkOperation/2","status":"COMPLETED","objectCount":"0","fileSize":null,"url":null}}}');
select is(public.shopify_orders_next_step('00000000-0000-4000-8000-0000000000c3', now() - interval '2 days', now()) ->> 'range_start',
  to_char(date_trunc('second', now() - interval '1 day') at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS+00:00'),
  'an empty result covers its range');

-- The end moves on with the clock: a tail of the last 15 minutes counts as done.
select public.shopify_bulk_operation_submitted('00000000-0000-4000-8000-0000000000c3', date_trunc('second', now() - interval '1 day'), date_trunc('second', now() - interval '10 minutes'), 'q',
  '{"data":{"bulkOperationRunQuery":{"bulkOperation":{"id":"gid://shopify/BulkOperation/3","status":"CREATED"},"userErrors":[]}}}');
select public.shopify_bulk_operation_checked('00000000-0000-4000-8000-0000000000c3', 'gid://shopify/BulkOperation/3',
  '{"data":{"node":{"id":"gid://shopify/BulkOperation/3","status":"COMPLETED","objectCount":"0","fileSize":null,"url":null}}}');
select is(public.shopify_orders_next_step('00000000-0000-4000-8000-0000000000c3', now() - interval '2 days', now()),
  '{"step":"done"}'::jsonb, 'the last 15 minutes are left for the next sync');

-- Normaliser data, connection c1 --------------------------------------------------

insert into public.shopify_orders (connection_id, data) values
  ('00000000-0000-4000-8000-0000000000c1', '{"id":"gid://shopify/Order/1","name":"#1001","presentmentCurrencyCode":"EUR","test":false,
     "shippingAddress":{"countryCodeV2":"DE"},"billingAddress":{"countryCodeV2":"AT"},"customer":{"id":"gid://shopify/Customer/111"}}'),
  ('00000000-0000-4000-8000-0000000000c1', '{"id":"gid://shopify/Order/2","name":"#1002","presentmentCurrencyCode":"EUR","test":false,
     "billingAddress":{"countryCodeV2":"fr"},"purchasingEntity":{"__typename":"PurchasingCompany","location":{"taxRegistrationId":"FR12345678901"}}}'),
  ('00000000-0000-4000-8000-0000000000c1', '{"id":"gid://shopify/Order/3","name":"#1003","presentmentCurrencyCode":"EUR","test":true}'),
  ('00000000-0000-4000-8000-0000000000c1', '{"id":"gid://shopify/Order/4","name":"#1004","presentmentCurrencyCode":"USD","test":false,
     "shippingAddress":{"countryCodeV2":"US"},"customer":{"id":"gid://shopify/Customer/444"}}');

insert into public.shopify_agreements (connection_id, data) values
  ('00000000-0000-4000-8000-0000000000c1', '{"id":"gid://shopify/OrderAgreement/11","__typename":"OrderAgreement","happenedAt":"2026-03-05T10:00:00Z","__parentId":"gid://shopify/Order/1"}'),
  ('00000000-0000-4000-8000-0000000000c1', '{"id":"gid://shopify/RefundAgreement/12","__typename":"RefundAgreement","happenedAt":"2026-03-10T10:00:00Z","__parentId":"gid://shopify/Order/1"}'),
  ('00000000-0000-4000-8000-0000000000c1', '{"id":"gid://shopify/OrderAgreement/21","__typename":"OrderAgreement","happenedAt":"2026-03-12T10:00:00Z","__parentId":"gid://shopify/Order/2"}'),
  ('00000000-0000-4000-8000-0000000000c1', '{"id":"gid://shopify/OrderAgreement/31","__typename":"OrderAgreement","happenedAt":"2026-03-15T10:00:00Z","__parentId":"gid://shopify/Order/3"}'),
  ('00000000-0000-4000-8000-0000000000c1', '{"id":"gid://shopify/OrderAgreement/41","__typename":"OrderAgreement","happenedAt":"2026-03-20T10:00:00Z","__parentId":"gid://shopify/Order/4"}');

insert into public.shopify_sales (connection_id, data) values
  ('00000000-0000-4000-8000-0000000000c1', '{"id":"gid://shopify/ProductSale/111","__typename":"ProductSale","__parentId":"gid://shopify/OrderAgreement/11","totalAmount":{"presentmentMoney":{"amount":"119.00","currencyCode":"EUR"}}}'),
  ('00000000-0000-4000-8000-0000000000c1', '{"id":"gid://shopify/ShippingLineSale/112","__typename":"ShippingLineSale","__parentId":"gid://shopify/OrderAgreement/11","totalAmount":{"presentmentMoney":{"amount":"5.95","currencyCode":"EUR"}}}'),
  ('00000000-0000-4000-8000-0000000000c1', '{"id":"gid://shopify/GiftCardSale/113","__typename":"GiftCardSale","__parentId":"gid://shopify/OrderAgreement/11","totalAmount":{"presentmentMoney":{"amount":"50.00","currencyCode":"EUR"}}}'),
  ('00000000-0000-4000-8000-0000000000c1', '{"id":"gid://shopify/ProductSale/121","__typename":"ProductSale","__parentId":"gid://shopify/RefundAgreement/12","totalAmount":{"presentmentMoney":{"amount":"-119.00","currencyCode":"EUR"}}}'),
  ('00000000-0000-4000-8000-0000000000c1', '{"id":"gid://shopify/ProductSale/211","__typename":"ProductSale","__parentId":"gid://shopify/OrderAgreement/21","totalAmount":{"presentmentMoney":{"amount":"119.00","currencyCode":"EUR"}}}'),
  ('00000000-0000-4000-8000-0000000000c1', '{"id":"gid://shopify/ProductSale/212","__typename":"ProductSale","__parentId":"gid://shopify/OrderAgreement/21","totalAmount":{"presentmentMoney":{"amount":"10.00","currencyCode":"EUR"}}}'),
  ('00000000-0000-4000-8000-0000000000c1', '{"id":"gid://shopify/ProductSale/311","__typename":"ProductSale","__parentId":"gid://shopify/OrderAgreement/31","totalAmount":{"presentmentMoney":{"amount":"99.00","currencyCode":"EUR"}}}'),
  ('00000000-0000-4000-8000-0000000000c1', '{"id":"gid://shopify/ProductSale/411","__typename":"ProductSale","__parentId":"gid://shopify/OrderAgreement/41","totalAmount":{"presentmentMoney":{"amount":"20.00","currencyCode":"USD"}}}');

insert into public.shopify_sale_taxes (connection_id, data) values
  ('00000000-0000-4000-8000-0000000000c1', '{"id":"gid://shopify/SaleTax/1111","__parentId":"gid://shopify/ProductSale/111","amount":{"presentmentMoney":{"amount":"19.00","currencyCode":"EUR"}},"taxLine":{"ratePercentage":19,"channelLiable":false}}'),
  ('00000000-0000-4000-8000-0000000000c1', '{"id":"gid://shopify/SaleTax/1121","__parentId":"gid://shopify/ShippingLineSale/112","amount":{"presentmentMoney":{"amount":"0.95","currencyCode":"EUR"}},"taxLine":{"ratePercentage":19,"channelLiable":false}}'),
  ('00000000-0000-4000-8000-0000000000c1', '{"id":"gid://shopify/SaleTax/1211","__parentId":"gid://shopify/ProductSale/121","amount":{"presentmentMoney":{"amount":"-19.00","currencyCode":"EUR"}},"taxLine":{"ratePercentage":19,"channelLiable":false}}'),
  ('00000000-0000-4000-8000-0000000000c1', '{"id":"gid://shopify/SaleTax/2111","__parentId":"gid://shopify/ProductSale/211","amount":{"presentmentMoney":{"amount":"19.00","currencyCode":"EUR"}},"taxLine":{"ratePercentage":19,"channelLiable":true}}');

insert into public.shopify_balance_transactions (connection_id, data) values
  ('00000000-0000-4000-8000-0000000000c1', '{"id":"gid://shopify/ShopifyPaymentsBalanceTransaction/1","type":"CHARGE","test":false,"transactionDate":"2026-03-05T10:05:00Z",
     "amount":{"amount":"174.95","currencyCode":"EUR"},"fee":{"amount":"2.00","currencyCode":"EUR"},
     "associatedOrder":{"id":"gid://shopify/Order/1","name":"#1001"},"sourceOrderTransactionId":"501"}'),
  ('00000000-0000-4000-8000-0000000000c1', '{"id":"gid://shopify/ShopifyPaymentsBalanceTransaction/2","type":"CHARGE","test":false,"transactionDate":"2026-03-20T11:00:00Z",
     "amount":{"amount":"18.50","currencyCode":"EUR"},"fee":{"amount":"0.60","currencyCode":"EUR"},
     "associatedOrder":{"id":"gid://shopify/Order/4","name":"#1004"},"sourceOrderTransactionId":"502"}'),
  ('00000000-0000-4000-8000-0000000000c1', '{"id":"gid://shopify/ShopifyPaymentsBalanceTransaction/3","type":"TRANSFER","test":false,"transactionDate":"2026-03-31T08:00:00Z",
     "amount":{"amount":"-100.00","currencyCode":"EUR"},"fee":{"amount":"0.00","currencyCode":"EUR"}}'),
  ('00000000-0000-4000-8000-0000000000c1', '{"id":"gid://shopify/ShopifyPaymentsBalanceTransaction/4","type":"CHARGE","test":true,"transactionDate":"2026-03-21T08:00:00Z",
     "amount":{"amount":"5.00","currencyCode":"EUR"},"fee":{"amount":"0.10","currencyCode":"EUR"}}'),
  ('00000000-0000-4000-8000-0000000000c1', '{"id":"gid://shopify/ShopifyPaymentsBalanceTransaction/5","type":"CHARGE","test":false,"transactionDate":"2026-02-10T08:00:00Z",
     "amount":{"amount":"5.00","currencyCode":"EUR"},"fee":{"amount":"0.10","currencyCode":"EUR"},"sourceOrderTransactionId":"503"}');

select is(
  array(select shopify_gid from public.shopify_sync_next_missing_order_transactions('00000000-0000-4000-8000-0000000000c1', 2)),
  array['gid://shopify/OrderTransaction/501', 'gid://shopify/OrderTransaction/502'],
  'order transactions that balance transactions refer to, in order, at most the limit');

insert into public.shopify_order_transactions (connection_id, data) values
  ('00000000-0000-4000-8000-0000000000c1', '{"id":"gid://shopify/OrderTransaction/501","kind":"SALE","amountSet":{"presentmentMoney":{"amount":"174.95","currencyCode":"EUR"}},"settlementCurrency":"EUR","settlementCurrencyRate":"1.0"}'),
  ('00000000-0000-4000-8000-0000000000c1', '{"id":"gid://shopify/OrderTransaction/502","kind":"SALE","amountSet":{"presentmentMoney":{"amount":"20.00","currencyCode":"USD"}},"settlementCurrency":"EUR","settlementCurrencyRate":"0.925"}'),
  ('00000000-0000-4000-8000-0000000000c1', '{"id":"gid://shopify/OrderTransaction/503","missing":true}');

select is(
  (select count(*)::int from public.shopify_sync_next_missing_order_transactions('00000000-0000-4000-8000-0000000000c1', 50)), 0,
  'one Shopify no longer returns is stored as missing and not asked for again');

-- Building a run ----------------------------------------------------------------

create temporary table run as
select (public.journal_run_create('2026-03-01', '2026-04-01', array['00000000-0000-4000-8000-0000000000c1']::uuid[]) ->> 'journal_run_id')::uuid as id;
grant select on run to authenticated;

do $$
begin
  for i in 1..12 loop
    perform public.journal_run_step((select id from run));
  end loop;
end;
$$;

select is((select status from public.journal_runs where id = (select id from run)), 'complete', 'a Shopify connection builds');

select results_eq(
  $$ select source_entity_id, document_kind, source_event_type, presentment_currency, presentment_amount, base_currency_amount,
            receivable_id, business_partner_name, business_partner_country, business_partner_vat_id, event_description
       from public.billing_documents where run_id = (select id from run) order by occurred_at $$,
  $$ values
       ('gid://shopify/OrderAgreement/11', 'sale', 'shopify_order.agreed', 'EUR', 17495::bigint, 17495::bigint,
        'Shopify#1001', 'Shopify-Kunde 111', 'DE', null::text, 'Shopify Bestellung'),
       ('gid://shopify/RefundAgreement/12', 'refund', 'shopify_order.refunded', 'EUR', -11900::bigint, -11900::bigint,
        'Shopify#1001', 'Shopify-Kunde 111', 'DE', null, 'Shopify Erstattung'),
       ('gid://shopify/OrderAgreement/21', 'sale', 'shopify_order.agreed', 'EUR', 11000::bigint, 11000::bigint,
        'Shopify#1002', null, 'FR', 'FR12345678901', 'Shopify Bestellung'),
       ('gid://shopify/OrderAgreement/41', 'sale', 'shopify_order.agreed', 'USD', 2000::bigint, null::bigint,
        'Shopify#1004', 'Shopify-Kunde 444', 'US', null, 'Shopify Bestellung') $$,
  'agreements become documents; test orders are left out; a marketplace-liable sale counts without its VAT');

select results_eq(
  $$ select l.source_entity_id, l.line_index, l.line_kind, l.presentment_amount, l.vat_rate, l.presentment_net_amount
       from public.billing_lines l where l.run_id = (select id from run) order by l.source_entity_id, l.line_index $$,
  $$ values
       ('gid://shopify/OrderAgreement/11', 1, 'gift_card', 5000::bigint, 0::numeric, 5000::bigint),
       ('gid://shopify/OrderAgreement/11', 2, 'tax_line', 12495::bigint, 19::numeric, 10500::bigint),
       ('gid://shopify/OrderAgreement/21', 1, 'marketplace_liable_vat', 10000::bigint, 0::numeric, 10000::bigint),
       ('gid://shopify/OrderAgreement/21', 2, 'untaxed', 1000::bigint, 0::numeric, 1000::bigint),
       ('gid://shopify/OrderAgreement/41', 1, 'untaxed', 2000::bigint, 0::numeric, 2000::bigint),
       ('gid://shopify/RefundAgreement/12', 1, 'tax_line', -11900::bigint, 19::numeric, -10000::bigint) $$,
  'one line per kind and rate, gross and net');

select results_eq(
  $$ select source_entity_id, line_index, transaction_kind, presentment_currency, presentment_amount, base_currency_amount,
            exchange_rate, exchange_rate_source, receivable_id, business_partner_name, event_description
       from public.balance_transactions where run_id = (select id from run) order by occurred_at, line_index $$,
  $$ values
       ('gid://shopify/ShopifyPaymentsBalanceTransaction/1', 0, 'receivable_settlement', 'EUR', 17495::bigint, 17495::bigint,
        null::numeric, null::text, 'Shopify#1001', 'Shopify-Kunde 111', 'Shopify Zahlungseingang'),
       ('gid://shopify/ShopifyPaymentsBalanceTransaction/1', 1, 'fee', 'EUR', -200::bigint, -200::bigint,
        null, null, null, null, 'Shopify Gebühr'),
       ('gid://shopify/ShopifyPaymentsBalanceTransaction/2', 0, 'receivable_settlement', 'USD', 2000::bigint, 1850::bigint,
        0.925, 'shopify', 'Shopify#1004', 'Shopify-Kunde 444', 'Shopify Zahlungseingang'),
       ('gid://shopify/ShopifyPaymentsBalanceTransaction/2', 1, 'fee', 'EUR', -60::bigint, -60::bigint,
        null, null, null, null, 'Shopify Gebühr'),
       ('gid://shopify/ShopifyPaymentsBalanceTransaction/3', 0, 'payout_transfer', 'EUR', -10000::bigint, -10000::bigint,
        null, null, null, null, 'Shopify Auszahlung') $$,
  'balance transactions in the period with their fee; a payment in another currency carries Shopify''s rate');

select results_eq(
  $$ select per_connection_sequence_number, connection_entity_type, debit_account, credit_account, presentment_amount
       from public.journal_entries where run_id = (select id from run) order by per_connection_sequence_number $$,
  $$ values
       (1, 'shopify_agreement', 'accounts_receivable', 'gift_card_liability', 5000::bigint),
       (2, 'shopify_agreement', 'accounts_receivable', 'revenue', 12495::bigint),
       (3, 'shopify_balance_transaction', 'shopify_balance', 'accounts_receivable', 17495::bigint),
       (4, 'shopify_balance_transaction', 'shopify_balance', 'shopify_fees', -200::bigint),
       (5, 'shopify_agreement', 'accounts_receivable', 'credit_notes', -11900::bigint),
       (6, 'shopify_agreement', 'accounts_receivable', 'revenue_marketplace_liable_vat', 10000::bigint),
       (7, 'shopify_agreement', 'accounts_receivable', 'revenue', 1000::bigint),
       (8, 'shopify_agreement', 'accounts_receivable', 'revenue', 2000::bigint),
       (9, 'shopify_balance_transaction', 'shopify_balance', 'accounts_receivable', 2000::bigint),
       (10, 'shopify_balance_transaction', 'shopify_balance', 'shopify_fees', -60::bigint),
       (11, 'shopify_balance_transaction', 'shopify_balance', 'transfer_shopify_payouts', -10000::bigint) $$,
  'the journal entries');

select is(
  (select array_agg(event_type order by per_connection_sequence_number) from public.journal_entries
    where run_id = (select id from run) and per_connection_sequence_number in (3, 4)),
  array['shopify_payment.charge', 'shopify_payment.fee'], 'balance entries are named shopify_payment.*');

-- Data the normaliser refuses -------------------------------------------------

insert into public.shopify_agreements (connection_id, data) values
  ('00000000-0000-4000-8000-0000000000c1', '{"id":"gid://shopify/NewAgreement/51","__typename":"NewAgreement","happenedAt":"2026-03-25T10:00:00Z","__parentId":"gid://shopify/Order/1"}');
select throws_ok(
  $$ select public.normalize_shopify((select id from run), '00000000-0000-4000-8000-0000000000c1', '2026-03-01', '2026-04-01') $$,
  'FT161', null, 'an agreement type the normaliser does not map (shopify_agreement_type_unknown)');
delete from public.shopify_agreements where shopify_gid = 'gid://shopify/NewAgreement/51';

insert into public.shopify_sale_taxes (connection_id, data) values
  ('00000000-0000-4000-8000-0000000000c1', '{"id":"gid://shopify/SaleTax/1112","__parentId":"gid://shopify/ProductSale/111","amount":{"presentmentMoney":{"amount":"1.00","currencyCode":"EUR"}},"taxLine":{"ratePercentage":7}}');
select throws_ok(
  $$ select public.normalize_shopify((select id from run), '00000000-0000-4000-8000-0000000000c1', '2026-03-01', '2026-04-01') $$,
  'FT162', null, 'a sale with two tax lines (shopify_multiple_tax_lines)');
delete from public.shopify_sale_taxes where shopify_gid = 'gid://shopify/SaleTax/1112';

insert into public.shopify_sales (connection_id, data) values
  ('00000000-0000-4000-8000-0000000000c1', '{"id":"gid://shopify/ProductSale/114","__typename":"ProductSale","__parentId":"gid://shopify/OrderAgreement/11","totalAmount":{"presentmentMoney":{"amount":"1.00","currencyCode":"USD"}}}');
select throws_ok(
  $$ select public.normalize_shopify((select id from run), '00000000-0000-4000-8000-0000000000c1', '2026-03-01', '2026-04-01') $$,
  'FT160', null, 'a sale in another currency than its order (shopify_sale_currency_mismatch)');
delete from public.shopify_sales where shopify_gid = 'gid://shopify/ProductSale/114';

select is(public.normalize_shopify((select id from run), '00000000-0000-4000-8000-0000000000c1', '2026-03-01', '2026-04-01'), 4,
  'normalising again replaces what it wrote');
select is((select count(*)::int from public.billing_lines where run_id = (select id from run)), 6, 'without duplicates');

-- Development stores: tests count ----------------------------------------------

insert into public.shopify_shops (connection_id, data) values
  ('00000000-0000-4000-8000-0000000000c1', '{"id":"gid://shopify/Shop/1","plan":{"partnerDevelopment":false,"publicDisplayName":"Basic"}}');
select is((select is_development from public.shopify_shops where connection_id = '00000000-0000-4000-8000-0000000000c1'), false,
  'a shop on a paid plan is no development store');
select is(public.normalize_shopify((select id from run), '00000000-0000-4000-8000-0000000000c1', '2026-03-01', '2026-04-01'), 4,
  'a live shop leaves test orders out');

update public.shopify_shops set data = '{"id":"gid://shopify/Shop/1","plan":{"partnerDevelopment":true,"publicDisplayName":"Development"}}'
 where connection_id = '00000000-0000-4000-8000-0000000000c1';
select is((select is_development from public.shopify_shops where connection_id = '00000000-0000-4000-8000-0000000000c1'), true,
  'a partner development store is a development store');
select is(public.normalize_shopify((select id from run), '00000000-0000-4000-8000-0000000000c1', '2026-03-01', '2026-04-01'), 5,
  'a development store keeps its test orders');
select is(
  (select presentment_amount from public.billing_documents
    where run_id = (select id from run) and source_entity_id = 'gid://shopify/OrderAgreement/31'),
  9900::bigint, 'the test order becomes a document');
select is(
  (select presentment_amount from public.balance_transactions
    where run_id = (select id from run) and source_entity_id = 'gid://shopify/ShopifyPaymentsBalanceTransaction/4' and line_index = 0),
  500::bigint, 'and the test payment a balance transaction');

update public.shopify_shops set data = '{"id":"gid://shopify/Shop/1","plan":{"partnerDevelopment":false,"publicDisplayName":"App Development"}}'
 where connection_id = '00000000-0000-4000-8000-0000000000c1';
select is((select is_development from public.shopify_shops where connection_id = '00000000-0000-4000-8000-0000000000c1'), true,
  'a Dev Dashboard store (App Development) is a development store too');

delete from public.shopify_shops where connection_id = '00000000-0000-4000-8000-0000000000c1';
select is(public.normalize_shopify((select id from run), '00000000-0000-4000-8000-0000000000c1', '2026-03-01', '2026-04-01'), 4,
  'a shop not read yet counts as live');
insert into public.shopify_shops (connection_id, data) values
  ('00000000-0000-4000-8000-0000000000c1', '{"id":"gid://shopify/Shop/1","plan":{"partnerDevelopment":true}}');

-- Isolation and deleting ----------------------------------------------------------

select pg_temp.act_as('b');
select is(
  (select count(*)::int from public.shopify_orders) + (select count(*)::int from public.shopify_balance_transactions)
  + (select count(*)::int from public.shopify_bulk_operations) + (select count(*)::int from public.shopify_shops), 0,
  'another user sees no Shopify rows');
select throws_ok(
  $$ insert into public.shopify_orders (connection_id, data) values ('00000000-0000-4000-8000-0000000000c1', '{"id":"gid://shopify/Order/x"}') $$,
  '23503', null, 'nor writes to another user''s connection');
select throws_ok(
  $$ select public.shopify_orders_next_step('00000000-0000-4000-8000-0000000000c1', '2026-03-01', '2026-04-01') $$,
  'FT105', null, 'nor syncs it');

select pg_temp.act_as('a');
do $$
begin
  while public.data_delete_raw(20000) > 0 loop end loop;
end;
$$;
select is(
  (select count(*)::int from public.shopify_orders) + (select count(*)::int from public.shopify_agreements)
  + (select count(*)::int from public.shopify_sales) + (select count(*)::int from public.shopify_sale_taxes)
  + (select count(*)::int from public.shopify_balance_transactions) + (select count(*)::int from public.shopify_order_transactions)
  + (select count(*)::int from public.shopify_bulk_operations), 0, 'data_delete_raw deletes every Shopify row');

select * from finish();
rollback;
