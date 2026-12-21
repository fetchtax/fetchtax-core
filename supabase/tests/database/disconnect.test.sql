-- connection_disconnect: deletes a connection's rows in batches, leaves
-- first, then the connection; never another connection's rows.
begin;
create extension if not exists pgtap with schema extensions;
select plan(6);

insert into auth.users (id, aud, role, email, instance_id)
values ('00000000-0000-4000-8000-00000000000a', 'authenticated', 'authenticated', 'a@example.test', '00000000-0000-0000-0000-000000000000');
insert into public.connections (id, owner_id, source, settings) values
  ('00000000-0000-4000-8000-0000000000c1', '00000000-0000-4000-8000-00000000000a', 'stripe', '{"account_id":"acct_a","mode":"live"}'),
  ('00000000-0000-4000-8000-0000000000c2', '00000000-0000-4000-8000-00000000000a', 'stripe', '{"account_id":"acct_b","mode":"live"}');

set local role authenticated;
set local request.jwt.claims = '{"sub":"00000000-0000-4000-8000-00000000000a","role":"authenticated"}';

insert into public.stripe_invoices (connection_id, data)
select c, jsonb_build_object('id', 'in_' || c || '_' || n, 'object', 'invoice', 'created', 1767225600)
  from unnest(array['00000000-0000-4000-8000-0000000000c1', '00000000-0000-4000-8000-0000000000c2']::uuid[]) c,
       generate_series(1, 3) n;

select throws_ok($$ select public.connection_disconnect('00000000-0000-4000-8000-0000000000c1', '00000000-0000-4000-8000-00000000000b') $$,
  'FT105', null, 'the connection must belong to the owner');
select is(public.connection_disconnect('00000000-0000-4000-8000-0000000000c1', '00000000-0000-4000-8000-00000000000a', 2),
  '{"done": false, "rows_deleted": 2}'::jsonb, 'a batch stops at the limit');
select is(public.connection_disconnect('00000000-0000-4000-8000-0000000000c1', '00000000-0000-4000-8000-00000000000a', 2),
  '{"done": true, "rows_deleted": 2}'::jsonb, 'the last batch deletes the connection too');
select is((select count(*)::integer from public.connections where id = '00000000-0000-4000-8000-0000000000c1'), 0, 'the connection is gone');
select is((select count(*)::integer from public.stripe_invoices), 3, 'the other connection keeps its rows');
select throws_ok($$ select public.connection_disconnect('00000000-0000-4000-8000-0000000000c1', '00000000-0000-4000-8000-00000000000a') $$,
  'FT105', null, 'a removed connection is not found');

select * from finish();
rollback;
