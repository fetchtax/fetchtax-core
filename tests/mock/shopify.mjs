// Mock Shopify Admin API: the token endpoint (client credentials, with a
// client secret or a client assertion), the GraphQL queries the Shopify
// engine's Shopify syncs send, and bulk operation result files.
//
// Shops are named in the path: /<shop>/admin/... Every shop has the same kind
// of made-up data, generated from a counter, so a period always yields the
// same objects. Only data before the real current time exists.
//
//   orders        one every 12 hours from 2025-01-01, #<1000+n>; every 10th
//                 (n % 10 == 9) in USD, untaxed, the others 119.00 EUR with
//                 19% VAT, every 6th (n % 6 == 2) with a 25.00 gift card;
//                 every 5th (n % 5 == 3) refunded 3 days later (updated then)
//   balance transactions
//                 one CHARGE per order, 5 minutes after it, in EUR (USD orders
//                 converted at 0.92), with a 2% fee, referring to order
//                 transaction 70000+n; a TRANSFER of -100.00 every 7 days
//   order transactions
//                 every 7th (n % 7 == 3) is unknown (nodes answers null)
//
// Shops whose name contains "slow" answer RUNNING to the first status check
// of a bulk operation; shops whose name contains "big" pad every order with
// about 42 kB of non-ASCII text, so a 31-day file spans several pieces; shops
// whose name contains "nopay" have no Shopify Payments account; shops whose
// name contains "busy" answer every other GraphQL call with THROTTLED (status
// 200, like Shopify); shops whose name contains "stuck" never finish a bulk
// operation; shops whose name contains "devstore" are development stores
// (plan.partnerDevelopment), where every order, balance transaction and
// order transaction is a test.
//
// Credentials: the custom app e2e-shopify-client / e2e-shopify-secret, or the
// public app e2e-shopify-app with an RS256 client assertion that verifies
// against MOCK_SHOPIFY_APP_PUBLIC_KEY (base64 SPKI DER), each jti once.

import { createPublicKey, verify } from "node:crypto";

const CUSTOM = { client_id: "e2e-shopify-client", client_secret: "e2e-shopify-secret" };
const APP_ID = "e2e-shopify-app";
const EPOCH = Date.parse("2025-01-01T00:00:00Z");
const H = 3600 * 1000;
const usedJti = new Set();
const tokens = new Map(); // token -> shop
const operations = new Map(); // number -> { shop, start, end, checks }
let nextOperation = 1;
const calls = new Map(); // shop -> GraphQL calls so far

const publicUrl = () => (process.env.MOCK_PUBLIC_URL ?? "http://fetchtax-e2e-mock:8080").replace(/\/+$/, "");
const iso = (ms) => new Date(ms).toISOString().replace(/\.\d{3}Z$/, "Z");
const money = (amount, currencyCode) => ({ amount: amount.toFixed(2), currencyCode });
const json = (body, status = 200) => ({ status, body });

function order(shop, n) {
  const created = EPOCH + n * 12 * H;
  const usd = n % 10 === 9;
  const refunded = n % 5 === 3;
  const id = 1000 + n;
  const o = {
    id: `gid://shopify/Order/${id}`,
    name: `#${id}`,
    createdAt: iso(created),
    processedAt: iso(created),
    updatedAt: iso(refunded ? created + 72 * H : created),
    currencyCode: "EUR",
    presentmentCurrencyCode: usd ? "USD" : "EUR",
    test: shop.includes("devstore"),
    shippingAddress: { countryCodeV2: usd ? "US" : n % 4 === 1 ? "AT" : "DE" },
    customer: { id: `gid://shopify/Customer/${5000 + (n % 50)}` },
  };
  if (shop.includes("big")) o.padding = "Bestelländerung ".repeat(2500);
  return o;
}

