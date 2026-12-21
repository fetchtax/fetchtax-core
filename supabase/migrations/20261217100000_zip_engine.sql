-- ZIP engine: jobs, members, the archive bucket and its policies.
--
-- Builds STORE-mode ZIP archives from files that are already in Supabase
-- Storage and writes the archive to the `zip-archives` bucket. See
-- docs/zip-engine.md for the workflows, the limits and the error codes.
--
-- The source files belong to whoever stored them, usually other workflows.
-- The ZIP engine only reads them, with the caller's rights: it never uploads,
-- changes, deletes or expires them, and it can only use files the caller may
-- read under the storage policies of their bucket (ground rules 4.3).
--
-- Everything here runs with the caller's rights (ground rules 3.1, 3.9):
-- every function is security invoker, and row level security decides what a
-- user can see and change.
--
-- Data categories (ground rules 4):
--   zip_jobs             expiring    1 day while building, 14 days once complete
--   zip_job_members      expiring    same expires_at as its job
--   bucket zip-archives  expiring    recorded by zip_jobs (archive_path, archive_size, expires_at)
--
-- Limits (ground rules 4.5-4.7), each with its own named constraint:
--   zip_job_members_size_limit    one source file is at most 100 MiB (104857600 bytes)
--   zip_job_members_count_limit   a job has at most 20000 members
--   zip_jobs_archive_size_limit   an archive is at most 3.5 GiB (3758096384 bytes);
--                                 the zip-archives bucket enforces the same limit on upload
-- With these limits an archive never needs ZIP64 records.

-- ---------------------------------------------------------------------------
-- Expired rows
-- ---------------------------------------------------------------------------

-- Row level security hides rows whose expires_at has passed (ground rules 4.1).
-- The clean-up functions below still have to find those rows to delete them,
-- so they switch this transaction-local setting on first. It only ever widens
-- a user's view to their own expired rows.
create function public.include_expired()
returns boolean
language sql
stable
security invoker
set search_path = ''
as $$
  select coalesce(current_setting('fetchtax.include_expired', true), '') = 'on';
$$;

comment on function public.include_expired() is
  'True inside the clean-up functions, which need to see the caller''s expired rows.';

-- ---------------------------------------------------------------------------
-- Tables
-- ---------------------------------------------------------------------------

create table public.zip_jobs (
  id             uuid primary key default gen_random_uuid(),
  owner_id       uuid not null default auth.uid() references auth.users (id) on delete cascade,
  status         text not null default 'building',
  file_name      text not null default 'archive.zip',
  archive_bucket text not null default 'zip-archives',
  archive_path   text generated always as (owner_id::text || '/' || id::text || '.zip') stored,
  member_count   integer,
  archive_size   bigint,
  upload_id      text,
  error_code     text,
  error_message  text,
  created_at     timestamptz not null default now(),
  completed_at   timestamptz,
  expires_at     timestamptz not null default now() + interval '1 day',

  constraint zip_jobs_id_owner_unique unique (id, owner_id),
  constraint zip_jobs_status_valid check (status in ('building', 'complete', 'failed')),
  constraint zip_jobs_archive_bucket_valid check (archive_bucket = 'zip-archives'),
  constraint zip_jobs_file_name_valid check (
    octet_length(file_name) between 1 and 255
    and file_name !~ '[/\\[:cntrl:]]'
    and file_name not in ('.', '..')
  ),
  constraint zip_jobs_archive_size_limit check (archive_size between 22 and 3758096384)
);

comment on table public.zip_jobs is
  'category: expiring. One ZIP archive to build from the job''s members. '
  'expires_at is 1 day while the job is building and 14 days once it is complete.';

create index zip_jobs_owner_expires_idx on public.zip_jobs (owner_id, expires_at);

