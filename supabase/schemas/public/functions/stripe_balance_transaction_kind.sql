-- Classifies a Stripe balance transaction by its reporting category.
CREATE OR REPLACE FUNCTION public.stripe_balance_transaction_kind (
  p_reporting_category text
)
  RETURNS text
  LANGUAGE sql
  IMMUTABLE
  SET search_path TO ''
  AS $function$
  select (case
    when p_reporting_category in (
      'charge', 'charge_failure', 'dispute', 'dispute_reversal',
      'partial_capture_reversal', 'refund', 'refund_failure'
    ) then 'receivable_settlement'
    when p_reporting_category in (
      'climate_order_purchase', 'climate_order_refund', 'contribution'
    ) then 'contribution'
    when p_reporting_category in ('fee', 'fee_credit_funding') then 'fee'
    when p_reporting_category in ('advance', 'advance_funding') then 'financing_liability'
    when p_reporting_category like 'financing\_%' then 'financing_liability'
    when p_reporting_category like 'payment\_network\_reserve\_%' then 'reserved_funds'
    when p_reporting_category like 'payout\_minimum\_balance\_%' then 'reserved_funds'
    when p_reporting_category in ('payout', 'payout_reversal') then 'payout_transfer'
    when p_reporting_category in ('topup', 'topup_reversal') then 'topup_transfer'
    when p_reporting_category = 'risk_reserved_funds' then 'reserved_funds'
    else 'unclassified'
  end)::text;
$function$;

REVOKE ALL ON FUNCTION "public"."stripe_balance_transaction_kind"(text) FROM PUBLIC, "anon";

GRANT EXECUTE ON FUNCTION "public"."stripe_balance_transaction_kind"(text) TO "authenticated";
