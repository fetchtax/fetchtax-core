-- ZIP engine: ownership, row level security, limits, state rules and clean-up.
begin;
create extension if not exists pgtap with schema extensions;
select plan(50);

-- Two users. Tests switch between them with act_as().
insert into auth.users (id, aud, role, email, instance_id)
values
  ('00000000-0000-4000-8000-00000000000a', 'authenticated', 'authenticated', 'a@example.test', '00000000-0000-0000-0000-000000000000'),
  ('00000000-0000-4000-8000-00000000000b', 'authenticated', 'authenticated', 'b@example.test', '00000000-0000-0000-0000-000000000000');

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

-- Source files belong to another feature. Here that is a test bucket in which
-- each user reads their own prefix; the files are stored as the superuser.
insert into storage.buckets (id, name, public) values ('pgtap-sources', 'pgtap-sources', false);
create policy "pgtap-sources select own" on storage.objects
  for select to authenticated
  using (bucket_id = 'pgtap-sources' and (storage.foldername(name))[1] = (select auth.uid())::text);

create function pg_temp.store(p_user text, p_path text, p_size bigint, p_bucket text default 'pgtap-sources')
returns void language sql as $$
  insert into storage.objects (bucket_id, name, owner_id, metadata)
  values (p_bucket, p_path, case p_user when 'a' then '00000000-0000-4000-8000-00000000000a'::uuid
                                        else '00000000-0000-4000-8000-00000000000b'::uuid end,
          jsonb_build_object('size', p_size, 'eTag', '"' || md5(p_path) || '"'));
$$;

-- Source file references for zip_job_create.
create function pg_temp.src(p_path text, p_name text default null) returns jsonb language sql as $$
  select jsonb_strip_nulls(jsonb_build_object('bucket', 'pgtap-sources', 'path', p_path, 'name', p_name));
$$;
grant execute on function pg_temp.src(text, text) to authenticated;

select pg_temp.store('a', '00000000-0000-4000-8000-00000000000a/one.txt', 5);
select pg_temp.store('a', '00000000-0000-4000-8000-00000000000a/sub/two.bin', 1000);
select pg_temp.store('a', '00000000-0000-4000-8000-00000000000a/big.bin', 104857601);
select pg_temp.store('a', '00000000-0000-4000-8000-00000000000a/max.bin', 104857600);
select pg_temp.store('b', '00000000-0000-4000-8000-00000000000b/b.txt', 3);

create temp table t (k text primary key, v jsonb);
grant all on t to authenticated;

-- ------------------------------------------------------------ create a job
select pg_temp.act_as('a');
insert into t values ('a1', public.zip_job_create(jsonb_build_array(
  pg_temp.src('00000000-0000-4000-8000-00000000000a/one.txt', 'one.txt'),
  pg_temp.src('00000000-0000-4000-8000-00000000000a/sub/two.bin', 'dir/two.bin')
), 'export.zip'));

