// The DATEV EXTF export's entry points (docs/export.md):
//
//   export-create-job  { period_start, period_end, connection_ids, datev, account_rules, base_currency? }
//   export-run         { export_job_id }
//                      -> the job with done and retry_after_seconds; call again
//                         until done, after waiting retry_after_seconds

import { type Ctx, EngineError, type Input, str, timeLeft } from "./engine.ts";
import { journalAddExchangeRates, journalBuildRun } from "./journal.ts";
import type { Sync, SyncResult } from "./sync/common.ts";
import { syncPaypalTransactions } from "./sync/paypal.ts";
import {
  syncShopifyBalanceTransactions,
  syncShopifyOrders,
  syncShopifyOrderTransactions,
} from "./sync/shopify.ts";
import {
  syncStripeBalanceTransactions,
  syncStripeCreditNotes,
  syncStripeDetails,
  syncStripeInvoicePayments,
  syncStripeInvoices,
  syncStripeVoidedInvoices,
} from "./sync/stripe.ts";
import { zipBuildJob, zipCreateJob } from "./zip/build.ts";

/** Creates an export job with its journal run, the syncs it needs and its account rules. Nothing runs yet. */
export async function exportCreateJob(ctx: Ctx, input: Input): Promise<unknown> {
  return await ctx.api.rpc("export_job_create", {
    p_period_start: input.period_start ?? null,
    p_period_end: input.period_end ?? null,
    p_connection_ids: input.connection_ids ?? null,
    p_datev: input.datev ?? null,
    p_account_rules: input.account_rules ?? null,
    p_base_currency: typeof input.base_currency === "string" && input.base_currency ? input.base_currency : "EUR",
  });
}

/** The syncs a job can dispatch, by the name export_job_next_step gives them. */
const SYNCS: Record<string, Sync> = {
  stripe_invoices: syncStripeInvoices,
  stripe_voided_invoices: syncStripeVoidedInvoices,
  stripe_credit_notes: syncStripeCreditNotes,
  stripe_invoice_payments: syncStripeInvoicePayments,
  stripe_balance_transactions: syncStripeBalanceTransactions,
  stripe_details: syncStripeDetails,
  shopify_orders: syncShopifyOrders,
  shopify_balance_transactions: syncShopifyBalanceTransactions,
  shopify_order_transactions: syncShopifyOrderTransactions,
  paypal_transactions: syncPaypalTransactions,
};

type NextStep = {
  step: string;
  position?: number;
  workflow?: string;
  connection_id?: string;
  period_start?: string;
  period_end?: string;
  journal_run_id?: string;
  file_name?: string;
  files?: unknown;
  zip_file_name?: string;
  zip_job_id?: string;
  package_index?: number;
  summary?: Record<string, unknown>;
};

type RenderedFile = { file_name: string; bucket: string; path: string; content_type: string; text: string };
type RenderedXml = { package_index: number; bucket: string; path: string; content_type: string; text: string };

/**
 * Runs an export job one recorded step at a time, so any request continues
 * where the last one stopped (ground rules 2.7). export_job_next_step names
 * the step: sync, build_journal, exchange_rates, map_accounts, plan_files,
 * plan_documents, write_file, write_package_xml, package_zip_create,
 * package_zip_build, zip_create or zip_build. It starts new steps until the time
 * budget has passed, then returns the job. A sync that waits for its data
 * source ends the request early and says when to call again. A ZIP build step
 * ends it too, because one such step may use most of a request's CPU time.
 */
export async function exportRun(ctx: Ctx, input: Input): Promise<Record<string, unknown>> {
  const jobId = str(input, "export_job_id");
  let retry = 0;
  for (;;) {
    const next = await ctx.api.rpc<NextStep>("export_job_next_step", { p_job_id: jobId });
    let stop = false;
    switch (next.step) {
      case "sync": {
        const sync = SYNCS[String(next.workflow)];
        if (!sync) throw new EngineError("unknown_sync", 500, `export_job_next_step named an unknown sync: ${next.workflow}`);
        const result: SyncResult = await sync(ctx, {
          connection_id: next.connection_id,
          period_start: next.period_start,
          period_end: next.period_end,
        });
        await ctx.api.rpc("export_job_sync_done", { p_job_id: jobId, p_position: next.position, p_done: result.done === true });
        retry = Number(result.retry_after_seconds ?? 0);
        stop = retry > 0;
        break;
      }
      case "build_journal":
        await journalBuildRun(ctx, { journal_run_id: next.journal_run_id });
        break;
      case "exchange_rates":
        await journalAddExchangeRates(ctx, { journal_run_id: next.journal_run_id });
        await ctx.api.rpc("export_job_rates_done", { p_job_id: jobId });
        break;
      case "map_accounts":
        await ctx.api.rpc("export_job_map_accounts", { p_job_id: jobId });
        break;
      case "plan_files":
        await ctx.api.rpc("export_job_plan_files", { p_job_id: jobId });
        break;
      case "plan_documents":
        await ctx.api.rpc("export_job_plan_documents", { p_job_id: jobId });
        break;
      case "write_file": {
        const file = await ctx.api.rpc<RenderedFile>("export_job_render_file", { p_job_id: jobId, p_file_name: next.file_name });
        await ctx.api.upload(file.bucket, file.path, file.text, file.content_type);
        await ctx.api.rpc("export_job_file_stored", { p_job_id: jobId, p_file_name: file.file_name });
        break;
      }
      case "write_package_xml": {
        const xml = await ctx.api.rpc<RenderedXml>("export_job_render_package_xml", {
          p_job_id: jobId,
          p_package_index: next.package_index,
        });
        await ctx.api.upload(xml.bucket, xml.path, xml.text, xml.content_type);
        await ctx.api.rpc("export_job_package_xml_stored", { p_job_id: jobId, p_package_index: xml.package_index });
        break;
      }
      case "package_zip_create": {
        const zip = await zipCreateJob(ctx, { files: next.files, file_name: next.zip_file_name });
        await ctx.api.rpc("export_job_package_zip_created", {
          p_job_id: jobId,
          p_package_index: next.package_index,
          p_zip_job_id: zip.job_id,
        });
        break;
      }
      case "zip_create": {
        const zip = await zipCreateJob(ctx, { files: next.files, file_name: next.zip_file_name });
        await ctx.api.rpc("export_job_zip_created", { p_job_id: jobId, p_zip_job_id: zip.job_id });
        break;
      }
      case "package_zip_build":
      case "zip_build":
        await zipBuildJob(ctx, { job_id: next.zip_job_id });
        stop = true;
        break;
      default:
        return { ...next.summary, retry_after_seconds: 0 };
    }
    if (stop || !timeLeft(ctx)) break;
  }
  const summary = await ctx.api.rpc<Record<string, unknown>>("export_job_summary", { p_job_id: jobId });
  return { ...summary, retry_after_seconds: retry };
}
