-- Connections and sync coverage: who may read and write, limits, coverage.
begin;
create extension if not exists pgtap with schema extensions;
select plan(21);

insert into auth.users (id, aud, role, email, instance_id)
values
  ('00000000-0000-4000-8000-00000000000a', 'authenticated', 'authenticated', 'a@example.test', '00000000-0000-0000-0000-000000000000'),
  ('00000000-0000-4000-8000-00000000000b', 'authenticated', 'authenticated', 'b@example.test', '00000000-0000-0000-0000-000000000000');

create function pg_temp.act_as(p_user text) returns void language plpgsql as $$
begin
  if p_user = 'service' then
    perform set_config('role', 'service_role', true);
    perform set_config('request.jwt.claims', '{"role":"service_role"}', true);
    return;
  end if;
  perform set_config('role', 'authenticated', true);
  perform set_config('request.jwt.claims',
    json_build_object('sub', case p_user when 'a' then '00000000-0000-4000-8000-00000000000a'
                                         else '00000000-0000-4000-8000-00000000000b' end,
                      'role', 'authenticated')::text, true);
end;
$$;
grant execute on function pg_temp.act_as(text) to authenticated, service_role;

-- The connect route writes as service_role (ground rules 2.14).
select pg_temp.act_as('service');
insert into public.connections (id, owner_id, source, settings, secrets) values
  ('00000000-0000-4000-8000-0000000000c1', '00000000-0000-4000-8000-00000000000a', 'paypal',
   '{"mode":"sandbox"}', '{"v":1,"iv":"x","ct":"y"}'),
  ('00000000-0000-4000-8000-0000000000c2', '00000000-0000-4000-8000-00000000000b', 'paypal',
   '{"mode":"sandbox"}', '{"v":1,"iv":"x","ct":"y"}');
select pass('service_role inserts connections');

select throws_ok(
  $$ update public.connections set owner_id = '00000000-0000-4000-8000-00000000000b'
      where id = '00000000-0000-4000-8000-0000000000c1' $$,
  'FT103', null, 'a connection''s owner cannot change');


select throws_ok(
  $$ insert into public.connections (owner_id, source) values ('00000000-0000-4000-8000-00000000000a', 'Pay Pal') $$,
  '23514', null, 'source must be a lower-case name');

-- User a
select pg_temp.act_as('a');
select results_eq(
  $$ select id from public.connections $$,
  $$ values ('00000000-0000-4000-8000-0000000000c1'::uuid) $$,
  'a user sees only their own connections');

select throws_ok(
  $$ insert into public.connections (owner_id, source) values ('00000000-0000-4000-8000-00000000000a', 'paypal') $$,
  '42501', null, 'users cannot create connections');

select throws_ok(
  $$ update public.connections set settings = '{"account":"someone-else"}' $$,
  '42501', null, 'users cannot change connections');

-- Coverage
select is(
  (select count(*)::int from public.sync_pending_ranges(
     '00000000-0000-4000-8000-0000000000c1', 'transactions', '2026-01-01', '2026-01-03', 24)),
  2, 'two days, nothing covered: two pending pieces of 24 hours');

select is(
  (public.sync_mark_covered('00000000-0000-4000-8000-0000000000c1', 'transactions', '2026-01-01', '2026-01-02')
     ->> 'covered'),
  '{["2026-01-01 00:00:00+00","2026-01-02 00:00:00+00")}', 'marking a day covered records it');

select results_eq(
  $$ select range_start, range_end from public.sync_pending_ranges(
       '00000000-0000-4000-8000-0000000000c1', 'transactions', '2026-01-01', '2026-01-03', 24) $$,
  $$ values ('2026-01-02'::timestamptz, '2026-01-03'::timestamptz) $$,
  'only the uncovered day is pending');

select is(
  (select count(*)::int from public.sync_pending_ranges(
     '00000000-0000-4000-8000-0000000000c1', 'other_entity', '2026-01-01', '2026-01-03', 0)),
  1, 'coverage is per entity, and max_hours 0 does not cut');

select is(
  (public.sync_mark_covered('00000000-0000-4000-8000-0000000000c1', 'transactions', '2026-01-02', '2999-01-01')
     ->> 'covered') ~ '2999', false, 'coverage never reaches past now()');

select throws_ok(
  $$ select * from public.sync_pending_ranges('00000000-0000-4000-8000-0000000000c1', 'transactions',
       '2026-02-01', '2026-01-01', 24) $$,
  'FT104', null, 'a sync period must start before it ends');

select throws_ok(
  $$ select * from public.sync_pending_ranges('00000000-0000-4000-8000-0000000000c2', 'transactions',
       '2026-01-01', '2026-01-02', 24) $$,
  'FT105', null, 'another user''s connection is not found');

select throws_ok(
  $$ select public.sync_mark_covered('00000000-0000-4000-8000-0000000000c2', 'transactions', '2026-01-01', '2026-01-02') $$,
  'FT105', null, 'another user''s connection cannot be marked covered');

select throws_ok(
  $$ insert into public.sync_coverage (connection_id, entity) values ('00000000-0000-4000-8000-0000000000c2', 'x_entity') $$,
  '23503', null, 'coverage cannot point at another user''s connection');

-- User b sees nothing of a
select pg_temp.act_as('b');
select is((select count(*)::int from public.sync_coverage), 0, 'b sees none of a''s coverage');
delete from public.connections where id = '00000000-0000-4000-8000-0000000000c1';
select pg_temp.act_as('a');
select is((select count(*)::int from public.connections), 1, 'b cannot delete a''s connection');

-- Users delete their own connections; coverage goes with them.
select pg_temp.act_as('a');
delete from public.connections where id = '00000000-0000-4000-8000-0000000000c1';
select is((select count(*)::int from public.connections), 0, 'a deletes their connection');
select is((select count(*)::int from public.sync_coverage), 0, 'its coverage goes with it');

-- Delete All removes connections
select pg_temp.act_as('b');
select ok(public.data_delete_all() >= 0, 'data_delete_all runs');
select is((select count(*)::int from public.connections), 0, 'data_delete_all removes the user''s connections');

select * from finish();
rollback;
