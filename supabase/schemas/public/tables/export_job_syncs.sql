CREATE TABLE "public"."export_job_syncs" (
  "job_id"        uuid                     NOT NULL,
  "position"      integer                  NOT NULL,
  "owner_id"      uuid                     NOT NULL DEFAULT auth.uid(),
  "connection_id" uuid                     NOT NULL,
  "workflow"      text                     NOT NULL,
  "period_start"  timestamp with time zone,
  "period_end"    timestamp with time zone,
  "done"          boolean                  NOT NULL DEFAULT false,
  "expires_at"    timestamp with time zone NOT NULL,
  CONSTRAINT "export_job_syncs_period_valid" CHECK (((period_start IS NULL) = (period_end IS NULL))),
  CONSTRAINT "export_job_syncs_pkey" PRIMARY KEY (job_id, "position"),
  CONSTRAINT "export_job_syncs_workflow_valid"
    CHECK
    ((workflow = ANY (ARRAY['stripe_invoices'::text, 'stripe_voided_invoices'::text, 'stripe_credit_notes'::text, 'stripe_invoice_payments'::text,
    'stripe_balance_transactions'::text,
    'stripe_details'::text, 'shopify_orders'::text, 'shopify_balance_transactions'::text, 'shopify_order_transactions'::text, 'paypal_transactions'::text]))),
  CONSTRAINT "export_job_syncs_connection_fk" FOREIGN KEY (connection_id, owner_id) REFERENCES public.connections(id, owner_id) ON DELETE CASCADE,
  CONSTRAINT "export_job_syncs_owner_id_fkey" FOREIGN KEY (owner_id) REFERENCES auth.users(id) ON DELETE CASCADE,
  CONSTRAINT "export_job_syncs_job_fk" FOREIGN KEY (job_id, owner_id) REFERENCES public.export_jobs(id, owner_id) ON DELETE CASCADE
);

ALTER TABLE "public"."export_job_syncs"
  ENABLE ROW LEVEL SECURITY;

CREATE INDEX export_job_syncs_connection_idx ON public.export_job_syncs USING btree (connection_id);

CREATE INDEX export_job_syncs_owner_idx ON public.export_job_syncs USING btree (owner_id, expires_at);

CREATE POLICY "export_job_syncs_delete" ON "public"."export_job_syncs"
  FOR DELETE
  TO "authenticated"
  USING ((owner_id = ( SELECT auth.uid() AS uid)));

CREATE POLICY "export_job_syncs_insert" ON "public"."export_job_syncs"
  FOR INSERT
  TO "authenticated"
  WITH CHECK ((owner_id = ( SELECT auth.uid() AS uid)));

CREATE POLICY "export_job_syncs_select" ON "public"."export_job_syncs"
  FOR SELECT
  TO "authenticated"
  USING (((owner_id = ( SELECT auth.uid() AS uid)) AND ((expires_at > now()) OR ( SELECT public.include_expired() AS include_expired))));

CREATE POLICY "export_job_syncs_update" ON "public"."export_job_syncs"
  FOR UPDATE
  TO "authenticated"
  USING (((owner_id = ( SELECT auth.uid() AS uid)) AND (expires_at > now())))
  WITH CHECK ((owner_id = ( SELECT auth.uid() AS uid)));

COMMENT ON TABLE "public"."export_job_syncs" IS 'category: expiring. The sync workflows an export job runs before building its journal, in order. expires_at follows the job''s creation.';

REVOKE ALL ON TABLE "public"."export_job_syncs" FROM "authenticated";

GRANT DELETE, INSERT, SELECT, UPDATE ON TABLE "public"."export_job_syncs" TO "authenticated";

REVOKE ALL ON TABLE "public"."export_job_syncs" FROM "anon";
