CREATE TABLE "public"."export_job_documents" (
  "job_id"        uuid                     NOT NULL,
  "guid"          uuid                     NOT NULL,
  "owner_id"      uuid                     NOT NULL DEFAULT auth.uid(),
  "package_index" integer                  NOT NULL,
  "pdf_bucket"    text                     NOT NULL DEFAULT 'stripe-invoice-pdfs'::text,
  "pdf_path"      text                     NOT NULL,
  "byte_size"     bigint                   NOT NULL,
  "expires_at"    timestamp with time zone NOT NULL,
  CONSTRAINT "export_job_documents_pdf_bucket_valid" CHECK ((pdf_bucket = 'stripe-invoice-pdfs'::text)),
  CONSTRAINT "export_job_documents_pkey" PRIMARY KEY (job_id, guid),
  CONSTRAINT "export_job_documents_package_fk" FOREIGN KEY (job_id, package_index) REFERENCES public.export_job_packages(job_id, package_index) ON DELETE CASCADE,
  CONSTRAINT "export_job_documents_owner_id_fkey" FOREIGN KEY (owner_id) REFERENCES auth.users(id) ON DELETE CASCADE,
  CONSTRAINT "export_job_documents_job_fk" FOREIGN KEY (job_id, owner_id) REFERENCES public.export_jobs(id, owner_id) ON DELETE CASCADE
);

ALTER TABLE "public"."export_job_documents"
  ENABLE ROW LEVEL SECURITY;

CREATE INDEX export_job_documents_package_idx ON public.export_job_documents USING btree (job_id, package_index);

CREATE INDEX export_job_documents_owner_idx ON public.export_job_documents USING btree (owner_id, expires_at);

CREATE POLICY "export_job_documents_delete" ON "public"."export_job_documents"
  FOR DELETE
  TO "authenticated"
  USING ((owner_id = ( SELECT auth.uid() AS uid)));

CREATE POLICY "export_job_documents_insert" ON "public"."export_job_documents"
  FOR INSERT
  TO "authenticated"
  WITH CHECK ((owner_id = ( SELECT auth.uid() AS uid)));

CREATE POLICY "export_job_documents_select" ON "public"."export_job_documents"
  FOR SELECT
  TO "authenticated"
  USING (((owner_id = ( SELECT auth.uid() AS uid)) AND ((expires_at > now()) OR ( SELECT public.include_expired() AS include_expired))));

CREATE POLICY "export_job_documents_update" ON "public"."export_job_documents"
  FOR UPDATE
  TO "authenticated"
  USING (((owner_id = ( SELECT auth.uid() AS uid)) AND (expires_at > now())))
  WITH CHECK ((owner_id = ( SELECT auth.uid() AS uid)));

COMMENT ON TABLE "public"."export_job_documents" IS 'category: expiring. One document (invoice PDF) of an export job, by the guid its booking lines link, and the package that holds it. expires_at is 1 day after the job was created.';

REVOKE ALL ON TABLE "public"."export_job_documents" FROM "authenticated";

GRANT DELETE, INSERT, SELECT, UPDATE ON TABLE "public"."export_job_documents" TO "authenticated";

REVOKE ALL ON TABLE "public"."export_job_documents" FROM "anon";
