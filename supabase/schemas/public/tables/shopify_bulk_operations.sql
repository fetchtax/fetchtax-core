CREATE TABLE "public"."shopify_bulk_operations" (
  "owner_id"      uuid                     NOT NULL DEFAULT auth.uid(),
  "connection_id" uuid                     NOT NULL,
  "shopify_gid"   text                     NOT NULL,
  "range_start"   timestamp with time zone NOT NULL,
  "range_end"     timestamp with time zone NOT NULL,
  "query"         text                     NOT NULL,
  "status"        text                     NOT NULL,
  "error_code"    text,
  "object_count"  bigint,
  "file_size"     bigint,
  "url"           text,
  "loaded_bytes"  bigint                   NOT NULL DEFAULT 0,
  "submitted_at"  timestamp with time zone NOT NULL DEFAULT now(),
  "checked_at"    timestamp with time zone,
  "completed_at"  timestamp with time zone,
  "finished_at"   timestamp with time zone,
  CONSTRAINT "shopify_bulk_operations_loaded_valid" CHECK (((loaded_bytes >= 0) AND (loaded_bytes <= COALESCE(file_size, (0)::bigint)))),
  CONSTRAINT "shopify_bulk_operations_pkey" PRIMARY KEY (connection_id, shopify_gid),
  CONSTRAINT "shopify_bulk_operations_range_valid" CHECK ((range_end > range_start)),
  CONSTRAINT "shopify_bulk_operations_status_valid"
    CHECK
    ((status = ANY (ARRAY['CREATED'::text, 'RUNNING'::text, 'CANCELING'::text, 'COMPLETED'::text, 'FAILED'::text, 'CANCELED'::text, 'EXPIRED'::text, 'LOADED'::text,
    'ABANDONED'::text]))),
  CONSTRAINT "shopify_bulk_operations_connection_fk" FOREIGN KEY (connection_id, owner_id) REFERENCES public.connections(id, owner_id) ON DELETE CASCADE,
  CONSTRAINT "shopify_bulk_operations_owner_id_fkey" FOREIGN KEY (owner_id) REFERENCES auth.users(id) ON DELETE CASCADE
);

ALTER TABLE "public"."shopify_bulk_operations"
  ENABLE ROW LEVEL SECURITY;

CREATE INDEX shopify_bulk_operations_open_idx ON public.shopify_bulk_operations USING btree (connection_id, submitted_at)
  WHERE (status = ANY (ARRAY['CREATED'::text, 'RUNNING'::text, 'CANCELING'::text, 'COMPLETED'::text]));

CREATE INDEX shopify_bulk_operations_owner_idx ON public.shopify_bulk_operations USING btree (owner_id);

CREATE POLICY "shopify_bulk_operations_delete" ON "public"."shopify_bulk_operations"
  FOR DELETE
  TO "authenticated"
  USING ((owner_id = ( SELECT auth.uid() AS uid)));

CREATE POLICY "shopify_bulk_operations_insert" ON "public"."shopify_bulk_operations"
  FOR INSERT
  TO "authenticated"
  WITH CHECK ((owner_id = ( SELECT auth.uid() AS uid)));

CREATE POLICY "shopify_bulk_operations_select" ON "public"."shopify_bulk_operations"
  FOR SELECT
  TO "authenticated"
  USING ((owner_id = ( SELECT auth.uid() AS uid)));

CREATE POLICY "shopify_bulk_operations_update" ON "public"."shopify_bulk_operations"
  FOR UPDATE
  TO "authenticated"
  USING ((owner_id = ( SELECT auth.uid() AS uid)))
  WITH CHECK ((owner_id = ( SELECT auth.uid() AS uid)));

COMMENT ON TABLE "public"."shopify_bulk_operations" IS 'category: persistent. The bulk operations Shopify Sync - Orders started, one per range of order updates, with their status and how many bytes of their result file are loaded.';

REVOKE ALL ON TABLE "public"."shopify_bulk_operations" FROM "authenticated";

GRANT DELETE, INSERT, SELECT, UPDATE ON TABLE "public"."shopify_bulk_operations" TO "authenticated";

REVOKE ALL ON TABLE "public"."shopify_bulk_operations" FROM "anon";
