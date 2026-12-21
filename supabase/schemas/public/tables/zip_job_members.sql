CREATE TABLE "public"."zip_job_members" (
  "job_id"        uuid                     NOT NULL,
  "position"      integer                  NOT NULL,
  "owner_id"      uuid                     NOT NULL DEFAULT auth.uid(),
  "name"          text                     NOT NULL,
  "source_bucket" text                     NOT NULL,
  "source_path"   text                     NOT NULL,
  "source_etag"   text                     NOT NULL,
  "byte_size"     bigint                   NOT NULL,
  "crc_offset"    bigint                   NOT NULL DEFAULT 0,
  "crc_state"     bigint                   NOT NULL DEFAULT '4294967295'::bigint,
  "crc32"         bigint,
  "expires_at"    timestamp with time zone NOT NULL,
  CONSTRAINT "zip_job_members_count_limit" CHECK ((("position" >= 0) AND ("position" < 20000))),
  CONSTRAINT "zip_job_members_crc32_valid" CHECK (((crc32 >= 0) AND (crc32 <= '4294967295'::bigint))),
  CONSTRAINT "zip_job_members_crc_progress_valid"
    CHECK ((((crc_offset >= 0) AND (crc_offset <= byte_size)) AND ((crc_state >= 0) AND (crc_state <= '4294967295'::bigint)) AND ((crc32 IS NULL) OR (crc_offset = byte_size)))),
  CONSTRAINT "zip_job_members_name_unique" UNIQUE (job_id, name),
  CONSTRAINT "zip_job_members_name_valid"
    CHECK ((((octet_length(name) >= 1) AND (octet_length(name) <= 1024)) AND (name !~ '[\\[:cntrl:]]'::text) AND (name !~ '(^|/)\.{0,2}(/|$)'::text))),
  CONSTRAINT "zip_job_members_pkey" PRIMARY KEY (job_id, "position"),
  CONSTRAINT "zip_job_members_size_limit" CHECK (((byte_size >= 0) AND (byte_size <= 104857600))),
  CONSTRAINT "zip_job_members_source_valid"
    CHECK ((((octet_length(source_bucket) >= 1) AND (octet_length(source_bucket) <= 100)) AND ((octet_length(source_path) >= 1) AND (octet_length(source_path) <= 1024)))),
  CONSTRAINT "zip_job_members_owner_id_fkey" FOREIGN KEY (owner_id) REFERENCES auth.users(id) ON DELETE CASCADE,
  CONSTRAINT "zip_job_members_job_fk" FOREIGN KEY (job_id, owner_id) REFERENCES public.zip_jobs(id, owner_id) ON DELETE CASCADE
);

ALTER TABLE "public"."zip_job_members"
  ENABLE ROW LEVEL SECURITY;

CREATE TRIGGER zip_job_members_guard
  BEFORE INSERT OR UPDATE ON public.zip_job_members
  FOR EACH ROW
  EXECUTE FUNCTION public.zip_job_members_guard();

CREATE INDEX zip_job_members_owner_expires_idx ON public.zip_job_members USING btree (owner_id, expires_at);

CREATE POLICY "zip_job_members_delete" ON "public"."zip_job_members"
  FOR DELETE
  TO "authenticated"
  USING ((owner_id = ( SELECT auth.uid() AS uid)));

CREATE POLICY "zip_job_members_insert" ON "public"."zip_job_members"
  FOR INSERT
  TO "authenticated"
  WITH CHECK ((owner_id = ( SELECT auth.uid() AS uid)));

CREATE POLICY "zip_job_members_select" ON "public"."zip_job_members"
  FOR SELECT
  TO "authenticated"
  USING (((owner_id = ( SELECT auth.uid() AS uid)) AND ((expires_at > now()) OR ( SELECT public.include_expired() AS include_expired))));

CREATE POLICY "zip_job_members_update" ON "public"."zip_job_members"
  FOR UPDATE
  TO "authenticated"
  USING (((owner_id = ( SELECT auth.uid() AS uid)) AND (expires_at > now())))
  WITH CHECK ((owner_id = ( SELECT auth.uid() AS uid)));

COMMENT ON TABLE "public"."zip_job_members" IS 'category: expiring. One file of a ZIP job, in archive order. Refers to a source file that someone else stored (source_bucket, source_path) and records its size and ETag when the job was created; the engine never changes or deletes that file. crc_offset and crc_state hold the progress of the checksum, crc32 the result. expires_at follows the job.';

REVOKE ALL ON TABLE "public"."zip_job_members" FROM "authenticated";

GRANT DELETE, INSERT, SELECT, UPDATE ON TABLE "public"."zip_job_members" TO "authenticated";

REVOKE ALL ON TABLE "public"."zip_job_members" FROM "anon";
