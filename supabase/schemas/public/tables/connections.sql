CREATE TABLE "public"."connections" (
  "id"         uuid                     NOT NULL DEFAULT gen_random_uuid(),
  "owner_id"   uuid                     NOT NULL,
  "source"     text                     NOT NULL,
  "settings"   jsonb                    NOT NULL DEFAULT '{}'::jsonb,
  "secrets"    jsonb,
  "created_at" timestamp with time zone NOT NULL DEFAULT now(),
  "updated_at" timestamp with time zone NOT NULL DEFAULT now(),
  CONSTRAINT "connections_id_owner_unique" UNIQUE (id, owner_id),
  CONSTRAINT "connections_owner_id_fkey" FOREIGN KEY (owner_id) REFERENCES auth.users(id) ON DELETE CASCADE,
  CONSTRAINT "connections_pkey" PRIMARY KEY (id),
  CONSTRAINT "connections_secrets_valid" CHECK (((secrets IS NULL) OR (jsonb_typeof(secrets) = 'object'::text))),
  CONSTRAINT "connections_settings_valid" CHECK ((jsonb_typeof(settings) = 'object'::text)),
  CONSTRAINT "connections_source_valid" CHECK ((source ~ '^[a-z][a-z0-9_]{1,30}$'::text))
);

ALTER TABLE "public"."connections"
  ENABLE ROW LEVEL SECURITY;

CREATE INDEX connections_owner_idx ON public.connections USING btree (owner_id);

CREATE TRIGGER connections_guard
  BEFORE UPDATE ON public.connections
  FOR EACH ROW
  EXECUTE FUNCTION public.connections_guard();

CREATE POLICY "connections_delete" ON "public"."connections"
  FOR DELETE
  TO "authenticated"
  USING ((owner_id = ( SELECT auth.uid() AS uid)));

CREATE POLICY "connections_select" ON "public"."connections"
  FOR SELECT
  TO "authenticated"
  USING ((owner_id = ( SELECT auth.uid() AS uid)));

COMMENT ON TABLE "public"."connections" IS 'category: persistent. One account a user connected at a data source (source). settings: what the adapter needs in clear, such as the account id under a platform key. secrets: the user''s key, encrypted by source-connect. Users read and delete their rows; only source-connect and source-disconnect write them, with the secret key (ground rules 2.14, 3.10).';

REVOKE ALL ON TABLE "public"."connections" FROM "authenticated";

GRANT DELETE, SELECT ON TABLE "public"."connections" TO "authenticated";

REVOKE ALL ON TABLE "public"."connections" FROM "service_role";

GRANT DELETE, INSERT, SELECT, UPDATE ON TABLE "public"."connections" TO "service_role";

REVOKE ALL ON TABLE "public"."connections" FROM "anon";
