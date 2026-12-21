// End-to-end tests for the Stripe sync functions, against the Stripe mock
// (tests/mock/stripe.mjs). No test reaches Stripe.
//
// Environment (scripts/e2e.sh sets all of it):
//   MOCK_URL, SUPABASE_URL, SUPABASE_PUBLISHABLE_KEY, SUPABASE_SECRET_KEY
//
// scripts/e2e.sh sets SYNC_TIME_BUDGET_MS=300 and
// points STRIPE_PDF_URL_PREFIX at the mock.

import { test } from "node:test";
import assert from "node:assert/strict";
import { randomBytes, randomUUID } from "node:crypto";
import { between, invoice } from "../mock/stripe.mjs";
import { callEngine, callStep } from "./engine.mjs";

const MOCK_URL = must("MOCK_URL");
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

async function connect(owner, account, mode = account.startsWith("acct_live") ? "live" : "sandbox") {
  const res = await fetch(`${SUPABASE_URL}/functions/v1/source-connect`, {
    method: "POST",
    headers: { apikey: SECRET, "content-type": "application/json" },
    body: JSON.stringify({ source: "stripe", owner_id: owner.id, settings: { account_id: account, mode } }),
  });
  return { status: res.status, body: await res.json() };
}

/** A user with a Stripe connection to a mock account (sandbox unless it starts with acct_live). */
async function connected(account = `acct_e2e${randomUUID().replace(/-/g, "").slice(0, 10)}`, mode) {
  const user = await newUser();
  const res = await connect(user, account, mode);
  assert.equal(res.status, 201, JSON.stringify(res.body));
  return { user, account, connectionId: res.body.connection_id };
}

async function call(path, user, inputs = {}) {
  return await callStep(`sync-stripe-${path}`, user?.token ?? "", inputs);
}

async function untilDone(path, user, inputs, max = 40) {
  const results = [];
  for (let i = 0; i < max; i++) {
    const r = await call(path, user, inputs);
    assert.equal(r.error, undefined, `${path}: ${JSON.stringify(r)}`);
    results.push(r);
    if (r.done) return results;
  }
  throw new Error(`${path}: not done after ${max} requests`);
}

async function rows(user, table, select = "stripe_id,data", filter = "") {
  const out = [];
  for (let from = 0; ; from += 1000) {
    const res = await fetch(`${SUPABASE_URL}/rest/v1/${table}?select=${select}${filter}&order=stripe_id&offset=${from}&limit=1000`, {
      headers: userHeaders(user),
    });
    assert.equal(res.status, 200, await res.clone().text());
    const page = await res.json();
    out.push(...page);
    if (page.length < 1000) return out;
  }
}

const sec = (iso) => Date.parse(iso) / 1000;

async function coverage(user, connectionId) {
  const res = await fetch(`${SUPABASE_URL}/rest/v1/sync_coverage?select=entity,covered&connection_id=eq.${connectionId}`, {
    headers: userHeaders(user),
  });
  return res.json();
}
const ids = (objects) => objects.map((o) => o.id).sort();

test("Invoices, Credit Notes, Invoice Payments and Balance Transactions store their period verbatim", async () => {
  const { user, account, connectionId } = await connected();
  const period = { connection_id: connectionId, period_start: "2026-01-01T00:00:00Z", period_end: "2026-01-07T00:00:00Z" };
  const gte = sec(period.period_start);
  const lt = sec(period.period_end);
  for (const [path, table, endpoint, opts] of [
    ["invoices", "stripe_invoices", "invoices", {}],
    ["credit-notes", "stripe_credit_notes", "credit_notes", {}],
    ["invoice-payments", "stripe_invoice_payments", "invoice_payments", {}],
    ["balance-transactions", "stripe_balance_transactions", "balance_transactions", { expand: true }],
  ]) {
    const results = await untilDone(path, user, period);
    const expected = between(endpoint, account, gte, lt, opts);
    assert.equal(results.reduce((n, r) => n + r.rows_written, 0), expected.length, path);
    const stored = await rows(user, table);
    assert.deepEqual(stored.map((r) => r.stripe_id), ids(expected), path);
    const byId = Object.fromEntries(expected.map((o) => [o.id, o]));
    for (const r of stored) assert.deepEqual(r.data, byId[r.stripe_id], `${path}: ${r.stripe_id} verbatim`);
  }
  const [bt] = await rows(user, "stripe_balance_transactions");
  assert.equal(typeof bt.data.source, "object", "balance transactions come with their source object");
  const cut = (await rows(user, "stripe_invoices", "stripe_id,lines_has_more")).filter((r) => r.lines_has_more);
  assert.ok(cut.length > 0, "the list cuts some invoices' lines off");

  const again = await call("invoices", user, period);
  assert.deepEqual(again, { connection_id: connectionId, entity: "stripe_invoices", done: true, rows_written: 0 });
});

