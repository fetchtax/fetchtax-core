CREATE TABLE "public"."eu_member_states" (
  "country_code" text NOT NULL,
  "valid_from"   date NOT NULL,
  "valid_to"     date,
  CONSTRAINT "eu_member_states_country_code_valid" CHECK ((country_code ~ '^[A-Z]{2}$'::text)),
  CONSTRAINT "eu_member_states_pkey" PRIMARY KEY (country_code),
  CONSTRAINT "eu_member_states_validity_valid" CHECK (((valid_to IS NULL) OR (valid_to > valid_from)))
);

ALTER TABLE "public"."eu_member_states"
  ENABLE ROW LEVEL SECURITY;

CREATE POLICY "eu_member_states_select" ON "public"."eu_member_states"
  FOR SELECT
  TO "authenticated"
  USING (true);

COMMENT ON TABLE "public"."eu_member_states" IS 'category: reference. EU member states by ISO 3166 code (GR for Greece), for the region conditions of account rules. valid_from inclusive, valid_to exclusive: the United Kingdom left the EU VAT area on 2021-01-01.';

REVOKE ALL ON TABLE "public"."eu_member_states" FROM "authenticated";

GRANT SELECT ON TABLE "public"."eu_member_states" TO "authenticated";

REVOKE ALL ON TABLE "public"."eu_member_states" FROM "anon";
