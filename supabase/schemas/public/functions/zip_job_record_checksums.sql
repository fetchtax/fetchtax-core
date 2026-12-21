-- Record checksum progress. The edge function computes each member's CRC-32
-- in steps over byte ranges and stores the running state after every step:
--   p_progress = [{ "position", "from", "offset", "state", "crc32"? }, ...]
-- A step is applied only if the member is still at "from", so two requests
-- working on the same job can't mix their states. crc32 is given once
-- "offset" reaches the end of the file. Returns the number of steps applied.
CREATE OR REPLACE FUNCTION public.zip_job_record_checksums (
  p_job_id   uuid,
  p_progress jsonb
)
  RETURNS integer
  LANGUAGE plpgsql
  SET search_path TO ''
  AS $function$
declare
  v_status text;
  v_count  integer;
begin
  select j.status into v_status from public.zip_jobs j where j.id = p_job_id;
  if v_status is null then
    raise exception using errcode = 'ZIP02', message = 'zip job not found';
  end if;
  if v_status <> 'building' then
    raise exception using errcode = 'ZIP03', message = format('zip job is %s, not building', v_status);
  end if;
  if jsonb_typeof(p_progress) is distinct from 'array' then
    raise exception using errcode = 'ZIP01', message = 'progress must be an array';
  end if;

  update public.zip_job_members m
     set crc_offset = (e.value ->> 'offset')::bigint,
         crc_state  = (e.value ->> 'state')::bigint,
         crc32      = (e.value ->> 'crc32')::bigint
    from jsonb_array_elements(p_progress) e(value)
   where m.job_id = p_job_id
     and m.position = (e.value ->> 'position')::integer
     and m.crc_offset = (e.value ->> 'from')::bigint
     and m.crc32 is null;
  get diagnostics v_count = row_count;
  return v_count;
end;
$function$;

REVOKE ALL ON FUNCTION "public"."zip_job_record_checksums"(uuid, jsonb) FROM PUBLIC, "anon";

GRANT EXECUTE ON FUNCTION "public"."zip_job_record_checksums"(uuid, jsonb) TO "authenticated";