test("Details fetches missing tax rates and invoices, completes line items and archives every PDF", async () => {
  const { user, account, connectionId } = await connected();
  // The invoice payment n=1125 (2026-01-11) pays invoice 0 (2025-01-01), which isn't in the period.
  const period = { connection_id: connectionId, period_start: "2026-01-11T00:00:00Z", period_end: "2026-01-13T00:00:00Z" };
  await untilDone("invoices", user, period);
  await untilDone("invoice-payments", user, period);
  const missing = `in_${account.slice(5)}_0`;
  assert.ok(!(await rows(user, "stripe_invoices")).some((r) => r.stripe_id === missing));

  const results = await untilDone("details", user, { connection_id: connectionId });
  assert.deepEqual(results.at(-1), { connection_id: connectionId, done: true });

  const invoices = await rows(user, "stripe_invoices", "stripe_id,data,lines_has_more,pdf_path");
  assert.ok(invoices.some((r) => r.stripe_id === missing), "the referenced invoice is fetched");
  for (const r of invoices) {
    const n = Number(r.stripe_id.split("_").pop());
    assert.equal(r.lines_has_more, false, r.stripe_id);
    assert.deepEqual(r.data.lines.data, invoice(account, n, { full: true }).lines.data, `${r.stripe_id}: all lines`);
    assert.equal(r.pdf_path, `${user.id}/${connectionId}/${r.stripe_id}.pdf`);
  }
  assert.ok(invoices.some((r) => r.data.lines.data.length === 25), "a long invoice is completed");

  const taxRates = (await rows(user, "stripe_tax_rates")).map((r) => r.stripe_id);
  const wanted = [...new Set(invoices.flatMap((r) => r.data.total_taxes.map((t) => t.tax_rate_details.tax_rate)))].sort();
  assert.deepEqual(taxRates, wanted);

  const pdf = await fetch(`${SUPABASE_URL}/storage/v1/object/authenticated/stripe-invoice-pdfs/${invoices[0].pdf_path}`, {
    headers: userHeaders(user),
  });
  assert.equal(pdf.status, 200);
  assert.ok(Buffer.from(await pdf.arrayBuffer()).subarray(0, 5).equals(Buffer.from("%PDF-")));
});

test("Voided Invoices replaces stored invoices with their voided version, four years back", async () => {
  const { user, account, connectionId } = await connected();
  const period = { connection_id: connectionId, period_start: "2026-02-01T00:00:00Z", period_end: "2026-02-02T00:00:00Z" };
  const results = await untilDone("voided-invoices", user, period);
  const expected = between("invoices", account, sec(period.period_start) - 4 * 365 * 86400, sec(period.period_end), { status: "void" });
  assert.equal(results.reduce((n, r) => n + r.rows_written, 0), expected.length);
  const stored = await rows(user, "stripe_invoices", "stripe_id,status");
  assert.deepEqual(stored.map((r) => r.stripe_id), ids(expected));
  assert.ok(stored.every((r) => r.status === "void"));
});

test("a quiet timeframe takes one request, however long it is", async () => {
  const { user, account, connectionId } = await connected();
  const period = { connection_id: connectionId, period_start: "2025-03-01T00:00:00Z", period_end: "2025-06-01T00:00:00Z" };
  const mark = (await (await fetch(`${MOCK_URL}/_requests`)).json()).length;
  const r = await call("credit-notes", user, period);
  const expected = between("credit_notes", account, sec(period.period_start), sec(period.period_end));
  assert.ok(expected.length > 20 && expected.length < 100);
  assert.deepEqual(r, { connection_id: connectionId, entity: "stripe_credit_notes", done: true, rows_written: expected.length });
  const calls = (await (await fetch(`${MOCK_URL}/_requests`)).json()).slice(mark)
    .filter((c) => c.stripe_account === account && c.path === "/v1/credit_notes");
  assert.equal(calls.length, 1, JSON.stringify(calls));
  const [cov] = await coverage(user, connectionId);
  assert.equal(cov.covered, '{["2025-03-01 00:00:00+00","2025-06-01 00:00:00+00")}');
});

test("a long period takes several requests, each continuing where the last stopped", async () => {
  const { user, account, connectionId } = await connected();
  const period = { connection_id: connectionId, period_start: "2025-01-01T00:00:00Z", period_end: "2026-12-01T00:00:00Z" };
  const results = await untilDone("invoices", user, period, 100);
  assert.ok(results.length > 1, "the time budget splits the work");
  const expected = between("invoices", account, sec(period.period_start), sec(period.period_end));
  // Each page after the first reads the objects of the previous page's oldest
  // second again, so rows_written counts those twice.
  const written = results.reduce((n, r) => n + r.rows_written, 0);
  assert.ok(written >= expected.length && written <= expected.length + Math.ceil(expected.length / 100) + results.length, String(written));
  assert.equal((await rows(user, "stripe_invoices", "stripe_id")).length, expected.length);
  const [cov] = await coverage(user, connectionId);
  assert.equal(cov.covered, '{["2025-01-01 00:00:00+00","2026-12-01 00:00:00+00")}', "recorded page by page into one range");
  const pages = results.length;
  assert.ok(pages < 40, `${pages} requests`);
});

