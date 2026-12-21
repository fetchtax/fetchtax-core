-- PayPal raw table: ownership, upserts, limits, timestamps, batched deletes.
begin;
create extension if not exists pgtap with schema extensions;
select plan(13);

insert into auth.users (id, aud, role, email, instance_id)
values
  ('00000000-0000-4000-8000-00000000000a', 'authenticated', 'authenticated', 'a@example.test', '00000000-0000-0000-0000-000000000000'),
  ('00000000-0000-4000-8000-00000000000b', 'authenticated', 'authenticated', 'b@example.test', '00000000-0000-0000-0000-000000000000');

insert into public.connections (id, owner_id, source, settings) values
  ('00000000-0000-4000-8000-0000000000c1', '00000000-0000-4000-8000-00000000000a', 'paypal', '{"mode":"sandbox"}'),
  ('00000000-0000-4000-8000-0000000000c2', '00000000-0000-4000-8000-00000000000b', 'paypal', '{"mode":"sandbox"}');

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

create function pg_temp.tx(p_id text, p_code text default 'T0006', p_date text default '2026-01-01T06:00:00+0000')
returns jsonb language sql as $$
  select jsonb_build_object('transaction_info', jsonb_build_object(
    'transaction_id', p_id, 'transaction_event_code', p_code, 'transaction_initiation_date', p_date))
$$;
grant execute on function pg_temp.tx(text, text, text) to authenticated;

-- Timestamps
select is(public.paypal_timestamp('2026-01-31T23:59:59+0000'), '2026-01-31 23:59:59+00'::timestamptz, 'paypal_timestamp: +0000');
select is(public.paypal_timestamp('2026-02-01T01:00:00+01:00'), '2026-02-01 00:00:00+00'::timestamptz, 'paypal_timestamp: +01:00');
select is(public.paypal_timestamp('2026-02-01T00:00:00-0530'), '2026-02-01 05:30:00+00'::timestamptz, 'paypal_timestamp: -0530');
select is(public.paypal_timestamp('2026-02-01T00:00:00Z'), '2026-02-01 00:00:00+00'::timestamptz, 'paypal_timestamp: Z');
select is(public.paypal_timestamp('yesterday'), null, 'paypal_timestamp: anything else is null');

select pg_temp.act_as('a');
insert into public.paypal_transactions (connection_id, data) values
  ('00000000-0000-4000-8000-0000000000c1', pg_temp.tx('T1')),
  ('00000000-0000-4000-8000-0000000000c1', pg_temp.tx('T1', 'T1107')),
  ('00000000-0000-4000-8000-0000000000c1', pg_temp.tx('T2'));
select results_eq(
  $$ select transaction_id, event_code, initiated_at, owner_id from public.paypal_transactions order by 1, 2 $$,
  $$ values ('T1', 'T0006', '2026-01-01 06:00+00'::timestamptz, '00000000-0000-4000-8000-00000000000a'::uuid),
            ('T1', 'T1107', '2026-01-01 06:00+00'::timestamptz, '00000000-0000-4000-8000-00000000000a'::uuid),
            ('T2', 'T0006', '2026-01-01 06:00+00'::timestamptz, '00000000-0000-4000-8000-00000000000a'::uuid) $$,
  'ids, event code, date and owner come from the data');

insert into public.paypal_transactions (connection_id, data) values
  ('00000000-0000-4000-8000-0000000000c1', pg_temp.tx('T2', 'T0006', '2026-01-02T00:00:00+0000'))
on conflict (connection_id, transaction_id, event_code) do update set data = excluded.data;
select is((select initiated_at from public.paypal_transactions where transaction_id = 'T2'),
  '2026-01-02 00:00+00'::timestamptz, 'an upsert replaces the stored transaction');

select throws_ok(
  $$ insert into public.paypal_transactions (connection_id, data) values
       ('00000000-0000-4000-8000-0000000000c2', pg_temp.tx('X')) $$,
  '23503', null, 'a user can''t write into another user''s connection');
select throws_ok(
  $$ insert into public.paypal_transactions (connection_id, data) values
       ('00000000-0000-4000-8000-0000000000c1', '{"transaction_info":{}}') $$,
  '23502', null, 'a transaction needs its id and event code');

select pg_temp.act_as('b');
select is((select count(*)::int from public.paypal_transactions), 0, 'another user sees none of them');
select is(public.data_delete_raw(), 0, 'data_delete_raw deletes nothing of other users');

select pg_temp.act_as('a');
select is(public.data_delete_raw(2), 2, 'data_delete_raw deletes at most the limit');
select is(public.data_delete_raw(2), 1, 'and fewer once nothing is left');

select * from finish();
rollback;
