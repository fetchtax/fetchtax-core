// End-to-end tests for the journal functions, on Stripe
// data synchronised from the Stripe mock (tests/mock/stripe.mjs). No test
// reaches Stripe.
//
// Environment (scripts/e2e.sh sets all of it):
//   MOCK_URL, SUPABASE_URL, SUPABASE_PUBLISHABLE_KEY, SUPABASE_SECRET_KEY
//
// scripts/e2e.sh sets JOURNAL_TIME_BUDGET_MS=1000.

import { test } from "node:test";
import assert from "node:assert/strict";
import { randomBytes, randomUUID } from "node:crypto";
import { between, invoice } from "../mock/stripe.mjs";
import { rate as ecbRate } from "../mock/ecb.mjs";
import { callEngine, callStep } from "./engine.mjs";

const SUPABASE_URL = must("SUPABASE_URL");
const PUBLISHABLE = must("SUPABASE_PUBLISHABLE_KEY");
const SECRET = must("SUPABASE_SECRET_KEY");
const MOCK_URL = must("MOCK_URL");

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
const admin = { apikey: SECRET, authorization: `Bearer ${SECRET}`, "content-type": "application/json" };

async function connected() {
  const user = await newUser();
  const account = `acct_e2e${randomUUID().replace(/-/g, "").slice(0, 10)}`;
  const res = await fetch(`${SUPABASE_URL}/functions/v1/source-connect`, {
    method: "POST",
    headers: { apikey: SECRET, "content-type": "application/json" },
    body: JSON.stringify({ source: "stripe", owner_id: user.id, settings: { account_id: account, mode: "sandbox" } }),
  });
  const body = await res.json();
  assert.equal(res.status, 201, JSON.stringify(body));
  return { user, account, connectionId: body.connection_id };
}

async function call(path, user, inputs = {}) {
  // stripe/invoices is the step sync-stripe-invoices, journal/build-run the
  // step journal-build-run; data/delete-all is the entry point data-delete-all.
  const token = user?.token ?? "";
  if (path.startsWith("data/")) return await callEngine(path.replace("/", "-"), token, inputs);
  const step = path.startsWith("stripe/") ? `sync-${path.replace("/", "-")}` : path.replace("/", "-");
  return await callStep(step, token, inputs);
}

async function untilDone(path, user, inputs, max = 60) {
  const results = [];
  for (let i = 0; i < max; i++) {
    const r = await call(path, user, inputs);
    assert.equal(r.error, undefined, `${path}: ${JSON.stringify(r)}`);
    results.push(r);
    if (r.done || r.status === "complete") return results;
  }
  throw new Error(`${path}: not done after ${max} requests`);
}

async function rpc(user, fn, args) {
  const res = await fetch(`${SUPABASE_URL}/rest/v1/rpc/${fn}`, { method: "POST", headers: userHeaders(user), body: JSON.stringify(args) });
  return { status: res.status, body: await res.json() };
}

async function entries(user, runId) {
  const res = await fetch(`${SUPABASE_URL}/rest/v1/journal_entries?run_id=eq.${runId}&order=per_connection_sequence_number&limit=10000`, {
    headers: userHeaders(user),
  });
  assert.equal(res.status, 200, await res.clone().text());
  return res.json();
}

const sec = (iso) => Date.parse(iso) / 1000;
const START = "2025-01-01T00:00:00Z";
const END = "2025-01-11T00:00:00Z";

/** Synchronises everything a Stripe journal run reads, except the details. */
async function syncLists(user, connectionId) {
  const period = { connection_id: connectionId, period_start: START, period_end: END };
  for (const list of ["invoices", "credit-notes", "invoice-payments", "balance-transactions"]) {
    await untilDone(`stripe/${list}`, user, period);
  }
}