// The JSONL lines of one order, as a bulk operation writes them.
export function orderLines(shop, n) {
  const o = order(shop, n);
  const usd = o.presentmentCurrencyCode === "USD";
  const cur = o.presentmentCurrencyCode;
  const lines = [o];
  const sale = (agreement, kind, id, amount, tax) => {
    const s = {
      id: `gid://shopify/${kind}/${id}`, __typename: kind, actionType: amount < 0 ? "RETURN" : "ORDER", lineType: "PRODUCT", quantity: 1,
      totalAmount: { presentmentMoney: money(amount, cur) },
      totalTaxAmount: { presentmentMoney: money(tax, cur) },
      taxes: tax === 0 ? [] : [{
        id: `gid://shopify/SaleTax/${id}1`,
        amount: { presentmentMoney: money(tax, cur) },
        taxLine: { rate: 0.19, ratePercentage: 19, title: "MwSt", channelLiable: false, source: "Shopify" },
      }],
      __parentId: agreement,
    };
    return s;
  };
  const agreed = `gid://shopify/OrderAgreement/${n * 10 + 1}`;
  lines.push({ id: agreed, __typename: "OrderAgreement", reason: "ORDER", happenedAt: o.createdAt, __parentId: o.id });
  lines.push(usd ? sale(agreed, "ProductSale", n * 100 + 1, 50, 0) : sale(agreed, "ProductSale", n * 100 + 1, 119, 19));
  if (n % 6 === 2) lines.push(sale(agreed, "GiftCardSale", n * 100 + 2, 25, 0));
  if (n % 5 === 3) {
    const refund = `gid://shopify/RefundAgreement/${n * 10 + 2}`;
    lines.push({ id: refund, __typename: "RefundAgreement", reason: "REFUND", happenedAt: o.updatedAt, refund: { id: `gid://shopify/Refund/${n}` }, __parentId: o.id });
    lines.push(usd ? sale(refund, "ProductSale", n * 100 + 3, -50, 0) : sale(refund, "ProductSale", n * 100 + 3, -119, -19));
  }
  return lines;
}

export function ordersUpdated(shop, start, end) {
  const out = [];
  const until = Math.min(end, Date.now());
  for (let n = 0; EPOCH + n * 12 * H < until; n++) {
    const updated = Date.parse(order(shop, n).updatedAt);
    if (updated >= start && updated < until) out.push(n);
  }
  return out;
}

function fileOf(op) {
  const text = ordersUpdated(op.shop, op.start, op.end)
    .flatMap((n) => orderLines(op.shop, n)).map((l) => JSON.stringify(l) + "\n").join("");
  return Buffer.from(text, "utf8");
}

export function balanceTransactions(shop, start, end) {
  const out = [];
  const until = Math.min(end, Date.now());
  for (let n = 0; EPOCH + n * 12 * H < until; n++) {
    const o = order(shop, n);
    const at = Date.parse(o.createdAt) + 5 * 60 * 1000;
    const gross = o.presentmentCurrencyCode === "USD" ? 46 : n % 6 === 2 ? 144 : 119;
    if (at >= start && at < until) {
      out.push({
        id: `gid://shopify/ShopifyPaymentsBalanceTransaction/${200000 + n}`, type: "CHARGE", test: shop.includes("devstore"), transactionDate: iso(at),
        amount: money(gross, "EUR"), fee: money(Math.round(gross * 2) / 100, "EUR"), net: money(gross - Math.round(gross * 2) / 100, "EUR"),
        sourceId: String(70000 + n), sourceType: "CHARGE", sourceOrderTransactionId: String(70000 + n),
        associatedOrder: { id: o.id, name: o.name }, associatedPayout: null,
      });
    }
    if (n % 14 === 13) {
      const t = Date.parse(o.createdAt) + 6 * H;
      if (t >= start && t < until) {
        out.push({
          id: `gid://shopify/ShopifyPaymentsBalanceTransaction/${900000 + n}`, type: "TRANSFER", test: shop.includes("devstore"), transactionDate: iso(t),
          amount: money(-100, "EUR"), fee: money(0, "EUR"), net: money(-100, "EUR"),
          sourceId: null, sourceType: "TRANSFER", sourceOrderTransactionId: null, associatedOrder: null, associatedPayout: { id: `gid://shopify/ShopifyPaymentsPayout/${n}` },
        });
      }
    }
  }
  return out.sort((a, b) => Date.parse(a.transactionDate) - Date.parse(b.transactionDate));
}

