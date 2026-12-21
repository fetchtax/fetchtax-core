CREATE TABLE "public"."export_jobs" (
  "id"                      uuid                     NOT NULL DEFAULT gen_random_uuid(),
  "owner_id"                uuid                     NOT NULL DEFAULT auth.uid(),
  "journal_run_id"          uuid,
  "period_start"            timestamp with time zone NOT NULL,
  "period_end"              timestamp with time zone NOT NULL,
  "base_currency"           text                     NOT NULL,
  "datev_consultant_number" integer                  NOT NULL,
  "datev_client_number"     integer                  NOT NULL,
  "gl_account_length"       integer                  NOT NULL,
  "fiscal_year_start_month" integer                  NOT NULL,
  "status"                  text                     NOT NULL DEFAULT 'building'::text,
  "rates_done"              boolean                  NOT NULL DEFAULT false,
  "accounts_mapped"         integer                  NOT NULL DEFAULT 0,
  "files_planned"           boolean                  NOT NULL DEFAULT false,
  "zip_job_id"              uuid,
  "archive_bucket"          text,
  "archive_path"            text,
  "created_at"              timestamp with time zone NOT NULL DEFAULT now(),
  "completed_at"            timestamp with time zone,
  "expires_at"              timestamp with time zone NOT NULL DEFAULT (now() + '1 day'::interval),
  "documents_planned"       boolean                  NOT NULL DEFAULT false,
  CONSTRAINT "export_jobs_archive_valid" CHECK (((status = 'complete'::text) = (archive_path IS NOT NULL))),
  CONSTRAINT "export_jobs_base_currency_valid" CHECK ((base_currency ~ '^[A-Z]{3}$'::text)),
  CONSTRAINT "export_jobs_datev_client_number_valid" CHECK (((datev_client_number >= 1) AND (datev_client_number <= 99999))),
  CONSTRAINT "export_jobs_datev_consultant_number_valid" CHECK (((datev_consultant_number >= 1001) AND (datev_consultant_number <= 9999999))),
  CONSTRAINT "export_jobs_fiscal_year_start_month_valid" CHECK (((fiscal_year_start_month >= 1) AND (fiscal_year_start_month <= 12))),
  CONSTRAINT "export_jobs_gl_account_length_valid" CHECK (((gl_account_length >= 4) AND (gl_account_length <= 8))),
  CONSTRAINT "export_jobs_period_months"
    CHECK
    (((period_end > period_start) AND (period_start = (date_trunc('month'::text, (period_start AT TIME ZONE 'UTC'::text)) AT TIME ZONE 'UTC'::text)) AND (period_end =
    (date_trunc('month'::text, (period_end AT TIME ZONE 'UTC'::text)) AT TIME ZONE 'UTC'::text)))),
  CONSTRAINT "export_jobs_pkey" PRIMARY KEY (id),
  CONSTRAINT "export_jobs_status_valid" CHECK ((status = ANY (ARRAY['building'::text, 'complete'::text]))),
  CONSTRAINT "export_jobs_zip_job_id_fkey" FOREIGN KEY (zip_job_id) REFERENCES public.zip_jobs(id) ON DELETE SET NULL,
  CONSTRAINT "export_jobs_id_owner_unique" UNIQUE (id, owner_id),
  CONSTRAINT "export_jobs_owner_id_fkey" FOREIGN KEY (owner_id) REFERENCES auth.users(id) ON DELETE CASCADE,
  CONSTRAINT "export_jobs_run_fk" FOREIGN KEY (journal_run_id, owner_id) REFERENCES public.journal_runs(id, owner_id) ON DELETE SET NULL (journal_run_id)
);

ALTER TABLE "public"."export_jobs"
  ENABLE ROW LEVEL SECURITY;

CREATE INDEX export_jobs_run_idx ON public.export_jobs USING btree (journal_run_id);

CREATE INDEX export_jobs_zip_idx ON public.export_jobs USING btree (zip_job_id);

CREATE INDEX export_jobs_owner_expires_idx ON public.export_jobs USING btree (owner_id, expires_at);

CREATE POLICY "export_jobs_delete" ON "public"."export_jobs"
  FOR DELETE
  TO "authenticated"
  USING ((owner_id = ( SELECT auth.uid() AS uid)));

CREATE POLICY "export_jobs_insert" ON "public"."export_jobs"
  FOR INSERT
  TO "authenticated"
  WITH CHECK ((owner_id = ( SELECT auth.uid() AS uid)));

CREATE POLICY "export_jobs_select" ON "public"."export_jobs"
  FOR SELECT
  TO "authenticated"
  USING (((owner_id = ( SELECT auth.uid() AS uid)) AND ((expires_at > now()) OR ( SELECT public.include_expired() AS include_expired))));

CREATE POLICY "export_jobs_update" ON "public"."export_jobs"
  FOR UPDATE
  TO "authenticated"
  USING (((owner_id = ( SELECT auth.uid() AS uid)) AND (expires_at > now())))
  WITH CHECK ((owner_id = ( SELECT auth.uid() AS uid)));

COMMENT ON TABLE "public"."export_jobs" IS 'category: expiring. One DATEV EXTF export: period, connections (through its journal run), DATEV settings and how far Export - Run got. expires_at is 1 day after creation; a complete job then expires with its ZIP.';

REVOKE ALL ON TABLE "public"."export_jobs" FROM "authenticated";

GRANT DELETE, INSERT, SELECT, UPDATE ON TABLE "public"."export_jobs" TO "authenticated";

REVOKE ALL ON TABLE "public"."export_jobs" FROM "anon";
