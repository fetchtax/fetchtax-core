CREATE TABLE "public"."shopify_order_transactions" (
  "owner_id"      uuid  NOT NULL DEFAULT auth.uid(),
  "connection_id" uuid  NOT NULL,
  "data"          jsonb NOT NULL,
  "shopify_gid"   text  GENERATED ALWAYS AS ((DATA ->> 'id'::text)) STORED NOT NULL,
  CONSTRAINT "shopify_order_transactions_pkey" PRIMARY KEY (connection_id, shopify_gid),
  CONSTRAINT "shopify_order_transactions_connection_fk" FOREIGN KEY (connection_id, owner_id) REFERENCES public.connections(id, owner_id) ON DELETE CASCADE,
  CONSTRAINT "shopify_order_transactions_owner_id_fkey" FOREIGN KEY (owner_id) REFERENCES auth.users(id) ON DELETE CASCADE
);

ALTER TABLE "public"."shopify_order_transactions"
  ENABLE ROW LEVEL SECURITY;

CREATE INDEX shopify_order_transactions_owner_idx ON public.shopify_order_transactions USING btree (owner_id);

CREATE POLICY "shopify_order_transactions_delete" ON "public"."shopify_order_transactions"
  FOR DELETE
  TO "authenticated"
  USING ((owner_id = ( SELECT auth.uid() AS uid)));

CREATE POLICY "shopify_order_transactions_insert" ON "public"."shopify_order_transactions"
  FOR INSERT
  TO "authenticated"
  WITH CHECK ((owner_id = ( SELECT auth.uid() AS uid)));

CREATE POLICY "shopify_order_transactions_select" ON "public"."shopify_order_transactions"
  FOR SELECT
  TO "authenticated"
  USING ((owner_id = ( SELECT auth.uid() AS uid)));

CREATE POLICY "shopify_order_transactions_update" ON "public"."shopify_order_transactions"
  FOR UPDATE
  TO "authenticated"
  USING ((owner_id = ( SELECT auth.uid() AS uid)))
  WITH CHECK ((owner_id = ( SELECT auth.uid() AS uid)));

ALTER TABLE "public"."shopify_order_transactions"
  ADD COLUMN "legacy_id" bigint GENERATED ALWAYS AS (public.shopify_id_number((DATA ->> 'id'::text))) STORED;

ALTER TABLE "public"."shopify_order_transactions"
  ADD COLUMN "order_gid" text GENERATED ALWAYS AS (NULLIF(((DATA -> 'order'::text) ->> 'id'::text), ''::text)) STORED;

ALTER TABLE "public"."shopify_order_transactions"
  ADD COLUMN "presentment_currency" text GENERATED ALWAYS AS (NULLIF((((DATA -> 'amountSet'::text) -> 'presentmentMoney'::text) ->> 'currencyCode'::text), ''::text)) STORED;

ALTER TABLE "public"."shopify_order_transactions"
  ADD COLUMN "presentment_amount_minor" bigint GENERATED ALWAYS AS (public.shopify_money_minor(((DATA -> 'amountSet'::text) -> 'presentmentMoney'::text))) STORED;

ALTER TABLE "public"."shopify_order_transactions"
  ADD COLUMN "settlement_currency" text GENERATED ALWAYS AS (NULLIF((DATA ->> 'settlementCurrency'::text), ''::text)) STORED;

ALTER TABLE "public"."shopify_order_transactions"
  ADD COLUMN "settlement_currency_rate" numeric GENERATED ALWAYS AS ((NULLIF((DATA ->> 'settlementCurrencyRate'::text), ''::text))::numeric) STORED;

ALTER TABLE "public"."shopify_order_transactions"
  ADD COLUMN "synced_at" timestamp WITH time zone NOT NULL DEFAULT now();

CREATE INDEX shopify_order_transactions_legacy_idx ON public.shopify_order_transactions USING btree (connection_id, legacy_id);

COMMENT ON TABLE "public"."shopify_order_transactions" IS 'category: persistent. Shopify order transactions that balance transactions refer to, verbatim in data, for their presentment amount and settlement rate. {"id": ..., "missing": true} marks one Shopify no longer returns.';

REVOKE ALL ON TABLE "public"."shopify_order_transactions" FROM "authenticated";

GRANT DELETE, INSERT, SELECT, UPDATE ON TABLE "public"."shopify_order_transactions" TO "authenticated";

REVOKE ALL ON TABLE "public"."shopify_order_transactions" FROM "anon";
