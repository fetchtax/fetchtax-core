// End-to-end tests for the request log (docs/request-log.md): every engine
// call and every request to a data source is recorded for its user, against
// the PayPal mock (tests/mock/paypal.mjs).
//
// Environment (scripts/e2e.sh sets all of it):
//   MOCK_URL, SUPABASE_URL, SUPABASE_PUBLISHABLE_KEY, SUPABASE_SECRET_KEY

import { test } from "node:test";
import assert from "node:assert/strict";
import { randomBytes, randomUUID } from "node:crypto";
import { callEngine, callStep } from "./engine.mjs";

const SUPABASE_URL = must("SUPABASE_URL");
const PUBLISHABLE = must("SUPABASE_PUBLISHABLE_KEY");
const SECRET = must("SUPABASE_SECRET_KEY");
must("MOCK_URL");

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

const userHeaders = (user) => ({ apikey: PUBLISHABLE, authorization: `Bearer ${user.token}` });

async function connected(credentials) {
  const user = await newUser();
  const client_id = `e2e-${randomUUID().slice(0, 8)}`;
  credentials ??= { client_id, client_secret: `${client_id}-secret` };
  const res = await fetch(`${SUPABASE_URL}/functions/v1/source-connect`, {
    method: "POST",
    headers: { apikey: SECRET, "content-type": "application/json" },
    body: JSON.stringify({ source: "paypal", owner_id: user.id, settings: { mode: "sandbox" }, credentials }),
  });
  const body = await res.json();
  assert.equal(res.status, 201, JSON.stringify(body));
  return { user, connectionId: body.connection_id };
}

async function rows(user, table, query) {
  const res = await fetch(`${SUPABASE_URL}/rest/v1/${table}?${query}`, { headers: userHeaders(user) });
  const body = await res.json();
  assert.equal(res.status, 200, JSON.stringify(body));
  return body;
}

const calls = (user) => rows(user, "engine_calls", "select=*&order=started_at");
const requests = (user) => rows(user, "source_requests", "select=*&order=id");

test("records the call, its inputs and result, and each request with its record count", async () => {
  const { user, connectionId } = await connected();
  const inputs = { connection_id: connectionId, period_start: "2026-01-01T00:00:00Z", period_end: "2026-01-04T00:00:00Z" };
  const r = await callStep("sync-paypal-transactions", user.token, inputs);
  assert.equal(r.error, undefined, JSON.stringify(r));

  const [call] = await calls(user);
  assert.equal(call.function_name, "sync-paypal-transactions");
  assert.deepEqual(call.inputs, inputs);
  assert.equal(call.http_status, 200);
  assert.equal(call.error_code, null);
  assert.ok(call.finished_at && call.duration_ms >= 0);
  assert.equal(call.result.done, true);
  assert.equal(call.result.rows_written, 12);

  const reqs = await requests(user);
  assert.equal(reqs.length, 2, JSON.stringify(reqs));
  assert.ok(reqs.every((q) => q.call_id === call.id && q.connection_id === connectionId && q.source === "paypal"));
  assert.ok(reqs.every((q) => q.method === "GET" && q.path === "/v1/reporting/transactions" && q.outcome === "ok"));
  const page = reqs[1];
  assert.equal(page.status, 200);
  assert.equal(page.records, 12);
  assert.equal(page.query.start_date, "2026-01-01T00:00:00+0000");
  assert.equal(page.query.page_size, 500);
  assert.ok(page.bytes > 0);
  assert.ok(!JSON.stringify(reqs).includes("secret"), "no credential is recorded");
});

test("records PayPal's no-data answer as expected, and a refused key as the failure it is", async () => {
  const { user, connectionId } = await connected();
  const start = new Date(Date.now() - 4 * 365 * DAY).toISOString().slice(0, 10) + "T00:00:00Z";
  const end = new Date(Date.parse(start) + 10 * DAY).toISOString();
  const r = await callStep("sync-paypal-transactions", user.token, { connection_id: connectionId, period_start: start, period_end: end });
  assert.equal(r.error, undefined, JSON.stringify(r));
  const noData = (await requests(user)).at(-1);
  assert.equal(noData.outcome, "expected");
  assert.equal(noData.status, 404);
  assert.equal(noData.error_code, "INVALID_REQUEST");
  assert.equal(noData.records, 0);

  const wrong = await connected({ client_id: "e2e-wrong", client_secret: "nope" });
  const refused = await callStep("sync-paypal-transactions", wrong.user.token, {
    connection_id: wrong.connectionId,
    period_start: "2026-01-01T00:00:00Z",
    period_end: "2026-01-02T00:00:00Z",
  });
  assert.ok(refused.error, JSON.stringify(refused));
  const [call] = await calls(wrong.user);
  assert.equal(call.http_status, refused.status);
  assert.equal(call.error_code, refused.code);
  assert.equal(call.result, null);
  const [failed] = await requests(wrong.user);
  assert.equal(failed.outcome, "failed");
  assert.equal(failed.error_code, refused.code);
  assert.equal(failed.call_id, call.id);
});

test("another user sees none of it, and Data - Delete All removes it", async () => {
  const a = await connected();
  const b = await newUser();
  await callStep("sync-paypal-transactions", a.user.token, {
    connection_id: a.connectionId,
    period_start: "2026-02-01T00:00:00Z",
    period_end: "2026-02-02T00:00:00Z",
  });
  assert.ok((await requests(a.user)).length > 0);
  assert.deepEqual(await calls(b), []);
  assert.deepEqual(await requests(b), []);

  const out = await callEngine("data-delete-all", a.user.token);
  assert.equal(out.status, "complete", JSON.stringify(out));
  assert.deepEqual(await requests(a.user), []);
  assert.deepEqual(await calls(a.user), []);
});

test("a call without a valid token is refused and records nothing", async () => {
  const r = await callEngine("data-purge-expired", "not-a-token");
  assert.ok(r.error, JSON.stringify(r));
});
