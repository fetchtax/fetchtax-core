CREATE TABLE "public"."shopify_sales" (
  "owner_id"      uuid  NOT NULL DEFAULT auth.uid(),
  "connection_id" uuid  NOT NULL,
  "data"          jsonb NOT NULL,
  "shopify_gid"   text  GENERATED ALWAYS AS ((DATA ->> 'id'::text)) STORED NOT NULL,
  "agreement_gid" text  GENERATED ALWAYS AS (NULLIF((DATA ->> '__parentId'::text), ''::text)) STORED,
  "sale_type"     text  GENERATED ALWAYS AS (NULLIF((DATA ->> '__typename'::text), ''::text)) STORED,
  "currency"      text  GENERATED ALWAYS AS (NULLIF((((DATA -> 'totalAmount'::text) -> 'presentmentMoney'::text) ->> 'currencyCode'::text), ''::text)) STORED,
  CONSTRAINT "shopify_sales_pkey" PRIMARY KEY (connection_id, shopify_gid),
  CONSTRAINT "shopify_sales_connection_fk" FOREIGN KEY (connection_id, owner_id) REFERENCES public.connections(id, owner_id) ON DELETE CASCADE,
  CONSTRAINT "shopify_sales_owner_id_fkey" FOREIGN KEY (owner_id) REFERENCES auth.users(id) ON DELETE CASCADE
);

ALTER TABLE "public"."shopify_sales"
  ENABLE ROW LEVEL SECURITY;

CREATE INDEX shopify_sales_agreement_idx ON public.shopify_sales USING btree (connection_id, agreement_gid);

CREATE INDEX shopify_sales_owner_idx ON public.shopify_sales USING btree (owner_id);

CREATE POLICY "shopify_sales_delete" ON "public"."shopify_sales"
  FOR DELETE
  TO "authenticated"
  USING ((owner_id = ( SELECT auth.uid() AS uid)));

CREATE POLICY "shopify_sales_insert" ON "public"."shopify_sales"
  FOR INSERT
  TO "authenticated"
  WITH CHECK ((owner_id = ( SELECT auth.uid() AS uid)));

CREATE POLICY "shopify_sales_select" ON "public"."shopify_sales"
  FOR SELECT
  TO "authenticated"
  USING ((owner_id = ( SELECT auth.uid() AS uid)));

CREATE POLICY "shopify_sales_update" ON "public"."shopify_sales"
  FOR UPDATE
  TO "authenticated"
  USING ((owner_id = ( SELECT auth.uid() AS uid)))
  WITH CHECK ((owner_id = ( SELECT auth.uid() AS uid)));

ALTER TABLE "public"."shopify_sales"
  ADD COLUMN "total_amount_minor" bigint GENERATED ALWAYS AS (public.shopify_money_minor(((DATA -> 'totalAmount'::text) -> 'presentmentMoney'::text))) STORED;

ALTER TABLE "public"."shopify_sales"
  ADD COLUMN "synced_at" timestamp WITH time zone NOT NULL DEFAULT now();

COMMENT ON TABLE "public"."shopify_sales" IS 'category: persistent. Sales of Shopify agreements, verbatim in data; __parentId is the agreement. Their taxes are rows of shopify_sale_taxes.';

REVOKE ALL ON TABLE "public"."shopify_sales" FROM "authenticated";

GRANT DELETE, INSERT, SELECT, UPDATE ON TABLE "public"."shopify_sales" TO "authenticated";

REVOKE ALL ON TABLE "public"."shopify_sales" FROM "anon";
