CREATE TABLE "public"."exchange_rates" (
  "owner_id"       uuid                     NOT NULL DEFAULT auth.uid(),
  "base_currency"  text                     NOT NULL,
  "quote_currency" text                     NOT NULL,
  "rate_date"      date                     NOT NULL,
  "rate"           numeric                  NOT NULL,
  "source"         text                     NOT NULL,
  "fetched_at"     timestamp with time zone NOT NULL DEFAULT now(),
  CONSTRAINT "exchange_rates_base_currency_valid" CHECK ((base_currency ~ '^[A-Z]{3}$'::text)),
  CONSTRAINT "exchange_rates_currencies_differ" CHECK ((base_currency <> quote_currency)),
  CONSTRAINT "exchange_rates_quote_currency_valid" CHECK ((quote_currency ~ '^[A-Z]{3}$'::text)),
  CONSTRAINT "exchange_rates_rate_valid" CHECK ((rate > (0)::numeric)),
  CONSTRAINT "exchange_rates_source_valid" CHECK ((source = ANY (ARRAY['ecb'::text, 'frankfurter_dev'::text]))),
  CONSTRAINT "exchange_rates_owner_id_fkey" FOREIGN KEY (owner_id) REFERENCES auth.users(id) ON DELETE CASCADE,
  CONSTRAINT "exchange_rates_pkey" PRIMARY KEY (owner_id, base_currency, quote_currency, rate_date)
);

ALTER TABLE "public"."exchange_rates"
  ENABLE ROW LEVEL SECURITY;

CREATE POLICY "exchange_rates_delete" ON "public"."exchange_rates"
  FOR DELETE
  TO "authenticated"
  USING ((owner_id = ( SELECT auth.uid() AS uid)));

CREATE POLICY "exchange_rates_insert" ON "public"."exchange_rates"
  FOR INSERT
  TO "authenticated"
  WITH CHECK ((owner_id = ( SELECT auth.uid() AS uid)));

CREATE POLICY "exchange_rates_select" ON "public"."exchange_rates"
  FOR SELECT
  TO "authenticated"
  USING ((owner_id = ( SELECT auth.uid() AS uid)));

CREATE POLICY "exchange_rates_update" ON "public"."exchange_rates"
  FOR UPDATE
  TO "authenticated"
  USING ((owner_id = ( SELECT auth.uid() AS uid)))
  WITH CHECK ((owner_id = ( SELECT auth.uid() AS uid)));

COMMENT ON TABLE "public"."exchange_rates" IS 'category: persistent. Daily reference rates fetched for journal runs, cached per user: rate is base currency units per one quote currency unit on rate_date.';

REVOKE ALL ON TABLE "public"."exchange_rates" FROM "authenticated";

GRANT DELETE, INSERT, SELECT, UPDATE ON TABLE "public"."exchange_rates" TO "authenticated";

REVOKE ALL ON TABLE "public"."exchange_rates" FROM "anon";
