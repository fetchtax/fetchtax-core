// End-to-end tests for the Shopify adapter and the Shopify sync functions, against
// the Shopify mock (tests/mock/shopify.mjs). No test reaches Shopify.
//
// Environment (scripts/e2e.sh sets all of it):
//   SUPABASE_URL, SUPABASE_PUBLISHABLE_KEY, SUPABASE_SECRET_KEY
//
// scripts/e2e.sh sets SYNC_TIME_BUDGET_MS=300, points
// SHOPIFY_BULK_URL_PREFIX at the mock and gives the Shopify adapter a throwaway
// public app key that the mock trusts.

import { test } from "node:test";
import assert from "node:assert/strict";
import { randomBytes, randomUUID } from "node:crypto";
import { balanceTransactions, orderLines, ordersUpdated, orderTransaction } from "../mock/shopify.mjs";
import { callEngine, callStep } from "./engine.mjs";

const SUPABASE_URL = must("SUPABASE_URL");
const PUBLISHABLE = must("SUPABASE_PUBLISHABLE_KEY");
const SECRET = must("SUPABASE_SECRET_KEY");

function must(name) {
  const v = process.env[name];
  if (!v) throw new Error(`${name} is required`);
  return v.replace(/\/+$/, "");
}

async function newUser() {
  const email = `e2e-${randomUUID()}@example.test`;
  const password = randomBytes(18).toString("base64url");
  let res = await fetch(`${SUPABASE_URL}/auth/v1/admin/users`, {
    method: "POST",
    headers: { apikey: SECRET, authorization: `Bearer ${SECRET}`, "content-type": "application/json" },
    body: JSON.stringify({ email, password, email_confirm: true }),
  });
  const created = await res.json();
  assert.equal(res.status, 200, JSON.stringify(created));
  res = await fetch(`${SUPABASE_URL}/auth/v1/token?grant_type=password`, {
    method: "POST",
    headers: { apikey: PUBLISHABLE, "content-type": "application/json" },
    body: JSON.stringify({ email, password }),
  });
  assert.equal(res.status, 200);
  return { id: created.id, token: (await res.json()).access_token };
}

const userHeaders = (user) => ({ apikey: PUBLISHABLE, authorization: `Bearer ${user.token}`, "content-type": "application/json" });
const shopName = (kind = "") => `e2e-${kind}${randomUUID().replace(/-/g, "").slice(0, 10)}`;

async function connect(owner, settings, credentials) {
  const res = await fetch(`${SUPABASE_URL}/functions/v1/source-connect`, {
    method: "POST",
    headers: { apikey: SECRET, "content-type": "application/json" },
    body: JSON.stringify({ source: "shopify", owner_id: owner.id, settings, credentials }),
  });
  return { status: res.status, body: await res.json() };
}

const CUSTOM = { client_id: "e2e-shopify-client", client_secret: "e2e-shopify-secret" };

/** A user with a Shopify connection to a mock shop, through the custom app or the public app. */
async function connected(shop = shopName(), app = "custom") {
  const user = await newUser();
  const res = await connect(user, { shop, app }, app === "custom" ? CUSTOM : null);
  assert.equal(res.status, 201, JSON.stringify(res.body));
  return { user, shop, connectionId: res.body.connection_id };
}


async function call(path, user, inputs = {}) {
  return await callStep(`sync-shopify-${path}`, user?.token ?? "", inputs);
}

async function untilDone(path, user, inputs, max = 60) {
  const results = [];
  for (let i = 0; i < max; i++) {
    const r = await call(path, user, inputs);
    assert.equal(r.error, undefined, `${path}: ${JSON.stringify(r)}`);
    results.push(r);
    if (r.done) return results;
  }
  throw new Error(`${path}: not done after ${max} requests`);
}

async function select(user, query) {
  const out = [];
  for (let from = 0; ; from += 1000) {
    const res = await fetch(`${SUPABASE_URL}/rest/v1/${query}&offset=${from}&limit=1000`, { headers: userHeaders(user) });
    assert.equal(res.status, 200, await res.clone().text());
    const page = await res.json();
    out.push(...page);
    if (page.length < 1000) return out;
  }
}

const day = 86400 * 1000;

