// End-to-end tests for PayPal Sync - Transactions, against the PayPal mock
// (tests/mock/paypal.mjs). No test reaches PayPal.
//
// Environment (scripts/e2e.sh sets all of it):
//   MOCK_URL, SUPABASE_URL, SUPABASE_PUBLISHABLE_KEY, SUPABASE_SECRET_KEY
//
// scripts/e2e.sh sets SYNC_TIME_BUDGET_MS=300, so a
// long period takes several requests.

import { test } from "node:test";
import assert from "node:assert/strict";
import { randomBytes, randomUUID } from "node:crypto";
import { transactionsBetween } from "../mock/paypal.mjs";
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

const DAY = 86400 * 1000;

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

/** A user with a PayPal connection; dense accounts have 720 transactions a day. */
async function connected({ dense = false, credentials } = {}) {
  const user = await newUser();
  const client_id = `e2e-${dense ? "dense-" : ""}${randomUUID().slice(0, 8)}`;
  credentials ??= { client_id, client_secret: `${client_id}-secret` };
  const res = await fetch(`${SUPABASE_URL}/functions/v1/source-connect`, {
    method: "POST",
    headers: { apikey: SECRET, "content-type": "application/json" },
    body: JSON.stringify({ source: "paypal", owner_id: user.id, settings: { mode: "sandbox" }, credentials }),
  });
  const body = await res.json();
  assert.equal(res.status, 201, JSON.stringify(body));
  return { user, clientId: credentials.client_id, connectionId: body.connection_id };
}

async function sync(user, connection_id, period_start, period_end) {
  return await callStep("sync-paypal-transactions", user.token, { connection_id, period_start, period_end });
}

async function syncUntilDone(user, connectionId, start, end, max = 40) {
  const results = [];
  for (let i = 0; i < max; i++) {
    const r = await sync(user, connectionId, start, end);
    assert.equal(r.error, undefined, JSON.stringify(r));
    results.push(r);
    if (r.done) return results;
  }
  throw new Error(`not done after ${max} requests`);
}

async function stored(user, connectionId) {
  const out = [];
  for (let from = 0; ; from += 1000) {
    const res = await fetch(
      `${SUPABASE_URL}/rest/v1/paypal_transactions?select=transaction_id,event_code,initiated_at,data&connection_id=eq.${connectionId}&order=initiated_at,transaction_id&offset=${from}&limit=1000`,
      { headers: userHeaders(user) },
    );
    assert.equal(res.status, 200);
    const page = await res.json();
    out.push(...page);
    if (page.length < 1000) return out;
  }
}

async function coverage(user, connectionId) {
  const res = await fetch(`${SUPABASE_URL}/rest/v1/sync_coverage?select=entity,covered&connection_id=eq.${connectionId}`, {
    headers: userHeaders(user),
  });
  return res.json();
}

// The mock's log is shared with other test files running at the same time:
// keep a client's own calls after a position taken with mockMark().
const mockLog = async () => (await fetch(`${MOCK_URL}/_requests`)).json();
const mockMark = async () => (await mockLog()).length;
const mockRequests = async (clientId, mark = 0) =>
  (await mockLog()).slice(mark).filter((c) => c.authorization?.startsWith(`Bearer mock-${clientId}-`));
const expectedIds = (clientId, start, end) =>
  transactionsBetween(clientId, Date.parse(start), Date.parse(end) - 1).map((t) => t.transaction_info.transaction_id);

