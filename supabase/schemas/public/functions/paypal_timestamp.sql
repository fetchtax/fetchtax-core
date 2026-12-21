-- PayPal's timestamps look like 2026-01-31T23:59:59+0000 (also Z or +01:00).
-- Parsed by hand: a text to timestamptz cast is not immutable, and generated
-- columns need an immutable expression. Null for anything else.
CREATE OR REPLACE FUNCTION public.paypal_timestamp (
  p_value text
)
  RETURNS timestamp WITH time zone
  LANGUAGE sql
  IMMUTABLE
  PARALLEL SAFE
  STRICT
  SET search_path TO ''
  AS $function$
  select timezone('UTC',
           make_timestamp(m[1]::int, m[2]::int, m[3]::int, m[4]::int, m[5]::int, m[6]::double precision)
           - case when m[7] in ('Z', 'z') then interval '0'
                  else make_interval(hours => (m[8] || m[9])::int, mins => (m[8] || m[10])::int) end)
    from regexp_match(p_value,
           '^(\d{4})-(\d{2})-(\d{2})T(\d{2}):(\d{2}):(\d{2}(?:\.\d+)?)(Z|z|([+-])(\d{2}):?(\d{2}))$') m
$function$;

GRANT EXECUTE ON FUNCTION "public"."paypal_timestamp"(text) TO PUBLIC, "anon", "authenticated";
