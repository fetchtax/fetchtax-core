-- Members are only added while zip_job_create assembles the job, that is
-- before the archive size is recorded, and inherit expires_at from their job.
-- Afterwards only the checksum progress may change, and a finished crc32 never
-- changes: a different checksum would mean the source file changed.
CREATE OR REPLACE FUNCTION public.zip_job_members_guard()
  RETURNS TRIGGER
  LANGUAGE plpgsql
  SET search_path TO ''
  AS $function$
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
$function$;

REVOKE ALL ON FUNCTION "public"."zip_job_members_guard"() FROM PUBLIC, "anon";

GRANT EXECUTE ON FUNCTION "public"."zip_job_members_guard"() TO "authenticated";