select is((select v ->> 'status' from t where k = 'a1'), 'building', 'a new job is building');
select is((select (v ->> 'member_count')::int from t where k = 'a1'), 2, 'a new job counts its members');
select is(
  (select (v ->> 'archive_size')::bigint from t where k = 'a1'),
  (30 + 7 + 5 + 46 + 7) + (30 + 11 + 1000 + 46 + 11) + 22::bigint,
  'the archive size follows the STORE layout'
);
select is(
  (select v ->> 'archive_path' from t where k = 'a1'),
  '00000000-0000-4000-8000-00000000000a/' || (select v ->> 'job_id' from t where k = 'a1') || '.zip',
  'the archive path starts with the owner''s id'
);
select results_eq(
  format($$ select name, source_path, byte_size, source_etag from public.zip_job_members where job_id = %L order by position $$,
         (select v ->> 'job_id' from t where k = 'a1')),
  $$ values ('one.txt', '00000000-0000-4000-8000-00000000000a/one.txt', 5::bigint, '"' || md5('00000000-0000-4000-8000-00000000000a/one.txt') || '"'),
            ('dir/two.bin', '00000000-0000-4000-8000-00000000000a/sub/two.bin', 1000::bigint, '"' || md5('00000000-0000-4000-8000-00000000000a/sub/two.bin') || '"') $$,
  'members record the source, its size and its ETag'
);
select is(
  (select count(*)::int from public.zip_job_members m where m.job_id = (select (v ->> 'job_id')::uuid from t where k = 'a1')
     and m.expires_at = (select j.expires_at from public.zip_jobs j where j.id = m.job_id)),
  2,
  'members inherit the job''s expires_at'
);
insert into t values ('a2', public.zip_job_create(jsonb_build_array(pg_temp.src('00000000-0000-4000-8000-00000000000a/sub/two.bin'))));
select is(
  (select m.name from public.zip_job_members m where m.job_id = (select (v ->> 'job_id')::uuid from t where k = 'a2')),
  'two.bin',
  'a name defaults to the last segment of the source path'
);
select throws_ok(
  $$ select public.zip_job_create(jsonb_build_array(pg_temp.src('00000000-0000-4000-8000-00000000000a/one.txt'),
                                                    pg_temp.src('00000000-0000-4000-8000-00000000000a/missing.pdf'))) $$,
  'ZIP07', '1 source files were not found or are not readable',
  'a job can''t be created from files that don''t exist'
);

-- ------------------------------------------------------- another user's view
select pg_temp.act_as('b');
select is_empty($$ select 1 from public.zip_jobs $$, 'B sees none of A''s jobs');
select is_empty($$ select 1 from public.zip_job_members $$, 'B sees none of A''s members');
select is_empty(
  format($$ update public.zip_jobs set file_name = 'x.zip' where id = %L returning 1 $$, (select v ->> 'job_id' from t where k = 'a1')),
  'B can''t change A''s job'
);
select is_empty(
  format($$ delete from public.zip_jobs where id = %L returning 1 $$, (select v ->> 'job_id' from t where k = 'a1')),
  'B can''t delete A''s job'
);
select throws_ok(
  format($$ insert into public.zip_job_members (job_id, position, name, source_bucket, source_path, source_etag, byte_size)
            values (%L, 5, 'evil', 'pgtap-sources', 'x', 'x', 1) $$, (select v ->> 'job_id' from t where k = 'a1')),
  'ZIP02', 'zip job not found',
  'B can''t add a member to A''s job'
);
select throws_ok(
  format($$ select public.zip_job_record_checksums(%L, '[]') $$, (select v ->> 'job_id' from t where k = 'a1')),
  'ZIP02', 'zip job not found',
  'B can''t record checksums for A''s job'
);
select throws_ok(
  format($$ select public.zip_job_complete(%L) $$, (select v ->> 'job_id' from t where k = 'a1')),
  'ZIP02', 'zip job not found',
  'B can''t complete A''s job'
);
select throws_ok(
  format($$ insert into public.zip_jobs (owner_id) values (%L) $$, '00000000-0000-4000-8000-00000000000a'),
  '42501', null,
  'B can''t create a job owned by A'
);
select throws_ok(
  $$ select public.zip_job_create(jsonb_build_array(pg_temp.src('00000000-0000-4000-8000-00000000000a/one.txt'))) $$,
  'ZIP07', null,
  'B can''t zip A''s files: they look missing'
);

