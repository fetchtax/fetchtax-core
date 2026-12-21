CREATE OR REPLACE FUNCTION public.zip_job_fail (
  p_job_id  uuid,
  p_code    text,
  p_message text
)
  RETURNS jsonb
  LANGUAGE plpgsql
  SET search_path TO ''
  AS $function$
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
$function$;

REVOKE ALL ON FUNCTION "public"."zip_job_fail"(uuid, text, text) FROM PUBLIC, "anon";

GRANT EXECUTE ON FUNCTION "public"."zip_job_fail"(uuid, text, text) TO "authenticated";