test("live and sandbox accounts are read with their own platform key", async () => {
  const live = await connected(`acct_livee2e${randomUUID().replace(/-/g, "").slice(0, 8)}`);
  const period = { connection_id: live.connectionId, period_start: "2026-01-01T00:00:00Z", period_end: "2026-01-02T00:00:00Z" };
  const results = await untilDone("invoices", live.user, period);
  assert.equal(results.reduce((n, r) => n + r.rows_written, 0), between("invoices", live.account, sec(period.period_start), sec(period.period_end)).length);

  // A sandbox account stored as live (or the other way round) is refused by Stripe.
  for (const [account, mode] of [[`acct_e2e${randomUUID().slice(0, 8).replace(/-/g, "")}`, "live"], [live.account, "sandbox"]]) {
    const wrong = await connected(account, mode);
    const r = await call("invoices", wrong.user, { ...period, connection_id: wrong.connectionId });
    assert.ok(r.error, `${account} as ${mode}: ${JSON.stringify(r)}`);
  }
});

test("an account's own restricted key reads that account, stored encrypted and never returned", async () => {
  const user = await newUser();
  const suffix = randomUUID().replace(/-/g, "").slice(0, 10);
  const key = `rk_test_e2e${suffix}`;
  const res = await fetch(`${SUPABASE_URL}/functions/v1/source-connect`, {
    method: "POST",
    headers: { apikey: SECRET, "content-type": "application/json" },
    body: JSON.stringify({ source: "stripe", owner_id: user.id, settings: {}, credentials: { api_key: key } }),
  });
  const body = await res.json();
  assert.equal(res.status, 201, JSON.stringify(body));
  const stored = await (await fetch(`${SUPABASE_URL}/rest/v1/connections?id=eq.${body.connection_id}&select=settings,secrets`, { headers: userHeaders(user) })).json();
  assert.deepEqual(stored[0].settings, { auth: "account_key", mode: "sandbox" });
  assert.ok(!JSON.stringify(stored[0].secrets).includes(suffix), "the key is stored encrypted");

  const period = { connection_id: body.connection_id, period_start: "2026-01-01T00:00:00Z", period_end: "2026-01-02T00:00:00Z" };
  const results = await untilDone("invoices", user, period);
  const expected = between("invoices", `acct_e2e${suffix}`, sec(period.period_start), sec(period.period_end));
  assert.equal(results.reduce((n, r) => n + r.rows_written, 0), expected.length);
  assert.deepEqual((await rows(user, "stripe_invoices")).map((r) => r.stripe_id), ids(expected));

  // A secret key could write, so connect refuses it.
  const refused = await fetch(`${SUPABASE_URL}/functions/v1/source-connect`, {
    method: "POST",
    headers: { apikey: SECRET, "content-type": "application/json" },
    body: JSON.stringify({ source: "stripe", owner_id: user.id, settings: {}, credentials: { api_key: "sk_" + `test_e2e${suffix}` } }),
  });
  assert.equal(refused.status, 400);
});

test("connect needs a Stripe account id and mode; syncs fail for refused accounts and other users' connections", async () => {
  const user = await newUser();
  assert.equal((await connect(user, "cus_123")).status, 400);
  assert.equal((await connect(user, "acct_e2e1", "test")).status, 400);

  const refused = await connected("acct_other123");
  const r = await call("invoices", refused.user, { connection_id: refused.connectionId, period_start: "2026-01-01T00:00:00Z", period_end: "2026-01-02T00:00:00Z" });
  assert.ok(r.error, JSON.stringify(r));

  const a = await connected();
  const b = await connected();
  const foreign = await call("invoices", b.user, { connection_id: a.connectionId, period_start: "2026-01-01T00:00:00Z", period_end: "2026-01-02T00:00:00Z" });
  assert.ok(foreign.error, JSON.stringify(foreign));
  assert.equal((await rows(a.user, "stripe_invoices")).length, 0);
});

