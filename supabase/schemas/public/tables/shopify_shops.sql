CREATE TABLE "public"."shopify_shops" (
  "owner_id"       uuid                     NOT NULL DEFAULT auth.uid(),
  "connection_id"  uuid                     NOT NULL,
  "data"           jsonb                    NOT NULL,
  "shopify_gid"    text                     GENERATED ALWAYS AS ((DATA ->> 'id'::text)) STORED,
  "is_development" boolean                  GENERATED ALWAYS AS
    ((COALESCE((((DATA -> 'plan'::text) ->> 'partnerDevelopment'::text))::boolean, false) OR (COALESCE(((DATA -> 'plan'::text) ->> 'publicDisplayName'::text), ''::text) = ANY
    (ARRAY['Development'::text, 'App Development'::text])))) STORED,
  "synced_at"      timestamp with time zone NOT NULL DEFAULT now(),
  CONSTRAINT "shopify_shops_pkey" PRIMARY KEY (connection_id),
  CONSTRAINT "shopify_shops_connection_fk" FOREIGN KEY (connection_id, owner_id) REFERENCES public.connections(id, owner_id) ON DELETE CASCADE,
  CONSTRAINT "shopify_shops_owner_id_fkey" FOREIGN KEY (owner_id) REFERENCES auth.users(id) ON DELETE CASCADE
);

ALTER TABLE "public"."shopify_shops"
  ENABLE ROW LEVEL SECURITY;

CREATE INDEX shopify_shops_owner_idx ON public.shopify_shops USING btree (owner_id);

CREATE POLICY "shopify_shops_delete" ON "public"."shopify_shops"
  FOR DELETE
  TO "authenticated"
  USING ((owner_id = ( SELECT auth.uid() AS uid)));

CREATE POLICY "shopify_shops_insert" ON "public"."shopify_shops"
  FOR INSERT
  TO "authenticated"
  WITH CHECK ((owner_id = ( SELECT auth.uid() AS uid)));

CREATE POLICY "shopify_shops_select" ON "public"."shopify_shops"
  FOR SELECT
  TO "authenticated"
  USING ((owner_id = ( SELECT auth.uid() AS uid)));

CREATE POLICY "shopify_shops_update" ON "public"."shopify_shops"
  FOR UPDATE
  TO "authenticated"
  USING ((owner_id = ( SELECT auth.uid() AS uid)))
  WITH CHECK ((owner_id = ( SELECT auth.uid() AS uid)));

COMMENT ON TABLE "public"."shopify_shops" IS 'category: persistent. The connected Shopify shop with its plan, verbatim in data, one row per connection; is_development decides whether the normaliser keeps test orders and test payments.';

REVOKE ALL ON TABLE "public"."shopify_shops" FROM "authenticated";

GRANT DELETE, INSERT, SELECT, UPDATE ON TABLE "public"."shopify_shops" TO "authenticated";

REVOKE ALL ON TABLE "public"."shopify_shops" FROM "anon";