test("connect stores custom app credentials encrypted and public app connections without secrets", async () => {
  const user = await newUser();
  const custom = await connect(user, { shop: "E2E-Shop", app: "custom" }, CUSTOM);
  assert.equal(custom.status, 201, JSON.stringify(custom.body));
  const pub = await connect(user, { shop: "e2e-shop", app: "public" }, null);
  assert.equal(pub.status, 201, JSON.stringify(pub.body));
  const rows = await select(user, `connections?select=id,settings,secrets&order=id`);
  const byId = Object.fromEntries(rows.map((r) => [r.id, r]));
  assert.deepEqual(byId[custom.body.connection_id].settings, { shop: "e2e-shop", app: "custom" });
  assert.ok(!JSON.stringify(byId[custom.body.connection_id].secrets).includes(CUSTOM.client_secret), "the secret is encrypted");
  assert.equal(byId[pub.body.connection_id].secrets, null);

  for (const bad of [{ shop: "e2e-shop.myshopify.com", app: "custom" }, { shop: "e2e-shop" }]) {
    assert.equal((await connect(user, bad, CUSTOM)).status, 400, JSON.stringify(bad));
  }
  assert.equal((await connect(user, { shop: "e2e-shop", app: "custom" }, null)).status, 400, "a custom app needs its credentials");
});

test("the adapter's module signs the syncs' GraphQL calls with either app", async () => {
  for (const app of ["custom", "public"]) {
    const { user, connectionId } = await connected(shopName(), app);
    const day1 = { connection_id: connectionId, period_start: "2026-01-01T00:00:00Z", period_end: "2026-01-02T00:00:00Z" };
    const ok = await untilDone("balance-transactions", user, day1);
    assert.equal(ok.at(-1).done, true, `${app}: ${JSON.stringify(ok)}`);
    // Each public app token request carries a new assertion: the mock refuses a reused jti.
    const again = await untilDone("balance-transactions", user, { ...day1, period_start: "2026-01-02T00:00:00Z", period_end: "2026-01-03T00:00:00Z" });
    assert.equal(again.at(-1).done, true, `${app}: ${JSON.stringify(again)}`);
  }
  const other = await newUser();
  const { connectionId } = await connected();
  const foreign = await call("balance-transactions", other, { connection_id: connectionId, period_start: "2026-01-01T00:00:00Z", period_end: "2026-01-02T00:00:00Z" });
  assert.equal(foreign.code, "FT105", "another user's connection is not found");
});

test("Orders submits, checks and loads a bulk operation per range, up to now", async () => {
  const { user, shop, connectionId } = await connected(shopName("slowbusy"));
  const start = new Date(Math.floor((Date.now() - 40 * day) / 1000) * 1000).toISOString();
  const period = { connection_id: connectionId, period_start: start, period_end: new Date(Date.now() - 30 * day).toISOString() };
  const results = await untilDone("orders", user, period);
  assert.ok(results.length > 2, "the steps take several requests");
  assert.equal(results.at(-1).entity, "shopify_orders");

  const ops = await select(user, `shopify_bulk_operations?select=status,range_start,range_end,loaded_bytes,file_size&connection_id=eq.${connectionId}&order=range_start`);
  assert.ok(ops.length >= 2, "40 days take two ranges of at most 31 days");
  assert.ok(ops.every((o) => o.status === "LOADED" && o.loaded_bytes === (o.file_size ?? 0)), JSON.stringify(ops));
  assert.equal(Date.parse(ops[0].range_end) - Date.parse(ops[0].range_start), 31 * day);

  const ns = ordersUpdated(shop, Date.parse(start), Date.now());
  const lines = ns.flatMap((n) => orderLines(shop, n));
  const orders = await select(user, `shopify_orders?select=shopify_gid,data&connection_id=eq.${connectionId}&order=shopify_gid`);
  assert.deepEqual(orders.map((o) => o.shopify_gid).sort(), lines.filter((l) => !l.__parentId).map((l) => l.id).sort());
  const first = lines.find((l) => l.id === orders[0].shopify_gid);
  assert.deepEqual(orders[0].data, first, "orders are stored verbatim");
  const count = async (table) => (await select(user, `${table}?select=shopify_gid&connection_id=eq.${connectionId}`)).length;
  assert.equal(await count("shopify_agreements"), lines.filter((l) => l.__typename?.endsWith("Agreement")).length);
  assert.equal(await count("shopify_sales"), lines.filter((l) => l.__parentId && !l.__typename?.endsWith("Agreement")).length);
  assert.equal(await count("shopify_sale_taxes"), lines.flatMap((l) => l.taxes ?? []).length);
  assert.equal(results.reduce((n, r) => n + r.rows_written, 0) >= lines.length + lines.flatMap((l) => l.taxes ?? []).length, true);

  const [cov] = await select(user, `sync_coverage?select=entity,covered&connection_id=eq.${connectionId}`);
  assert.equal(cov.entity, "shopify_orders");
  assert.ok(cov.covered.startsWith(`{["${start.replace("T", " ").replace(".000Z", "+00")}",`), cov.covered);
});

