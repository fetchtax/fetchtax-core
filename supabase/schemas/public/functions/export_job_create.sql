-- Creates a job, its journal run, its sync plan and its account rules.
-- p_datev: { consultant_number, client_number, gl_account_length,
-- fiscal_year_start_month }. p_account_rules: an array of rules, first match
-- wins: { internal_account, external_account, vat_rate, region_scope,
-- country_codes, business_partner_vat_id_provided, external_tax_code,
-- eu_treatment, valid_from, valid_to }, all but the first two optional.
CREATE OR REPLACE FUNCTION public.export_job_create (
  p_period_start   timestamp with time zone,
  p_period_end     timestamp with time zone,
  p_connection_ids uuid[],
  p_datev          jsonb,
  p_account_rules  jsonb,
  p_base_currency  text                     DEFAULT 'EUR'::text
)
  RETURNS jsonb
  LANGUAGE plpgsql
  SET search_path TO ''
  AS $function$
declare
  v_run_id uuid;
  v_run    public.journal_runs;
  v_job    public.export_jobs;
begin
  v_run_id := (public.journal_run_create(p_period_start, p_period_end, p_connection_ids, p_base_currency) ->> 'journal_run_id')::uuid;
  select r.* into v_run from public.journal_runs r where r.id = v_run_id;

  insert into public.export_jobs (
    journal_run_id, period_start, period_end, base_currency,
    datev_consultant_number, datev_client_number, gl_account_length, fiscal_year_start_month)
  values (
    v_run.id, v_run.period_start, v_run.period_end, v_run.base_currency,
    (p_datev ->> 'consultant_number')::integer, (p_datev ->> 'client_number')::integer,
    (p_datev ->> 'gl_account_length')::integer, (p_datev ->> 'fiscal_year_start_month')::integer)
  returning * into v_job;

  -- Per source: the documents over the journal's whole window (12 months
  -- back, for the PRAP file), the money movements over the period, then what
  -- they refer to. Stripe: lists, then Details. Shopify: orders (updated up
  -- to now), balance transactions, then their order transactions. PayPal:
  -- its transactions over the period (it has no documents).
  insert into public.export_job_syncs (job_id, position, connection_id, workflow, period_start, period_end, expires_at)
  select v_job.id, (c.position * 10 + w.ord - 1)::integer, c.connection_id, w.workflow,
         case when w.span = 'documents' then v_run.documents_start
              when w.span = 'period' then v_run.period_start end,
         case when w.span is not null then v_run.period_end end,
         v_job.expires_at
    from public.journal_run_connections c
    join (values
        ('stripe', 1, 'stripe_invoices', 'documents'),
        ('stripe', 2, 'stripe_voided_invoices', 'documents'),
        ('stripe', 3, 'stripe_credit_notes', 'documents'),
        ('stripe', 4, 'stripe_invoice_payments', 'period'),
        ('stripe', 5, 'stripe_balance_transactions', 'period'),
        ('stripe', 6, 'stripe_details', null),
        ('shopify', 1, 'shopify_orders', 'documents'),
        ('shopify', 2, 'shopify_balance_transactions', 'period'),
        ('shopify', 3, 'shopify_order_transactions', null),
        ('paypal', 1, 'paypal_transactions', 'period')) as w(source, ord, workflow, span)
      on w.source = c.source
   where c.run_id = v_run.id;

  insert into public.export_job_account_rules (
    job_id, rule_index, internal_account, external_account, vat_rate, region_scope, country_codes,
    business_partner_vat_id_provided, external_tax_code, eu_treatment, valid_from, valid_to, expires_at)
  select v_job.id, (r.ord - 1)::integer,
         r.rule ->> 'internal_account', r.rule ->> 'external_account',
         (r.rule ->> 'vat_rate')::numeric, r.rule ->> 'region_scope',
         case when jsonb_typeof(r.rule -> 'country_codes') = 'array'
              then array(select upper(x) from jsonb_array_elements_text(r.rule -> 'country_codes') x) end,
         (r.rule ->> 'business_partner_vat_id_provided')::boolean,
         r.rule ->> 'external_tax_code', r.rule ->> 'eu_treatment',
         (r.rule ->> 'valid_from')::date, (r.rule ->> 'valid_to')::date,
         v_job.expires_at
    from jsonb_array_elements(coalesce(p_account_rules, '[]'::jsonb)) with ordinality as r(rule, ord);

  return public.export_job_summary(v_job.id);
end;
$function$;

REVOKE ALL ON FUNCTION "public"."export_job_create"(timestamp WITH time zone, timestamp WITH time zone, uuid[], jsonb, jsonb, text) FROM PUBLIC, "anon";

GRANT EXECUTE ON FUNCTION "public"."export_job_create"(timestamp WITH time zone, timestamp WITH time zone, uuid[], jsonb, jsonb, text) TO "authenticated";
