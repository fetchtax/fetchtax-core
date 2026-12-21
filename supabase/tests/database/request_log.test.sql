-- Request log: ownership, append-only requests, expiry, clean-up, limits.
begin;
create extension if not exists pgtap with schema extensions;
select plan(14);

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

create function pg_temp.req(p_call text, p_connection text, p_expires timestamptz default now() + interval '7 days')
returns void language sql as $$
  insert into public.source_requests (call_id, connection_id, source, requested_at, duration_ms, attempt,
                                      method, path, query, status, outcome, records, expires_at)
  values (p_call::uuid, p_connection::uuid, 'paypal', now(), 12, 1, 'GET', '/v1/reporting/transactions',
          '{"page":1}', 200, 'ok', 3, p_expires)
$$;
grant execute on function pg_temp.req(text, text, timestamptz) to authenticated;

select pg_temp.act_as('a');
insert into public.engine_calls (id, function_name, inputs) values
  ('00000000-0000-4000-8000-0000000000e1', 'sync-paypal-transactions', '{"connection_id":"c1"}');
select pg_temp.req('00000000-0000-4000-8000-0000000000e1', '00000000-0000-4000-8000-0000000000c1');
select pg_temp.req('00000000-0000-4000-8000-0000000000e1', '00000000-0000-4000-8000-0000000000c1');

update public.engine_calls set finished_at = now(), duration_ms = 40, http_status = 200, result = '{"done":true}'
 where id = '00000000-0000-4000-8000-0000000000e1';
select results_eq(
  $$ select function_name, http_status, result, owner_id from public.engine_calls $$,
  $$ values ('sync-paypal-transactions', 200, '{"done":true}'::jsonb, '00000000-0000-4000-8000-00000000000a'::uuid) $$,
  'a call is recorded, completed and owned by its caller');
select is((select count(*)::int from public.source_requests), 2, 'its requests are recorded');

select throws_ok(
  $$ update public.source_requests set status = 500 $$,
  '42501', null, 'requests can''t be changed');
select throws_ok(
  $$ update public.engine_calls set http_status = 200, finished_at = null $$,
  '23514', null, 'a finished call has a status');
select throws_ok(
  $$ select pg_temp.req('00000000-0000-4000-8000-0000000000e1', '00000000-0000-4000-8000-0000000000c2') $$,
  '23503', null, 'a request can''t name another user''s connection');

select pg_temp.act_as('b');
select is((select count(*)::int from public.engine_calls) + (select count(*)::int from public.source_requests), 0,
  'another user sees none of them');
select throws_ok(
  $$ select pg_temp.req('00000000-0000-4000-8000-0000000000e1', '00000000-0000-4000-8000-0000000000c2') $$,
  '23503', null, 'nor can add requests to them');
delete from public.engine_calls;
delete from public.source_requests;
select pg_temp.act_as('a');
select is((select count(*)::int from public.source_requests), 2, 'nor delete them');

-- Expiry and clean-up
select pg_temp.req('00000000-0000-4000-8000-0000000000e1', '00000000-0000-4000-8000-0000000000c1', now() - interval '1 minute');
select is((select count(*)::int from public.source_requests), 2, 'an expired request is hidden');
select ok(public.data_purge_expired() >= 0, 'data_purge_expired runs');
reset role;
select is((select count(*)::int from public.source_requests), 2, 'and deletes the expired request only');
select pg_temp.act_as('a');
select is(public.data_delete_raw(1), 1, 'data_delete_raw deletes requests in batches');
select is(public.data_delete_raw(), 2, 'then the rest and the call');
select is((select count(*)::int from public.engine_calls), 0, 'nothing is left');

select * from finish();
rollback;
