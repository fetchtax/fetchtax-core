CREATE TABLE "public"."zip_jobs" (
  "id"             uuid                     NOT NULL DEFAULT gen_random_uuid(),
  "owner_id"       uuid                     NOT NULL DEFAULT auth.uid(),
  "status"         text                     NOT NULL DEFAULT 'building'::text,
  "file_name"      text                     NOT NULL DEFAULT 'archive.zip'::text,
  "archive_bucket" text                     NOT NULL DEFAULT 'zip-archives'::text,
  "archive_path"   text                     GENERATED ALWAYS AS (((((owner_id)::text || '/'::text) || (id)::text) || '.zip'::text)) STORED,
  "member_count"   integer,
  "archive_size"   bigint,
  "upload_id"      text,
  "error_code"     text,
  "error_message"  text,
  "created_at"     timestamp with time zone NOT NULL DEFAULT now(),
  "completed_at"   timestamp with time zone,
  "expires_at"     timestamp with time zone NOT NULL DEFAULT (now() + '1 day'::interval),
  CONSTRAINT "zip_jobs_archive_bucket_valid" CHECK ((archive_bucket = 'zip-archives'::text)),
  CONSTRAINT "zip_jobs_file_name_valid"
    CHECK ((((octet_length(file_name) >= 1) AND (octet_length(file_name) <= 255)) AND (file_name !~ '[/\\[:cntrl:]]'::text) AND (file_name <> ALL (ARRAY['.'::text, '..'::text])))),
  CONSTRAINT "zip_jobs_pkey" PRIMARY KEY (id),
  CONSTRAINT "zip_jobs_status_valid" CHECK ((status = ANY (ARRAY['building'::text, 'complete'::text, 'failed'::text]))),
  CONSTRAINT "zip_jobs_archive_size_limit" CHECK (((archive_size >= 22) AND (archive_size <= '3758096384'::bigint))),
  CONSTRAINT "zip_jobs_id_owner_unique" UNIQUE (id, owner_id),
  CONSTRAINT "zip_jobs_owner_id_fkey" FOREIGN KEY (owner_id) REFERENCES auth.users(id) ON DELETE CASCADE
);

ALTER TABLE "public"."zip_jobs"
  ENABLE ROW LEVEL SECURITY;

CREATE TRIGGER zip_jobs_guard
  BEFORE INSERT OR UPDATE ON public.zip_jobs
  FOR EACH ROW
  EXECUTE FUNCTION public.zip_jobs_guard();

CREATE INDEX zip_jobs_owner_expires_idx ON public.zip_jobs USING btree (owner_id, expires_at);

CREATE TRIGGER zip_jobs_sync_expiry
  AFTER UPDATE OF expires_at ON public.zip_jobs
  FOR EACH ROW
  EXECUTE FUNCTION public.zip_jobs_sync_expiry();

CREATE POLICY "zip_jobs_delete" ON "public"."zip_jobs"
  FOR DELETE
  TO "authenticated"
  USING ((owner_id = ( SELECT auth.uid() AS uid)));

CREATE POLICY "zip_jobs_insert" ON "public"."zip_jobs"
  FOR INSERT
  TO "authenticated"
  WITH CHECK ((owner_id = ( SELECT auth.uid() AS uid)));

CREATE POLICY "zip_jobs_select" ON "public"."zip_jobs"
  FOR SELECT
  TO "authenticated"
  USING (((owner_id = ( SELECT auth.uid() AS uid)) AND ((expires_at > now()) OR ( SELECT public.include_expired() AS include_expired))));

CREATE POLICY "zip_jobs_update" ON "public"."zip_jobs"
  FOR UPDATE
  TO "authenticated"
  USING (((owner_id = ( SELECT auth.uid() AS uid)) AND (expires_at > now())))
  WITH CHECK ((owner_id = ( SELECT auth.uid() AS uid)));

COMMENT ON TABLE "public"."zip_jobs" IS 'category: expiring. One ZIP archive to build from the job''s members. expires_at is 1 day while the job is building and 14 days once it is complete.';

REVOKE ALL ON TABLE "public"."zip_jobs" FROM "authenticated";

GRANT DELETE, INSERT, SELECT, UPDATE ON TABLE "public"."zip_jobs" TO "authenticated";

REVOKE ALL ON TABLE "public"."zip_jobs" FROM "anon";