-- ------------------------------------------------------------- state rules
select pg_temp.act_as('a');
select throws_ok(
  format($$ insert into public.zip_job_members (job_id, position, name, source_bucket, source_path, source_etag, byte_size)
            values (%L, 2, 'late.txt', 'pgtap-sources', '00000000-0000-4000-8000-00000000000a/one.txt', 'x', 5) $$,
         (select v ->> 'job_id' from t where k = 'a1')),
  'ZIP03', null,
  'members can''t be added after the job was created'
);
select throws_ok(
  format($$ update public.zip_job_members set source_path = 'elsewhere' where job_id = %L and position = 0 $$, (select v ->> 'job_id' from t where k = 'a1')),
  'ZIP05', null,
  'a member''s source can''t change'
);
select throws_ok(
  $$ insert into public.zip_jobs (status) values ('complete') $$,
  'ZIP05', null,
  'jobs can only be created by zip_job_create'
);
select throws_ok(
  format($$ update public.zip_jobs set archive_size = 1000 where id = %L $$, (select v ->> 'job_id' from t where k = 'a1')),
  'ZIP03', null,
  'the archive layout can''t change'
);
select throws_ok(
  format($$ select public.zip_job_complete(%L) $$, (select v ->> 'job_id' from t where k = 'a1')),
  'ZIP03', '2 members have no checksum yet',
  'a job can''t complete before every checksum is known'
);
select is(
  public.zip_job_record_checksums((select (v ->> 'job_id')::uuid from t where k = 'a1'),
    '[{"position":0,"from":0,"offset":2,"state":123}]'),
  1,
  'a checksum step is recorded'
);
select is(
  public.zip_job_record_checksums((select (v ->> 'job_id')::uuid from t where k = 'a1'),
    '[{"position":0,"from":0,"offset":2,"state":456}]'),
  0,
  'a step that doesn''t start where the member stands is ignored'
);
select throws_like(
  format($$ select public.zip_job_record_checksums(%L, '[{"position":0,"from":2,"offset":4,"state":1,"crc32":7}]') $$,
         (select v ->> 'job_id' from t where k = 'a1')),
  '%zip_job_members_crc_progress_valid%',
  'a checksum is only final at the end of the file'
);
select is(
  public.zip_job_record_checksums((select (v ->> 'job_id')::uuid from t where k = 'a1'),
    '[{"position":0,"from":2,"offset":5,"state":1,"crc32":7},{"position":1,"from":0,"offset":1000,"state":2,"crc32":8}]'),
  2,
  'finished checksums are recorded'
);
select throws_ok(
  format($$ update public.zip_job_members set crc32 = 99 where job_id = %L and position = 0 $$, (select v ->> 'job_id' from t where k = 'a1')),
  'ZIP04', null,
  'a finished checksum never changes'
);
insert into t values ('a1c', public.zip_job_complete((select (v ->> 'job_id')::uuid from t where k = 'a1')));
select is((select v ->> 'status' from t where k = 'a1c'), 'complete', 'a job completes once every checksum is known');
select ok(
  (select (v ->> 'expires_at')::timestamptz between now() + interval '13 days 23 hours' and now() + interval '14 days 1 hour' from t where k = 'a1c'),
  'a complete archive is kept for 14 days'
);
select is(
  (select count(*)::int from public.zip_job_members m
    where m.job_id = (select (v ->> 'job_id')::uuid from t where k = 'a1')
      and m.expires_at = (select (v ->> 'expires_at')::timestamptz from t where k = 'a1c')),
  2,
  'members follow the job''s new expires_at'
);
select throws_ok(
  format($$ update public.zip_jobs set status = 'building' where id = %L $$, (select v ->> 'job_id' from t where k = 'a1')),
  'ZIP03', null,
  'a complete job can''t go back to building'
);
select is(
  public.zip_job_complete((select (v ->> 'job_id')::uuid from t where k = 'a1')) ->> 'status',
  'complete',
  'completing a job again changes nothing'
);

