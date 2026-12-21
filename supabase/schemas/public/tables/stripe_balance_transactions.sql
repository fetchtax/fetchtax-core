CREATE TABLE "public"."stripe_balance_transactions" (
  "owner_id"          uuid                     NOT NULL DEFAULT auth.uid(),
  "connection_id"     uuid                     NOT NULL,
  "data"              jsonb                    NOT NULL,
  "stripe_id"         text                     GENERATED ALWAYS AS ((DATA ->> 'id'::text)) STORED NOT NULL,
  "created"           timestamp with time zone GENERATED ALWAYS AS (to_timestamp(((DATA ->> 'created'::text))::double precision)) STORED,
  "type"              text                     GENERATED ALWAYS AS ((DATA ->> 'type'::text)) STORED,
  "synced_at"         timestamp with time zone NOT NULL DEFAULT now(),
  "payment_intent_id" text                     GENERATED ALWAYS AS (
CASE
    WHEN (jsonb_typeof((DATA -> 'source'::text)) = 'object'::text) THEN NULLIF(((DATA -> 'source'::text) ->> 'payment_intent'::text), ''::text)
    ELSE NULL::text
END) STORED,
  CONSTRAINT "stripe_balance_transactions_pkey" PRIMARY KEY (connection_id, stripe_id),
  CONSTRAINT "stripe_balance_transactions_connection_fk" FOREIGN KEY (connection_id, owner_id) REFERENCES public.connections(id, owner_id) ON DELETE CASCADE,
  CONSTRAINT "stripe_balance_transactions_owner_id_fkey" FOREIGN KEY (owner_id) REFERENCES auth.users(id) ON DELETE CASCADE
);

ALTER TABLE "public"."stripe_balance_transactions"
  ENABLE ROW LEVEL SECURITY;

CREATE INDEX stripe_balance_transactions_created_idx ON public.stripe_balance_transactions USING btree (connection_id, created);

CREATE INDEX stripe_balance_transactions_intent_idx ON public.stripe_balance_transactions USING btree (connection_id, payment_intent_id)
  WHERE (payment_intent_id IS NOT NULL);

CREATE INDEX stripe_balance_transactions_owner_idx ON public.stripe_balance_transactions USING btree (owner_id);

CREATE POLICY "stripe_balance_transactions_delete" ON "public"."stripe_balance_transactions"
  FOR DELETE
  TO "authenticated"
  USING ((owner_id = ( SELECT auth.uid() AS uid)));

CREATE POLICY "stripe_balance_transactions_insert" ON "public"."stripe_balance_transactions"
  FOR INSERT
  TO "authenticated"
  WITH CHECK ((owner_id = ( SELECT auth.uid() AS uid)));

CREATE POLICY "stripe_balance_transactions_select" ON "public"."stripe_balance_transactions"
  FOR SELECT
  TO "authenticated"
  USING ((owner_id = ( SELECT auth.uid() AS uid)));

CREATE POLICY "stripe_balance_transactions_update" ON "public"."stripe_balance_transactions"
  FOR UPDATE
  TO "authenticated"
  USING ((owner_id = ( SELECT auth.uid() AS uid)))
  WITH CHECK ((owner_id = ( SELECT auth.uid() AS uid)));

COMMENT ON TABLE "public"."stripe_balance_transactions" IS 'category: persistent. Stripe balance transactions with their source object expanded, verbatim in data.';

REVOKE ALL ON TABLE "public"."stripe_balance_transactions" FROM "authenticated";

GRANT DELETE, INSERT, SELECT, UPDATE ON TABLE "public"."stripe_balance_transactions" TO "authenticated";

REVOKE ALL ON TABLE "public"."stripe_balance_transactions" FROM "anon";
