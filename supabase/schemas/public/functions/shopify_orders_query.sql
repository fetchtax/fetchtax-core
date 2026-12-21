-- The bulk query for the orders updated in [p_start, p_end): each order with
-- its agreements, their sales and the sales' tax lines. An order agreed in a
-- period is updated again by every later refund or edit, so selecting by
-- updated_at brings back the order with all its agreements. Protected
-- customer data (names, emails) is not read.
CREATE OR REPLACE FUNCTION public.shopify_orders_query (
  p_start timestamp with time zone,
  p_end   timestamp with time zone
)
  RETURNS text
  LANGUAGE sql
  IMMUTABLE
  SET search_path TO ''
  AS $function$
  select format(
    '{ orders(query: "updated_at:>=''%s'' AND updated_at:<''%s''") { edges { node { '
    'id name createdAt processedAt updatedAt currencyCode presentmentCurrencyCode taxesIncluded taxExempt test '
    'billingAddress { company countryCodeV2 } shippingAddress { countryCodeV2 } customer { id } '
    'purchasingEntity { __typename ... on PurchasingCompany { company { id name } location { id name taxRegistrationId } } } '
    'agreements { edges { node { id __typename reason happenedAt ... on RefundAgreement { refund { id } } '
    'sales { edges { node { id __typename actionType lineType quantity '
    'totalAmount { presentmentMoney { amount currencyCode } } '
    'totalTaxAmount { presentmentMoney { amount currencyCode } } '
    'taxes { id amount { presentmentMoney { amount currencyCode } } '
    'taxLine { rate ratePercentage title channelLiable source } } '
    '} } } } } } } } } }',
    to_char(p_start at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'),
    to_char(p_end at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'));
$function$;

REVOKE ALL ON FUNCTION "public"."shopify_orders_query"(timestamp WITH time zone, timestamp WITH time zone) FROM PUBLIC, "anon";

GRANT EXECUTE ON FUNCTION "public"."shopify_orders_query"(timestamp WITH time zone, timestamp WITH time zone) TO "authenticated";