test("a run turns synchronised Stripe data into balanced journal entries, after the details are complete", async () => {
  const { user, account, connectionId } = await connected();
  await syncLists(user, connectionId);

  const run = await call("journal/create-run", user, { period_start: START, period_end: END, connection_ids: [connectionId] });
  assert.equal(run.error, undefined, JSON.stringify(run));
  assert.equal(run.status, "building");
  assert.equal(run.documents_start, "2024-01-11T00:00:00+00:00");
  assert.equal(run.base_currency, "EUR");

  // Three invoices of the period have line items the lists cut off: the build
  // stops until Stripe Sync - Details has fetched them.
  const early = await call("journal/build-run", user, { journal_run_id: run.journal_run_id });
  assert.ok(early.error, JSON.stringify(early));
  let step;
  for (let i = 0; i < 20; i++) {
    step = await rpc(user, "journal_run_step", { p_run_id: run.journal_run_id });
    if (step.status !== 200 || step.body.done) break;
  }
  assert.equal(step.body.code, "FT131", JSON.stringify(step.body));

  await untilDone("stripe/details", user, { connection_id: connectionId });
  const results = await untilDone("journal/build-run", user, { journal_run_id: run.journal_run_id });
  const done = results.at(-1);
  assert.equal(done.status, "complete");

  // Expected from the mock: every invoice finalised in the window is a sale of
  // two lines (the first line has a service period, the others share one rate
  // and none); a voided invoice adds its void, a credit note one refund line,
  // and every balance transaction in the period its charge and its fee.
  const invoices = between("invoices", account, sec(START), sec(END));
  const voids = invoices.filter((i) => i.status === "void");
  const creditNotes = between("credit_notes", account, sec(START), sec(END));
  const txns = between("balance_transactions", account, sec(START), sec(END));
  const expected = (invoices.length + voids.length) * 2 + creditNotes.length + txns.length * 2;
  assert.equal(done.entry_count, expected);

  const got = await entries(user, run.journal_run_id);
  assert.deepEqual(got.map((e) => e.per_connection_sequence_number), got.map((_, i) => i + 1), "numbered without gaps");
  assert.ok(got.every((e, i) => i === 0 || e.occurred_at >= got[i - 1].occurred_at), "in order of occurrence");

  const sum = (rows) => rows.reduce((n, e) => n + Number(e.presentment_amount), 0);
  const fullTotal = (n) => invoice(account, n, { full: true }).total;
  const n = (id) => Number(id.split("_").pop());
  assert.equal(sum(got.filter((e) => e.event_type === "invoice.finalized")), invoices.reduce((t, i) => t + fullTotal(n(i.id)), 0));
  assert.equal(sum(got.filter((e) => e.event_type === "invoice.voided")), -voids.reduce((t, i) => t + fullTotal(n(i.id)), 0));
  assert.equal(sum(got.filter((e) => e.event_type === "credit_note.issued")), -creditNotes.reduce((t, c) => t + c.total, 0));
  assert.equal(sum(got.filter((e) => e.event_type === "balance_transaction.fee")), -59 * txns.length);

  const sale = got.filter((e) => e.connection_entity_id === invoices[1].id);
  assert.deepEqual(sale.map((e) => [e.vat_rate, e.credit_account, e.receivable_id, e.business_partner_country]),
    [[7, "revenue", "E2E-1", "AT"], [7, "revenue", "E2E-1", "AT"]], "tax rate from Stripe Sync - Details, number, country");
  assert.ok(sale[0].service_period_start && !sale[1].service_period_start, "the first line has the service period");
  assert.ok(sale[0].pdf_path?.endsWith(`/${invoices[1].id}.pdf`), "the sale links the archived PDF");

  const charge = got.find((e) => e.connection_entity_id === txns[3].id && e.event_type === "balance_transaction.charge");
  assert.deepEqual([charge.debit_account, charge.credit_account, charge.receivable_id, charge.business_partner_name],
    ["stripe_balance", "accounts_receivable", "E2E-3", "Customer 3"], "a charge settles the invoice its payment paid");
  assert.equal(got.filter((e) => e.credit_account === "needs_clarification").length, 0);
});

test("runs belong to their user, and Data - Delete All removes them", async () => {
  const a = await connected();
  const b = await newUser();
  const other = await rpc(b, "journal_run_create", { p_period_start: START, p_period_end: END, p_connection_ids: [a.connectionId] });
  assert.equal(other.body.code, "FT105", JSON.stringify(other.body));
  const tooLong = await rpc(a.user, "journal_run_create", { p_period_start: "2025-01-01T00:00:00Z", p_period_end: "2026-02-01T00:00:00Z", p_connection_ids: [a.connectionId] });
  assert.match(tooLong.body.message, /journal_runs_period_limit/);

  const run = await call("journal/create-run", a.user, { period_start: "2026-06-01T00:00:00Z", period_end: "2026-07-01T00:00:00Z", connection_ids: [a.connectionId], base_currency: "usd" });
  assert.equal(run.base_currency, "USD");
  const results = await untilDone("journal/build-run", a.user, { journal_run_id: run.journal_run_id });
  assert.equal(results.at(-1).entry_count, 0, "nothing synchronised, nothing posted");
  assert.equal((await rpc(b, "journal_run_step", { p_run_id: run.journal_run_id })).body.code, "FT105");

  let out;
  for (let i = 0; i < 5; i++) {
    out = await call("data/delete-all", a.user, {});
    assert.equal(out.error, undefined, JSON.stringify(out));
    if (out.status === "complete") break;
  }
  assert.equal(out.status, "complete");
  const left = await fetch(`${SUPABASE_URL}/rest/v1/journal_runs?owner_id=eq.${a.user.id}&select=id`, { headers: admin });
  assert.deepEqual(await left.json(), []);
});

async function insertRows(user, table, rows) {
  const res = await fetch(`${SUPABASE_URL}/rest/v1/${table}`, { method: "POST", headers: userHeaders(user), body: JSON.stringify(rows) });
  assert.equal(res.status, 201, await res.text());
}

const stripeInvoice = (id, finalizedAt, currency, total) => ({
  id, object: "invoice", number: id.toUpperCase(), created: finalizedAt - 60, status: "paid", currency,
  status_transitions: { finalized_at: finalizedAt }, total, total_excluding_tax: total,
  lines: { has_more: false, data: [{ id: `il_${id}`, amount: total, taxes: [] }] },
});

