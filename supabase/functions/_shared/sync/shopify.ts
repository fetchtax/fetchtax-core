// The Shopify syncs (docs/adapters/shopify.md): orders through bulk
// operations, Shopify Payments balance transactions, and the order
// transactions those refer to. Every GraphQL request is signed by the Shopify
// adapter's module; this code never sees a key or token.

import { GRAPHQL_PATH, shopify } from "../sources/shopify.ts";
import { type Ctx, EngineError, prefixSetting, sleep, timeLeft } from "../engine.ts";
import { connectionOf, fetchPublic, markCovered, pendingRanges, type Range, sourceJson, type Sync } from "./common.ts";

type GraphqlResponse = { data?: Record<string, unknown> | null; errors?: unknown };

const THROTTLE_WAIT_MS = 2000;
const THROTTLE_ATTEMPTS = 10;

/**
 * One GraphQL request. Shopify answers GraphQL errors with status 200:
 * throttling is waited out, any other error fails the request. `records`
 * counts the records of the answer for the request log.
 */
export async function graphql(
  ctx: Ctx,
  connectionId: string,
  query: string,
  variables: Record<string, unknown>,
  records?: (r: GraphqlResponse) => number,
): Promise<GraphqlResponse> {
  for (let attempt = 1;; attempt++) {
    const r = await sourceJson<GraphqlResponse>(shopify, ctx, connectionId, {
      method: "POST",
      path: GRAPHQL_PATH,
      body: { query, variables },
    }, {
      inspect: (r) => {
        const errors = graphqlErrors(r);
        if (errors.length === 0) return { records: records?.(r) };
        const throttled = errors.every((e) => e?.extensions?.code === "THROTTLED");
        return {
          error: {
            code: throttled ? "THROTTLED" : "graphql_error",
            message: errorMessage(errors),
            retry: throttled && attempt < THROTTLE_ATTEMPTS,
          },
        };
      },
    });
    const errors = graphqlErrors(r);
    if (errors.length === 0) return r;
    const throttled = errors.every((e) => e?.extensions?.code === "THROTTLED");
    if (!throttled || attempt >= THROTTLE_ATTEMPTS) {
      throw new EngineError(throttled ? "THROTTLED" : "graphql_error", 502, `Shopify GraphQL error: ${errorMessage(errors)}`);
    }
    await sleep(THROTTLE_WAIT_MS);
  }
}

type GraphqlError = { message?: string; extensions?: { code?: string } } | null;

const graphqlErrors = (r: GraphqlResponse): GraphqlError[] =>
  (Array.isArray(r.errors) ? r.errors : r.errors ? [{ message: String(r.errors) }] : []) as GraphqlError[];

const errorMessage = (errors: GraphqlError[]) =>
  errors.map((e) => (e && e.message) || JSON.stringify(e)).join("; ").slice(0, 1000);

// --------------------------------------------------------------- shop --

const SHOP = "query Shop { shop { id name myshopifyDomain plan { partnerDevelopment publicDisplayName shopifyPlus } } }";

/**
 * Stores the shop with its plan in shopify_shops: whether it is a development
 * store decides whether the normaliser keeps test orders and test payments.
 * Read again whenever an orders sync finishes, so a store that leaves
 * development counts as live from its next export on.
 */
async function storeShop(ctx: Ctx, connectionId: string): Promise<void> {
  const r = await graphql(ctx, connectionId, SHOP, {}, (r) => (r.data?.shop ? 1 : 0));
  await ctx.api.upsert("shopify_shops", "connection_id", [
    { connection_id: connectionId, data: r.data?.shop, synced_at: new Date().toISOString() },
  ]);
}

// ------------------------------------------------------------- orders --

const SUBMIT =
  "mutation RunOrders($query: String!) { bulkOperationRunQuery(query: $query) { bulkOperation { id status } userErrors { field message } } }";
const CHECK =
  "query Operation($id: ID!) { node(id: $id) { ... on BulkOperation { id status errorCode objectCount fileSize url } } }";

const PIECE_BYTES = 1_048_576;
/** Waits up to this long are waited out inside the request. */
const WAIT_HERE_SECONDS = 10;

type OrdersStep = {
  step: "submit" | "check" | "load" | "wait" | "done";
  query?: string;
  range_start?: string;
  range_end?: string;
  operation_id?: string;
  url?: string;
  offset?: number;
  file_size?: number;
  retry_after_seconds?: number;
};

/**
 * Orders updated from period_start up to now, with their sales agreements,
 * sales and tax lines, through bulk operations, in recorded steps that
 * shopify_orders_next_step names (submit, check, load, wait, done); at done,
 * the shop itself (storeShop).
 */
