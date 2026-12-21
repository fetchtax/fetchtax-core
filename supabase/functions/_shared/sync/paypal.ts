// The PayPal sync (docs/adapters/paypal.md): the transactions of a period,
// through Transaction Search. Every request is signed by the PayPal adapter's
// module; this code never sees a key or token.

import { paypal } from "../sources/paypal.ts";
import { timeLeft } from "../engine.ts";
import { connectionOf, type Expected, markCovered, pendingRanges, type Range, sourceJson, type Sync } from "./common.ts";

const ENTITY = "paypal_transactions";
/** The longest period Transaction Search accepts: 31 days. */
const MAX_HOURS = 744;

/** PayPal's date format: whole seconds with an explicit offset. */
const paypalDate = (ms: number) => new Date(ms).toISOString().replace(/\.\d+Z$/, "+0000");

type SearchPage = {
  transaction_details?: unknown[];
  total_pages?: number;
  last_refreshed_datetime?: string;
};

/**
 * Transaction Search answers 404 with the name INVALID_REQUEST ("Data for the
 * given start date is not available.") when it holds no data for the start
 * date, for example before the account's data begins. That is a valid answer
 * with no transactions, not a failure; any other 404 (RESOURCE_NOT_FOUND)
 * still is.
 */
/** The request log counts a page's transactions. */
const pageRecords = (page: SearchPage) => ({ records: page.transaction_details?.length ?? 0 });

export const noData: Expected<SearchPage> = (status, body) =>
  status === 404 && body.name === "INVALID_REQUEST" ? { transaction_details: [], total_pages: 1 } : undefined;

/**
 * The connection's transactions of the period, in pieces of 31 days, one page
 * of up to 500 at a time. PayPal pages only by number, so a piece cut off by
 * the time budget starts again: a piece with more than two pages is cut into
 * as many smaller pieces as it has pages. A piece counts as synchronised only
 * after its last page is stored. PayPal makes transactions searchable with a
 * delay of about three hours, so the period is cut at its
 * last_refreshed_datetime, and synced_until says where.
 */
export const syncPaypalTransactions: Sync = async (ctx, input) => {
  const connectionId = connectionOf(input);
  const now = Date.now();
  // The refresh point lags about three hours, and a start date after it gets
  // the no-data answer, which carries no refresh point: start a day back.
  const refresh = await sourceJson<SearchPage>(paypal, ctx, connectionId, {
    method: "GET",
    path: "/v1/reporting/transactions",
    query: { start_date: paypalDate(now - 86_400_000), end_date: paypalDate(now), fields: "transaction_info", page_size: 1 },
  }, { inspect: pageRecords });

  // An invalid period goes to sync_pending_ranges unchanged, so Supabase
  // rejects it with its own error (ground rules 2.11).
  const refreshed = Date.parse(String(refresh.last_refreshed_datetime ?? ""));
  const start = Date.parse(String(input.period_start ?? ""));
  const end = Date.parse(String(input.period_end ?? ""));
  let pEnd = input.period_end;
  if (Number.isFinite(start) && Number.isFinite(end) && Number.isFinite(refreshed) && start <= end && refreshed < end) {
    pEnd = new Date(Math.max(start, refreshed)).toISOString();
  }
  let ranges = await pendingRanges(ctx, connectionId, ENTITY, input.period_start, pEnd, MAX_HOURS);

  let rows = 0;
  let i = 0;
  let page = 1;
  while (i < ranges.length) {
    const range = ranges[i];
    const from = Date.parse(range.range_start);
    const to = Date.parse(range.range_end);
    const res = await sourceJson<SearchPage>(paypal, ctx, connectionId, {
      method: "GET",
      path: "/v1/reporting/transactions",
      query: {
        start_date: paypalDate(from),
        end_date: paypalDate(to - 1000),
        fields: "all",
        balance_affecting_records_only: "Y",
        page_size: 500,
        page,
      },
    }, { expected: noData, inspect: pageRecords });
    const details = res.transaction_details ?? [];
    await ctx.api.upsert(
      ENTITY,
      "connection_id,transaction_id,event_code",
      details.map((d) => ({ connection_id: connectionId, data: d })),
    );
    const total = Number(res.total_pages ?? 1);
    let mark: Range | null = null;
    if (page === 1 && total > 2 && to - from >= 120_000) {
      // A busy piece: cut it into as many pieces as it has pages (at least a
      // minute each), so each takes about one page and is marked on its own.
      // This page is stored again with its smaller piece.
      const parts = Math.min(total, Math.floor((to - from) / 60_000));
      const step = Math.ceil((to - from) / parts / 1000) * 1000;
      const pieces: Range[] = [];
      for (let t = from; t < to; t += step) {
        pieces.push({ range_start: new Date(t).toISOString(), range_end: new Date(Math.min(t + step, to)).toISOString() });
      }
      ranges = [...ranges.slice(0, i), ...pieces, ...ranges.slice(i + 1)];
    } else {
      rows += details.length;
      if (page < total) {
        page++;
      } else {
        mark = range;
        i++;
        page = 1;
      }
    }
    if (mark) await markCovered(ctx, connectionId, ENTITY, mark);
    if (!timeLeft(ctx)) break;
  }
  return {
    connection_id: connectionId,
    entity: ENTITY,
    done: i >= ranges.length,
    rows_written: rows,
    synced_until: new Date(String(pEnd)).toISOString(),
  };
};