create table public.zip_job_members (
  job_id        uuid not null,
  position      integer not null,
  owner_id      uuid not null default auth.uid() references auth.users (id) on delete cascade,
  name          text not null,
  source_bucket text not null,
  source_path   text not null,
  source_etag   text not null,
  byte_size     bigint not null,
  crc_offset    bigint not null default 0,
  crc_state     bigint not null default 4294967295,
  crc32         bigint,
  expires_at    timestamptz not null,

  primary key (job_id, position),
  constraint zip_job_members_job_fk foreign key (job_id, owner_id)
    references public.zip_jobs (id, owner_id) on delete cascade,
  constraint zip_job_members_name_unique unique (job_id, name),
  constraint zip_job_members_count_limit check (position >= 0 and position < 20000),
  constraint zip_job_members_size_limit check (byte_size between 0 and 104857600),
  constraint zip_job_members_crc_progress_valid check (
    crc_offset between 0 and byte_size
    and crc_state between 0 and 4294967295
    and (crc32 is null or crc_offset = byte_size)
  ),
  constraint zip_job_members_crc32_valid check (crc32 between 0 and 4294967295),
  constraint zip_job_members_source_valid check (
    octet_length(source_bucket) between 1 and 100
    and octet_length(source_path) between 1 and 1024
  ),
  -- A relative path inside the archive: no leading or trailing slash, no empty,
  -- "." or ".." segments, no backslashes or control characters.
  constraint zip_job_members_name_valid check (
    octet_length(name) between 1 and 1024
    and name !~ '[\\[:cntrl:]]'
    and name !~ '(^|/)\.{0,2}(/|$)'
  )
);

comment on table public.zip_job_members is
  'category: expiring. One file of a ZIP job, in archive order. Refers to a source file '
  'that someone else stored (source_bucket, source_path) and records its size and ETag '
  'when the job was created; the engine never changes or deletes that file. '
  'crc_offset and crc_state hold the progress of the checksum, crc32 the result. '
  'expires_at follows the job.';

create index zip_job_members_owner_expires_idx on public.zip_job_members (owner_id, expires_at);

-- ---------------------------------------------------------------------------
-- Triggers that keep the job's state consistent
-- ---------------------------------------------------------------------------

-- Members are only added while zip_job_create assembles the job, that is
-- before the archive size is recorded, and inherit expires_at from their job.
-- Afterwards only the checksum progress may change, and a finished crc32 never
-- changes: a different checksum would mean the source file changed.
create function public.zip_job_members_guard()
returns trigger
language plpgsql
security invoker
set search_path = ''
as $$
declare
  v_job public.zip_jobs;
begin
  select * into v_job from public.zip_jobs j where j.id = new.job_id;

  if tg_op = 'INSERT' then
    if v_job.id is null then
      raise exception using errcode = 'ZIP02', message = 'zip job not found';
    end if;
    if v_job.archive_size is not null or v_job.status <> 'building' then
      raise exception using errcode = 'ZIP03',
        message = 'members can only be added while zip_job_create assembles the job';
    end if;
    new.expires_at := v_job.expires_at;
    return new;
  end if;

  -- UPDATE
  if new.job_id <> old.job_id or new.position <> old.position
     or new.owner_id <> old.owner_id or new.name <> old.name
     or new.source_bucket <> old.source_bucket or new.source_path <> old.source_path
     or new.source_etag <> old.source_etag or new.byte_size <> old.byte_size then
    raise exception using errcode = 'ZIP05',
      message = 'a member''s job, position, owner, name and source cannot change';
  end if;
  if old.crc32 is not null and new.crc32 is distinct from old.crc32 then
    raise exception using errcode = 'ZIP04',
      message = format('source file %s changed while the archive was being built', old.name);
  end if;
  return new;
end;
$$;

create trigger zip_job_members_guard
  before insert or update on public.zip_job_members
  for each row execute function public.zip_job_members_guard();

