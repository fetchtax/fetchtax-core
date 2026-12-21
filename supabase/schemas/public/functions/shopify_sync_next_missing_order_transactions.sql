-- The order transactions that stored balance transactions refer to and that
-- aren't stored yet, as Shopify ids, at most p_limit.
CREATE OR REPLACE FUNCTION public.shopify_sync_next_missing_order_transactions (
  p_connection_id uuid,
  p_limit         integer DEFAULT 50
)
  RETURNS TABLE (
    shopify_gid text
  )
  LANGUAGE sql
  STABLE
  SET search_path TO ''
  AS $function$
  select 'gid://shopify/OrderTransaction/' || m.id
    from (select distinct b.source_order_transaction_id as id
            from public.shopify_balance_transactions b
           where b.connection_id = p_connection_id
             and b.source_order_transaction_id is not null
             and not exists (select 1 from public.shopify_order_transactions t
                              where t.connection_id = p_connection_id
                                and t.legacy_id = b.source_order_transaction_id)) m
   order by m.id
   limit least(greatest(coalesce(p_limit, 50), 1), 250);
$function$;

REVOKE ALL ON FUNCTION "public"."shopify_sync_next_missing_order_transactions"(uuid, integer) FROM PUBLIC, "anon";

GRANT EXECUTE ON FUNCTION "public"."shopify_sync_next_missing_order_transactions"(uuid, integer) TO "authenticated";
