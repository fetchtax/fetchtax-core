CREATE POLICY "exports delete own" ON "storage"."objects"
  FOR DELETE
  TO "authenticated"
  USING (((bucket_id = 'exports'::text) AND ((storage.foldername(name))[1] = (( SELECT auth.uid() AS uid))::text)));

CREATE POLICY "exports insert package xml" ON "storage"."objects"
  FOR INSERT
  TO "authenticated"
  WITH CHECK (((bucket_id = 'exports'::text) AND ((storage.foldername(name))[1] = (( SELECT auth.uid() AS uid))::text) AND (EXISTS ( SELECT 1
   FROM public.export_job_packages p
  WHERE ((p.xml_bucket = 'exports'::text) AND (p.xml_path = objects.name) AND (p.xml_stored_at IS NULL) AND (p.expires_at > now()))))));

CREATE POLICY "exports insert planned" ON "storage"."objects"
  FOR INSERT
  TO "authenticated"
  WITH CHECK (((bucket_id = 'exports'::text) AND ((storage.foldername(name))[1] = (( SELECT auth.uid() AS uid))::text) AND (EXISTS ( SELECT 1
   FROM public.export_job_files f
  WHERE ((f.bucket = 'exports'::text) AND (f.path = objects.name) AND (f.stored_at IS NULL) AND (f.expires_at > now()))))));

CREATE POLICY "exports select own" ON "storage"."objects"
  FOR SELECT
  TO "authenticated"
  USING (((bucket_id = 'exports'::text) AND ((storage.foldername(name))[1] = (( SELECT auth.uid() AS uid))::text)));

CREATE POLICY "exports update package xml" ON "storage"."objects"
  FOR UPDATE
  TO "authenticated"
  USING (((bucket_id = 'exports'::text) AND ((storage.foldername(name))[1] = (( SELECT auth.uid() AS uid))::text)))
  WITH CHECK (((bucket_id = 'exports'::text) AND ((storage.foldername(name))[1] = (( SELECT auth.uid() AS uid))::text) AND (EXISTS ( SELECT 1
   FROM public.export_job_packages p
  WHERE ((p.xml_bucket = 'exports'::text) AND (p.xml_path = objects.name) AND (p.xml_stored_at IS NULL) AND (p.expires_at > now()))))));

CREATE POLICY "exports update planned" ON "storage"."objects"
  FOR UPDATE
  TO "authenticated"
  USING (((bucket_id = 'exports'::text) AND ((storage.foldername(name))[1] = (( SELECT auth.uid() AS uid))::text)))
  WITH CHECK (((bucket_id = 'exports'::text) AND ((storage.foldername(name))[1] = (( SELECT auth.uid() AS uid))::text) AND (EXISTS ( SELECT 1
   FROM public.export_job_files f
  WHERE ((f.bucket = 'exports'::text) AND (f.path = objects.name) AND (f.stored_at IS NULL) AND (f.expires_at > now()))))));

CREATE POLICY "stripe-invoice-pdfs delete own" ON "storage"."objects"
  FOR DELETE
  TO "authenticated"
  USING (((bucket_id = 'stripe-invoice-pdfs'::text) AND ((storage.foldername(name))[1] = (( SELECT auth.uid() AS uid))::text)));

CREATE POLICY "stripe-invoice-pdfs insert own" ON "storage"."objects"
  FOR INSERT
  TO "authenticated"
  WITH CHECK (((bucket_id = 'stripe-invoice-pdfs'::text) AND ((storage.foldername(name))[1] = (( SELECT auth.uid() AS uid))::text) AND (EXISTS ( SELECT 1
   FROM public.connections c
  WHERE (((c.id)::text = (storage.foldername(objects.name))[2]) AND (c.source = 'stripe'::text))))));

CREATE POLICY "stripe-invoice-pdfs select own" ON "storage"."objects"
  FOR SELECT
  TO "authenticated"
  USING (((bucket_id = 'stripe-invoice-pdfs'::text) AND ((storage.foldername(name))[1] = (( SELECT auth.uid() AS uid))::text)));

CREATE POLICY "stripe-invoice-pdfs update own" ON "storage"."objects"
  FOR UPDATE
  TO "authenticated"
  USING (((bucket_id = 'stripe-invoice-pdfs'::text) AND ((storage.foldername(name))[1] = (( SELECT auth.uid() AS uid))::text)))
  WITH CHECK (((bucket_id = 'stripe-invoice-pdfs'::text) AND ((storage.foldername(name))[1] = (( SELECT auth.uid() AS uid))::text) AND (EXISTS ( SELECT 1
   FROM public.connections c
  WHERE (((c.id)::text = (storage.foldername(objects.name))[2]) AND (c.source = 'stripe'::text))))));

CREATE POLICY "zip-archives delete own" ON "storage"."objects"
  FOR DELETE
  TO "authenticated"
  USING (((bucket_id = 'zip-archives'::text) AND ((storage.foldername(name))[1] = (( SELECT auth.uid() AS uid))::text)));

CREATE POLICY "zip-archives select own" ON "storage"."objects"
  FOR SELECT
  TO "authenticated"
  USING (((bucket_id = 'zip-archives'::text) AND ((storage.foldername(name))[1] = (( SELECT auth.uid() AS uid))::text)));

CREATE POLICY "zip-archives insert building" ON "storage"."objects"
  FOR INSERT
  TO "authenticated"
  WITH CHECK (((bucket_id = 'zip-archives'::text) AND ((storage.foldername(name))[1] = (( SELECT auth.uid() AS uid))::text) AND (EXISTS ( SELECT 1
   FROM public.zip_jobs j
  WHERE ((j.archive_path = objects.name) AND (j.status = 'building'::text))))));

CREATE POLICY "zip-archives update building" ON "storage"."objects"
  FOR UPDATE
  TO "authenticated"
  USING (((bucket_id = 'zip-archives'::text) AND ((storage.foldername(name))[1] = (( SELECT auth.uid() AS uid))::text) AND (EXISTS ( SELECT 1
   FROM public.zip_jobs j
  WHERE ((j.archive_path = objects.name) AND (j.status = 'building'::text))))))
  WITH CHECK (((bucket_id = 'zip-archives'::text) AND ((storage.foldername(name))[1] = (( SELECT auth.uid() AS uid))::text)));
