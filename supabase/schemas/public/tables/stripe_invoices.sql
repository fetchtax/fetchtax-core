CREATE TABLE "public"."stripe_invoices" (
  "owner_id"      uuid                     NOT NULL DEFAULT auth.uid(),
  "connection_id" uuid                     NOT NULL,
  "data"          jsonb                    NOT NULL,
  "stripe_id"     text                     GENERATED ALWAYS AS ((DATA ->> 'id'::text)) STORED NOT NULL,
  "created"       timestamp with time zone GENERATED ALWAYS AS (to_timestamp(((DATA ->> 'created'::text))::double precision)) STORED,
  "status"        text                     GENERATED ALWAYS AS ((DATA ->> 'status'::text)) STORED,
  CONSTRAINT "stripe_invoices_pkey" PRIMARY KEY (connection_id, stripe_id),
  CONSTRAINT "stripe_invoices_connection_fk" FOREIGN KEY (connection_id, owner_id) REFERENCES public.connections(id, owner_id) ON DELETE CASCADE,
  CONSTRAINT "stripe_invoices_owner_id_fkey" FOREIGN KEY (owner_id) REFERENCES auth.users(id) ON DELETE CASCADE
);

ALTER TABLE "public"."stripe_invoices"
  ENABLE ROW LEVEL SECURITY;

CREATE INDEX stripe_invoices_created_idx ON public.stripe_invoices USING btree (connection_id, created);

CREATE INDEX stripe_invoices_owner_idx ON public.stripe_invoices USING btree (owner_id);

CREATE POLICY "stripe_invoices_delete" ON "public"."stripe_invoices"
  FOR DELETE
  TO "authenticated"
  USING ((owner_id = ( SELECT auth.uid() AS uid)));

CREATE POLICY "stripe_invoices_insert" ON "public"."stripe_invoices"
  FOR INSERT
  TO "authenticated"
  WITH CHECK ((owner_id = ( SELECT auth.uid() AS uid)));

CREATE POLICY "stripe_invoices_select" ON "public"."stripe_invoices"
  FOR SELECT
  TO "authenticated"
  USING ((owner_id = ( SELECT auth.uid() AS uid)));

CREATE POLICY "stripe_invoices_update" ON "public"."stripe_invoices"
  FOR UPDATE
  TO "authenticated"
  USING ((owner_id = ( SELECT auth.uid() AS uid)))
  WITH CHECK ((owner_id = ( SELECT auth.uid() AS uid)));

ALTER TABLE "public"."stripe_invoices"
  ADD COLUMN "tax_rate_ids" text[] GENERATED ALWAYS AS (public.stripe_tax_rate_ids(DATA)) STORED;

ALTER TABLE "public"."stripe_invoices"
  ADD COLUMN "lines_has_more" boolean GENERATED ALWAYS AS (COALESCE((((DATA -> 'lines'::text) ->> 'has_more'::text))::boolean, false)) STORED;

ALTER TABLE "public"."stripe_invoices"
  ADD COLUMN "pdf_path" text;

ALTER TABLE "public"."stripe_invoices"
  ADD COLUMN "synced_at" timestamp WITH time zone NOT NULL DEFAULT now();

ALTER TABLE "public"."stripe_invoices"
  ADD COLUMN "finalized_at" timestamp WITH time zone GENERATED ALWAYS AS (public.stripe_time(((DATA -> 'status_transitions'::text) ->> 'finalized_at'::text))) STORED;

ALTER TABLE "public"."stripe_invoices"
  ADD COLUMN "voided_at" timestamp WITH time zone GENERATED ALWAYS AS (public.stripe_time(((DATA -> 'status_transitions'::text) ->> 'voided_at'::text))) STORED;

ALTER TABLE "public"."stripe_invoices"
  ADD COLUMN "customer_eu_vat_id" text GENERATED ALWAYS AS (public.stripe_eu_vat_id(DATA)) STORED;

CREATE INDEX stripe_invoices_finalized_idx ON public.stripe_invoices USING btree (connection_id, finalized_at)
  WHERE (finalized_at IS NOT NULL);

CREATE INDEX stripe_invoices_voided_idx ON public.stripe_invoices USING btree (connection_id, voided_at)
  WHERE (voided_at IS NOT NULL);

COMMENT ON TABLE "public"."stripe_invoices" IS 'category: persistent. Stripe invoices, verbatim in data, with their complete line items. pdf_path names the archived PDF in the stripe-invoice-pdfs bucket.';

REVOKE ALL ON TABLE "public"."stripe_invoices" FROM "authenticated";

GRANT DELETE, INSERT, SELECT, UPDATE ON TABLE "public"."stripe_invoices" TO "authenticated";

REVOKE ALL ON TABLE "public"."stripe_invoices" FROM "anon";
