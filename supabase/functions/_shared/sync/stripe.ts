// The Stripe syncs (docs/adapters/stripe.md): five list syncs over a period
// and the details sync, which completes what they stored. Each request is
// signed by the Stripe adapter's module; this code never sees a key.

import { stripe } from "../sources/stripe.ts";
import { type Ctx, EngineError, type Input, prefixSetting, timeLeft } from "../engine.ts";
import {
  connectionOf,
  fetchPublic,
  markCovered,
  pendingRanges,
  type Range,
  sourceJson,
  type Sync,
  type SyncResult,
} from "./common.ts";

type StripeList = { data?: Array<{ id: string; created: number }>; has_more?: boolean };

/** A list page holds its data; anything else is one object. */
const listRecords = { inspect: (page: StripeList) => ({ records: page.data?.length ?? 0 }) };
const oneRecord = { inspect: () => ({ records: 1 }) };

type ListSpec = {
  /** sync_coverage entity, also returned as `entity`. */
  entity: string;
  path: string;
  table: string;
  expand?: string[];
  /**
   * Void invoices: every invoice created from four years before the period
   * that is void now, checked as one piece per pending range and recorded
   * only after its last page, paging with Stripe's cursor.
   */
  voided?: boolean;
};

const FOUR_YEARS_S = 4 * 365 * 86400;

/**
 * One page of up to 100 objects at a time over each pending range. Stripe
 * lists newest first: after each page, the time from the page's oldest second
 * to the end of what is already recorded is marked synchronised, and the next
 * page asks only for older objects, so an interrupted sync repeats at most
 * one page. If a whole page shares one second, it pages on with Stripe's
 * cursor instead. Pages are upserted, so a page stored twice changes nothing.
 */
function listSync(spec: ListSpec): Sync {
  return async (ctx: Ctx, input: Input): Promise<SyncResult> => {
    const connectionId = connectionOf(input);
    const ranges = await pendingRanges(ctx, connectionId, spec.entity, input.period_start, input.period_end, 0);
    let rows = 0;
    let i = 0;
    // Per range: lt is Stripe's created[lt] (seconds), coveredFrom the start
    // of what is already recorded, startingAfter the cursor.
    let lt = 0;
    let coveredFrom = "";
    let startingAfter: string | null = null;
    const begin = (r: Range | undefined) => {
      if (!r) return;
      lt = Math.ceil(Date.parse(r.range_end) / 1000);
      coveredFrom = r.range_end;
      startingAfter = null;
    };
    begin(ranges[0]);

    while (i < ranges.length) {
      const range = ranges[i];
      const gte = Math.ceil(Date.parse(range.range_start) / 1000);
      const query: Record<string, unknown> = spec.voided
        ? { status: "void", "created[gte]": gte - FOUR_YEARS_S, "created[lt]": lt }
        : { "created[gte]": gte, "created[lt]": lt };
      if (spec.expand) query["expand[]"] = spec.expand;
      query.limit = 100;
      if (startingAfter) query.starting_after = startingAfter;
      const page = await sourceJson<StripeList>(stripe, ctx, connectionId, { method: "GET", path: spec.path, query }, listRecords);
      const data = page.data ?? [];
      await ctx.api.upsert(spec.table, "connection_id,stripe_id", data.map((d) => ({ connection_id: connectionId, data: d })));
      rows += data.length;

      let mark: Range | null = null;
      if (page.has_more && data.length > 0) {
        const oldest = Math.min(...data.map((o) => o.created));
        if (!spec.voided && oldest + 1 < lt) {
          // Objects sharing the oldest second are read again (upserted, harmless).
          const from = new Date((oldest + 1) * 1000).toISOString();
          mark = { range_start: from, range_end: coveredFrom };
          coveredFrom = from;
          lt = oldest + 1;
          startingAfter = null;
        } else {
          startingAfter = data[data.length - 1].id;
        }
      } else {
        mark = { range_start: range.range_start, range_end: spec.voided ? range.range_end : coveredFrom };
        i++;
        begin(ranges[i]);
      }
      if (mark) await markCovered(ctx, connectionId, spec.entity, mark);
      if (!timeLeft(ctx)) break;
    }
    return { connection_id: connectionId, entity: spec.entity, done: i >= ranges.length, rows_written: rows };
  };
}

