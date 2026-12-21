-- Classifies a Shopify Payments balance transaction by its type.
CREATE OR REPLACE FUNCTION public.shopify_balance_transaction_kind (
  p_type text
)
  RETURNS text
  LANGUAGE sql
  IMMUTABLE
  SET search_path TO ''
  AS $function$
  select (case upper(coalesce(p_type, ''))
    when 'CHARGE'                              then 'receivable_settlement'
    when 'CHARGE_ADJUSTMENT'                   then 'receivable_settlement'
    when 'REFUND'                              then 'receivable_settlement'
    when 'REFUND_ADJUSTMENT'                   then 'receivable_settlement'
    when 'REFUND_FAILURE'                      then 'receivable_settlement'
    when 'DISPUTE_WITHDRAWAL'                  then 'receivable_settlement'
    when 'DISPUTE_REVERSAL'                    then 'receivable_settlement'
    when 'TRANSFER'                            then 'payout_transfer'
    when 'TRANSFER_CANCEL'                     then 'payout_transfer'
    when 'TRANSFER_FAILURE'                    then 'payout_transfer'
    when 'TRANSFER_REFUND'                     then 'payout_transfer'
    when 'RESERVED_FUNDS'                      then 'reserved_funds'
    when 'RESERVED_FUNDS_REVERSAL'             then 'reserved_funds'
    when 'RESERVED_FUNDS_WITHDRAWAL'           then 'reserved_funds'
    when 'RISK_WITHDRAWAL'                     then 'reserved_funds'
    when 'RISK_REVERSAL'                       then 'reserved_funds'
    when 'CHARGEBACK_HOLD'                     then 'reserved_funds'
    when 'CHARGEBACK_HOLD_RELEASE'             then 'reserved_funds'
    when 'STRIPE_FEE'                          then 'fee'
    when 'CHARGEBACK_FEE'                      then 'fee'
    when 'CHARGEBACK_FEE_REFUND'               then 'fee'
    when 'REFERRAL_FEE'                        then 'fee'
    when 'REFERRAL_FEE_TAX'                    then 'fee'
    when 'APPLICATION_FEE_REFUND'              then 'fee'
    when 'ACH_BANK_FAILURE_DEBIT_FEE'          then 'fee'
    when 'ACH_BANK_FAILURE_DEBIT_REVERSAL_FEE' then 'fee'
    when 'MARKETPLACE_FEE_CREDIT'              then 'fee'
    when 'MARKETPLACE_FEE_CREDIT_REVERSAL'     then 'fee'
    else 'unclassified'
  end)::text;
$function$;

REVOKE ALL ON FUNCTION "public"."shopify_balance_transaction_kind"(text) FROM PUBLIC, "anon";

GRANT EXECUTE ON FUNCTION "public"."shopify_balance_transaction_kind"(text) TO "authenticated";
