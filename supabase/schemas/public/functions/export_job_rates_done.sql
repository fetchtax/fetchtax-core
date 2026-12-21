-- Records that Journal - Add Exchange Rates succeeded.
CREATE OR REPLACE FUNCTION public.export_job_rates_done (
  p_job_id uuid
)
  RETURNS jsonb
  LANGUAGE plpgsql
  SET search_path TO ''
  AS $function$
begin
  perform public.export_job_check_step(p_job_id, 'exchange_rates');
  update public.export_jobs j set rates_done = true where j.id = p_job_id;
  return jsonb_build_object('export_job_id', p_job_id, 'rates_done', true);
end;
$function$;

REVOKE ALL ON FUNCTION "public"."export_job_rates_done"(uuid) FROM PUBLIC, "anon";

GRANT EXECUTE ON FUNCTION "public"."export_job_rates_done"(uuid) TO "authenticated";