export const syncStripeInvoices = listSync({
  entity: "stripe_invoices",
  path: "/v1/invoices",
  table: "stripe_invoices",
  expand: ["data.shipping_cost.taxes"],
});

export const syncStripeVoidedInvoices = listSync({
  entity: "stripe_invoices_voided",
  path: "/v1/invoices",
  table: "stripe_invoices",
  expand: ["data.shipping_cost.taxes"],
  voided: true,
});

export const syncStripeCreditNotes = listSync({
  entity: "stripe_credit_notes",
  path: "/v1/credit_notes",
  table: "stripe_credit_notes",
  expand: ["data.shipping_cost.taxes"],
});

export const syncStripeInvoicePayments = listSync({
  entity: "stripe_invoice_payments",
  path: "/v1/invoice_payments",
  table: "stripe_invoice_payments",
});

export const syncStripeBalanceTransactions = listSync({
  entity: "stripe_balance_transactions",
  path: "/v1/balance_transactions",
  table: "stripe_balance_transactions",
  expand: ["data.source"],
});

type Work = {
  kind: "object" | "lines" | "pdf" | null;
  stripe_id: string;
  path: string;
  target_table: string;
  starting_after: string | null;
  url: string | null;
  storage_path: string | null;
};

/**
 * Completes what the list syncs stored, one piece of work at a time, as
 * stripe_sync_next_work hands it out: referenced objects that aren't stored
 * yet, line items Stripe cut off after ten, and invoice PDFs.
 */
export const syncStripeDetails: Sync = async (ctx, input) => {
  const connectionId = connectionOf(input);
  const pdfPrefix = prefixSetting(ctx.env, "STRIPE_PDF_URL_PREFIX", "https://pay.stripe.com/");
  for (;;) {
    const [work] = await ctx.api.rpc<Work[]>("stripe_sync_next_work", { p_connection_id: connectionId, p_limit: 1 });
    if (!work?.kind) return { connection_id: connectionId, done: true };

    if (work.kind === "object") {
      const query = work.target_table === "stripe_invoices" ? { "expand[]": ["shipping_cost.taxes"] } : {};
      const object = await sourceJson(stripe, ctx, connectionId, { method: "GET", path: work.path, query }, oneRecord);
      await ctx.api.upsert(work.target_table, "connection_id,stripe_id", [{ connection_id: connectionId, data: object }]);
    } else if (work.kind === "lines") {
      const query: Record<string, unknown> = { limit: 100 };
      if (work.starting_after) query.starting_after = work.starting_after;
      const page = await sourceJson<StripeList>(stripe, ctx, connectionId, { method: "GET", path: work.path, query }, listRecords);
      await ctx.api.rpc("stripe_append_lines", {
        p_connection_id: connectionId,
        p_target_table: work.target_table,
        p_stripe_id: work.stripe_id,
        p_lines: page.data ?? [],
        p_has_more: page.has_more === true,
      });
    } else {
      // The invoice's public PDF link, fetched directly (ground rules 2.13).
      // Only Stripe's own links: the link comes from data the user can
      // write, so anything else could point the download anywhere.
      if (typeof work.url !== "string" || !work.url.startsWith(pdfPrefix)) {
        throw new EngineError("pdf_link_refused", 422, `invoice_pdf link of ${work.stripe_id} does not start with ${pdfPrefix}`);
      }
      const pdf = await fetchPublic(ctx, work.url, { redirect: "follow" }, `the invoice PDF of ${work.stripe_id}`, {
        source: stripe.source,
        connectionId,
      });
      await ctx.api.upload("stripe-invoice-pdfs", String(work.storage_path), await pdf.arrayBuffer(), "application/pdf");
      await ctx.api.update(
        "stripe_invoices",
        `connection_id=eq.${connectionId}&stripe_id=eq.${encodeURIComponent(work.stripe_id)}`,
        { pdf_path: work.storage_path },
      );
    }
    if (!timeLeft(ctx)) return { connection_id: connectionId, done: false };
  }
};

