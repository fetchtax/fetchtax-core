CREATE OR REPLACE FUNCTION public.journal_run_summary (
  p_run_id uuid
)
  RETURNS jsonb
  LANGUAGE sql
  STABLE
  SET search_path TO ''
  AS $function$
  select jsonb_build_object(
    'journal_run_id', r.id,
    'status', r.status,
    'done', r.status = 'complete',
    'period_start', r.period_start,
    'period_end', r.period_end,
    'documents_start', r.documents_start,
    'base_currency', r.base_currency,
    'expires_at', r.expires_at,
    'connections', coalesce((
      select jsonb_agg(jsonb_build_object(
               'connection_id', c.connection_id, 'source', c.source,
               'done', c.next_month is null, 'entry_count', c.entry_count) order by c.position)
        from public.journal_run_connections c where c.run_id = r.id), '[]'::jsonb),
    'entry_count', coalesce((select sum(c.entry_count) from public.journal_run_connections c where c.run_id = r.id), 0))
  from public.journal_runs r
  where r.id = p_run_id;
$function$;

REVOKE ALL ON FUNCTION "public"."journal_run_summary"(uuid) FROM PUBLIC, "anon";

GRANT EXECUTE ON FUNCTION "public"."journal_run_summary"(uuid) TO "authenticated";
