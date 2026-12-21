-- Archives of the caller's jobs past expires_at that still exist.
CREATE OR REPLACE FUNCTION public.data_expired_files()
  RETURNS TABLE (
    bucket text,
    path   text
  )
  LANGUAGE plpgsql
  SET search_path TO ''
  AS $function$
begin
  perform set_config('fetchtax.include_expired', 'on', true);
  return query
    select o.bucket_id, o.name
      from storage.objects o
      join public.zip_jobs j
        on o.bucket_id = j.archive_bucket and o.name = j.archive_path
     where j.expires_at <= now()
    union all
    select o.bucket_id, o.name
      from storage.objects o
      join public.export_job_files f
        on o.bucket_id = f.bucket and o.name = f.path
     where f.expires_at <= now()
    union all
    select o.bucket_id, o.name
      from storage.objects o
      join public.export_job_packages p
        on o.bucket_id = p.xml_bucket and o.name = p.xml_path
     where p.expires_at <= now();
end;
$function$;

REVOKE ALL ON FUNCTION "public"."data_expired_files"() FROM PUBLIC, "anon";

GRANT EXECUTE ON FUNCTION "public"."data_expired_files"() TO "authenticated";
