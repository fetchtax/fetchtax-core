CREATE OR REPLACE FUNCTION public.zip_job_complete (
  p_job_id uuid
)
  RETURNS jsonb
  LANGUAGE plpgsql
  SET search_path TO ''
  AS $function$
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
$function$;

REVOKE ALL ON FUNCTION "public"."zip_job_complete"(uuid) FROM PUBLIC, "anon";

GRANT EXECUTE ON FUNCTION "public"."zip_job_complete"(uuid) TO "authenticated";
