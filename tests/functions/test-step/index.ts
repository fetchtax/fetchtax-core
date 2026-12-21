// test-step: test-only (ground rules 2.3, 8.4), never deployed. Runs one step
// of the engine on its own, so the e2e tests can check a single sync, journal
// or ZIP step that export-run otherwise runs as part of an export:
//
//   POST /functions/v1/test-step/<step>   with the step's inputs as the body
//
// scripts/e2e.sh copies this directory to supabase/functions/test-step for the
// run and removes it afterwards; the imports are relative to that place.
// The request is handled as if it had been made to /functions/v1/<step>, so
// the request log records the step's name.

import { type Budget, type Ctx, type Handler, handle, type Input, json, optStr } from "../_shared/engine.ts";
import { journalAddExchangeRates, journalBuildRun } from "../_shared/journal.ts";
import { syncPaypalTransactions } from "../_shared/sync/paypal.ts";
import {
  syncShopifyBalanceTransactions,
  syncShopifyOrders,
  syncShopifyOrderTransactions,
} from "../_shared/sync/shopify.ts";
import {
  syncStripeBalanceTransactions,
  syncStripeCreditNotes,
  syncStripeDetails,
  syncStripeInvoicePayments,
  syncStripeInvoices,
  syncStripeVoidedInvoices,
} from "../_shared/sync/stripe.ts";
import { zipBuildJob, zipCreateJob } from "../_shared/zip/build.ts";

const SYNC: Budget = { setting: "SYNC_TIME_BUDGET_MS", defaultMs: 25_000 };
const JOURNAL: Budget = { setting: "JOURNAL_TIME_BUDGET_MS", defaultMs: 25_000 };

/** Creates a journal run on its own; in an export, export_job_create does this. */
const journalCreateRun = async (ctx: Ctx, input: Input) =>
  await ctx.api.rpc("journal_run_create", {
    p_period_start: input.period_start ?? null,
    p_period_end: input.period_end ?? null,
    p_connection_ids: input.connection_ids ?? null,
    p_base_currency: optStr(input, "base_currency"),
  });

const STEPS: Record<string, [Handler, Budget?]> = {
  "journal-create-run": [journalCreateRun],
  "journal-build-run": [journalBuildRun, JOURNAL],
  "journal-add-exchange-rates": [journalAddExchangeRates],
  "sync-paypal-transactions": [syncPaypalTransactions, SYNC],
  "sync-shopify-balance-transactions": [syncShopifyBalanceTransactions, SYNC],
  "sync-shopify-order-transactions": [syncShopifyOrderTransactions, SYNC],
  "sync-shopify-orders": [syncShopifyOrders, SYNC],
  "sync-stripe-balance-transactions": [syncStripeBalanceTransactions, SYNC],
  "sync-stripe-credit-notes": [syncStripeCreditNotes, SYNC],
  "sync-stripe-details": [syncStripeDetails, SYNC],
  "sync-stripe-invoice-payments": [syncStripeInvoicePayments, SYNC],
  "sync-stripe-invoices": [syncStripeInvoices, SYNC],
  "sync-stripe-voided-invoices": [syncStripeVoidedInvoices, SYNC],
  "zip-build-job": [zipBuildJob],
  "zip-create-job": [zipCreateJob],
};

Deno.serve((req) => {
  const url = new URL(req.url);
  const segments = url.pathname.split("/").filter(Boolean);
  const step = segments[segments.indexOf("test-step") + 1] ?? "";
  const entry = STEPS[step];
  if (!entry) return json({ code: "unknown_step", message: `no step ${step}` }, 404);
  url.pathname = `/functions/v1/${step}`;
  return handle(entry[0], new Request(url, req), Deno.env, entry[1]);
});
