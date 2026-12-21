CREATE TABLE "public"."shopify_orders" (
  "owner_id"      uuid  NOT NULL DEFAULT auth.uid(),
  "connection_id" uuid  NOT NULL,
  "data"          jsonb NOT NULL,
  "shopify_gid"   text  GENERATED ALWAYS AS ((DATA ->> 'id'::text)) STORED NOT NULL,
  "order_name"    text  GENERATED ALWAYS AS (NULLIF((DATA ->> 'name'::text), ''::text)) STORED,
  CONSTRAINT "shopify_orders_pkey" PRIMARY KEY (connection_id, shopify_gid),
  CONSTRAINT "shopify_orders_connection_fk" FOREIGN KEY (connection_id, owner_id) REFERENCES public.connections(id, owner_id) ON DELETE CASCADE,
  CONSTRAINT "shopify_orders_owner_id_fkey" FOREIGN KEY (owner_id) REFERENCES auth.users(id) ON DELETE CASCADE
);

ALTER TABLE "public"."shopify_orders"
  ENABLE ROW LEVEL SECURITY;

CREATE INDEX shopify_orders_owner_idx ON public.shopify_orders USING btree (owner_id);

CREATE POLICY "shopify_orders_delete" ON "public"."shopify_orders"
  FOR DELETE
  TO "authenticated"
  USING ((owner_id = ( SELECT auth.uid() AS uid)));

CREATE POLICY "shopify_orders_insert" ON "public"."shopify_orders"
  FOR INSERT
  TO "authenticated"
  WITH CHECK ((owner_id = ( SELECT auth.uid() AS uid)));

CREATE POLICY "shopify_orders_select" ON "public"."shopify_orders"
  FOR SELECT
  TO "authenticated"
  USING ((owner_id = ( SELECT auth.uid() AS uid)));

CREATE POLICY "shopify_orders_update" ON "public"."shopify_orders"
  FOR UPDATE
  TO "authenticated"
  USING ((owner_id = ( SELECT auth.uid() AS uid)))
  WITH CHECK ((owner_id = ( SELECT auth.uid() AS uid)));

ALTER TABLE "public"."shopify_orders"
  ADD COLUMN "created_at" timestamp WITH time zone GENERATED ALWAYS AS (public.shopify_timestamp((DATA ->> 'createdAt'::text))) STORED;

ALTER TABLE "public"."shopify_orders"
  ADD COLUMN "processed_at" timestamp WITH time zone GENERATED ALWAYS AS (public.shopify_timestamp((DATA ->> 'processedAt'::text))) STORED;

ALTER TABLE "public"."shopify_orders"
  ADD COLUMN "updated_at" timestamp WITH time zone GENERATED ALWAYS AS (public.shopify_timestamp((DATA ->> 'updatedAt'::text))) STORED;

ALTER TABLE "public"."shopify_orders"
  ADD COLUMN "presentment_currency" text GENERATED ALWAYS AS (NULLIF((DATA ->> 'presentmentCurrencyCode'::text), ''::text)) STORED;

ALTER TABLE "public"."shopify_orders"
  ADD COLUMN "is_test" boolean GENERATED ALWAYS AS (COALESCE(((DATA ->> 'test'::text))::boolean, false)) STORED;

ALTER TABLE "public"."shopify_orders"
  ADD COLUMN "billing_country" text GENERATED ALWAYS AS (NULLIF(((DATA -> 'billingAddress'::text) ->> 'countryCodeV2'::text), ''::text)) STORED;

ALTER TABLE "public"."shopify_orders"
  ADD COLUMN "shipping_country" text GENERATED ALWAYS AS (NULLIF(((DATA -> 'shippingAddress'::text) ->> 'countryCodeV2'::text), ''::text)) STORED;

ALTER TABLE "public"."shopify_orders"
  ADD COLUMN "customer_name" text GENERATED ALWAYS AS
    (COALESCE(NULLIF(((DATA -> 'billingAddress'::text) ->> 'name'::text), ''::text), NULLIF(((DATA -> 'customer'::text) ->> 'displayName'::text), ''::text))) STORED;

ALTER TABLE "public"."shopify_orders"
  ADD COLUMN "customer_vat_id" text GENERATED ALWAYS AS (NULLIF((((DATA -> 'purchasingEntity'::text) -> 'location'::text) ->> 'taxRegistrationId'::text), ''::text)) STORED;

ALTER TABLE "public"."shopify_orders"
  ADD COLUMN "synced_at" timestamp WITH time zone NOT NULL DEFAULT now();

COMMENT ON TABLE "public"."shopify_orders" IS 'category: persistent. Shopify orders, verbatim in data, as the Orders bulk export lists them (without their agreements, which are rows of shopify_agreements).';

REVOKE ALL ON TABLE "public"."shopify_orders" FROM "authenticated";

GRANT DELETE, INSERT, SELECT, UPDATE ON TABLE "public"."shopify_orders" TO "authenticated";

REVOKE ALL ON TABLE "public"."shopify_orders" FROM "anon";
