CREATE OR REPLACE FUNCTION public.zip_job_summary (
  p_job public.zip_jobs
)
  RETURNS jsonb
  LANGUAGE sql
  STABLE
  SET search_path TO ''
  AS $function$
  select jsonb_build_object(
    'job_id',         p_job.id,
    'status',         p_job.status,
    'file_name',      p_job.file_name,
    'member_count',   p_job.member_count,
    'archive_bucket', p_job.archive_bucket,
    'archive_path',   p_job.archive_path,
    'archive_size',   p_job.archive_size,
    'error_code',     p_job.error_code,
    'error_message',  p_job.error_message,
    'created_at',     p_job.created_at,
    'completed_at',   p_job.completed_at,
    'expires_at',     p_job.expires_at
  );
$function$;

REVOKE ALL ON FUNCTION "public"."zip_job_summary"(public.zip_jobs) FROM PUBLIC, "anon";

GRANT EXECUTE ON FUNCTION "public"."zip_job_summary"(public.zip_jobs) TO "authenticated";
