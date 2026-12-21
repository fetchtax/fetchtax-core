CREATE TABLE "public"."paypal_transactions" (
  "owner_id"       uuid  NOT NULL DEFAULT auth.uid(),
  "connection_id"  uuid  NOT NULL,
  "data"           jsonb NOT NULL,
  "transaction_id" text  GENERATED ALWAYS AS (((DATA -> 'transaction_info'::text) ->> 'transaction_id'::text)) STORED NOT NULL,
  "event_code"     text  GENERATED ALWAYS AS (((DATA -> 'transaction_info'::text) ->> 'transaction_event_code'::text)) STORED NOT NULL,
  CONSTRAINT "paypal_transactions_pkey" PRIMARY KEY (connection_id, transaction_id, event_code),
  CONSTRAINT "paypal_transactions_connection_fk" FOREIGN KEY (connection_id, owner_id) REFERENCES public.connections(id, owner_id) ON DELETE CASCADE,
  CONSTRAINT "paypal_transactions_owner_id_fkey" FOREIGN KEY (owner_id) REFERENCES auth.users(id) ON DELETE CASCADE
);

ALTER TABLE "public"."paypal_transactions"
  ENABLE ROW LEVEL SECURITY;

CREATE INDEX paypal_transactions_reference_idx ON public.paypal_transactions USING btree (connection_id, (((DATA -> 'transaction_info'::text) ->> 'paypal_reference_id'::text)))
  WHERE (event_code = ANY (ARRAY['T0200'::text, 'T0201'::text, 'T0202'::text]));

CREATE INDEX paypal_transactions_owner_idx ON public.paypal_transactions USING btree (owner_id);

CREATE POLICY "paypal_transactions_delete" ON "public"."paypal_transactions"
  FOR DELETE
  TO "authenticated"
  USING ((owner_id = ( SELECT auth.uid() AS uid)));

CREATE POLICY "paypal_transactions_insert" ON "public"."paypal_transactions"
  FOR INSERT
  TO "authenticated"
  WITH CHECK ((owner_id = ( SELECT auth.uid() AS uid)));

CREATE POLICY "paypal_transactions_select" ON "public"."paypal_transactions"
  FOR SELECT
  TO "authenticated"
  USING ((owner_id = ( SELECT auth.uid() AS uid)));

CREATE POLICY "paypal_transactions_update" ON "public"."paypal_transactions"
  FOR UPDATE
  TO "authenticated"
  USING ((owner_id = ( SELECT auth.uid() AS uid)))
  WITH CHECK ((owner_id = ( SELECT auth.uid() AS uid)));

ALTER TABLE "public"."paypal_transactions"
  ADD COLUMN "initiated_at" timestamp
    WITH time zone GENERATED ALWAYS AS (public.paypal_timestamp(((DATA -> 'transaction_info'::text) ->> 'transaction_initiation_date'::text))) STORED;

ALTER TABLE "public"."paypal_transactions"
  ADD COLUMN "synced_at" timestamp WITH time zone NOT NULL DEFAULT now();

CREATE INDEX paypal_transactions_initiated_idx ON public.paypal_transactions USING btree (connection_id, initiated_at);

COMMENT ON TABLE "public"."paypal_transactions" IS 'category: persistent. PayPal Transaction Search results of a connection, verbatim in data. Upserted page by page by PayPal Sync - Transactions; deleted with the connection.';

REVOKE ALL ON TABLE "public"."paypal_transactions" FROM "authenticated";

GRANT DELETE, INSERT, SELECT, UPDATE ON TABLE "public"."paypal_transactions" TO "authenticated";

REVOKE ALL ON TABLE "public"."paypal_transactions" FROM "anon";