export function orderTransaction(shop, legacy) {
  const n = legacy - 70000;
  if (n < 0 || n % 7 === 3) return null;
  const o = order(shop, n);
  const usd = o.presentmentCurrencyCode === "USD";
  const gross = usd ? 50 : n % 6 === 2 ? 144 : 119;
  return {
    id: `gid://shopify/OrderTransaction/${legacy}`, gateway: "shopify_payments", kind: "SALE", status: "SUCCESS", test: shop.includes("devstore"),
    processedAt: o.createdAt,
    amountSet: { presentmentMoney: money(gross, o.presentmentCurrencyCode), shopMoney: money(usd ? 46 : gross, "EUR") },
    settlementCurrency: "EUR", settlementCurrencyRate: usd ? "0.92" : "1.0",
    order: { id: o.id, name: o.name },
  };
}

// "processed_at:>='2026-01-01T00:00:00Z' AND processed_at:<'2026-02-01T00:00:00Z'"
function range(search, field) {
  const from = search.match(new RegExp(`${field}:>='([^']+)'`));
  const to = search.match(new RegExp(`${field}:<'([^']+)'`));
  return [from ? Date.parse(from[1]) : EPOCH, to ? Date.parse(to[1]) : Date.now()];
}

function token(shop, form) {
  if (form.get("grant_type") !== "client_credentials") return json({ error: "unsupported_grant_type" }, 400);
  const clientId = form.get("client_id");
  if (clientId === CUSTOM.client_id) {
    if (form.get("client_secret") !== CUSTOM.client_secret) return json({ error: "invalid_client" }, 401);
    const t = `e2e_token_${shop}_custom_${Date.now()}`;
    tokens.set(t, shop);
    return json({ access_token: t, scope: "read_orders,read_all_orders,read_shopify_payments_payouts", expires_in: 86399 });
  }
  if (clientId !== APP_ID || form.get("client_assertion_type") !== "urn:ietf:params:oauth:client-assertion-type:jwt-bearer") {
    return json({ error: "invalid_client" }, 401);
  }
  const [h, c, s] = String(form.get("client_assertion") ?? "").split(".");
  const key = process.env.MOCK_SHOPIFY_APP_PUBLIC_KEY;
  if (!h || !c || !s || !key) return json({ error: "invalid_client", error_description: "Invalid client assertion" }, 401);
  const ok = verify("RSA-SHA256", Buffer.from(`${h}.${c}`), createPublicKey({ key: Buffer.from(key, "base64"), format: "der", type: "spki" }), Buffer.from(s, "base64url"));
  const claims = JSON.parse(Buffer.from(c, "base64url").toString("utf8"));
  const header = JSON.parse(Buffer.from(h, "base64url").toString("utf8"));
  const now = Date.now() / 1000;
  if (!ok || header.alg !== "RS256" || !header.kid || claims.iss !== APP_ID || claims.sub !== APP_ID
    || !String(claims.aud).endsWith(`/${shop}/admin/oauth/access_token`) || !(claims.exp > now) || claims.exp - now > 120
    || !claims.jti || usedJti.has(claims.jti)) {
    return json({ error: "invalid_client", error_description: "Invalid client assertion" }, 401);
  }
  usedJti.add(claims.jti);
  const t = `e2e_token_${shop}_app_${Date.now()}`;
  tokens.set(t, shop);
  return json({ access_token: t, scope: "read_orders,read_all_orders,read_shopify_payments_payouts", expires_in: 86399 });
}

