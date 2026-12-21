CREATE TABLE "public"."export_job_files" (
  "job_id"      uuid                     NOT NULL,
  "file_name"   text                     NOT NULL,
  "owner_id"    uuid                     NOT NULL DEFAULT auth.uid(),
  "position"    integer                  NOT NULL,
  "kind"        text                     NOT NULL,
  "period"      text,
  "entry_count" integer,
  "bucket"      text                     NOT NULL DEFAULT 'exports'::text,
  "path"        text                     NOT NULL,
  "byte_size"   bigint,
  "sha256"      text,
  "rendered_at" timestamp with time zone,
  "stored_at"   timestamp with time zone,
  "expires_at"  timestamp with time zone NOT NULL,
  CONSTRAINT "export_job_files_bucket_valid" CHECK ((bucket = 'exports'::text)),
  CONSTRAINT "export_job_files_kind_valid" CHECK ((kind = ANY (ARRAY['readme'::text, 'extf'::text, 'prap'::text]))),
  CONSTRAINT "export_job_files_period_valid" CHECK ((((kind = 'extf'::text) = (period IS NOT NULL)) AND ((period IS NULL) OR (period ~ '^\d{6}$'::text)))),
  CONSTRAINT "export_job_files_pkey" PRIMARY KEY (job_id, file_name),
  CONSTRAINT "export_job_files_position_unique" UNIQUE (job_id, "position"),
  CONSTRAINT "export_job_files_sha256_valid" CHECK (((sha256 IS NULL) OR (sha256 ~ '^[0-9a-f]{64}$'::text))),
  CONSTRAINT "export_job_files_stored_valid" CHECK (((stored_at IS NULL) OR (rendered_at IS NOT NULL))),
  CONSTRAINT "export_job_files_owner_id_fkey" FOREIGN KEY (owner_id) REFERENCES auth.users(id) ON DELETE CASCADE,
  CONSTRAINT "export_job_files_job_fk" FOREIGN KEY (job_id, owner_id) REFERENCES public.export_jobs(id, owner_id) ON DELETE CASCADE
);

ALTER TABLE "public"."export_job_files"
  ENABLE ROW LEVEL SECURITY;

CREATE INDEX export_job_files_owner_idx ON public.export_job_files USING btree (owner_id, expires_at);

CREATE POLICY "export_job_files_delete" ON "public"."export_job_files"
  FOR DELETE
  TO "authenticated"
  USING ((owner_id = ( SELECT auth.uid() AS uid)));

CREATE POLICY "export_job_files_insert" ON "public"."export_job_files"
  FOR INSERT
  TO "authenticated"
  WITH CHECK ((owner_id = ( SELECT auth.uid() AS uid)));

CREATE POLICY "export_job_files_select" ON "public"."export_job_files"
  FOR SELECT
  TO "authenticated"
  USING (((owner_id = ( SELECT auth.uid() AS uid)) AND ((expires_at > now()) OR ( SELECT public.include_expired() AS include_expired))));

CREATE POLICY "export_job_files_update" ON "public"."export_job_files"
  FOR UPDATE
  TO "authenticated"
  USING (((owner_id = ( SELECT auth.uid() AS uid)) AND (expires_at > now())))
  WITH CHECK ((owner_id = ( SELECT auth.uid() AS uid)));

COMMENT ON COLUMN "public"."export_job_files"."path" IS 'Path in the exports bucket (category: expiring, rows in export_job_files): <user id>/<job id>/<file name>.';

COMMENT ON TABLE "public"."export_job_files" IS 'category: expiring. One file of an export job''s archive, stored in the exports bucket at path. expires_at is 1 day after the job was created; the ZIP keeps the content.';

REVOKE ALL ON TABLE "public"."export_job_files" FROM "authenticated";

GRANT DELETE, INSERT, SELECT, UPDATE ON TABLE "public"."export_job_files" TO "authenticated";

REVOKE ALL ON TABLE "public"."export_job_files" FROM "anon";
