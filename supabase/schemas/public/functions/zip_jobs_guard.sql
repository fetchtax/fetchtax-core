-- A job starts as building with no layout. The layout (member count and
-- archive size) is recorded once and never changes. Allowed status changes:
-- building -> complete and building -> failed.
CREATE OR REPLACE FUNCTION public.zip_jobs_guard()
  RETURNS TRIGGER
  LANGUAGE plpgsql
  SET search_path TO ''
  AS $function$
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
$function$;

REVOKE ALL ON FUNCTION "public"."zip_jobs_guard"() FROM PUBLIC, "anon";

GRANT EXECUTE ON FUNCTION "public"."zip_jobs_guard"() TO "authenticated";
