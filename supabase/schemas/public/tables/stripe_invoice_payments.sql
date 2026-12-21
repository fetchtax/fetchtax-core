CREATE TABLE "public"."stripe_invoice_payments" (
  "owner_id"          uuid                     NOT NULL DEFAULT auth.uid(),
  "connection_id"     uuid                     NOT NULL,
  "data"              jsonb                    NOT NULL,
  "stripe_id"         text                     GENERATED ALWAYS AS ((DATA ->> 'id'::text)) STORED NOT NULL,
  "created"           timestamp with time zone GENERATED ALWAYS AS (to_timestamp(((DATA ->> 'created'::text))::double precision)) STORED,
  "invoice_id"        text                     GENERATED ALWAYS AS ((DATA ->> 'invoice'::text)) STORED,
  "synced_at"         timestamp with time zone NOT NULL DEFAULT now(),
  "payment_intent_id" text                     GENERATED ALWAYS AS (
CASE
    WHEN (jsonb_typeof((DATA -> 'payment'::text)) = 'object'::text) THEN NULLIF(((DATA -> 'payment'::text) ->> 'payment_intent'::text), ''::text)
    ELSE NULL::text
END) STORED,
  CONSTRAINT "stripe_invoice_payments_pkey" PRIMARY KEY (connection_id, stripe_id),
  CONSTRAINT "stripe_invoice_payments_connection_fk" FOREIGN KEY (connection_id, owner_id) REFERENCES public.connections(id, owner_id) ON DELETE CASCADE,
  CONSTRAINT "stripe_invoice_payments_owner_id_fkey" FOREIGN KEY (owner_id) REFERENCES auth.users(id) ON DELETE CASCADE
);

ALTER TABLE "public"."stripe_invoice_payments"
  ENABLE ROW LEVEL SECURITY;

CREATE INDEX stripe_invoice_payments_intent_idx ON public.stripe_invoice_payments USING btree (connection_id, payment_intent_id)
  WHERE (payment_intent_id IS NOT NULL);

CREATE INDEX stripe_invoice_payments_invoice_idx ON public.stripe_invoice_payments USING btree (connection_id, invoice_id);

CREATE INDEX stripe_invoice_payments_owner_idx ON public.stripe_invoice_payments USING btree (owner_id);

CREATE POLICY "stripe_invoice_payments_delete" ON "public"."stripe_invoice_payments"
  FOR DELETE
  TO "authenticated"
  USING ((owner_id = ( SELECT auth.uid() AS uid)));

CREATE POLICY "stripe_invoice_payments_insert" ON "public"."stripe_invoice_payments"
  FOR INSERT
  TO "authenticated"
  WITH CHECK ((owner_id = ( SELECT auth.uid() AS uid)));

CREATE POLICY "stripe_invoice_payments_select" ON "public"."stripe_invoice_payments"
  FOR SELECT
  TO "authenticated"
  USING ((owner_id = ( SELECT auth.uid() AS uid)));

CREATE POLICY "stripe_invoice_payments_update" ON "public"."stripe_invoice_payments"
  FOR UPDATE
  TO "authenticated"
  USING ((owner_id = ( SELECT auth.uid() AS uid)))
  WITH CHECK ((owner_id = ( SELECT auth.uid() AS uid)));

COMMENT ON TABLE "public"."stripe_invoice_payments" IS 'category: persistent. Stripe invoice payments, verbatim in data.';

REVOKE ALL ON TABLE "public"."stripe_invoice_payments" FROM "authenticated";

GRANT DELETE, INSERT, SELECT, UPDATE ON TABLE "public"."stripe_invoice_payments" TO "authenticated";

REVOKE ALL ON TABLE "public"."stripe_invoice_payments" FROM "anon";
