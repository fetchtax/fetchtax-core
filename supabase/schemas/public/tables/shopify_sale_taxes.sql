CREATE TABLE "public"."shopify_sale_taxes" (
  "owner_id"      uuid  NOT NULL DEFAULT auth.uid(),
  "connection_id" uuid  NOT NULL,
  "data"          jsonb NOT NULL,
  "shopify_gid"   text  GENERATED ALWAYS AS ((DATA ->> 'id'::text)) STORED NOT NULL,
  "sale_gid"      text  GENERATED ALWAYS AS (NULLIF((DATA ->> '__parentId'::text), ''::text)) STORED,
  "currency"      text  GENERATED ALWAYS AS (NULLIF((((DATA -> 'amount'::text) -> 'presentmentMoney'::text) ->> 'currencyCode'::text), ''::text)) STORED,
  CONSTRAINT "shopify_sale_taxes_pkey" PRIMARY KEY (connection_id, shopify_gid),
  CONSTRAINT "shopify_sale_taxes_connection_fk" FOREIGN KEY (connection_id, owner_id) REFERENCES public.connections(id, owner_id) ON DELETE CASCADE,
  CONSTRAINT "shopify_sale_taxes_owner_id_fkey" FOREIGN KEY (owner_id) REFERENCES auth.users(id) ON DELETE CASCADE
);

ALTER TABLE "public"."shopify_sale_taxes"
  ENABLE ROW LEVEL SECURITY;

CREATE INDEX shopify_sale_taxes_sale_idx ON public.shopify_sale_taxes USING btree (connection_id, sale_gid);

CREATE INDEX shopify_sale_taxes_owner_idx ON public.shopify_sale_taxes USING btree (owner_id);

CREATE POLICY "shopify_sale_taxes_delete" ON "public"."shopify_sale_taxes"
  FOR DELETE
  TO "authenticated"
  USING ((owner_id = ( SELECT auth.uid() AS uid)));

CREATE POLICY "shopify_sale_taxes_insert" ON "public"."shopify_sale_taxes"
  FOR INSERT
  TO "authenticated"
  WITH CHECK ((owner_id = ( SELECT auth.uid() AS uid)));

CREATE POLICY "shopify_sale_taxes_select" ON "public"."shopify_sale_taxes"
  FOR SELECT
  TO "authenticated"
  USING ((owner_id = ( SELECT auth.uid() AS uid)));

CREATE POLICY "shopify_sale_taxes_update" ON "public"."shopify_sale_taxes"
  FOR UPDATE
  TO "authenticated"
  USING ((owner_id = ( SELECT auth.uid() AS uid)))
  WITH CHECK ((owner_id = ( SELECT auth.uid() AS uid)));

ALTER TABLE "public"."shopify_sale_taxes"
  ADD COLUMN "tax_amount_minor" bigint GENERATED ALWAYS AS (public.shopify_money_minor(((DATA -> 'amount'::text) -> 'presentmentMoney'::text))) STORED;

ALTER TABLE "public"."shopify_sale_taxes"
  ADD COLUMN "rate_percentage" numeric GENERATED ALWAYS AS ((NULLIF(((DATA -> 'taxLine'::text) ->> 'ratePercentage'::text), ''::text))::numeric) STORED;

ALTER TABLE "public"."shopify_sale_taxes"
  ADD COLUMN "channel_liable" boolean GENERATED ALWAYS AS (COALESCE((((DATA -> 'taxLine'::text) ->> 'channelLiable'::text))::boolean, false)) STORED;

ALTER TABLE "public"."shopify_sale_taxes"
  ADD COLUMN "synced_at" timestamp WITH time zone NOT NULL DEFAULT now();

COMMENT ON TABLE "public"."shopify_sale_taxes" IS 'category: persistent. Tax lines of Shopify sales, verbatim in data; __parentId is the sale.';

REVOKE ALL ON TABLE "public"."shopify_sale_taxes" FROM "authenticated";

GRANT DELETE, INSERT, SELECT, UPDATE ON TABLE "public"."shopify_sale_taxes" TO "authenticated";

REVOKE ALL ON TABLE "public"."shopify_sale_taxes" FROM "anon";