-- ------------------------------------------------------------------ limits
select throws_like(
  $$ select public.zip_job_create((select jsonb_agg(pg_temp.src('00000000-0000-4000-8000-00000000000a/one.txt', 'f' || i))
                                     from generate_series(1, 20001) i)) $$,
  '%zip_job_members_count_limit%',
  'a job has at most 20000 members'
);
select lives_ok(
  $$ select public.zip_job_create((select jsonb_agg(pg_temp.src('00000000-0000-4000-8000-00000000000a/one.txt', 'f' || i))
                                     from generate_series(1, 20000) i)) $$,
  '20000 members are fine'
);
select throws_like(
  $$ select public.zip_job_create(jsonb_build_array(pg_temp.src('00000000-0000-4000-8000-00000000000a/one.txt', '../x'))) $$,
  '%zip_job_members_name_valid%', 'names can''t climb out of the archive'
);
select throws_like(
  $$ select public.zip_job_create(jsonb_build_array(pg_temp.src('00000000-0000-4000-8000-00000000000a/one.txt', '/abs'))) $$,
  '%zip_job_members_name_valid%', 'names can''t be absolute'
);
select throws_like(
  $$ select public.zip_job_create(jsonb_build_array(pg_temp.src('00000000-0000-4000-8000-00000000000a/one.txt', 'a//b'))) $$,
  '%zip_job_members_name_valid%', 'names have no empty segments'
);
select throws_like(
  $$ select public.zip_job_create(jsonb_build_array(pg_temp.src('00000000-0000-4000-8000-00000000000a/one.txt', 'a'),
                                                    pg_temp.src('00000000-0000-4000-8000-00000000000a/sub/two.bin', 'a'))) $$,
  '%zip_job_members_name_unique%', 'names are unique in a job'
);
select throws_ok($$ select public.zip_job_create('[]') $$, 'ZIP01', null, 'a job needs at least one file');
select throws_ok($$ select public.zip_job_create('[{"name":"x"}]') $$, 'ZIP01', null, 'every file needs a bucket and a path');
select throws_like(
  $$ select public.zip_job_create(jsonb_build_array(pg_temp.src('00000000-0000-4000-8000-00000000000a/big.bin'))) $$,
  '%zip_job_members_size_limit%',
  'one member is at most 100 MiB'
);
select throws_like(
  $$ select public.zip_job_create((select jsonb_agg(pg_temp.src('00000000-0000-4000-8000-00000000000a/max.bin', 'p' || i))
                                     from generate_series(1, 36) i)) $$,
  '%zip_jobs_archive_size_limit%',
  'an archive is at most 3.5 GiB'
);

-- ---------------------------------------------------------------- clean-up
-- B has a job too, so we can see that A's clean-up leaves it alone.
select pg_temp.act_as('b');
insert into t values ('b1', public.zip_job_create(jsonb_build_array(pg_temp.src('00000000-0000-4000-8000-00000000000b/b.txt'))));

-- A's finished archive is in Storage, and then time passes for it.
reset role;
select pg_temp.store('a', (select v ->> 'archive_path' from t where k = 'a1'), 1144, 'zip-archives');
update public.zip_jobs set expires_at = now() - interval '1 minute'
 where id = (select (v ->> 'job_id')::uuid from t where k = 'a1');
insert into t values ('sources', (select to_jsonb(count(*)) from storage.objects where bucket_id = 'pgtap-sources'));

select pg_temp.act_as('a');
select is_empty(
  format($$ select 1 from public.zip_jobs where id = %L $$, (select v ->> 'job_id' from t where k = 'a1')),
  'expired jobs are hidden at once'
);
select results_eq(
  $$ select bucket, path from public.data_expired_files() $$,
  format($$ values ('zip-archives', %L) $$, (select v ->> 'archive_path' from t where k = 'a1')),
  'data_expired_files lists the expired job''s archive and no source file'
);
select is(public.data_purge_expired(), 1, 'data_purge_expired deletes the expired job');
select is((select count(*)::int from public.zip_jobs), 2, 'jobs that haven''t expired are kept');
select ok(
  not exists (select 1 from public.data_all_files()
               where bucket <> 'zip-archives' or path not like '00000000-0000-4000-8000-00000000000a/%'),
  'data_all_files lists only the caller''s own archives'
);
select is(public.data_delete_all(), 2, 'data_delete_all deletes all of A''s jobs');

select pg_temp.act_as('b');
select is((select count(*)::int from public.zip_jobs), 1, 'B''s job survives A''s clean-up');

reset role;
select is(
  (select to_jsonb(count(*)) from storage.objects where bucket_id = 'pgtap-sources'),
  (select v from t where k = 'sources'),
  'clean-up never touches the source files'
);

select * from finish();
rollback;
