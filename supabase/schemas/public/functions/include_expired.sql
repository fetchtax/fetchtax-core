-- Row level security hides rows whose expires_at has passed (ground rules 4.1).
-- The clean-up functions below still have to find those rows to delete them,
-- so they switch this transaction-local setting on first. It only ever widens
-- a user's view to their own expired rows.
CREATE OR REPLACE FUNCTION public.include_expired()
  RETURNS boolean
  LANGUAGE sql
  STABLE
  SET search_path TO ''
  AS $function$
  select coalesce(current_setting('fetchtax.include_expired', true), '') = 'on';
$function$;

COMMENT ON FUNCTION "public"."include_expired"() IS 'True inside the clean-up functions, which need to see the caller''s expired rows.';

REVOKE ALL ON FUNCTION "public"."include_expired"() FROM PUBLIC, "anon";

GRANT EXECUTE ON FUNCTION "public"."include_expired"() TO "authenticated";
