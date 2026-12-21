-- The event type of a balance movement's journal entry: the movement itself
-- at line 0, its fees after.
CREATE OR REPLACE FUNCTION public.balance_transaction_event_type (
  p_source                  text,
  p_source_transaction_type text,
  p_line_index              integer
)
  RETURNS text
  LANGUAGE sql
  IMMUTABLE
  SET search_path TO ''
  AS $function$
  select (case
    when p_source = 'stripe' and p_line_index = 0
      then 'balance_transaction.' || p_source_transaction_type
    when p_source = 'stripe'
      then 'balance_transaction.fee'
    when p_source = 'paypal' and p_line_index = 0
      then 'paypal_transaction.' || lower(p_source_transaction_type)
    when p_source = 'paypal'
      then 'paypal_transaction.fee'
    when p_line_index = 0
      then 'shopify_payment.' || lower(p_source_transaction_type)
    else 'shopify_payment.fee'
  end)::text;
$function$;

REVOKE ALL ON FUNCTION "public"."balance_transaction_event_type"(text, text, integer) FROM PUBLIC, "anon";

GRANT EXECUTE ON FUNCTION "public"."balance_transaction_event_type"(text, text, integer) TO "authenticated";
