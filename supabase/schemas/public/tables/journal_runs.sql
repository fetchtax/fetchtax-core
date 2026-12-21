CREATE TABLE "public"."journal_runs" (
  "id"              uuid                     NOT NULL DEFAULT gen_random_uuid(),
  "owner_id"        uuid                     NOT NULL DEFAULT auth.uid(),
  "period_start"    timestamp with time zone NOT NULL,
  "period_end"      timestamp with time zone NOT NULL,
  "documents_start" timestamp with time zone NOT NULL,
  "base_currency"   text                     NOT NULL DEFAULT 'EUR'::text,
  "status"          text                     NOT NULL DEFAULT 'building'::text,
  "created_at"      timestamp with time zone NOT NULL DEFAULT now(),
  "completed_at"    timestamp with time zone,
  "expires_at"      timestamp with time zone NOT NULL DEFAULT (now() + '1 day'::interval),
  CONSTRAINT "journal_runs_base_currency_valid" CHECK ((base_currency ~ '^[A-Z]{3}$'::text)),
  CONSTRAINT "journal_runs_documents_start_valid" CHECK ((documents_start <= period_start)),
  CONSTRAINT "journal_runs_period_limit" CHECK ((period_end <= (((period_start AT TIME ZONE 'UTC'::text) + '1 year'::interval) AT TIME ZONE 'UTC'::text))),
  CONSTRAINT "journal_runs_period_valid" CHECK ((period_end > period_start)),
  CONSTRAINT "journal_runs_pkey" PRIMARY KEY (id),
  CONSTRAINT "journal_runs_status_valid" CHECK ((status = ANY (ARRAY['building'::text, 'complete'::text]))),
  CONSTRAINT "journal_runs_id_owner_unique" UNIQUE (id, owner_id),
  CONSTRAINT "journal_runs_owner_id_fkey" FOREIGN KEY (owner_id) REFERENCES auth.users(id) ON DELETE CASCADE
);

ALTER TABLE "public"."journal_runs"
  ENABLE ROW LEVEL SECURITY;

CREATE INDEX journal_runs_owner_expires_idx ON public.journal_runs USING btree (owner_id, expires_at);

CREATE POLICY "journal_runs_delete" ON "public"."journal_runs"
  FOR DELETE
  TO "authenticated"
  USING ((owner_id = ( SELECT auth.uid() AS uid)));

CREATE POLICY "journal_runs_insert" ON "public"."journal_runs"
  FOR INSERT
  TO "authenticated"
  WITH CHECK ((owner_id = ( SELECT auth.uid() AS uid)));

CREATE POLICY "journal_runs_select" ON "public"."journal_runs"
  FOR SELECT
  TO "authenticated"
  USING (((owner_id = ( SELECT auth.uid() AS uid)) AND ((expires_at > now()) OR ( SELECT public.include_expired() AS include_expired))));

CREATE POLICY "journal_runs_update" ON "public"."journal_runs"
  FOR UPDATE
  TO "authenticated"
  USING (((owner_id = ( SELECT auth.uid() AS uid)) AND (expires_at > now())))
  WITH CHECK ((owner_id = ( SELECT auth.uid() AS uid)));

COMMENT ON TABLE "public"."journal_runs" IS 'category: expiring. One journal run: the journal entries of a set of connections for a period. Billing documents are collected from documents_start (12 months before period_end, for the PRAP file), balance movements from period_start. expires_at is 1 day after creation.';

REVOKE ALL ON TABLE "public"."journal_runs" FROM "authenticated";

GRANT DELETE, INSERT, SELECT, UPDATE ON TABLE "public"."journal_runs" TO "authenticated";

REVOKE ALL ON TABLE "public"."journal_runs" FROM "anon";