-- A job starts as building with no layout. The layout (member count and
-- archive size) is recorded once and never changes. Allowed status changes:
-- building -> complete and building -> failed.
create function public.zip_jobs_guard()
returns trigger
language plpgsql
security invoker
set search_path = ''
as $$
begin
  if tg_op = 'INSERT' then
    if new.status <> 'building' or new.archive_size is not null or new.member_count is not null
       or new.upload_id is not null or new.completed_at is not null then
      raise exception using errcode = 'ZIP05', message = 'create zip jobs with zip_job_create';
    end if;
    return new;
  end if;

  if new.id <> old.id or new.owner_id <> old.owner_id or new.archive_bucket <> old.archive_bucket then
    raise exception using errcode = 'ZIP05', message = 'a zip job''s id, owner and archive bucket cannot change';
  end if;
  if (old.archive_size is not null and new.archive_size is distinct from old.archive_size)
     or (old.member_count is not null and new.member_count is distinct from old.member_count) then
    raise exception using errcode = 'ZIP03', message = 'the archive layout is fixed once it is recorded';
  end if;
  if new.status <> old.status and not (old.status = 'building' and new.status in ('complete', 'failed')) then
    raise exception using errcode = 'ZIP03',
      message = format('a zip job cannot change from %s to %s', old.status, new.status);
  end if;
  return new;
end;
$$;

create trigger zip_jobs_guard
  before insert or update on public.zip_jobs
  for each row execute function public.zip_jobs_guard();

create function public.zip_jobs_sync_expiry()
returns trigger
language plpgsql
security invoker
set search_path = ''
as $$
begin
  update public.zip_job_members m
     set expires_at = new.expires_at
   where m.job_id = new.id;
  return null;
end;
$$;

create trigger zip_jobs_sync_expiry
  after update of expires_at on public.zip_jobs
  for each row execute function public.zip_jobs_sync_expiry();

-- ---------------------------------------------------------------------------
-- Row level security (ground rules 3.6, 3.7, 4.1)
-- ---------------------------------------------------------------------------

alter table public.zip_jobs enable row level security;
alter table public.zip_job_members enable row level security;

create policy zip_jobs_select on public.zip_jobs
  for select to authenticated
  using (owner_id = (select auth.uid()) and (expires_at > now() or (select public.include_expired())));

create policy zip_jobs_insert on public.zip_jobs
  for insert to authenticated
  with check (owner_id = (select auth.uid()));

create policy zip_jobs_update on public.zip_jobs
  for update to authenticated
  using (owner_id = (select auth.uid()) and expires_at > now())
  with check (owner_id = (select auth.uid()));

create policy zip_jobs_delete on public.zip_jobs
  for delete to authenticated
  using (owner_id = (select auth.uid()));

create policy zip_job_members_select on public.zip_job_members
  for select to authenticated
  using (owner_id = (select auth.uid()) and (expires_at > now() or (select public.include_expired())));

create policy zip_job_members_insert on public.zip_job_members
  for insert to authenticated
  with check (owner_id = (select auth.uid()));

create policy zip_job_members_update on public.zip_job_members
  for update to authenticated
  using (owner_id = (select auth.uid()) and expires_at > now())
  with check (owner_id = (select auth.uid()));

create policy zip_job_members_delete on public.zip_job_members
  for delete to authenticated
  using (owner_id = (select auth.uid()));

revoke all on public.zip_jobs, public.zip_job_members from anon, authenticated;
grant select, insert, update, delete on public.zip_jobs, public.zip_job_members to authenticated;

-- ---------------------------------------------------------------------------
-- Storage bucket and policies (ground rules 3.10)
-- ---------------------------------------------------------------------------

-- Buckets have no comment field, so the category is recorded at the top of
-- this file and in docs/zip-engine.md.
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('zip-archives', 'zip-archives', false, 3758096384, array['application/zip'])
on conflict (id) do update
  set public = excluded.public,
      file_size_limit = excluded.file_size_limit,
      allowed_mime_types = excluded.allowed_mime_types;

-- zip-archives: readable and deletable under the user's own prefix; written
-- only to the archive path of one of the user's jobs that is building.
create policy "zip-archives select own" on storage.objects
  for select to authenticated
  using (bucket_id = 'zip-archives' and (storage.foldername(name))[1] = (select auth.uid())::text);

