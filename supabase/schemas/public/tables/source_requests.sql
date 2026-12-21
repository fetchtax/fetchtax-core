CREATE TABLE "public"."source_requests" (
  "id"            bigint                   GENERATED ALWAYS AS IDENTITY NOT NULL,
  "owner_id"      uuid                     NOT NULL DEFAULT auth.uid(),
  "call_id"       uuid                     NOT NULL,
  "connection_id" uuid                     NOT NULL,
  "source"        text                     NOT NULL,
  "requested_at"  timestamp with time zone NOT NULL,
  "duration_ms"   integer                  NOT NULL,
  "attempt"       integer                  NOT NULL,
  "method"        text                     NOT NULL,
  "path"          text                     NOT NULL,
  "query"         jsonb,
  "body"          jsonb,
  "status"        integer,
  "outcome"       text                     NOT NULL,
  "records"       integer,
  "bytes"         bigint,
  "error_code"    text,
  "error_message" text,
  "expires_at"    timestamp with time zone NOT NULL DEFAULT (now() + '7 days'::interval),
  CONSTRAINT "source_requests_attempt_valid" CHECK (((attempt >= 1) AND (attempt <= 100))),
  CONSTRAINT "source_requests_outcome_valid" CHECK ((outcome = ANY (ARRAY['ok'::text, 'expected'::text, 'retry'::text, 'failed'::text]))),
  CONSTRAINT "source_requests_pkey" PRIMARY KEY (id),
  CONSTRAINT "source_requests_call_fk" FOREIGN KEY (call_id, owner_id) REFERENCES public.engine_calls(id, owner_id) ON DELETE CASCADE,
  CONSTRAINT "source_requests_connection_fk" FOREIGN KEY (connection_id, owner_id) REFERENCES public.connections(id, owner_id) ON DELETE CASCADE,
  CONSTRAINT "source_requests_owner_id_fkey" FOREIGN KEY (owner_id) REFERENCES auth.users(id) ON DELETE CASCADE
);

ALTER TABLE "public"."source_requests"
  ENABLE ROW LEVEL SECURITY;

CREATE INDEX source_requests_call_idx ON public.source_requests USING btree (call_id);

CREATE INDEX source_requests_connection_idx ON public.source_requests USING btree (connection_id, requested_at);

CREATE INDEX source_requests_owner_expires_idx ON public.source_requests USING btree (owner_id, expires_at);

CREATE POLICY "source_requests_delete" ON "public"."source_requests"
  FOR DELETE
  TO "authenticated"
  USING ((owner_id = ( SELECT auth.uid() AS uid)));

CREATE POLICY "source_requests_insert" ON "public"."source_requests"
  FOR INSERT
  TO "authenticated"
  WITH CHECK ((owner_id = ( SELECT auth.uid() AS uid)));

CREATE POLICY "source_requests_select" ON "public"."source_requests"
  FOR SELECT
  TO "authenticated"
  USING (((owner_id = ( SELECT auth.uid() AS uid)) AND ((expires_at > now()) OR ( SELECT public.include_expired() AS include_expired))));

COMMENT ON TABLE "public"."source_requests" IS 'category: expiring. One request (one attempt) to a data source or to a pre-signed link of one, made by an engine call: what was asked, the status, the number of records, the data source''s error, and whether it was retried. expires_at is 7 days after the request.';

REVOKE ALL ON TABLE "public"."source_requests" FROM "authenticated";

GRANT DELETE, INSERT, SELECT ON TABLE "public"."source_requests" TO "authenticated";

REVOKE ALL ON TABLE "public"."source_requests" FROM "anon";

REVOKE ALL ON SEQUENCE "public"."source_requests_id_seq" FROM "anon";

REVOKE ALL ON SEQUENCE "public"."source_requests_id_seq" FROM "authenticated";
