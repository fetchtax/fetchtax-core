-- Stripe raw tables: ownership, detail work, line completion, PDFs, deletes.
begin;
create extension if not exists pgtap with schema extensions;
select plan(15);

insert into auth.users (id, aud, role, email, instance_id)
values
  ('00000000-0000-4000-8000-00000000000a', 'authenticated', 'authenticated', 'a@example.test', '00000000-0000-0000-0000-000000000000'),
  ('00000000-0000-4000-8000-00000000000b', 'authenticated', 'authenticated', 'b@example.test', '00000000-0000-0000-0000-000000000000');

insert into public.connections (id, owner_id, source, settings) values
  ('00000000-0000-4000-8000-0000000000c1', '00000000-0000-4000-8000-00000000000a', 'stripe', '{"account_id":"acct_a"}'),
  ('00000000-0000-4000-8000-0000000000c2', '00000000-0000-4000-8000-00000000000b', 'stripe', '{"account_id":"acct_b"}'),
  ('00000000-0000-4000-8000-0000000000c3', '00000000-0000-4000-8000-00000000000a', 'paypal', '{"mode":"live"}');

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

select is(public.stripe_tax_rate_ids('{"total_taxes":[{"tax_rate_details":{"tax_rate":"txr_2"}},{"tax_rate_details":{"tax_rate":"txr_1"}},{"tax_rate_details":{"tax_rate":"txr_2"}},{"amount":1}]}'),
  array['txr_1', 'txr_2'], 'stripe_tax_rate_ids: distinct, sorted');

select pg_temp.act_as('a');
insert into public.stripe_invoices (connection_id, data) values
  ('00000000-0000-4000-8000-0000000000c1', '{"id":"in_1","created":1767225600,"status":"paid","invoice_pdf":"https://pay.example/in_1",
     "total_taxes":[{"tax_rate_details":{"tax_rate":"txr_1"}}],"lines":{"data":[{"id":"il_1"}],"has_more":true}}'),
  ('00000000-0000-4000-8000-0000000000c1', '{"id":"in_2","created":1767225600,"status":"void","invoice_pdf":"https://pay.example/in_2",
     "lines":{"data":[],"has_more":false}}');
insert into public.stripe_invoice_payments (connection_id, data) values
  ('00000000-0000-4000-8000-0000000000c1', '{"id":"inpay_1","created":1767225600,"invoice":"in_1"}'),
  ('00000000-0000-4000-8000-0000000000c1', '{"id":"inpay_2","created":1767225600,"invoice":"in_old"}');

select results_eq(
  $$ select status, created, tax_rate_ids, lines_has_more from public.stripe_invoices where stripe_id = 'in_1' $$,
  $$ values ('paid', '2026-01-01 00:00+00'::timestamptz, array['txr_1'], true) $$,
  'generated columns come from the data');

select results_eq(
  $$ select kind, stripe_id, coalesce(path, url), target_table, starting_after, storage_path
       from public.stripe_sync_next_work('00000000-0000-4000-8000-0000000000c1') order by 1, 2 $$,
  $$ values ('lines', 'in_1', '/v1/invoices/in_1/lines', 'stripe_invoices', 'il_1', null::text),
            ('object', 'in_old', '/v1/invoices/in_old', 'stripe_invoices', null, null),
            ('object', 'txr_1', '/v1/tax_rates/txr_1', 'stripe_tax_rates', null, null),
            ('pdf', 'in_2', 'https://pay.example/in_2', 'stripe_invoices', null,
             '00000000-0000-4000-8000-00000000000a/00000000-0000-4000-8000-0000000000c1/in_2.pdf') $$,
  'next work: missing tax rates and invoices, cut-off lines, PDFs of complete invoices');

select public.stripe_append_lines('00000000-0000-4000-8000-0000000000c1', 'stripe_invoices', 'in_1', '[{"id":"il_2"},{"id":"il_3"}]', true);
select results_eq(
  $$ select jsonb_array_length(data -> 'lines' -> 'data'), lines_has_more from public.stripe_invoices where stripe_id = 'in_1' $$,
  $$ values (3, true) $$, 'appending lines keeps has_more');
select public.stripe_append_lines('00000000-0000-4000-8000-0000000000c1', 'stripe_invoices', 'in_1', '[]', true);
select is((select lines_has_more from public.stripe_invoices where stripe_id = 'in_1'), false,
  'an empty page ends the list even if Stripe says more follow');
select throws_ok(
  $$ select public.stripe_append_lines('00000000-0000-4000-8000-0000000000c1', 'stripe_tax_rates', 'in_1', '[]', false) $$,
  '22023', null, 'stripe_append_lines only writes invoices and credit notes');
select throws_ok(
  $$ select public.stripe_append_lines('00000000-0000-4000-8000-0000000000c2', 'stripe_invoices', 'in_1', '[]', false) $$,
  'FT105', null, 'stripe_append_lines can''t reach another user''s object');

-- PDFs
insert into storage.objects (bucket_id, name) values
  ('stripe-invoice-pdfs', '00000000-0000-4000-8000-00000000000a/00000000-0000-4000-8000-0000000000c1/in_2.pdf');
select pass('a PDF can be stored under the user''s own Stripe connection');
select throws_ok(
  $$ insert into storage.objects (bucket_id, name) values
       ('stripe-invoice-pdfs', '00000000-0000-4000-8000-00000000000a/00000000-0000-4000-8000-0000000000c3/x.pdf') $$,
  '42501', null, 'not under a connection that isn''t Stripe');
select throws_ok(
  $$ insert into storage.objects (bucket_id, name) values
       ('stripe-invoice-pdfs', '00000000-0000-4000-8000-00000000000b/00000000-0000-4000-8000-0000000000c2/x.pdf') $$,
  '42501', null, 'not under another user''s prefix');
select ok(exists (select 1 from public.data_all_files() where bucket = 'stripe-invoice-pdfs'),
  'data_all_files lists the PDFs for Data - Delete All');

-- Isolation
select throws_ok(
  $$ insert into public.stripe_invoices (connection_id, data) values ('00000000-0000-4000-8000-0000000000c2', '{"id":"in_x"}') $$,
  '23503', null, 'a user can''t write into another user''s connection');

select pg_temp.act_as('b');
select is((select count(*)::int from public.stripe_invoices), 0, 'another user sees none of them');
select is((select count(*)::int from public.stripe_sync_next_work('00000000-0000-4000-8000-0000000000c1')), 0,
  'and gets no work for them');

select pg_temp.act_as('a');
select is(public.data_delete_raw(), 4, 'data_delete_raw deletes the Stripe rows too');

select * from finish();
rollback;
