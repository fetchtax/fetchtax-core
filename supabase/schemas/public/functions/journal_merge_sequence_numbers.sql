-- Numbers the entries of a complete run in one order across its connections.
-- Returns {"entries": n}.
--
-- Nested loop and merge joins are off for this function, so its joins are
-- hash joins. A run's entries are written just before this step and have no
-- planner statistics yet, so the planner expects one row per run and joins
-- the entries to themselves in a way that grows with the square of their
-- number: 11 months of Stripe took over 8 s and hit the statement timeout.
-- A hash join on the full key stays linear.
CREATE OR REPLACE FUNCTION public.journal_merge_sequence_numbers (
  p_run_id uuid
)
  RETURNS jsonb
  LANGUAGE plpgsql
  SET search_path TO ''
  SET enable_nestloop TO 'off'
  SET enable_mergejoin TO 'off'
  AS $function$
declare
  v_status text;
  v_count  integer;
begin
  select r.status into v_status from public.journal_runs r where r.id = p_run_id;
  if not found then
    raise exception using errcode = 'FT105', message = 'journal run not found';
  end if;
  if v_status <> 'complete' then
    raise exception using errcode = 'FT138', message = 'journal_run_not_complete: build the run first (Journal - Build Run)';
  end if;

  with ordered as (
    select e.connection_id, e.per_connection_sequence_number,
           (row_number() over (order by e.occurred_at, c.position, e.per_connection_sequence_number))::integer as seq
      from public.journal_entries e
      join public.journal_run_connections c on c.run_id = e.run_id and c.connection_id = e.connection_id
     where e.run_id = p_run_id
  )
  update public.journal_entries e
     set sequence_number = o.seq
    from ordered o
   where e.run_id = p_run_id
     and e.connection_id = o.connection_id
     and e.per_connection_sequence_number = o.per_connection_sequence_number
     and e.sequence_number is distinct from o.seq;

  select count(*) into v_count from public.journal_entries e where e.run_id = p_run_id;
  return jsonb_build_object('entries', v_count);
end;
$function$;

REVOKE ALL ON FUNCTION "public"."journal_merge_sequence_numbers"(uuid) FROM PUBLIC, "anon";

GRANT EXECUTE ON FUNCTION "public"."journal_merge_sequence_numbers"(uuid) TO "authenticated";