test("a bulk file over 1 MiB loads in pieces, byte-exact across multi-byte characters", async () => {
  const { user, shop, connectionId } = await connected(shopName("big"), "public");
  const start = new Date(Math.floor((Date.now() - 20 * day) / 1000) * 1000).toISOString();
  await untilDone("orders", user, { connection_id: connectionId, period_start: start, period_end: new Date(Date.now() - 19 * day).toISOString() });
  const [op] = await select(user, `shopify_bulk_operations?select=status,loaded_bytes,file_size&connection_id=eq.${connectionId}`);
  assert.ok(op.file_size > 1048576, `${op.file_size} bytes`);
  assert.equal(op.loaded_bytes, op.file_size);
  const orders = await select(user, `shopify_orders?select=data&connection_id=eq.${connectionId}&order=shopify_gid`);
  assert.equal(orders.length, ordersUpdated(shop, Date.parse(start), Date.now()).length);
  assert.ok(orders.every((o) => o.data.padding === "Bestelländerung ".repeat(2500)), "every line arrives whole");
});

test("Balance Transactions pages oldest first, and Order Transactions fetches what they refer to", async () => {
  const { user, shop, connectionId } = await connected(shopName("busy"));
  const period = { connection_id: connectionId, period_start: "2026-01-01T00:00:00Z", period_end: "2026-03-01T00:00:00Z" };
  const results = await untilDone("balance-transactions", user, period);
  const expected = balanceTransactions(shop, Date.parse(period.period_start), Date.parse(period.period_end));
  assert.ok(expected.length > 100, "more than one page");
  // A resumed request reads the transactions of the last recorded second again.
  assert.ok(results.reduce((n, r) => n + r.rows_written, 0) >= expected.length);
  const stored = await select(user, `shopify_balance_transactions?select=data&connection_id=eq.${connectionId}&order=shopify_gid`);
  const byId = Object.fromEntries(expected.map((t) => [t.id, t]));
  assert.equal(stored.length, expected.length);
  for (const r of stored) assert.deepEqual(r.data, byId[r.data.id]);
  const [cov] = await select(user, `sync_coverage?select=covered&connection_id=eq.${connectionId}&entity=eq.shopify_balance_transactions`);
  assert.equal(cov.covered, '{["2026-01-01 00:00:00+00","2026-03-01 00:00:00+00")}');

  const done = await untilDone("order-transactions", user, { connection_id: connectionId });
  assert.deepEqual(done.at(-1), { connection_id: connectionId, done: true });
  const refs = [...new Set(expected.map((t) => t.sourceOrderTransactionId).filter(Boolean))].map(Number);
  const txs = await select(user, `shopify_order_transactions?select=legacy_id,data&connection_id=eq.${connectionId}&order=legacy_id`);
  assert.deepEqual(txs.map((t) => t.legacy_id), refs.sort((a, b) => a - b));
  for (const t of txs) {
    const want = orderTransaction(shop, t.legacy_id);
    assert.deepEqual(t.data, want ?? { id: `gid://shopify/OrderTransaction/${t.legacy_id}`, missing: true });
  }
  assert.ok(txs.some((t) => t.data.missing), "one Shopify no longer has is stored as missing");
});

test("a shop without Shopify Payments has no balance transactions", async () => {
  const { user, connectionId } = await connected(shopName("nopay"));
  const r = await call("balance-transactions", user, { connection_id: connectionId, period_start: "2026-01-01T00:00:00Z", period_end: "2026-02-01T00:00:00Z" });
  assert.deepEqual(r, { connection_id: connectionId, entity: "shopify_balance_transactions", done: true, rows_written: 0 });
});

test("a finished orders sync stores the shop, and whether it is a development store", async () => {
  for (const [kind, development] of [["", false], ["devstore", true]]) {
    const { user, shop, connectionId } = await connected(shopName(kind));
    const start = new Date(Math.floor((Date.now() - 2 * day) / 1000) * 1000).toISOString();
    await untilDone("orders", user, { connection_id: connectionId, period_start: start, period_end: new Date(Date.now() - day).toISOString() });
    const shops = await select(user, `shopify_shops?select=is_development,data&connection_id=eq.${connectionId}`);
    assert.equal(shops.length, 1, JSON.stringify(shops));
    assert.equal(shops[0].data.myshopifyDomain, `${shop}.myshopify.com`);
    assert.equal(shops[0].is_development, development, kind || "live shop");
    const orders = await select(user, `shopify_orders?select=is_test&connection_id=eq.${connectionId}`);
    assert.ok(orders.length > 0 && orders.every((o) => o.is_test === development), "the mock's development store has only test orders");
  }
});