export const syncShopifyOrders: Sync = async (ctx, input) => {
  const connectionId = connectionOf(input);
  const filePrefix = prefixSetting(ctx.env, "SHOPIFY_BULK_URL_PREFIX", "https://storage.googleapis.com/");
  let rows = 0;
  const result = (done: boolean, retry = 0) => ({
    connection_id: connectionId,
    entity: "shopify_orders",
    done,
    rows_written: rows,
    // A bulk operation that has run for long is checked less often: wait this
    // long before calling again (0: call again right away).
    retry_after_seconds: retry,
  });
  for (;;) {
    const next = await ctx.api.rpc<OrdersStep>("shopify_orders_next_step", {
      p_connection_id: connectionId,
      p_start: input.period_start ?? null,
      p_end: input.period_end ?? null,
    });
    switch (next.step) {
      case "submit": {
        const response = await graphql(ctx, connectionId, SUBMIT, { query: next.query });
        await ctx.api.rpc("shopify_bulk_operation_submitted", {
          p_connection_id: connectionId,
          p_range_start: next.range_start,
          p_range_end: next.range_end,
          p_query: next.query,
          p_response: response,
        });
        break;
      }
      case "check": {
        const response = await graphql(ctx, connectionId, CHECK, { id: next.operation_id });
        await ctx.api.rpc("shopify_bulk_operation_checked", {
          p_connection_id: connectionId,
          p_operation_id: next.operation_id,
          p_response: response,
        });
        break;
      }
      case "load":
        rows += await loadPiece(ctx, connectionId, next, filePrefix);
        break;
      case "wait": {
        const seconds = Number(next.retry_after_seconds ?? 0);
        if (seconds > WAIT_HERE_SECONDS) return result(false, seconds);
        await sleep(seconds * 1000);
        break;
      }
      default:
        // Once the orders are complete, so every finished sync reads it, even
        // one that had nothing left to load.
        await storeShop(ctx, connectionId);
        return result(true);
    }
    if (!timeLeft(ctx)) return result(false);
  }
};

/**
 * Reads the next piece of a bulk operation's result file with an HTTP range
 * request and stores its complete lines. The file is a pre-signed link,
 * fetched directly without credentials (ground rules 2.13).
 */
async function loadPiece(ctx: Ctx, connectionId: string, step: OrdersStep, prefix: string): Promise<number> {
  // Only Shopify's own file links: the link comes from data the user can
  // write, so anything else could point the download anywhere.
  if (typeof step.url !== "string" || !step.url.startsWith(prefix)) {
    throw new EngineError(
      "bulk_link_refused",
      422,
      `the bulk operation file link of ${step.operation_id} does not start with ${prefix}`,
    );
  }
  const offset = Number(step.offset);
  const size = Number(step.file_size);
  const end = Math.min(offset + PIECE_BYTES, size) - 1;
  const atEnd = end + 1 >= size;
  const res = await fetchPublic(
    ctx,
    step.url,
    { headers: { range: `bytes=${offset}-${end}` }, redirect: "follow" },
    `the bulk operation file of ${step.operation_id}`,
    { source: shopify.source, connectionId },
  );
  if (res.status !== 206 && offset > 0) {
    await res.body?.cancel();
    throw new EngineError("range_not_supported", 502, "the bulk operation file's host ignored the range request");
  }
  const bytes = new Uint8Array(await res.arrayBuffer()).subarray(0, end + 1 - offset);
  // The complete lines of the piece. The last line usually continues in the
  // next piece, so the piece ends after its last newline; the next request
  // starts there. A line longer than a piece leaves nothing to store, which
  // Supabase refuses (FT159).
  const cut = atEnd ? bytes.length : bytes.lastIndexOf(0x0a) + 1;
  const text = new TextDecoder().decode(bytes.subarray(0, cut));
  const lines = text.split("\n").filter((l) => l.trim() !== "").map((l) => JSON.parse(l));
  const stored = await ctx.api.rpc<{ rows?: number }>("shopify_bulk_load", {
    p_connection_id: connectionId,
    p_operation_id: step.operation_id,
    p_offset: offset,
    p_next_offset: offset + cut,
    p_lines: lines,
  });
  return Number(stored?.rows ?? 0);
}

// ------------------------------------------------ balance transactions --

const BALANCE =
  "query Balance($first: Int!, $after: String, $q: String!) { shopifyPaymentsAccount { balanceTransactions(first: $first, after: $after, sortKey: PROCESSED_AT, query: $q) { pageInfo { hasNextPage endCursor } edges { node { id type test transactionDate amount { amount currencyCode } fee { amount currencyCode } net { amount currencyCode } sourceId sourceType sourceOrderTransactionId associatedOrder { id name } associatedPayout { id } } } } } }";

