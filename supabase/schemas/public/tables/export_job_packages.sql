CREATE TABLE "public"."export_job_packages" (
  "job_id"         uuid                     NOT NULL,
  "package_index"  integer                  NOT NULL,
  "owner_id"       uuid                     NOT NULL DEFAULT auth.uid(),
  "file_name"      text                     NOT NULL,
  "document_count" integer                  NOT NULL,
  "byte_size"      bigint                   NOT NULL,
  "xml_bucket"     text                     NOT NULL DEFAULT 'exports'::text,
  "xml_path"       text                     NOT NULL,
  "xml_byte_size"  bigint,
  "xml_stored_at"  timestamp with time zone,
  "zip_job_id"     uuid,
  "expires_at"     timestamp with time zone NOT NULL,
  CONSTRAINT "export_job_packages_document_limit" CHECK (((document_count >= 1) AND (document_count <= 2500))),
  CONSTRAINT "export_job_packages_index_limit" CHECK (((package_index >= 1) AND (package_index <= 999))),
  CONSTRAINT "export_job_packages_pkey" PRIMARY KEY (job_id, package_index),
  CONSTRAINT "export_job_packages_size_limit" CHECK (((byte_size >= 0) AND (byte_size <= 100000000))),
  CONSTRAINT "export_job_packages_stored_valid" CHECK (((xml_stored_at IS NULL) OR (xml_byte_size IS NOT NULL))),
  CONSTRAINT "export_job_packages_xml_bucket_valid" CHECK ((xml_bucket = 'exports'::text)),
  CONSTRAINT "export_job_packages_zip_job_id_fkey" FOREIGN KEY (zip_job_id) REFERENCES public.zip_jobs(id) ON DELETE SET NULL,
  CONSTRAINT "export_job_packages_owner_id_fkey" FOREIGN KEY (owner_id) REFERENCES auth.users(id) ON DELETE CASCADE,
  CONSTRAINT "export_job_packages_job_fk" FOREIGN KEY (job_id, owner_id) REFERENCES public.export_jobs(id, owner_id) ON DELETE CASCADE
);

ALTER TABLE "public"."export_job_packages"
  ENABLE ROW LEVEL SECURITY;

CREATE INDEX export_job_packages_zip_idx ON public.export_job_packages USING btree (zip_job_id);

CREATE INDEX export_job_packages_owner_idx ON public.export_job_packages USING btree (owner_id, expires_at);

CREATE POLICY "export_job_packages_delete" ON "public"."export_job_packages"
  FOR DELETE
  TO "authenticated"
  USING ((owner_id = ( SELECT auth.uid() AS uid)));

CREATE POLICY "export_job_packages_insert" ON "public"."export_job_packages"
  FOR INSERT
  TO "authenticated"
  WITH CHECK ((owner_id = ( SELECT auth.uid() AS uid)));

CREATE POLICY "export_job_packages_select" ON "public"."export_job_packages"
  FOR SELECT
  TO "authenticated"
  USING (((owner_id = ( SELECT auth.uid() AS uid)) AND ((expires_at > now()) OR ( SELECT public.include_expired() AS include_expired))));

CREATE POLICY "export_job_packages_update" ON "public"."export_job_packages"
  FOR UPDATE
  TO "authenticated"
  USING (((owner_id = ( SELECT auth.uid() AS uid)) AND (expires_at > now())))
  WITH CHECK ((owner_id = ( SELECT auth.uid() AS uid)));

COMMENT ON TABLE "public"."export_job_packages" IS 'category: expiring. One DATEV DXSO package of an export job: its document.xml in the exports bucket at xml_path, and the ZIP job that packs it with the PDFs. expires_at is 1 day after the job was created.';

REVOKE ALL ON TABLE "public"."export_job_packages" FROM "authenticated";

GRANT DELETE, INSERT, SELECT, UPDATE ON TABLE "public"."export_job_packages" TO "authenticated";

REVOKE ALL ON TABLE "public"."export_job_packages" FROM "anon";
