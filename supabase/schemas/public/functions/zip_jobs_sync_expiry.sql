CREATE OR REPLACE FUNCTION public.zip_jobs_sync_expiry()
  RETURNS TRIGGER
  LANGUAGE plpgsql
  SET search_path TO ''
  AS $function$
begin
  update public.zip_job_members m
     set expires_at = new.expires_at
   where m.job_id = new.id;
  return null;
end;
$function$;

REVOKE ALL ON FUNCTION "public"."zip_jobs_sync_expiry"() FROM PUBLIC, "anon";

GRANT EXECUTE ON FUNCTION "public"."zip_jobs_sync_expiry"() TO "authenticated";
