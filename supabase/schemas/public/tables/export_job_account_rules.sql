CREATE TABLE "public"."export_job_account_rules" (
  "job_id"                           uuid                     NOT NULL,
  "rule_index"                       integer                  NOT NULL,
  "owner_id"                         uuid                     NOT NULL DEFAULT auth.uid(),
  "internal_account"                 text                     NOT NULL,
  "external_account"                 text                     NOT NULL,
  "vat_rate"                         numeric(9,4),
  "region_scope"                     text,
  "country_codes"                    text[],
  "business_partner_vat_id_provided" boolean,
  "external_tax_code"                text,
  "eu_treatment"                     text,
  "valid_from"                       date,
  "valid_to"                         date,
  "expires_at"                       timestamp with time zone NOT NULL,
  CONSTRAINT "export_job_account_rules_country_codes_valid" CHECK (
CASE
    WHEN (region_scope = 'countries'::text) THEN ((country_codes IS
      NOT NULL) AND (array_length(country_codes, 1) >= 1) AND (array_to_string(country_codes, ','::text) ~ '^[A-Z]{2}(,[A-Z]{2})*$'::text))
    ELSE (country_codes IS NULL)
END),
  CONSTRAINT "export_job_account_rules_eu_treatment_valid" CHECK (((eu_treatment IS NULL) OR (eu_treatment = ANY (ARRAY['reverse_charge'::text, 'oss'::text])))),
  CONSTRAINT "export_job_account_rules_external_account_valid" CHECK ((btrim(external_account) <> ''::text)),
  CONSTRAINT "export_job_account_rules_internal_account_valid" CHECK ((btrim(internal_account) <> ''::text)),
  CONSTRAINT "export_job_account_rules_pkey" PRIMARY KEY (job_id, rule_index),
  CONSTRAINT "export_job_account_rules_region_scope_valid"
    CHECK (((region_scope IS NULL) OR (region_scope = ANY (ARRAY['domestic'::text, 'eu_other'::text, 'third_country'::text, 'countries'::text])))),
  CONSTRAINT "export_job_account_rules_tax_code_valid" CHECK (((external_tax_code IS NULL) OR (btrim(external_tax_code) <> ''::text))),
  CONSTRAINT "export_job_account_rules_validity_valid" CHECK (((valid_from IS NULL) OR (valid_to IS NULL) OR (valid_from < valid_to))),
  CONSTRAINT "export_job_account_rules_owner_id_fkey" FOREIGN KEY (owner_id) REFERENCES auth.users(id) ON DELETE CASCADE,
  CONSTRAINT "export_job_account_rules_job_fk" FOREIGN KEY (job_id, owner_id) REFERENCES public.export_jobs(id, owner_id) ON DELETE CASCADE
);

ALTER TABLE "public"."export_job_account_rules"
  ENABLE ROW LEVEL SECURITY;

CREATE INDEX export_job_account_rules_owner_idx ON public.export_job_account_rules USING btree (owner_id, expires_at);

CREATE POLICY "export_job_account_rules_delete" ON "public"."export_job_account_rules"
  FOR DELETE
  TO "authenticated"
  USING ((owner_id = ( SELECT auth.uid() AS uid)));

CREATE POLICY "export_job_account_rules_insert" ON "public"."export_job_account_rules"
  FOR INSERT
  TO "authenticated"
  WITH CHECK ((owner_id = ( SELECT auth.uid() AS uid)));

CREATE POLICY "export_job_account_rules_select" ON "public"."export_job_account_rules"
  FOR SELECT
  TO "authenticated"
  USING (((owner_id = ( SELECT auth.uid() AS uid)) AND ((expires_at > now()) OR ( SELECT public.include_expired() AS include_expired))));

CREATE POLICY "export_job_account_rules_update" ON "public"."export_job_account_rules"
  FOR UPDATE
  TO "authenticated"
  USING (((owner_id = ( SELECT auth.uid() AS uid)) AND (expires_at > now())))
  WITH CHECK ((owner_id = ( SELECT auth.uid() AS uid)));

COMMENT ON TABLE "public"."export_job_account_rules" IS 'category: expiring. An export job''s account rules: each side of each journal entry takes the first rule (lowest rule_index) whose conditions match. expires_at follows the job''s creation.';

REVOKE ALL ON TABLE "public"."export_job_account_rules" FROM "authenticated";

GRANT DELETE, INSERT, SELECT, UPDATE ON TABLE "public"."export_job_account_rules" TO "authenticated";

REVOKE ALL ON TABLE "public"."export_job_account_rules" FROM "anon";
