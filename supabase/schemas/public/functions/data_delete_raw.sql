-- Deletes up to p_limit of the user's raw data-source rows and returns how
-- many it deleted; fewer than p_limit means none are left. data-delete-all
-- calls it until then, before data_delete_all, which deletes the
-- connections. Every raw table is listed here; journal rows can be many, so they
-- are deleted in batches first.
CREATE OR REPLACE FUNCTION public.data_delete_raw (
  p_limit integer DEFAULT 20000
)
  RETURNS integer
  LANGUAGE plpgsql
  SET search_path TO ''
  AS $function$
declare
  v_left  integer := least(greatest(coalesce(p_limit, 20000), 1), 50000);
  v_count integer;
  v_total integer := 0;
begin
  perform set_config('fetchtax.include_expired', 'on', true);
  delete from public.source_requests t
   where t.ctid in (select p.ctid from public.source_requests p where p.owner_id = (select auth.uid()) limit v_left);
  get diagnostics v_count = row_count; v_total := v_total + v_count; v_left := v_left - v_count;
  delete from public.engine_calls t
   where t.ctid in (select p.ctid from public.engine_calls p where p.owner_id = (select auth.uid()) limit v_left);
  get diagnostics v_count = row_count; v_total := v_total + v_count; v_left := v_left - v_count;
  delete from public.journal_entries t
   where t.ctid in (select p.ctid from public.journal_entries p where p.owner_id = (select auth.uid()) limit v_left);
  get diagnostics v_count = row_count; v_total := v_total + v_count; v_left := v_left - v_count;
  if v_left > 0 then
    delete from public.billing_lines t
     where t.ctid in (select p.ctid from public.billing_lines p where p.owner_id = (select auth.uid()) limit v_left);
    get diagnostics v_count = row_count; v_total := v_total + v_count; v_left := v_left - v_count;
  end if;
  if v_left > 0 then
    delete from public.billing_documents t
     where t.ctid in (select p.ctid from public.billing_documents p where p.owner_id = (select auth.uid()) limit v_left);
    get diagnostics v_count = row_count; v_total := v_total + v_count; v_left := v_left - v_count;
  end if;
  if v_left > 0 then
    delete from public.balance_transactions t
     where t.ctid in (select p.ctid from public.balance_transactions p where p.owner_id = (select auth.uid()) limit v_left);
    get diagnostics v_count = row_count; v_total := v_total + v_count; v_left := v_left - v_count;
  end if;
  if v_left > 0 then
    delete from public.shopify_sale_taxes t
     where t.ctid in (select p.ctid from public.shopify_sale_taxes p where p.owner_id = (select auth.uid()) limit v_left);
    get diagnostics v_count = row_count; v_total := v_total + v_count; v_left := v_left - v_count;
  end if;
  if v_left > 0 then
    delete from public.shopify_sales t
     where t.ctid in (select p.ctid from public.shopify_sales p where p.owner_id = (select auth.uid()) limit v_left);
    get diagnostics v_count = row_count; v_total := v_total + v_count; v_left := v_left - v_count;
  end if;
  if v_left > 0 then
    delete from public.shopify_agreements t
     where t.ctid in (select p.ctid from public.shopify_agreements p where p.owner_id = (select auth.uid()) limit v_left);
    get diagnostics v_count = row_count; v_total := v_total + v_count; v_left := v_left - v_count;
  end if;
  if v_left > 0 then
    delete from public.shopify_orders t
     where t.ctid in (select p.ctid from public.shopify_orders p where p.owner_id = (select auth.uid()) limit v_left);
    get diagnostics v_count = row_count; v_total := v_total + v_count; v_left := v_left - v_count;
  end if;
  if v_left > 0 then
    delete from public.shopify_order_transactions t
     where t.ctid in (select p.ctid from public.shopify_order_transactions p where p.owner_id = (select auth.uid()) limit v_left);
    get diagnostics v_count = row_count; v_total := v_total + v_count; v_left := v_left - v_count;
  end if;
  if v_left > 0 then
    delete from public.shopify_balance_transactions t
     where t.ctid in (select p.ctid from public.shopify_balance_transactions p where p.owner_id = (select auth.uid()) limit v_left);
    get diagnostics v_count = row_count; v_total := v_total + v_count; v_left := v_left - v_count;
  end if;
  if v_left > 0 then
    delete from public.shopify_bulk_operations t
     where t.ctid in (select p.ctid from public.shopify_bulk_operations p where p.owner_id = (select auth.uid()) limit v_left);
    get diagnostics v_count = row_count; v_total := v_total + v_count; v_left := v_left - v_count;
  end if;
  if v_left > 0 then
    delete from public.paypal_transactions t
     where t.ctid in (select p.ctid from public.paypal_transactions p where p.owner_id = (select auth.uid()) limit v_left);
    get diagnostics v_count = row_count; v_total := v_total + v_count; v_left := v_left - v_count;
  end if;
  if v_left > 0 then
    delete from public.stripe_balance_transactions t
     where t.ctid in (select p.ctid from public.stripe_balance_transactions p where p.owner_id = (select auth.uid()) limit v_left);
    get diagnostics v_count = row_count; v_total := v_total + v_count; v_left := v_left - v_count;
  end if;
  if v_left > 0 then
    delete from public.stripe_invoice_payments t
     where t.ctid in (select p.ctid from public.stripe_invoice_payments p where p.owner_id = (select auth.uid()) limit v_left);
    get diagnostics v_count = row_count; v_total := v_total + v_count; v_left := v_left - v_count;
  end if;
  if v_left > 0 then
    delete from public.stripe_credit_notes t
     where t.ctid in (select p.ctid from public.stripe_credit_notes p where p.owner_id = (select auth.uid()) limit v_left);
    get diagnostics v_count = row_count; v_total := v_total + v_count; v_left := v_left - v_count;
  end if;
  if v_left > 0 then
    delete from public.stripe_invoices t
     where t.ctid in (select p.ctid from public.stripe_invoices p where p.owner_id = (select auth.uid()) limit v_left);
    get diagnostics v_count = row_count; v_total := v_total + v_count; v_left := v_left - v_count;
  end if;
  if v_left > 0 then
    delete from public.stripe_tax_rates t
     where t.ctid in (select p.ctid from public.stripe_tax_rates p where p.owner_id = (select auth.uid()) limit v_left);
    get diagnostics v_count = row_count; v_total := v_total + v_count;
  end if;
  return v_total;
end;
$function$;

REVOKE ALL ON FUNCTION "public"."data_delete_raw"(integer) FROM PUBLIC, "anon";

GRANT EXECUTE ON FUNCTION "public"."data_delete_raw"(integer) TO "authenticated";