create policy "zip-archives insert building" on storage.objects
  for insert to authenticated
  with check (
    bucket_id = 'zip-archives'
    and (storage.foldername(name))[1] = (select auth.uid())::text
    and exists (
      select 1 from public.zip_jobs j
       where j.archive_path = objects.name
         and j.status = 'building'
    )
  );

create policy "zip-archives update building" on storage.objects
  for update to authenticated
  using (
    bucket_id = 'zip-archives'
    and (storage.foldername(name))[1] = (select auth.uid())::text
    and exists (
      select 1 from public.zip_jobs j
       where j.archive_path = objects.name
         and j.status = 'building'
    )
  )
  with check (
    bucket_id = 'zip-archives'
    and (storage.foldername(name))[1] = (select auth.uid())::text
  );

create policy "zip-archives delete own" on storage.objects
  for delete to authenticated
  using (bucket_id = 'zip-archives' and (storage.foldername(name))[1] = (select auth.uid())::text);

-- ---------------------------------------------------------------------------
-- Functions the workflows and the zip-build edge function call
-- ---------------------------------------------------------------------------

create function public.zip_job_summary(p_job public.zip_jobs)
returns jsonb
language sql
stable
security invoker
set search_path = ''
as $$
  select jsonb_build_object(
    'job_id',         p_job.id,
    'status',         p_job.status,
    'file_name',      p_job.file_name,
    'member_count',   p_job.member_count,
    'archive_bucket', p_job.archive_bucket,
    'archive_path',   p_job.archive_path,
    'archive_size',   p_job.archive_size,
    'error_code',     p_job.error_code,
    'error_message',  p_job.error_message,
    'created_at',     p_job.created_at,
    'completed_at',   p_job.completed_at,
    'expires_at',     p_job.expires_at
  );
$$;

-- Create a job from files that are already in Storage, in archive order:
--   p_files = [{ "bucket": "...", "path": "...", "name"?: "dir/file.pdf" }, ...]
-- name is the path inside the archive and defaults to the last segment of
-- path. Every source must exist and be readable by the caller; its size and
-- ETag are recorded now, and the build fails if the file changes later. The
-- limits are checked here, so an oversized job fails before any work starts.
create function public.zip_job_create(p_files jsonb, p_file_name text default null)
returns jsonb
language plpgsql
security invoker
set search_path = ''
as $$
declare
  v_job     public.zip_jobs;
  v_missing integer;
  v_list    text;
  v_count   integer;
  v_size    bigint;
begin
  if jsonb_typeof(p_files) is distinct from 'array' or jsonb_array_length(p_files) = 0 then
    raise exception using errcode = 'ZIP01', message = 'files must be a non-empty array';
  end if;
  if exists (
    select 1 from jsonb_array_elements(p_files) e(value)
     where jsonb_typeof(e.value) <> 'object'
        or jsonb_typeof(e.value -> 'bucket') is distinct from 'string'
        or jsonb_typeof(e.value -> 'path') is distinct from 'string'
        or (e.value ? 'name' and jsonb_typeof(e.value -> 'name') not in ('string', 'null'))
  ) then
    raise exception using errcode = 'ZIP01',
      message = 'every entry in files needs a bucket and a path, and name must be a string if given';
  end if;

  -- Sources the caller can't read look exactly like missing ones: storage
  -- policies hide them.
  select count(*) filter (where o.id is null),
         string_agg((e.value ->> 'bucket') || '/' || (e.value ->> 'path'), ', ' order by e.ordinality)
           filter (where o.id is null)
    into v_missing, v_list
    from jsonb_array_elements(p_files) with ordinality as e(value, ordinality)
    left join storage.objects o
      on o.bucket_id = e.value ->> 'bucket' and o.name = e.value ->> 'path';

  if v_missing > 0 then
    raise exception using errcode = 'ZIP07',
      message = format('%s source files were not found or are not readable', v_missing),
      detail = left(v_list, 1000);
  end if;

  insert into public.zip_jobs (file_name)
  values (coalesce(nullif(btrim(p_file_name), ''), 'archive.zip'))
  returning * into v_job;

  insert into public.zip_job_members
    (job_id, position, name, source_bucket, source_path, source_etag, byte_size)
  select v_job.id,
         (e.ordinality - 1)::integer,
         coalesce(e.value ->> 'name', regexp_replace(e.value ->> 'path', '^.*/', '')),
         o.bucket_id,
         o.name,
         coalesce(o.metadata ->> 'eTag', ''),
         (o.metadata ->> 'size')::bigint
    from jsonb_array_elements(p_files) with ordinality as e(value, ordinality)
    join storage.objects o
      on o.bucket_id = e.value ->> 'bucket' and o.name = e.value ->> 'path';

  -- STORE-mode layout without ZIP64: a 30 byte local header plus the name per
  -- member, the data, a 46 byte central directory entry plus the name per
  -- member, and the 22 byte end record.
  select count(*),
         coalesce(sum(30 + octet_length(m.name) + m.byte_size + 46 + octet_length(m.name)), 0) + 22
    into v_count, v_size
    from public.zip_job_members m
   where m.job_id = v_job.id;

  update public.zip_jobs j
     set member_count = v_count,
         archive_size = v_size
   where j.id = v_job.id
  returning * into v_job;

  return public.zip_job_summary(v_job);
