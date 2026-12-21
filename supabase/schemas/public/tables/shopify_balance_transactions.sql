CREATE TABLE "public"."shopify_balance_transactions" (
  "owner_id"         uuid  NOT NULL DEFAULT auth.uid(),
  "connection_id"    uuid  NOT NULL,
  "data"             jsonb NOT NULL,
  "shopify_gid"      text  GENERATED ALWAYS AS ((DATA ->> 'id'::text)) STORED NOT NULL,
  "transaction_type" text  GENERATED ALWAYS AS (NULLIF((DATA ->> 'type'::text), ''::text)) STORED,
  CONSTRAINT "shopify_balance_transactions_pkey" PRIMARY KEY (connection_id, shopify_gid),
  CONSTRAINT "shopify_balance_transactions_connection_fk" FOREIGN KEY (connection_id, owner_id) REFERENCES public.connections(id, owner_id) ON DELETE CASCADE,
  CONSTRAINT "shopify_balance_transactions_owner_id_fkey" FOREIGN KEY (owner_id) REFERENCES auth.users(id) ON DELETE CASCADE
);

ALTER TABLE "public"."shopify_balance_transactions"
  ENABLE ROW LEVEL SECURITY;

CREATE INDEX shopify_balance_transactions_owner_idx ON public.shopify_balance_transactions USING btree (owner_id);

CREATE POLICY "shopify_balance_transactions_delete" ON "public"."shopify_balance_transactions"
  FOR DELETE
  TO "authenticated"
  USING ((owner_id = ( SELECT auth.uid() AS uid)));

CREATE POLICY "shopify_balance_transactions_insert" ON "public"."shopify_balance_transactions"
  FOR INSERT
  TO "authenticated"
  WITH CHECK ((owner_id = ( SELECT auth.uid() AS uid)));

CREATE POLICY "shopify_balance_transactions_select" ON "public"."shopify_balance_transactions"
  FOR SELECT
  TO "authenticated"
  USING ((owner_id = ( SELECT auth.uid() AS uid)));

CREATE POLICY "shopify_balance_transactions_update" ON "public"."shopify_balance_transactions"
  FOR UPDATE
  TO "authenticated"
  USING ((owner_id = ( SELECT auth.uid() AS uid)))
  WITH CHECK ((owner_id = ( SELECT auth.uid() AS uid)));

ALTER TABLE "public"."shopify_balance_transactions"
  ADD COLUMN "transaction_date" timestamp WITH time zone GENERATED ALWAYS AS (public.shopify_timestamp((DATA ->> 'transactionDate'::text))) STORED;

ALTER TABLE "public"."shopify_balance_transactions"
  ADD COLUMN "currency" text GENERATED ALWAYS AS (NULLIF(((DATA -> 'amount'::text) ->> 'currencyCode'::text), ''::text)) STORED;

ALTER TABLE "public"."shopify_balance_transactions"
  ADD COLUMN "amount_minor" bigint GENERATED ALWAYS AS (public.shopify_money_minor((DATA -> 'amount'::text))) STORED;

ALTER TABLE "public"."shopify_balance_transactions"
  ADD COLUMN "fee_minor" bigint GENERATED ALWAYS AS (public.shopify_money_minor((DATA -> 'fee'::text))) STORED;

ALTER TABLE "public"."shopify_balance_transactions"
  ADD COLUMN "is_test" boolean GENERATED ALWAYS AS (COALESCE(((DATA ->> 'test'::text))::boolean, false)) STORED;

ALTER TABLE "public"."shopify_balance_transactions"
  ADD COLUMN "associated_order_gid" text GENERATED ALWAYS AS (NULLIF(((DATA -> 'associatedOrder'::text) ->> 'id'::text), ''::text)) STORED;

ALTER TABLE "public"."shopify_balance_transactions"
  ADD COLUMN "source_order_transaction_id" bigint GENERATED ALWAYS AS (public.shopify_id_number((DATA ->> 'sourceOrderTransactionId'::text))) STORED;

ALTER TABLE "public"."shopify_balance_transactions"
  ADD COLUMN "synced_at" timestamp WITH time zone NOT NULL DEFAULT now();

CREATE INDEX shopify_balance_transactions_date_idx ON public.shopify_balance_transactions USING btree (connection_id, transaction_date);

CREATE INDEX shopify_balance_transactions_source_idx ON public.shopify_balance_transactions USING btree (connection_id, source_order_transaction_id)
  WHERE (source_order_transaction_id IS NOT NULL);

COMMENT ON TABLE "public"."shopify_balance_transactions" IS 'category: persistent. Shopify Payments balance transactions, verbatim in data.';

REVOKE ALL ON TABLE "public"."shopify_balance_transactions" FROM "authenticated";

GRANT DELETE, INSERT, SELECT, UPDATE ON TABLE "public"."shopify_balance_transactions" TO "authenticated";

REVOKE ALL ON TABLE "public"."shopify_balance_transactions" FROM "anon";
