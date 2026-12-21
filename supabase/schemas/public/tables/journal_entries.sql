CREATE TABLE "public"."journal_entries" (
  "run_id"                         uuid                     NOT NULL,
  "connection_id"                  uuid                     NOT NULL,
  "owner_id"                       uuid                     NOT NULL DEFAULT auth.uid(),
  "per_connection_sequence_number" integer                  NOT NULL,
  "occurred_at"                    timestamp with time zone NOT NULL,
  "event_type"                     text                     NOT NULL,
  "connection_entity_type"         text                     NOT NULL,
  "connection_entity_id"           text                     NOT NULL,
  "presentment_amount"             bigint                   NOT NULL,
  "presentment_currency"           text                     NOT NULL,
  "base_currency_amount"           bigint,
  "exchange_rate"                  numeric(18,10),
  "exchange_rate_source"           text,
  "vat_rate"                       numeric(9,4),
  "receivable_id"                  text,
  "credit_note_number"             text,
  "business_partner_name"          text,
  "business_partner_country"       text,
  "business_partner_vat_id"        text,
  "event_description"              text,
  "debit_account"                  text                     NOT NULL,
  "credit_account"                 text                     NOT NULL,
  "pdf_path"                       text,
  "service_period_start"           timestamp with time zone,
  "service_period_end"             timestamp with time zone,
  "presentment_net_amount"         bigint,
  "expires_at"                     timestamp with time zone NOT NULL,
  "sequence_number"                integer,
  "debit_account_external"         text,
  "credit_account_external"        text,
  "debit_tax_code_external"        text,
  "credit_tax_code_external"       text,
  "debit_eu_treatment"             text,
  "credit_eu_treatment"            text,
  CONSTRAINT "journal_entries_country_valid" CHECK (((business_partner_country IS NULL) OR (business_partner_country ~ '^[A-Z]{2}$'::text))),
  CONSTRAINT "journal_entries_credit_account_valid"
    CHECK
    ((credit_account = ANY (ARRAY['accounts_receivable'::text, 'revenue'::text, 'voided_revenue'::text, 'credit_notes'::text, 'voided_credit_notes'::text, 'stripe_balance'::text,
    'stripe_fees'::text,
    'stripe_financing_liabilities'::text,
    'stripe_reserved_funds'::text,
    'transfer_stripe_payouts'::text,
    'transfer_stripe_topups'::text,
    'shopify_balance'::text,
    'shopify_fees'::text,
    'shopify_reserved_funds'::text,
    'transfer_shopify_payouts'::text,
    'paypal_balance'::text,
    'paypal_fees'::text,
    'paypal_reserved_funds'::text,
    'transfer_paypal_payouts'::text,
    'transfer_paypal_topups'::text, 'contributions'::text, 'gift_card_liability'::text, 'revenue_marketplace_liable_vat'::text, 'needs_clarification'::text]))),
  CONSTRAINT "journal_entries_debit_account_valid"
    CHECK
    ((debit_account = ANY (ARRAY['accounts_receivable'::text, 'revenue'::text, 'voided_revenue'::text, 'credit_notes'::text, 'voided_credit_notes'::text, 'stripe_balance'::text,
    'stripe_fees'::text,
    'stripe_financing_liabilities'::text,
    'stripe_reserved_funds'::text,
    'transfer_stripe_payouts'::text,
    'transfer_stripe_topups'::text,
    'shopify_balance'::text,
    'shopify_fees'::text,
    'shopify_reserved_funds'::text,
    'transfer_shopify_payouts'::text,
    'paypal_balance'::text,
    'paypal_fees'::text,
    'paypal_reserved_funds'::text,
    'transfer_paypal_payouts'::text,
    'transfer_paypal_topups'::text, 'contributions'::text, 'gift_card_liability'::text, 'revenue_marketplace_liable_vat'::text, 'needs_clarification'::text]))),
  CONSTRAINT "journal_entries_eu_treatment_valid"
    CHECK
    ((((debit_eu_treatment IS NULL) OR (debit_eu_treatment = ANY (ARRAY['reverse_charge'::text, 'oss'::text]))) AND ((credit_eu_treatment IS NULL) OR (credit_eu_treatment = ANY
    (ARRAY['reverse_charge'::text, 'oss'::text]))))),
  CONSTRAINT "journal_entries_exchange_rate_source_valid"
    CHECK
    (((exchange_rate_source IS NULL) OR (exchange_rate_source = ANY (ARRAY['stripe'::text, 'shopify'::text, 'paypal'::text, 'implied_by_later_journal_entry'::text, 'ecb'::text,
    'frankfurter_dev'::text])))),
  CONSTRAINT "journal_entries_pkey" PRIMARY KEY (run_id, connection_id, per_connection_sequence_number),
  CONSTRAINT "journal_entries_service_period_valid" CHECK ((((service_period_start IS NULL) AND (service_period_end IS NULL)) OR ((service_period_start IS
    NOT NULL) AND (service_period_end IS NOT NULL) AND (service_period_end > service_period_start) AND (presentment_net_amount IS NOT NULL)))),
  CONSTRAINT "journal_entries_sign_valid"
    CHECK (((base_currency_amount IS NULL) OR (sign((base_currency_amount)::double precision) = sign((presentment_amount)::double precision)))),
  CONSTRAINT "journal_entries_vat_id_valid" CHECK (((business_partner_vat_id IS NULL) OR (business_partner_vat_id ~ '^[A-Z]{2}[A-Za-z0-9]{1,13}$'::text))),
  CONSTRAINT "journal_entries_owner_id_fkey" FOREIGN KEY (owner_id) REFERENCES auth.users(id) ON DELETE CASCADE,
  CONSTRAINT "journal_entries_run_connection_fk" FOREIGN KEY (run_id, connection_id, owner_id) REFERENCES public.journal_run_connections(run_id, connection_id, owner_id)
    ON DELETE CASCADE
);

