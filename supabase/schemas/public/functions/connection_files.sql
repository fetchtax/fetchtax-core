CREATE OR REPLACE FUNCTION public.connection_files (
  p_connection_id uuid,
  p_owner_id      uuid
)
  RETURNS TABLE (
    bucket text,
    path   text
  )
  LANGUAGE sql
  STABLE
  SET search_path TO ''
  AS $function$
  select o.bucket_id, o.name
    from storage.objects o
   where o.name like p_owner_id::text || '/' || p_connection_id::text || '/%'
     and exists (select 1 from public.connections c where c.id = p_connection_id and c.owner_id = p_owner_id)
   order by o.bucket_id, o.name;
$function$;

REVOKE ALL ON FUNCTION "public"."connection_files"(uuid, uuid) FROM PUBLIC, "anon";

GRANT EXECUTE ON FUNCTION "public"."connection_files"(uuid, uuid) TO "authenticated";