function graphql(shop, body) {
  const { query = "", variables = {} } = JSON.parse(body || "{}");
  const call = (calls.get(shop) ?? 0) + 1;
  calls.set(shop, call);
  if (shop.includes("busy") && call % 2 === 1) {
    return json({ errors: [{ message: "Throttled", extensions: { code: "THROTTLED", documentation: "https://shopify.dev/api/usage/rate-limits" } }] });
  }
  if (query.includes("bulkOperationRunQuery")) {
    const [start, end] = range(String(variables.query ?? ""), "updated_at");
    const n = nextOperation++;
    operations.set(n, { shop, start, end, checks: 0 });
    return json({ data: { bulkOperationRunQuery: { bulkOperation: { id: `gid://shopify/BulkOperation/${n}`, status: "CREATED" }, userErrors: [] } } });
  }
  if (query.includes("node(id:")) {
    const n = Number(String(variables.id ?? "").split("/").pop());
    const op = operations.get(n);
    if (!op || op.shop !== shop) return json({ data: { node: null } });
    op.checks++;
    if (shop.includes("stuck") || (shop.includes("slow") && op.checks === 1)) {
      return json({ data: { node: { id: variables.id, status: "RUNNING", errorCode: null, objectCount: "0", fileSize: null, url: null } } });
    }
    const file = fileOf(op);
    return json({ data: { node: {
      id: variables.id, status: "COMPLETED", errorCode: null,
      objectCount: String(file.toString("utf8").split("\n").filter(Boolean).length),
      fileSize: file.length ? String(file.length) : null,
      url: file.length ? `${publicUrl()}/shopify/files/${n}.jsonl?signature=e2e` : null,
    } } });
  }
  if (query.includes("shopifyPaymentsAccount")) {
    if (shop.includes("nopay")) return json({ data: { shopifyPaymentsAccount: null } });
    const [start, end] = range(String(variables.q ?? ""), "processed_at");
    const all = balanceTransactions(shop, start, end);
    const from = variables.after ? Number(String(variables.after).replace(/^c/, "")) : 0;
    const first = Math.min(Number(variables.first ?? 50), 250);
    const page = all.slice(from, from + first);
    return json({ data: { shopifyPaymentsAccount: { balanceTransactions: {
      pageInfo: { hasNextPage: from + first < all.length, endCursor: page.length ? `c${from + page.length}` : null },
      edges: page.map((node) => ({ node })),
    } } } });
  }
  if (query.includes("nodes(ids:")) {
    const ids = Array.isArray(variables.ids) ? variables.ids : [];
    return json({ data: { nodes: ids.map((id) => orderTransaction(shop, Number(String(id).split("/").pop()))) } });
  }
  if (query.includes("shop {")) {
    const dev = shop.includes("devstore");
    return json({ data: { shop: {
      id: `gid://shopify/Shop/${[...shop].reduce((h, c) => (h * 31 + c.charCodeAt(0)) % 1e9, 7)}`,
      name: shop, myshopifyDomain: `${shop}.myshopify.com`,
      plan: { partnerDevelopment: dev, publicDisplayName: dev ? "Development" : "Basic", shopifyPlus: false },
    } } });
  }
  return json({ errors: [{ message: "this query is not mocked" }] });
}

export function handle({ method, path, headers, body }) {
  const file = path.match(/^\/files\/(\d+)\.jsonl$/);
  if (method === "GET" && file) {
    // A pre-signed link: no credentials, range requests like Google Cloud Storage.
    const op = operations.get(Number(file[1]));
    if (!op) return { status: 404, body: "not found", headers: { "content-type": "text/plain" } };
    const data = fileOf(op);
    const m = String(headers.range ?? "").match(/^bytes=(\d+)-(\d+)?$/);
    if (!m) return { status: 200, body: data, headers: { "content-type": "application/jsonl" } };
    const from = Number(m[1]);
    const to = Math.min(m[2] === undefined ? data.length - 1 : Number(m[2]), data.length - 1);
    return {
      status: 206,
      body: data.subarray(from, to + 1),
      headers: { "content-type": "application/jsonl", "content-range": `bytes ${from}-${to}/${data.length}` },
    };
  }

  const tokenPath = path.match(/^\/([a-z0-9][a-z0-9-]*)\/admin\/oauth\/access_token$/);
  if (method === "POST" && tokenPath) return token(tokenPath[1], new URLSearchParams(body));

  const api = path.match(/^\/([a-z0-9][a-z0-9-]*)\/admin\/api\/2026-07\/graphql\.json$/);
  if (method === "POST" && api) {
    const shop = api[1];
    if (tokens.get(headers["x-shopify-access-token"] ?? "") !== shop) {
      return json({ errors: "[API] Invalid API key or access token (unrecognized login or wrong shop domain)" }, 401);
    }
    return graphql(shop, body);
  }
  return json({ errors: "Not Found" }, 404);
}