end;
$$;

-- Record checksum progress. The edge function computes each member's CRC-32
-- in steps over byte ranges and stores the running state after every step:
--   p_progress = [{ "position", "from", "offset", "state", "crc32"? }, ...]
-- A step is applied only if the member is still at "from", so two requests
-- working on the same job can't mix their states. crc32 is given once
-- "offset" reaches the end of the file. Returns the number of steps applied.
create function public.zip_job_record_checksums(p_job_id uuid, p_progress jsonb)
returns integer
language plpgsql
security invoker
set search_path = ''
as $$
declare
  v_status text;
  v_count  integer;
begin
  select j.status into v_status from public.zip_jobs j where j.id = p_job_id;
  if v_status is null then
    raise exception using errcode = 'ZIP02', message = 'zip job not found';
  end if;
  if v_status <> 'building' then
    raise exception using errcode = 'ZIP03', message = format('zip job is %s, not building', v_status);
  end if;
  if jsonb_typeof(p_progress) is distinct from 'array' then
    raise exception using errcode = 'ZIP01', message = 'progress must be an array';
  end if;

  update public.zip_job_members m
     set crc_offset = (e.value ->> 'offset')::bigint,
         crc_state  = (e.value ->> 'state')::bigint,
         crc32      = (e.value ->> 'crc32')::bigint
    from jsonb_array_elements(p_progress) e(value)
   where m.job_id = p_job_id
     and m.position = (e.value ->> 'position')::integer
     and m.crc_offset = (e.value ->> 'from')::bigint
     and m.crc32 is null;
  get diagnostics v_count = row_count;
  return v_count;
end;
$$;

create function public.zip_job_complete(p_job_id uuid)
returns jsonb
language plpgsql
security invoker
set search_path = ''
as $$
declare
  v_job     public.zip_jobs;
  v_missing integer;
begin
  select * into v_job from public.zip_jobs j where j.id = p_job_id for update;
  if not found then
    raise exception using errcode = 'ZIP02', message = 'zip job not found';
  end if;
  if v_job.status = 'complete' then
    return public.zip_job_summary(v_job);
  end if;
  if v_job.status <> 'building' then
    raise exception using errcode = 'ZIP03', message = format('zip job is %s, not building', v_job.status);
  end if;

  select count(*) into v_missing
    from public.zip_job_members m
   where m.job_id = p_job_id and m.crc32 is null;
  if v_missing > 0 then
    raise exception using errcode = 'ZIP03', message = format('%s members have no checksum yet', v_missing);
  end if;

  update public.zip_jobs j
     set status       = 'complete',
         completed_at = now(),
         upload_id    = null,
         expires_at   = now() + interval '14 days'
   where j.id = p_job_id
  returning * into v_job;

  return public.zip_job_summary(v_job);
end;
$$;

