CREATE TABLE "public"."billing_lines" (
  "run_id"                 uuid                     NOT NULL,
  "connection_id"          uuid                     NOT NULL,
  "owner_id"               uuid                     NOT NULL DEFAULT auth.uid(),
  "source_entity_type"     text                     NOT NULL,
  "source_entity_id"       text                     NOT NULL,
  "document_kind"          text                     NOT NULL,
  "line_index"             integer                  NOT NULL,
  "line_kind"              text                     NOT NULL,
  "presentment_amount"     bigint                   NOT NULL,
  "base_currency_amount"   bigint,
  "vat_rate"               numeric,
  "service_period_start"   timestamp with time zone,
  "service_period_end"     timestamp with time zone,
  "presentment_net_amount" bigint,
  "expires_at"             timestamp with time zone NOT NULL,
  CONSTRAINT "billing_lines_document_fk" FOREIGN KEY (run_id, connection_id, source_entity_type, source_entity_id, document_kind)
    REFERENCES public.billing_documents(run_id, connection_id, source_entity_type, source_entity_id, document_kind) ON DELETE CASCADE,
  CONSTRAINT "billing_lines_line_kind_valid" CHECK ((line_kind = ANY (ARRAY['tax_line'::text, 'untaxed'::text, 'gift_card'::text, 'marketplace_liable_vat'::text]))),
  CONSTRAINT "billing_lines_pkey" PRIMARY KEY (run_id, connection_id, source_entity_type, source_entity_id, document_kind, line_index),
  CONSTRAINT "billing_lines_service_period_valid" CHECK ((((service_period_start IS NULL) AND (service_period_end IS NULL)) OR ((service_period_start IS
    NOT NULL) AND (service_period_end IS NOT NULL) AND (service_period_end > service_period_start) AND (presentment_net_amount IS NOT NULL)))),
  CONSTRAINT "billing_lines_sign_valid" CHECK (((base_currency_amount IS NULL) OR (sign((base_currency_amount)::double precision) = sign((presentment_amount)::double precision)))),
  CONSTRAINT "billing_lines_owner_id_fkey" FOREIGN KEY (owner_id) REFERENCES auth.users(id) ON DELETE CASCADE
);

ALTER TABLE "public"."billing_lines"
  ENABLE ROW LEVEL SECURITY;

CREATE INDEX billing_lines_owner_idx ON public.billing_lines USING btree (owner_id);

CREATE POLICY "billing_lines_delete" ON "public"."billing_lines"
  FOR DELETE
  TO "authenticated"
  USING ((owner_id = ( SELECT auth.uid() AS uid)));

CREATE POLICY "billing_lines_insert" ON "public"."billing_lines"
  FOR INSERT
  TO "authenticated"
  WITH CHECK ((owner_id = ( SELECT auth.uid() AS uid)));

CREATE POLICY "billing_lines_select" ON "public"."billing_lines"
  FOR SELECT
  TO "authenticated"
  USING (((owner_id = ( SELECT auth.uid() AS uid)) AND ((expires_at > now()) OR ( SELECT public.include_expired() AS include_expired))));

CREATE POLICY "billing_lines_update" ON "public"."billing_lines"
  FOR UPDATE
  TO "authenticated"
  USING (((owner_id = ( SELECT auth.uid() AS uid)) AND (expires_at > now())))
  WITH CHECK ((owner_id = ( SELECT auth.uid() AS uid)));

COMMENT ON TABLE "public"."billing_lines" IS 'category: expiring. One line of a billing document per VAT rate and service period, gross (presentment_amount) and net, signed like the document. expires_at follows the run.';

REVOKE ALL ON TABLE "public"."billing_lines" FROM "authenticated";

GRANT DELETE, INSERT, SELECT, UPDATE ON TABLE "public"."billing_lines" TO "authenticated";

REVOKE ALL ON TABLE "public"."billing_lines" FROM "anon";
