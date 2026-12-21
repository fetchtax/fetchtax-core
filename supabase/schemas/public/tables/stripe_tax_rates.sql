CREATE TABLE "public"."stripe_tax_rates" (
  "owner_id"      uuid                     NOT NULL DEFAULT auth.uid(),
  "connection_id" uuid                     NOT NULL,
  "data"          jsonb                    NOT NULL,
  "stripe_id"     text                     GENERATED ALWAYS AS ((DATA ->> 'id'::text)) STORED NOT NULL,
  "synced_at"     timestamp with time zone NOT NULL DEFAULT now(),
  CONSTRAINT "stripe_tax_rates_pkey" PRIMARY KEY (connection_id, stripe_id),
  CONSTRAINT "stripe_tax_rates_connection_fk" FOREIGN KEY (connection_id, owner_id) REFERENCES public.connections(id, owner_id) ON DELETE CASCADE,
  CONSTRAINT "stripe_tax_rates_owner_id_fkey" FOREIGN KEY (owner_id) REFERENCES auth.users(id) ON DELETE CASCADE
);

ALTER TABLE "public"."stripe_tax_rates"
  ENABLE ROW LEVEL SECURITY;

CREATE INDEX stripe_tax_rates_owner_idx ON public.stripe_tax_rates USING btree (owner_id);

CREATE POLICY "stripe_tax_rates_delete" ON "public"."stripe_tax_rates"
  FOR DELETE
  TO "authenticated"
  USING ((owner_id = ( SELECT auth.uid() AS uid)));

CREATE POLICY "stripe_tax_rates_insert" ON "public"."stripe_tax_rates"
  FOR INSERT
  TO "authenticated"
  WITH CHECK ((owner_id = ( SELECT auth.uid() AS uid)));

CREATE POLICY "stripe_tax_rates_select" ON "public"."stripe_tax_rates"
  FOR SELECT
  TO "authenticated"
  USING ((owner_id = ( SELECT auth.uid() AS uid)));

CREATE POLICY "stripe_tax_rates_update" ON "public"."stripe_tax_rates"
  FOR UPDATE
  TO "authenticated"
  USING ((owner_id = ( SELECT auth.uid() AS uid)))
  WITH CHECK ((owner_id = ( SELECT auth.uid() AS uid)));

COMMENT ON TABLE "public"."stripe_tax_rates" IS 'category: persistent. Stripe tax rates referenced by stored invoices and credit notes, verbatim in data.';

REVOKE ALL ON TABLE "public"."stripe_tax_rates" FROM "authenticated";

GRANT DELETE, INSERT, SELECT, UPDATE ON TABLE "public"."stripe_tax_rates" TO "authenticated";

REVOKE ALL ON TABLE "public"."stripe_tax_rates" FROM "anon";