test("syncs a period into paypal_transactions, verbatim, and marks the days covered", async () => {
  const { user, clientId, connectionId } = await connected();
  const start = "2026-01-01T00:00:00Z";
  const end = "2026-01-04T00:00:00Z";
  const r = await sync(user, connectionId, start, end);
  assert.equal(r.error, undefined, JSON.stringify(r));
  assert.deepEqual({ ...r, synced_until: undefined }, {
    connection_id: connectionId, entity: "paypal_transactions", done: true, rows_written: 12, synced_until: undefined,
  });
  assert.equal(r.synced_until, "2026-01-04T00:00:00.000Z");

  const rows = await stored(user, connectionId);
  assert.deepEqual(rows.map((x) => x.transaction_id), expectedIds(clientId, start, end));
  const first = transactionsBetween(clientId, Date.parse(start), Date.parse(start))[0];
  assert.deepEqual(rows[0].data, first, "stored verbatim");
  assert.equal(new Date(rows[0].initiated_at).toISOString(), "2026-01-01T00:00:00.000Z");
  assert.ok(rows.some((x) => x.event_code === "T1107"), "refunds are kept as their own rows");

  const [cov] = await coverage(user, connectionId);
  assert.equal(cov.entity, "paypal_transactions");
  assert.match(cov.covered, /2026-01-01 00:00:00\+00.*2026-01-04 00:00:00\+00/);
});

test("a second sync of the same period requests nothing from PayPal but the refresh point", async () => {
  const { user, clientId, connectionId } = await connected();
  const start = "2026-02-01T00:00:00Z";
  const end = "2026-02-03T00:00:00Z";
  assert.equal((await sync(user, connectionId, start, end)).rows_written, 8);
  const mark = await mockMark();
  const again = await sync(user, connectionId, start, end);
  assert.equal(again.done, true);
  assert.equal(again.rows_written, 0);
  const calls = (await mockRequests(clientId, mark)).filter((c) => c.path === "/v1/reporting/transactions");
  assert.equal(calls.length, 1, JSON.stringify(calls));
  assert.equal(calls[0].query.page_size, "1");

  const wider = await syncUntilDone(user, connectionId, "2026-01-31T00:00:00Z", "2026-02-04T00:00:00Z");
  assert.equal(wider.reduce((n, r) => n + r.rows_written, 0), 8, "only the days not covered yet");
  assert.equal((await stored(user, connectionId)).length, 16);
});

test("pages through days with more than 500 transactions", async () => {
  const { user, clientId, connectionId } = await connected({ dense: true });
  const start = "2026-03-01T00:00:00Z";
  const end = "2026-03-02T00:00:00Z";
  const mark = await mockMark();
  const results = await syncUntilDone(user, connectionId, start, end);
  assert.equal(results.reduce((n, r) => n + r.rows_written, 0), 720);
  const pages = (await mockRequests(clientId, mark))
    .filter((c) => c.path === "/v1/reporting/transactions" && c.query.page_size === "500")
    .map((c) => c.query.page);
  assert.deepEqual(pages, ["1", "2"]);
  const rows = await stored(user, connectionId);
  assert.deepEqual(rows.map((x) => x.transaction_id), expectedIds(clientId, start, end));
});

test("a year takes one request per 31 days when the account is quiet", async () => {
  const { user, clientId, connectionId } = await connected();
  const start = "2025-01-01T00:00:00Z";
  const end = "2026-01-01T00:00:00Z";
  const mark = await mockMark();
  const results = await syncUntilDone(user, connectionId, start, end);
  assert.equal(results.reduce((n, r) => n + r.rows_written, 0), 365 * 4);
  const pages = (await mockRequests(clientId, mark)).filter((c) => c.path === "/v1/reporting/transactions" && c.query.page_size === "500");
  assert.equal(pages.length, 12, "365 days in pieces of 31 days, one page each");
  assert.ok(pages.every((c) => Date.parse(c.query.end_date) - Date.parse(c.query.start_date) <= 31 * DAY));
  assert.deepEqual((await stored(user, connectionId)).map((x) => x.transaction_id), expectedIds(clientId, start, end));
});

