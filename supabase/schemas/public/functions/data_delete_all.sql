-- Delete all of the caller's rows, in every category. Returns the number of
-- jobs deleted.
CREATE OR REPLACE FUNCTION public.data_delete_all()
  RETURNS integer
  LANGUAGE plpgsql
  SET search_path TO ''
  AS $function$
declare
  v_count integer;
begin
  perform set_config('fetchtax.include_expired', 'on', true);
  delete from public.export_jobs j where j.owner_id = (select auth.uid());
  delete from public.zip_job_members m where m.owner_id = (select auth.uid());
  delete from public.zip_jobs j where j.owner_id = (select auth.uid());
  get diagnostics v_count = row_count;
  delete from public.journal_runs r where r.owner_id = (select auth.uid());
  delete from public.exchange_rates x where x.owner_id = (select auth.uid());
  delete from public.sync_coverage s where s.owner_id = (select auth.uid());
  delete from public.connections c where c.owner_id = (select auth.uid());
  return v_count;
end;
$function$;

REVOKE ALL ON FUNCTION "public"."data_delete_all"() FROM PUBLIC, "anon";

GRANT EXECUTE ON FUNCTION "public"."data_delete_all"() TO "authenticated";