test("Add Exchange Rates prices every entry: the one-hour rule, then ECB rates (frankfurter.dev when the ECB is unavailable) cached per user", async () => {
  const { user, connectionId } = await connected();
  // 2026-03-04 is a Wednesday, 03-08 a Sunday, 03-10 a Tuesday, 03-11 a Wednesday.
  await insertRows(user, "stripe_invoices", [
    stripeInvoice("in_usd_wed", 1772625600, "usd", 1000),
    stripeInvoice("in_usd_sun", 1772928000, "usd", 2000),
    stripeInvoice("in_jpy", 1773100800, "jpy", 10000),
    stripeInvoice("in_chf", 1773100800, "chf", 500),
    stripeInvoice("in_usd_paid", 1773223200, "usd", 1000),
  ].map((data) => ({ connection_id: connectionId, data })));
  await insertRows(user, "stripe_invoice_payments", [{ connection_id: connectionId,
    data: { id: "inpay_1", created: 1773223500, invoice: "in_usd_paid", payment: { payment_intent: "pi_1" } } }]);
  await insertRows(user, "stripe_balance_transactions", [{ connection_id: connectionId,
    data: { id: "txn_1", created: 1773224400, type: "charge", reporting_category: "charge", amount: 950, currency: "eur",
      exchange_rate: 0.95, fee_details: [], source: { object: "charge", payment_intent: "pi_1", currency: "usd", amount: 1000 } } }]);

  const run = await call("journal/create-run", user, { period_start: "2026-03-01T00:00:00Z", period_end: "2026-04-01T00:00:00Z", connection_ids: [connectionId] });
  const early = await call("journal/add-exchange-rates", user, { journal_run_id: run.journal_run_id });
  assert.ok(early.error, JSON.stringify(early));
  assert.equal((await rpc(user, "journal_merge_sequence_numbers", { p_run_id: run.journal_run_id })).body.code, "FT138");

  await untilDone("journal/build-run", user, { journal_run_id: run.journal_run_id });
  const logStart = (await (await fetch(`${MOCK_URL}/_requests`)).json()).length;
  const r = await call("journal/add-exchange-rates", user, { journal_run_id: run.journal_run_id });
  assert.equal(r.error, undefined, JSON.stringify(r));
  assert.deepEqual({ ...r, rates_stored: undefined }, { journal_run_id: run.journal_run_id, entry_count: 6, implied: 1,
    currencies_fetched: 3, currencies_from_fallback: 1, rates_stored: undefined, priced: 4 });
  assert.ok(r.rates_stored > 0);
  const fallback = (await (await fetch(`${MOCK_URL}/_requests`)).json()).slice(logStart)
    .filter((q) => q.source === "frankfurter");
  assert.ok(fallback.length > 0 && fallback.every((q) => q.query.symbols === "CHF" && q.path === "/v1/2026-02-28..2026-03-10" && q.authorization === null),
    "only the currency the ECB couldn't serve goes to frankfurter.dev, without credentials");

  const got = Object.fromEntries((await entries(user, run.journal_run_id)).map((e) => [e.connection_entity_id, e]));
  const usd = (date, amount) => Math.round(amount / ecbRate("USD", date));
  assert.deepEqual(
    ["in_usd_wed", "in_usd_sun", "in_jpy", "in_chf", "in_usd_paid", "txn_1"].map((id) => [id, Number(got[id].base_currency_amount), got[id].exchange_rate_source]),
    [["in_usd_wed", usd("2026-03-04", 1000), "ecb"],
     ["in_usd_sun", usd("2026-03-06", 2000), "ecb"],
     ["in_jpy", Math.round(10000 / ecbRate("JPY", "2026-03-10") * 100), "ecb"],
     ["in_chf", Math.round(500 / ecbRate("CHF", "2026-03-10")), "frankfurter_dev"],
     ["in_usd_paid", 950, "implied_by_later_journal_entry"],
     ["txn_1", 950, "stripe"]],
    "weekday and Friday rates for Sunday; yen without minor units; francs from the fallback; the payment's own rate within the hour");
  assert.deepEqual(Object.values(got).map((e) => e.sequence_number).sort((a, b) => a - b), [1, 2, 3, 4, 5, 6]);

  const again = await call("journal/add-exchange-rates", user, { journal_run_id: run.journal_run_id });
  assert.equal(again.currencies_fetched, 0, "cached rates make no request");

  await insertRows(user, "stripe_invoices", [{ connection_id: connectionId, data: stripeInvoice("in_gbp", 1773100800, "gbp", 700) }]);
  const run2 = await call("journal/create-run", user, { period_start: "2026-03-01T00:00:00Z", period_end: "2026-04-01T00:00:00Z", connection_ids: [connectionId] });
  await untilDone("journal/build-run", user, { journal_run_id: run2.journal_run_id });
  const gbp = await call("journal/add-exchange-rates", user, { journal_run_id: run2.journal_run_id });
  assert.ok(gbp.error, "a currency neither the ECB nor frankfurter.dev publishes fails the request");
});
