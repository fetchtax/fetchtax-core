-- A connection's id, owner and source never change; updated_at follows edits.
CREATE OR REPLACE FUNCTION public.connections_guard()
  RETURNS TRIGGER
  LANGUAGE plpgsql
  SET search_path TO ''
  AS $function$
begin
  if new.id <> old.id or new.owner_id <> old.owner_id or new.source <> old.source then
    raise exception using errcode = 'FT103', message = 'a connection''s id, owner and source cannot change';
  end if;
  new.updated_at := now();
  return new;
end;
$function$;

REVOKE ALL ON FUNCTION "public"."connections_guard"() FROM PUBLIC, "anon";

GRANT EXECUTE ON FUNCTION "public"."connections_guard"() TO "authenticated";
