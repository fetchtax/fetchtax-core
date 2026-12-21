CREATE TABLE "public"."balance_transactions" (
  "run_id"                   uuid                     NOT NULL,
  "connection_id"            uuid                     NOT NULL,
  "owner_id"                 uuid                     NOT NULL DEFAULT auth.uid(),
  "source"                   text                     NOT NULL,
  "source_entity_id"         text                     NOT NULL,
  "line_index"               integer                  NOT NULL,
  "transaction_kind"         text                     NOT NULL,
  "source_transaction_type"  text                     NOT NULL,
  "occurred_at"              timestamp with time zone NOT NULL,
  "entity_rank"              smallint                 NOT NULL,
  "tie_break"                text                     NOT NULL,
  "presentment_currency"     text                     NOT NULL,
  "presentment_amount"       bigint                   NOT NULL,
  "base_currency_amount"     bigint,
  "exchange_rate"            numeric,
  "exchange_rate_source"     text,
  "receivable_id"            text,
  "business_partner_name"    text,
  "business_partner_country" text,
  "business_partner_vat_id"  text,
  "event_description"        text,
  "expires_at"               timestamp with time zone NOT NULL,
  CONSTRAINT "balance_transactions_country_valid" CHECK (((business_partner_country IS NULL) OR (business_partner_country ~ '^[A-Z]{2}$'::text))),
  CONSTRAINT "balance_transactions_exchange_rate_source_valid"
    CHECK (((exchange_rate_source IS NULL) OR (exchange_rate_source = ANY (ARRAY['stripe'::text, 'shopify'::text, 'paypal'::text])))),
  CONSTRAINT "balance_transactions_fee_attribution_valid"
    CHECK (((line_index = 0) OR ((receivable_id IS NULL) AND (business_partner_name IS NULL) AND (business_partner_country IS NULL) AND (business_partner_vat_id IS NULL)))),
  CONSTRAINT "balance_transactions_kind_valid"
    CHECK
    ((transaction_kind = ANY (ARRAY['receivable_settlement'::text, 'fee'::text, 'payout_transfer'::text, 'topup_transfer'::text, 'reserved_funds'::text,
    'financing_liability'::text, 'contribution'::text, 'unclassified'::text]))),
  CONSTRAINT "balance_transactions_pkey" PRIMARY KEY (run_id, connection_id, source_entity_id, line_index),
  CONSTRAINT "balance_transactions_sign_valid"
    CHECK (((base_currency_amount IS NULL) OR (sign((base_currency_amount)::double precision) = sign((presentment_amount)::double precision)))),
  CONSTRAINT "balance_transactions_source_valid" CHECK ((source = ANY (ARRAY['stripe'::text, 'shopify'::text, 'paypal'::text]))),
  CONSTRAINT "balance_transactions_vat_id_valid" CHECK (((business_partner_vat_id IS NULL) OR (business_partner_vat_id ~ '^[A-Z]{2}[A-Za-z0-9]{1,13}$'::text))),
  CONSTRAINT "balance_transactions_owner_id_fkey" FOREIGN KEY (owner_id) REFERENCES auth.users(id) ON DELETE CASCADE,
  CONSTRAINT "balance_transactions_run_connection_fk" FOREIGN KEY (run_id, connection_id, owner_id) REFERENCES public.journal_run_connections(run_id, connection_id, owner_id)
    ON DELETE CASCADE
);

ALTER TABLE "public"."balance_transactions"
  ENABLE ROW LEVEL SECURITY;

CREATE INDEX balance_transactions_month_idx ON public.balance_transactions USING btree (run_id, connection_id, occurred_at);

CREATE INDEX balance_transactions_owner_idx ON public.balance_transactions USING btree (owner_id);

CREATE POLICY "balance_transactions_delete" ON "public"."balance_transactions"
  FOR DELETE
  TO "authenticated"
  USING ((owner_id = ( SELECT auth.uid() AS uid)));

CREATE POLICY "balance_transactions_insert" ON "public"."balance_transactions"
  FOR INSERT
  TO "authenticated"
  WITH CHECK ((owner_id = ( SELECT auth.uid() AS uid)));

CREATE POLICY "balance_transactions_select" ON "public"."balance_transactions"
  FOR SELECT
  TO "authenticated"
  USING (((owner_id = ( SELECT auth.uid() AS uid)) AND ((expires_at > now()) OR ( SELECT public.include_expired() AS include_expired))));

CREATE POLICY "balance_transactions_update" ON "public"."balance_transactions"
  FOR UPDATE
  TO "authenticated"
  USING (((owner_id = ( SELECT auth.uid() AS uid)) AND (expires_at > now())))
  WITH CHECK ((owner_id = ( SELECT auth.uid() AS uid)));

COMMENT ON TABLE "public"."balance_transactions" IS 'category: expiring. A movement of the processor''s balance in a journal run (line 0) and its fees (lines 1 and up). expires_at follows the run.';

REVOKE ALL ON TABLE "public"."balance_transactions" FROM "authenticated";

GRANT DELETE, INSERT, SELECT, UPDATE ON TABLE "public"."balance_transactions" TO "authenticated";

REVOKE ALL ON TABLE "public"."balance_transactions" FROM "anon";
