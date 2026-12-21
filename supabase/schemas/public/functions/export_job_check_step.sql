CREATE OR REPLACE FUNCTION public.export_job_check_step (
  p_job_id uuid,
  p_step   text
)
  RETURNS public.export_jobs
  LANGUAGE plpgsql
  SET search_path TO ''
  AS $function$
declare
  v_job public.export_jobs;
begin
  select * into v_job from public.export_jobs j where j.id = p_job_id;
  if not found then
    raise exception using errcode = 'FT105', message = 'export job not found';
  end if;
  if public.export_job_current_step(p_job_id) is distinct from p_step then
    raise exception using errcode = 'FT149',
      message = format('export_job_step_invalid: the job is not at step %s', p_step);
  end if;
  return v_job;
end;
$function$;

REVOKE ALL ON FUNCTION "public"."export_job_check_step"(uuid, text) FROM PUBLIC, "anon";

GRANT EXECUTE ON FUNCTION "public"."export_job_check_step"(uuid, text) TO "authenticated";
