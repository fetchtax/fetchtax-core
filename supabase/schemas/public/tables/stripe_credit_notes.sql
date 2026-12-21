CREATE TABLE "public"."stripe_credit_notes" (
  "owner_id"      uuid                     NOT NULL DEFAULT auth.uid(),
  "connection_id" uuid                     NOT NULL,
  "data"          jsonb                    NOT NULL,
  "stripe_id"     text                     GENERATED ALWAYS AS ((DATA ->> 'id'::text)) STORED NOT NULL,
  "created"       timestamp with time zone GENERATED ALWAYS AS (to_timestamp(((DATA ->> 'created'::text))::double precision)) STORED,
  "invoice_id"    text                     GENERATED ALWAYS AS ((DATA ->> 'invoice'::text)) STORED,
  CONSTRAINT "stripe_credit_notes_pkey" PRIMARY KEY (connection_id, stripe_id),
  CONSTRAINT "stripe_credit_notes_connection_fk" FOREIGN KEY (connection_id, owner_id) REFERENCES public.connections(id, owner_id) ON DELETE CASCADE,
  CONSTRAINT "stripe_credit_notes_owner_id_fkey" FOREIGN KEY (owner_id) REFERENCES auth.users(id) ON DELETE CASCADE
);

ALTER TABLE "public"."stripe_credit_notes"
  ENABLE ROW LEVEL SECURITY;

CREATE INDEX stripe_credit_notes_created_idx ON public.stripe_credit_notes USING btree (connection_id, created);

CREATE INDEX stripe_credit_notes_owner_idx ON public.stripe_credit_notes USING btree (owner_id);

CREATE POLICY "stripe_credit_notes_delete" ON "public"."stripe_credit_notes"
  FOR DELETE
  TO "authenticated"
  USING ((owner_id = ( SELECT auth.uid() AS uid)));

CREATE POLICY "stripe_credit_notes_insert" ON "public"."stripe_credit_notes"
  FOR INSERT
  TO "authenticated"
  WITH CHECK ((owner_id = ( SELECT auth.uid() AS uid)));

CREATE POLICY "stripe_credit_notes_select" ON "public"."stripe_credit_notes"
  FOR SELECT
  TO "authenticated"
  USING ((owner_id = ( SELECT auth.uid() AS uid)));

CREATE POLICY "stripe_credit_notes_update" ON "public"."stripe_credit_notes"
  FOR UPDATE
  TO "authenticated"
  USING ((owner_id = ( SELECT auth.uid() AS uid)))
  WITH CHECK ((owner_id = ( SELECT auth.uid() AS uid)));

ALTER TABLE "public"."stripe_credit_notes"
  ADD COLUMN "tax_rate_ids" text[] GENERATED ALWAYS AS (public.stripe_tax_rate_ids(DATA)) STORED;

ALTER TABLE "public"."stripe_credit_notes"
  ADD COLUMN "lines_has_more" boolean GENERATED ALWAYS AS (COALESCE((((DATA -> 'lines'::text) ->> 'has_more'::text))::boolean, false)) STORED;

ALTER TABLE "public"."stripe_credit_notes"
  ADD COLUMN "synced_at" timestamp WITH time zone NOT NULL DEFAULT now();

ALTER TABLE "public"."stripe_credit_notes"
  ADD COLUMN "voided_at" timestamp WITH time zone GENERATED ALWAYS AS (public.stripe_time((DATA ->> 'voided_at'::text))) STORED;

CREATE INDEX stripe_credit_notes_voided_idx ON public.stripe_credit_notes USING btree (connection_id, voided_at)
  WHERE (voided_at IS NOT NULL);

COMMENT ON TABLE "public"."stripe_credit_notes" IS 'category: persistent. Stripe credit notes, verbatim in data, with their complete line items.';

REVOKE ALL ON TABLE "public"."stripe_credit_notes" FROM "authenticated";

GRANT DELETE, INSERT, SELECT, UPDATE ON TABLE "public"."stripe_credit_notes" TO "authenticated";

REVOKE ALL ON TABLE "public"."stripe_credit_notes" FROM "anon";