create function public.zip_job_fail(p_job_id uuid, p_code text, p_message text)
returns jsonb
language plpgsql
security invoker
set search_path = ''
as $$
declare
  v_job public.zip_jobs;
begin
  update public.zip_jobs j
     set status        = 'failed',
         error_code    = p_code,
         error_message = left(p_message, 2000),
         upload_id     = null
   where j.id = p_job_id
     and j.status = 'building'
  returning * into v_job;

  if v_job.id is null then
    select * into v_job from public.zip_jobs j where j.id = p_job_id;
    if v_job.id is null then
      raise exception using errcode = 'ZIP02', message = 'zip job not found';
    end if;
  end if;
  return public.zip_job_summary(v_job);
end;
$$;

-- ---------------------------------------------------------------------------
-- Clean-up (ground rules 5). The workflows delete the files listed by the
-- *_files functions through the Storage API first, then call the delete
-- functions for the rows. Only files the engine stored are listed: source
-- files belong to whoever stored them.
-- ---------------------------------------------------------------------------

-- Archives of the caller's jobs past expires_at that still exist.
create function public.data_expired_files()
returns table (bucket text, path text)
language plpgsql
security invoker
set search_path = ''
as $$
begin
  perform set_config('fetchtax.include_expired', 'on', true);
  return query
    select o.bucket_id, o.name
      from storage.objects o
      join public.zip_jobs j
        on o.bucket_id = j.archive_bucket and o.name = j.archive_path
     where j.expires_at <= now();
end;
$$;

-- Delete the caller's temporary rows and their expiring rows past expires_at.
-- Returns the number of jobs deleted; members go with their job.
create function public.data_purge_expired()
returns integer
language plpgsql
security invoker
set search_path = ''
as $$
declare
  v_count integer;
begin
  perform set_config('fetchtax.include_expired', 'on', true);
  delete from public.zip_job_members m where m.expires_at <= now();
  delete from public.zip_jobs j where j.expires_at <= now();
  get diagnostics v_count = row_count;
  return v_count;
end;
$$;

-- Every file of the caller in the engine's own bucket, whether or not a row
-- still records it.
create function public.data_all_files()
returns table (bucket text, path text)
language sql
security invoker
set search_path = ''
as $$
  select o.bucket_id, o.name
    from storage.objects o
   where o.bucket_id = 'zip-archives'
     and (storage.foldername(o.name))[1] = (select auth.uid())::text;
$$;

-- Delete all of the caller's rows, in every category. Returns the number of
-- jobs deleted.
create function public.data_delete_all()
returns integer
language plpgsql
security invoker
set search_path = ''
as $$
declare
  v_count integer;
begin
  perform set_config('fetchtax.include_expired', 'on', true);
  delete from public.zip_job_members m where m.owner_id = (select auth.uid());
  delete from public.zip_jobs j where j.owner_id = (select auth.uid());
  get diagnostics v_count = row_count;
  return v_count;
end;
$$;

-- ---------------------------------------------------------------------------
-- Privileges: only signed-in users call the engine's functions.
-- ---------------------------------------------------------------------------

revoke execute on function
  public.include_expired(),
  public.zip_job_members_guard(),
  public.zip_jobs_guard(),
  public.zip_jobs_sync_expiry(),
  public.zip_job_summary(public.zip_jobs),
  public.zip_job_create(jsonb, text),
  public.zip_job_record_checksums(uuid, jsonb),
  public.zip_job_complete(uuid),
  public.zip_job_fail(uuid, text, text),
  public.data_expired_files(),
  public.data_purge_expired(),
  public.data_all_files(),
  public.data_delete_all()
from public, anon;

grant execute on function
  public.include_expired(),
  public.zip_job_summary(public.zip_jobs),
  public.zip_job_create(jsonb, text),
  public.zip_job_record_checksums(uuid, jsonb),
  public.zip_job_complete(uuid),
  public.zip_job_fail(uuid, text, text),
  public.data_expired_files(),
  public.data_purge_expired(),
  public.data_all_files(),
  public.data_delete_all()
to authenticated;
