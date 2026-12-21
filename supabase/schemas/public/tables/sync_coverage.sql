CREATE TABLE "public"."sync_coverage" (
  "owner_id"      uuid                     NOT NULL DEFAULT auth.uid(),
  "connection_id" uuid                     NOT NULL,
  "entity"        text                     NOT NULL,
  "covered"       tstzmultirange           NOT NULL DEFAULT '{}'::tstzmultirange,
  "updated_at"    timestamp with time zone NOT NULL DEFAULT now(),
  CONSTRAINT "sync_coverage_entity_valid" CHECK ((entity ~ '^[a-z][a-z0-9_]{1,40}$'::text)),
  CONSTRAINT "sync_coverage_pkey" PRIMARY KEY (connection_id, entity),
  CONSTRAINT "sync_coverage_connection_fk" FOREIGN KEY (connection_id, owner_id) REFERENCES public.connections(id, owner_id) ON DELETE CASCADE,
  CONSTRAINT "sync_coverage_owner_id_fkey" FOREIGN KEY (owner_id) REFERENCES auth.users(id) ON DELETE CASCADE
);

ALTER TABLE "public"."sync_coverage"
  ENABLE ROW LEVEL SECURITY;

CREATE INDEX sync_coverage_owner_idx ON public.sync_coverage USING btree (owner_id);

CREATE POLICY "sync_coverage_delete" ON "public"."sync_coverage"
  FOR DELETE
  TO "authenticated"
  USING ((owner_id = ( SELECT auth.uid() AS uid)));

CREATE POLICY "sync_coverage_insert" ON "public"."sync_coverage"
  FOR INSERT
  TO "authenticated"
  WITH CHECK ((owner_id = ( SELECT auth.uid() AS uid)));

CREATE POLICY "sync_coverage_select" ON "public"."sync_coverage"
  FOR SELECT
  TO "authenticated"
  USING ((owner_id = ( SELECT auth.uid() AS uid)));

CREATE POLICY "sync_coverage_update" ON "public"."sync_coverage"
  FOR UPDATE
  TO "authenticated"
  USING ((owner_id = ( SELECT auth.uid() AS uid)))
  WITH CHECK ((owner_id = ( SELECT auth.uid() AS uid)));

COMMENT ON TABLE "public"."sync_coverage" IS 'category: persistent. The periods of one entity of a connection that are completely synchronised. A period is added only after its last page is stored, so an interrupted sync repeats it.';

REVOKE ALL ON TABLE "public"."sync_coverage" FROM "authenticated";

GRANT DELETE, INSERT, SELECT, UPDATE ON TABLE "public"."sync_coverage" TO "authenticated";

REVOKE ALL ON TABLE "public"."sync_coverage" FROM "anon";
