CREATE TABLE "public"."journal_run_connections" (
  "run_id"        uuid                     NOT NULL,
  "connection_id" uuid                     NOT NULL,
  "owner_id"      uuid                     NOT NULL DEFAULT auth.uid(),
  "position"      integer                  NOT NULL,
  "source"        text                     NOT NULL,
  "next_month"    date,
  "entry_count"   integer                  NOT NULL DEFAULT 0,
  "expires_at"    timestamp with time zone NOT NULL,
  CONSTRAINT "journal_run_connections_month_valid" CHECK ((next_month = (date_trunc('month'::text, (next_month)::timestamp with time zone))::date)),
  CONSTRAINT "journal_run_connections_pkey" PRIMARY KEY (run_id, connection_id),
  CONSTRAINT "journal_run_connections_position_unique" UNIQUE (run_id, "position"),
  CONSTRAINT "journal_run_connections_source_valid" CHECK ((source = ANY (ARRAY['stripe'::text, 'shopify'::text, 'paypal'::text]))),
  CONSTRAINT "journal_run_connections_connection_fk" FOREIGN KEY (connection_id, owner_id) REFERENCES public.connections(id, owner_id) ON DELETE CASCADE,
  CONSTRAINT "journal_run_connections_owner_id_fkey" FOREIGN KEY (owner_id) REFERENCES auth.users(id) ON DELETE CASCADE,
  CONSTRAINT "journal_run_connections_owner_unique" UNIQUE (run_id, connection_id, owner_id),
  CONSTRAINT "journal_run_connections_run_fk" FOREIGN KEY (run_id, owner_id) REFERENCES public.journal_runs(id, owner_id) ON DELETE CASCADE
);

ALTER TABLE "public"."journal_run_connections"
  ENABLE ROW LEVEL SECURITY;

CREATE INDEX journal_run_connections_connection_idx ON public.journal_run_connections USING btree (connection_id);

CREATE INDEX journal_run_connections_owner_idx ON public.journal_run_connections USING btree (owner_id, expires_at);

CREATE POLICY "journal_run_connections_delete" ON "public"."journal_run_connections"
  FOR DELETE
  TO "authenticated"
  USING ((owner_id = ( SELECT auth.uid() AS uid)));

CREATE POLICY "journal_run_connections_insert" ON "public"."journal_run_connections"
  FOR INSERT
  TO "authenticated"
  WITH CHECK ((owner_id = ( SELECT auth.uid() AS uid)));

CREATE POLICY "journal_run_connections_select" ON "public"."journal_run_connections"
  FOR SELECT
  TO "authenticated"
  USING (((owner_id = ( SELECT auth.uid() AS uid)) AND ((expires_at > now()) OR ( SELECT public.include_expired() AS include_expired))));

CREATE POLICY "journal_run_connections_update" ON "public"."journal_run_connections"
  FOR UPDATE
  TO "authenticated"
  USING (((owner_id = ( SELECT auth.uid() AS uid)) AND (expires_at > now())))
  WITH CHECK ((owner_id = ( SELECT auth.uid() AS uid)));

COMMENT ON TABLE "public"."journal_run_connections" IS 'category: expiring. One connection of a journal run. next_month is the first calendar month (UTC) still to build, null once the connection is built. expires_at follows the run.';

REVOKE ALL ON TABLE "public"."journal_run_connections" FROM "authenticated";

GRANT DELETE, INSERT, SELECT, UPDATE ON TABLE "public"."journal_run_connections" TO "authenticated";

REVOKE ALL ON TABLE "public"."journal_run_connections" FROM "anon";
