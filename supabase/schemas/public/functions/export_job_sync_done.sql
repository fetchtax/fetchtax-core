-- Records a sync workflow's result. done = false leaves it to be called again.
CREATE OR REPLACE FUNCTION public.export_job_sync_done (
  p_job_id   uuid,
  p_position integer,
  p_done     boolean
)
  RETURNS jsonb
  LANGUAGE plpgsql
  SET search_path TO ''
  AS $function$
begin
  perform public.export_job_check_step(p_job_id, 'sync');
  update public.export_job_syncs s set done = coalesce(p_done, false)
   where s.job_id = p_job_id and s.position = p_position;
  return jsonb_build_object('export_job_id', p_job_id, 'position', p_position, 'done', coalesce(p_done, false));
end;
$function$;

REVOKE ALL ON FUNCTION "public"."export_job_sync_done"(uuid, integer, boolean) FROM PUBLIC, "anon";

GRANT EXECUTE ON FUNCTION "public"."export_job_sync_done"(uuid, integer, boolean) TO "authenticated";
