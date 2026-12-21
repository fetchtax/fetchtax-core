-- Appends a page of line items to an invoice or credit note and records
-- whether more follow.
CREATE OR REPLACE FUNCTION public.stripe_append_lines (
  p_connection_id uuid,
  p_target_table  text,
  p_stripe_id     text,
  p_lines         jsonb,
  p_has_more      boolean
)
  RETURNS void
  LANGUAGE plpgsql
  SET search_path TO ''
  AS $function$
declare
  v_lines jsonb := case when jsonb_typeof(p_lines) = 'array' then p_lines else '[]'::jsonb end;
  -- An empty page ends the list even if Stripe says more follow, so a
  -- connection can never loop on one object.
  v_more  boolean := coalesce(p_has_more, false) and jsonb_array_length(v_lines) > 0;
begin
  if p_target_table = 'stripe_invoices' then
    update public.stripe_invoices t
       set data = jsonb_set(jsonb_set(t.data, '{lines,data}', coalesce(t.data -> 'lines' -> 'data', '[]'::jsonb) || v_lines, true),
                            '{lines,has_more}', to_jsonb(v_more), true),
           synced_at = now()
     where t.connection_id = p_connection_id and t.stripe_id = p_stripe_id;
  elsif p_target_table = 'stripe_credit_notes' then
    update public.stripe_credit_notes t
       set data = jsonb_set(jsonb_set(t.data, '{lines,data}', coalesce(t.data -> 'lines' -> 'data', '[]'::jsonb) || v_lines, true),
                            '{lines,has_more}', to_jsonb(v_more), true),
           synced_at = now()
     where t.connection_id = p_connection_id and t.stripe_id = p_stripe_id;
  else
    raise exception using errcode = '22023', message = 'p_target_table must be stripe_invoices or stripe_credit_notes';
  end if;
  if not found then
    raise exception using errcode = 'FT105', message = 'object not found';
  end if;
end;
$function$;

REVOKE ALL ON FUNCTION "public"."stripe_append_lines"(uuid, text, text, jsonb, boolean) FROM PUBLIC, "anon";

GRANT EXECUTE ON FUNCTION "public"."stripe_append_lines"(uuid, text, text, jsonb, boolean) TO "authenticated";
