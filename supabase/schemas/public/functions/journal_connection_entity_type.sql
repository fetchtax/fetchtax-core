-- The entity type a journal entry names, as exports know it.
CREATE OR REPLACE FUNCTION public.journal_connection_entity_type (
  p_source             text,
  p_source_entity_type text
)
  RETURNS text
  LANGUAGE sql
  IMMUTABLE
  SET search_path TO ''
  AS $function$
  select (case
    when p_source_entity_type = 'agreement' then 'shopify_agreement'
    when p_source_entity_type = 'balance_transaction'
      then case p_source
             when 'stripe' then 'balance_transaction'
             when 'paypal' then 'paypal_balance_transaction'
             else 'shopify_balance_transaction'
           end
    else p_source_entity_type
  end)::text;
$function$;

REVOKE ALL ON FUNCTION "public"."journal_connection_entity_type"(text, text) FROM PUBLIC, "anon";

GRANT EXECUTE ON FUNCTION "public"."journal_connection_entity_type"(text, text) TO "authenticated";