test("Details refuses to download a PDF from anywhere but Stripe's PDF links", async () => {
  const { user, connectionId } = await connected();
  await untilDone("invoices", user, { connection_id: connectionId, period_start: "2026-03-01T00:00:00Z", period_end: "2026-03-01T12:00:00Z" });
  const [inv] = await rows(user, "stripe_invoices");
  const res = await fetch(`${SUPABASE_URL}/rest/v1/stripe_invoices?connection_id=eq.${connectionId}&stripe_id=eq.${inv.stripe_id}`, {
    method: "PATCH",
    headers: userHeaders(user),
    body: JSON.stringify({ data: { ...inv.data, invoice_pdf: `${MOCK_URL}/_requests` } }),
  });
  assert.equal(res.status, 204);
  let r;
  for (let i = 0; i < 10; i++) {
    r = await call("details", user, { connection_id: connectionId });
    if (r.error || r.done) break;
  }
  assert.ok(r.error, JSON.stringify(r));
  const seen = await (await fetch(`${MOCK_URL}/_requests`)).json();
  assert.ok(!seen.some((c) => c.path === "/_requests"), "the foreign link is never requested");
});

test("Data - Delete All removes the Stripe rows and the archived PDFs", async () => {
  const { user, connectionId } = await connected();
  await untilDone("invoices", user, { connection_id: connectionId, period_start: "2026-04-01T00:00:00Z", period_end: "2026-04-02T00:00:00Z" });
  await untilDone("details", user, { connection_id: connectionId });
  const [inv] = await rows(user, "stripe_invoices", "stripe_id,pdf_path");
  assert.ok(inv.pdf_path);
  let out;
  for (let i = 0; i < 5; i++) {
    out = await callEngine("data-delete-all", user.token);
    assert.equal(out.error, undefined, JSON.stringify(out));
    if (out.status === "complete") break;
  }
  assert.equal(out.status, "complete");
  for (const t of ["stripe_invoices", "stripe_tax_rates"]) assert.deepEqual(await rows(user, t, "stripe_id"), [], t);
  const pdf = await fetch(`${SUPABASE_URL}/storage/v1/object/authenticated/stripe-invoice-pdfs/${inv.pdf_path}`, {
    headers: userHeaders(user),
  });
  assert.notEqual(pdf.status, 200);
});

test("disconnect removes the connection with its synchronised rows and PDFs, and only for the integration", async () => {
  const { user, connectionId } = await connected();
  const other = await connected();
  for (const c of [{ user, connectionId }, other]) {
    await untilDone("invoices", c.user, { connection_id: c.connectionId, period_start: "2026-04-01T00:00:00Z", period_end: "2026-04-02T00:00:00Z" });
    await untilDone("details", c.user, { connection_id: c.connectionId });
  }
  const [inv] = await rows(user, "stripe_invoices", "stripe_id,pdf_path");
  assert.ok(inv.pdf_path);

  const disconnect = (apikey, body) =>
    fetch(`${SUPABASE_URL}/functions/v1/source-disconnect`, {
      method: "POST",
      headers: { apikey, authorization: `Bearer ${user.token}`, "content-type": "application/json" },
      body: JSON.stringify(body),
    });
  let res = await disconnect(PUBLISHABLE, { owner_id: user.id, connection_id: connectionId });
  assert.equal(res.status, 403, "users can't call it");
  res = await disconnect(SECRET, { owner_id: other.user.id, connection_id: connectionId });
  assert.equal(res.status, 404, "the connection must belong to the owner");

  let out;
  for (let i = 0; i < 5; i++) {
    res = await disconnect(SECRET, { owner_id: user.id, connection_id: connectionId });
    out = await res.json();
    assert.equal(res.status, 200, JSON.stringify(out));
    if (out.status === "complete") break;
  }
  assert.equal(out.status, "complete");
  assert.equal(out.connection_id, connectionId);
  const table = async (u, name) => (await fetch(`${SUPABASE_URL}/rest/v1/${name}?select=connection_id&limit=1`, { headers: userHeaders(u) })).json();
  assert.deepEqual(await (await fetch(`${SUPABASE_URL}/rest/v1/connections?select=id`, { headers: userHeaders(user) })).json(), []);
  for (const t of ["stripe_invoices", "stripe_tax_rates", "sync_coverage"]) assert.deepEqual(await table(user, t), [], t);
  const pdf = await fetch(`${SUPABASE_URL}/storage/v1/object/authenticated/stripe-invoice-pdfs/${inv.pdf_path}`, { headers: userHeaders(user) });
  assert.notEqual(pdf.status, 200, "the archived PDFs are gone");
  res = await disconnect(SECRET, { owner_id: user.id, connection_id: connectionId });
  assert.equal(res.status, 404, "a removed connection is gone");

  assert.equal((await (await fetch(`${SUPABASE_URL}/rest/v1/connections?select=id`, { headers: userHeaders(other.user) })).json()).length, 1,
    "other connections stay");
  assert.ok((await rows(other.user, "stripe_invoices", "stripe_id")).length > 0);
});
