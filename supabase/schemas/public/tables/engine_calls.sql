CREATE TABLE "public"."engine_calls" (
  "id"            uuid                     NOT NULL,
  "owner_id"      uuid                     NOT NULL DEFAULT auth.uid(),
  "function_name" text                     NOT NULL,
  "inputs"        jsonb                    NOT NULL DEFAULT '{}'::jsonb,
  "started_at"    timestamp with time zone NOT NULL DEFAULT now(),
  "finished_at"   timestamp with time zone,
  "duration_ms"   integer,
  "http_status"   integer,
  "error_code"    text,
  "error_message" text,
  "result"        jsonb,
  "expires_at"    timestamp with time zone NOT NULL DEFAULT (now() + '7 days'::interval),
  CONSTRAINT "engine_calls_finished_valid" CHECK (((finished_at IS NULL) = (http_status IS NULL))),
  CONSTRAINT "engine_calls_function_name_valid" CHECK ((function_name ~ '^[a-z][a-z0-9-]{0,62}$'::text)),
  CONSTRAINT "engine_calls_pkey" PRIMARY KEY (id),
  CONSTRAINT "engine_calls_id_owner_unique" UNIQUE (id, owner_id),
  CONSTRAINT "engine_calls_owner_id_fkey" FOREIGN KEY (owner_id) REFERENCES auth.users(id) ON DELETE CASCADE
);

ALTER TABLE "public"."engine_calls"
  ENABLE ROW LEVEL SECURITY;

CREATE INDEX engine_calls_owner_expires_idx ON public.engine_calls USING btree (owner_id, expires_at);

CREATE INDEX engine_calls_owner_started_idx ON public.engine_calls USING btree (owner_id, started_at);

CREATE POLICY "engine_calls_delete" ON "public"."engine_calls"
  FOR DELETE
  TO "authenticated"
  USING ((owner_id = ( SELECT auth.uid() AS uid)));

CREATE POLICY "engine_calls_insert" ON "public"."engine_calls"
  FOR INSERT
  TO "authenticated"
  WITH CHECK ((owner_id = ( SELECT auth.uid() AS uid)));

CREATE POLICY "engine_calls_select" ON "public"."engine_calls"
  FOR SELECT
  TO "authenticated"
  USING (((owner_id = ( SELECT auth.uid() AS uid)) AND ((expires_at > now()) OR ( SELECT public.include_expired() AS include_expired))));

CREATE POLICY "engine_calls_update" ON "public"."engine_calls"
  FOR UPDATE
  TO "authenticated"
  USING (((owner_id = ( SELECT auth.uid() AS uid)) AND (expires_at > now())))
  WITH CHECK ((owner_id = ( SELECT auth.uid() AS uid)));

COMMENT ON TABLE "public"."engine_calls" IS 'category: expiring. One call of an entry-point edge function by the integration: inputs, outcome and the scalar fields of the result. Inserted when the call starts, completed when it ends. expires_at is 7 days after the call.';

REVOKE ALL ON TABLE "public"."engine_calls" FROM "authenticated";

GRANT DELETE, INSERT, SELECT, UPDATE ON TABLE "public"."engine_calls" TO "authenticated";

REVOKE ALL ON TABLE "public"."engine_calls" FROM "anon";
