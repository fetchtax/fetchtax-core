CREATE TABLE "public"."shopify_agreements" (
  "owner_id"       uuid  NOT NULL DEFAULT auth.uid(),
  "connection_id"  uuid  NOT NULL,
  "data"           jsonb NOT NULL,
  "shopify_gid"    text  GENERATED ALWAYS AS ((DATA ->> 'id'::text)) STORED NOT NULL,
  "order_gid"      text  GENERATED ALWAYS AS (NULLIF((DATA ->> '__parentId'::text), ''::text)) STORED,
  "agreement_type" text  GENERATED ALWAYS AS (NULLIF((DATA ->> '__typename'::text), ''::text)) STORED,
  CONSTRAINT "shopify_agreements_pkey" PRIMARY KEY (connection_id, shopify_gid),
  CONSTRAINT "shopify_agreements_connection_fk" FOREIGN KEY (connection_id, owner_id) REFERENCES public.connections(id, owner_id) ON DELETE CASCADE,
  CONSTRAINT "shopify_agreements_owner_id_fkey" FOREIGN KEY (owner_id) REFERENCES auth.users(id) ON DELETE CASCADE
);

ALTER TABLE "public"."shopify_agreements"
  ENABLE ROW LEVEL SECURITY;

CREATE INDEX shopify_agreements_order_idx ON public.shopify_agreements USING btree (connection_id, order_gid);

CREATE INDEX shopify_agreements_owner_idx ON public.shopify_agreements USING btree (owner_id);

CREATE POLICY "shopify_agreements_delete" ON "public"."shopify_agreements"
  FOR DELETE
  TO "authenticated"
  USING ((owner_id = ( SELECT auth.uid() AS uid)));

CREATE POLICY "shopify_agreements_insert" ON "public"."shopify_agreements"
  FOR INSERT
  TO "authenticated"
  WITH CHECK ((owner_id = ( SELECT auth.uid() AS uid)));

CREATE POLICY "shopify_agreements_select" ON "public"."shopify_agreements"
  FOR SELECT
  TO "authenticated"
  USING ((owner_id = ( SELECT auth.uid() AS uid)));

CREATE POLICY "shopify_agreements_update" ON "public"."shopify_agreements"
  FOR UPDATE
  TO "authenticated"
  USING ((owner_id = ( SELECT auth.uid() AS uid)))
  WITH CHECK ((owner_id = ( SELECT auth.uid() AS uid)));

ALTER TABLE "public"."shopify_agreements"
  ADD COLUMN "happened_at" timestamp WITH time zone GENERATED ALWAYS AS (public.shopify_timestamp((DATA ->> 'happenedAt'::text))) STORED;

ALTER TABLE "public"."shopify_agreements"
  ADD COLUMN "synced_at" timestamp WITH time zone NOT NULL DEFAULT now();

CREATE INDEX shopify_agreements_happened_idx ON public.shopify_agreements USING btree (connection_id, happened_at);

COMMENT ON TABLE "public"."shopify_agreements" IS 'category: persistent. Sales agreements of Shopify orders (order, edit, refund, return), verbatim in data; __parentId is the order.';

REVOKE ALL ON TABLE "public"."shopify_agreements" FROM "authenticated";

GRANT DELETE, INSERT, SELECT, UPDATE ON TABLE "public"."shopify_agreements" TO "authenticated";

REVOKE ALL ON TABLE "public"."shopify_agreements" FROM "anon";
