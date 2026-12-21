CREATE TABLE "public"."billing_documents" (
  "run_id"                   uuid                     NOT NULL,
  "connection_id"            uuid                     NOT NULL,
  "owner_id"                 uuid                     NOT NULL DEFAULT auth.uid(),
  "source"                   text                     NOT NULL,
  "source_entity_type"       text                     NOT NULL,
  "source_entity_id"         text                     NOT NULL,
  "document_kind"            text                     NOT NULL,
  "source_event_type"        text                     NOT NULL,
  "occurred_at"              timestamp with time zone NOT NULL,
  "entity_rank"              smallint                 NOT NULL,
  "tie_break"                text                     NOT NULL,
  "presentment_currency"     text                     NOT NULL,
  "presentment_amount"       bigint                   NOT NULL,
  "base_currency_amount"     bigint,
  "exchange_rate"            numeric,
  "exchange_rate_source"     text,
  "receivable_id"            text,
  "credit_note_number"       text,
  "business_partner_name"    text,
  "business_partner_country" text,
  "business_partner_vat_id"  text,
  "event_description"        text,
  "pdf_path"                 text,
  "expires_at"               timestamp with time zone NOT NULL,
  CONSTRAINT "billing_documents_country_valid" CHECK (((business_partner_country IS NULL) OR (business_partner_country ~ '^[A-Z]{2}$'::text))),
  CONSTRAINT "billing_documents_document_kind_valid" CHECK ((document_kind = ANY (ARRAY['sale'::text, 'sale_void'::text, 'refund'::text, 'refund_void'::text]))),
  CONSTRAINT "billing_documents_exchange_rate_source_valid" CHECK (((exchange_rate_source IS NULL) OR (exchange_rate_source = ANY (ARRAY['stripe'::text, 'shopify'::text])))),
  CONSTRAINT "billing_documents_pkey" PRIMARY KEY (run_id, connection_id, source_entity_type, source_entity_id, document_kind),
  CONSTRAINT "billing_documents_sign_valid"
    CHECK (((base_currency_amount IS NULL) OR (sign((base_currency_amount)::double precision) = sign((presentment_amount)::double precision)))),
  CONSTRAINT "billing_documents_source_entity_type_valid" CHECK ((source_entity_type = ANY (ARRAY['invoice'::text, 'credit_note'::text, 'agreement'::text]))),
  CONSTRAINT "billing_documents_vat_id_valid" CHECK (((business_partner_vat_id IS NULL) OR (business_partner_vat_id ~ '^[A-Z]{2}[A-Za-z0-9]{1,13}$'::text))),
  CONSTRAINT "billing_documents_owner_id_fkey" FOREIGN KEY (owner_id) REFERENCES auth.users(id) ON DELETE CASCADE,
  CONSTRAINT "billing_documents_run_connection_fk" FOREIGN KEY (run_id, connection_id, owner_id) REFERENCES public.journal_run_connections(run_id, connection_id, owner_id)
    ON DELETE CASCADE
);

ALTER TABLE "public"."billing_documents"
  ENABLE ROW LEVEL SECURITY;

CREATE INDEX billing_documents_month_idx ON public.billing_documents USING btree (run_id, connection_id, occurred_at);

CREATE INDEX billing_documents_owner_idx ON public.billing_documents USING btree (owner_id);

CREATE POLICY "billing_documents_delete" ON "public"."billing_documents"
  FOR DELETE
  TO "authenticated"
  USING ((owner_id = ( SELECT auth.uid() AS uid)));

CREATE POLICY "billing_documents_insert" ON "public"."billing_documents"
  FOR INSERT
  TO "authenticated"
  WITH CHECK ((owner_id = ( SELECT auth.uid() AS uid)));

CREATE POLICY "billing_documents_select" ON "public"."billing_documents"
  FOR SELECT
  TO "authenticated"
  USING (((owner_id = ( SELECT auth.uid() AS uid)) AND ((expires_at > now()) OR ( SELECT public.include_expired() AS include_expired))));

CREATE POLICY "billing_documents_update" ON "public"."billing_documents"
  FOR UPDATE
  TO "authenticated"
  USING (((owner_id = ( SELECT auth.uid() AS uid)) AND (expires_at > now())))
  WITH CHECK ((owner_id = ( SELECT auth.uid() AS uid)));

COMMENT ON TABLE "public"."billing_documents" IS 'category: expiring. A billing document of a journal run: an invoice, credit note or one of their voids, with its total signed by its effect on the receivable. expires_at follows the run.';

REVOKE ALL ON TABLE "public"."billing_documents" FROM "authenticated";

GRANT DELETE, INSERT, SELECT, UPDATE ON TABLE "public"."billing_documents" TO "authenticated";

REVOKE ALL ON TABLE "public"."billing_documents" FROM "anon";