test("a long period takes several requests and each continues where the last stopped", async () => {
  const { user, clientId, connectionId } = await connected({ dense: true });
  const start = "2025-06-01T00:00:00Z";
  const end = "2025-07-11T00:00:00Z";
  const results = await syncUntilDone(user, connectionId, start, end, 200);
  assert.ok(results.length > 1, "the time budget splits the work");
  assert.ok(results.slice(0, -1).every((r) => r.done === false));
  const total = results.reduce((n, r) => n + r.rows_written, 0);
  assert.equal(total, 40 * 720);
  assert.deepEqual((await stored(user, connectionId)).map((x) => x.transaction_id), expectedIds(clientId, start, end));
});

test("the period is cut at PayPal's refresh point, about three hours ago", async () => {
  const { user, connectionId } = await connected();
  const now = Date.now();
  const r = await sync(user, connectionId, new Date(now - 2 * DAY).toISOString(), new Date(now + DAY).toISOString());
  assert.equal(r.error, undefined, JSON.stringify(r));
  assert.equal(r.done, true);
  const until = Date.parse(r.synced_until);
  assert.ok(Math.abs(until - (now - 3 * 3600 * 1000)) < 60 * 1000, r.synced_until);
  const latest = (await stored(user, connectionId)).at(-1);
  assert.ok(Date.parse(latest.initiated_at) < until);
  const [cov] = await coverage(user, connectionId);
  const coveredEnd = Date.parse(cov.covered.match(/,"?([^")\]]+)"?\)\}$/)[1]);
  assert.ok(Math.abs(coveredEnd - until) < 1000, "nothing after the refresh point counts as covered");
});

test("a period PayPal holds no data for is synchronised as empty", async () => {
  const { user, clientId, connectionId } = await connected();
  // The mock, like PayPal, answers 404 "Data for the given start date is not
  // available." for start dates more than three years back.
  const start = new Date(Date.now() - 4 * 365 * DAY).toISOString().slice(0, 10) + "T00:00:00Z";
  const end = new Date(Date.parse(start) + 40 * DAY).toISOString();
  const mark = await mockMark();
  const results = await syncUntilDone(user, connectionId, start, end);
  assert.equal(results.reduce((n, r) => n + r.rows_written, 0), 0);
  const pages = (await mockRequests(clientId, mark)).filter((c) => c.path === "/v1/reporting/transactions" && c.query.page_size === "500");
  assert.equal(pages.length, 2, "two pieces of up to 31 days");
  assert.equal((await stored(user, connectionId)).length, 0);
  const [cov] = await coverage(user, connectionId);
  assert.equal(cov.entity, "paypal_transactions", "the empty period counts as synchronised");
});

test("fails for another user's connection, an invalid period and refused credentials", async () => {
  const a = await connected();
  const b = await connected();
  const foreign = await sync(b.user, a.connectionId, "2026-01-01T00:00:00Z", "2026-01-02T00:00:00Z");
  assert.ok(foreign.error, JSON.stringify(foreign));
  assert.equal((await stored(a.user, a.connectionId)).length, 0);

  const backwards = await sync(a.user, a.connectionId, "2026-01-02T00:00:00Z", "2026-01-01T00:00:00Z");
  assert.ok(backwards.error, JSON.stringify(backwards));

  const wrong = await connected({ credentials: { client_id: "e2e-wrong", client_secret: "nope" } });
  const refused = await sync(wrong.user, wrong.connectionId, "2026-01-01T00:00:00Z", "2026-01-02T00:00:00Z");
  assert.ok(refused.error, JSON.stringify(refused));
});

test("Data - Delete All removes synchronised transactions", async () => {
  const { user, connectionId } = await connected({ dense: true });
  await syncUntilDone(user, connectionId, "2026-04-01T00:00:00Z", "2026-04-02T00:00:00Z");
  assert.equal((await stored(user, connectionId)).length, 720);
  const out = await callEngine("data-delete-all", user.token);
  assert.equal(out.error, undefined, JSON.stringify(out));
  assert.equal(out.status, "complete");
  assert.equal((await stored(user, connectionId)).length, 0);
  assert.deepEqual(await coverage(user, connectionId), []);
});