const balanceRecords = (r: GraphqlResponse) =>
  ((r.data?.shopifyPaymentsAccount as { balanceTransactions?: BalancePage } | null | undefined)?.balanceTransactions?.edges ?? [])
    .length;

type BalancePage = {
  pageInfo?: { hasNextPage?: boolean; endCursor?: string };
  edges?: Array<{ node: { transactionDate: string } }>;
};

/** Shopify's search takes whole seconds: the start rounded down, the end up. */
const second = (t: string, up: boolean) => {
  const ms = Date.parse(t);
  const r = (up ? Math.ceil(ms / 1000) : Math.floor(ms / 1000)) * 1000;
  return new Date(r).toISOString().replace(".000Z", "Z");
};

/**
 * Shopify Payments balance transactions processed in the period, 100 per
 * page, oldest first: after each page, the time from the start to the page's
 * newest transaction (to the second) is marked synchronised. A shop without
 * Shopify Payments has none.
 */
export const syncShopifyBalanceTransactions: Sync = async (ctx, input) => {
  const connectionId = connectionOf(input);
  const entity = "shopify_balance_transactions";
  const ranges = await pendingRanges(ctx, connectionId, entity, input.period_start, input.period_end, 0);
  let rows = 0;
  let i = 0;
  // Per range: the query (from, to) stays fixed while Shopify's cursor pages
  // through it; markFrom is where the next recorded coverage starts.
  let from = ranges[0]?.range_start ?? "";
  let markFrom = from;
  let after: string | null = null;
  while (i < ranges.length) {
    const range = ranges[i];
    const q = `processed_at:>='${second(from, false)}' AND processed_at:<'${second(range.range_end, true)}'`;
    const r = await graphql(ctx, connectionId, BALANCE, { first: 100, after, q }, balanceRecords);
    const account = r.data?.shopifyPaymentsAccount as { balanceTransactions?: BalancePage } | null | undefined;
    const page = account?.balanceTransactions;
    const nodes = (page?.edges ?? []).map((e) => e.node);
    await ctx.api.upsert(entity, "connection_id,shopify_gid", nodes.map((n) => ({ connection_id: connectionId, data: n })));
    rows += nodes.length;

    let mark: Range | null = null;
    if (page?.pageInfo?.hasNextPage && nodes.length > 0) {
      // Transactions of the newest second are read again after a resume.
      const newest = Math.floor(Date.parse(nodes[nodes.length - 1].transactionDate) / 1000) * 1000;
      if (newest > Date.parse(markFrom)) {
        mark = { range_start: markFrom, range_end: new Date(newest).toISOString() };
        markFrom = mark.range_end;
      }
      after = page.pageInfo.endCursor ?? null;
    } else {
      mark = { range_start: markFrom, range_end: range.range_end };
      i++;
      after = null;
      if (ranges[i]) from = markFrom = ranges[i].range_start;
    }
    if (mark) await markCovered(ctx, connectionId, entity, mark);
    if (!timeLeft(ctx)) break;
  }
  return { connection_id: connectionId, entity, done: i >= ranges.length, rows_written: rows };
};

// -------------------------------------------------- order transactions --

const ORDER_TRANSACTIONS =
  "query OrderTransactions($ids: [ID!]!) { nodes(ids: $ids) { ... on OrderTransaction { id gateway kind status test processedAt amountSet { presentmentMoney { amount currencyCode } shopMoney { amount currencyCode } } settlementCurrency settlementCurrencyRate order { id name } } } }";

/**
 * The order transactions that stored balance transactions refer to and that
 * aren't stored yet, 50 at a time. One Shopify no longer returns (a deleted
 * order) is stored as { id, missing: true }, so it isn't asked for again.
 */
export const syncShopifyOrderTransactions: Sync = async (ctx, input) => {
  const connectionId = connectionOf(input);
  for (;;) {
    const missing = await ctx.api.rpc<Array<{ shopify_gid: string }>>(
      "shopify_sync_next_missing_order_transactions",
      { p_connection_id: connectionId, p_limit: 50 },
    );
    const ids = missing.map((m) => m.shopify_gid).filter(Boolean);
    if (ids.length === 0) return { connection_id: connectionId, done: true };
    const r = await graphql(ctx, connectionId, ORDER_TRANSACTIONS, { ids }, (r) => ((r.data?.nodes ?? []) as unknown[]).filter(Boolean).length);
    const nodes = (r.data?.nodes ?? []) as Array<{ id?: string } | null>;
    await ctx.api.upsert(
      "shopify_order_transactions",
      "connection_id,shopify_gid",
      ids.map((id, i) => ({ connection_id: connectionId, data: nodes[i]?.id ? nodes[i] : { id, missing: true } })),
    );
    if (!timeLeft(ctx)) return { connection_id: connectionId, done: false };
  }
};
