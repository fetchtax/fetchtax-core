-- What a PayPal transaction event code means for the balance, as the live
-- system classified it. Anything else is 'unclassified' and posts to
-- needs_clarification.
CREATE OR REPLACE FUNCTION public.paypal_balance_transaction_kind (
  p_code text
)
  RETURNS text
  LANGUAGE sql
  IMMUTABLE
  PARALLEL SAFE
  SET search_path TO ''
  AS $function$
  select (case
    -- Payments received, every channel PayPal distinguishes; money going back
    -- to the buyer and chargebacks are the same receivable, signed the other
    -- way.
    when upper(coalesce(p_code, '')) in (
      'T0000', 'T0001', 'T0002', 'T0003', 'T0004', 'T0005', 'T0006', 'T0007',
      'T0008', 'T0009', 'T0010', 'T0011', 'T0012', 'T0013',
      'T1106', 'T1107', 'T1201', 'T1202', 'T1205') then 'receivable_settlement'
    -- Fees PayPal charged, and their reversals.
    when upper(coalesce(p_code, '')) in (
      'T0100', 'T0101', 'T0102', 'T0103', 'T0104', 'T0105', 'T0106', 'T0107',
      'T0108', 'T0109', 'T0110', 'T0111', 'T0112', 'T0113', 'T1108') then 'fee'
    -- Money moved into the PayPal balance from the merchant's own funds.
    when upper(coalesce(p_code, '')) in ('T0300', 'T0301', 'T0302', 'T0303') then 'topup_transfer'
    -- Money withdrawn from the PayPal balance to the merchant's own account.
    when upper(coalesce(p_code, '')) in ('T0400', 'T0401', 'T1700', 'T1701') then 'payout_transfer'
    -- Balance PayPal holds back rather than releasing.
    when upper(coalesce(p_code, '')) in (
      'T1500', 'T1501', 'T1502', 'T1503', 'T2101', 'T2102', 'T2103', 'T2104',
      'T2105', 'T2106', 'T2107', 'T2108', 'T2111', 'T2112') then 'reserved_funds'
    else 'unclassified'
  end)::text;
$function$;

REVOKE ALL ON FUNCTION "public"."paypal_balance_transaction_kind"(text) FROM PUBLIC, "anon";

GRANT EXECUTE ON FUNCTION "public"."paypal_balance_transaction_kind"(text) TO "authenticated";