ALTER TABLE "public"."journal_entries"
  ENABLE ROW LEVEL SECURITY;

CREATE INDEX journal_entries_month_idx ON public.journal_entries USING btree (run_id, connection_id, occurred_at);

CREATE INDEX journal_entries_receivable_idx ON public.journal_entries USING btree (run_id, receivable_id)
  WHERE (receivable_id IS NOT NULL);

CREATE INDEX journal_entries_owner_idx ON public.journal_entries USING btree (owner_id);

CREATE POLICY "journal_entries_delete" ON "public"."journal_entries"
  FOR DELETE
  TO "authenticated"
  USING ((owner_id = ( SELECT auth.uid() AS uid)));

CREATE POLICY "journal_entries_insert" ON "public"."journal_entries"
  FOR INSERT
  TO "authenticated"
  WITH CHECK ((owner_id = ( SELECT auth.uid() AS uid)));

CREATE POLICY "journal_entries_select" ON "public"."journal_entries"
  FOR SELECT
  TO "authenticated"
  USING (((owner_id = ( SELECT auth.uid() AS uid)) AND ((expires_at > now()) OR ( SELECT public.include_expired() AS include_expired))));

CREATE POLICY "journal_entries_update" ON "public"."journal_entries"
  FOR UPDATE
  TO "authenticated"
  USING (((owner_id = ( SELECT auth.uid() AS uid)) AND (expires_at > now())))
  WITH CHECK ((owner_id = ( SELECT auth.uid() AS uid)));

COMMENT ON COLUMN "public"."journal_entries"."debit_account_external" IS 'The debit account in the export''s chart of accounts, from the first matching account rule. Likewise credit_account_external, the tax codes and EU treatments of both sides.';

COMMENT ON TABLE "public"."journal_entries" IS 'category: expiring. One posting of a journal run, numbered per connection in the order of occurrence (per_connection_sequence_number). Accounts are the engine''s internal accounts; exports map them. expires_at follows the run.';

REVOKE ALL ON TABLE "public"."journal_entries" FROM "authenticated";

GRANT DELETE, INSERT, SELECT, UPDATE ON TABLE "public"."journal_entries" TO "authenticated";

REVOKE ALL ON TABLE "public"."journal_entries" FROM "anon";
