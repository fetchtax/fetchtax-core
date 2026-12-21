-- Create a job from files that are already in Storage, in archive order:
--   p_files = [{ "bucket": "...", "path": "...", "name"?: "dir/file.pdf" }, ...]
-- name is the path inside the archive and defaults to the last segment of
-- path. Every source must exist and be readable by the caller; its size and
-- ETag are recorded now, and the build fails if the file changes later. The
-- limits are checked here, so an oversized job fails before any work starts.
CREATE OR REPLACE FUNCTION public.zip_job_create (
  p_files     jsonb,
  p_file_name text  DEFAULT NULL::text
)
  RETURNS jsonb
  LANGUAGE plpgsql
  SET search_path TO ''
  AS $function$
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
$function$;

REVOKE ALL ON FUNCTION "public"."zip_job_create"(jsonb, text) FROM PUBLIC, "anon";

GRANT EXECUTE ON FUNCTION "public"."zip_job_create"(jsonb, text) TO "authenticated";
