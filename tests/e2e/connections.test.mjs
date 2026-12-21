// End-to-end tests for connections, source-connect and source-disconnect
// (ground rules 2.12-2.15, 3.10), against the local stack and the data source mock
// (tests/mock). No test reaches a real data source.
//
// Environment (scripts/e2e.sh sets all of it):
//   MOCK_URL, SUPABASE_URL, SUPABASE_PUBLISHABLE_KEY, SUPABASE_SECRET_KEY
//
// The secret key plays the integration's part: it creates test users and
// vouches for an account when it calls POST source-connect.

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

const userHeaders = (user) => ({
  apikey: PUBLISHABLE,
  authorization: `Bearer ${user.token}`,
  "content-type": "application/json",
});

/** The integration's call: the secret key, no user token. */
async function connect(body, apikey = SECRET) {
  const res = await fetch(`${SUPABASE_URL}/functions/v1/source-connect`, {
    method: "POST",
    headers: { apikey, "content-type": "application/json" },
    body: JSON.stringify({ source: "paypal", ...body }),
  });
  return { status: res.status, error: res.headers.get("x-adapter-error"), body: await res.json() };
}

/** A sync's call, signed by the adapter's module with the stored credentials. */
const sync = (user, connection_id, period_start = "2026-01-01T00:00:00Z", period_end = "2026-01-02T00:00:00Z") =>
  callStep("sync-paypal-transactions", user.token, { connection_id, period_start, period_end });

async function rows(user, query = "") {
  const res = await fetch(`${SUPABASE_URL}/rest/v1/connections?select=*${query}`, { headers: userHeaders(user) });
  assert.equal(res.status, 200);
  return res.json();
}

function paypalAccount() {
  const client_id = `e2e-${randomUUID().slice(0, 8)}`;
  return { client_id, client_secret: `${client_id}-secret` };
}

const userA = await newUser();
const userB = await newUser();
const accountA = paypalAccount();
const created = await connect({ owner_id: userA.id, settings: { mode: "sandbox" }, credentials: accountA });

test("connect stores a connection the user can read, with the secrets encrypted", async () => {
  assert.equal(created.status, 201, JSON.stringify(created.body));
  const [row] = await rows(userA);
  assert.equal(row.id, created.body.connection_id);
  assert.equal(row.owner_id, userA.id);
  assert.equal(row.source, "paypal");
  assert.deepEqual(row.settings, { mode: "sandbox" });
  assert.equal(row.secrets.v, 1);
  assert.ok(!JSON.stringify(row.secrets).includes(accountA.client_secret), "secrets are not stored in clear text");
  assert.ok(!JSON.stringify(row.secrets).includes(accountA.client_id));
  assert.deepEqual(await rows(userB), [], "another user sees nothing");
});

test("connect needs the secret key", async () => {
  const body = { owner_id: userA.id, settings: { mode: "sandbox" }, credentials: paypalAccount() };
  const withPublishable = await connect(body, PUBLISHABLE);
  assert.equal(withPublishable.status, 403);
  assert.equal(withPublishable.error, "forbidden");
  const withToken = await fetch(`${SUPABASE_URL}/functions/v1/source-connect`, {
    method: "POST",
    headers: userHeaders(userA),
    body: JSON.stringify({ source: "paypal", ...body }),
  });
  assert.equal(withToken.status, 403);
  assert.equal((await rows(userA)).length, 1, "nothing was written");
});

test("connect rejects bad input", async () => {
  const noMode = await connect({ owner_id: userA.id, credentials: paypalAccount() });
  assert.equal(noMode.status, 400);
  const noSecret = await connect({ owner_id: userA.id, settings: { mode: "live" }, credentials: { client_id: "x" } });
  assert.equal(noSecret.status, 400);
  const unknownOwner = await connect({ owner_id: randomUUID(), settings: { mode: "live" }, credentials: paypalAccount() });
  assert.notEqual(unknownOwner.status, 201);
  for (const source of [undefined, "mollie", "PayPal", "toString"]) {
    const res = await connect({ source, owner_id: userA.id, settings: { mode: "sandbox" }, credentials: paypalAccount() });
    assert.equal(res.status, 400, String(source));
    assert.equal(res.error, "bad_request", String(source));
    assert.match(res.body.message, /paypal, shopify, stripe/);
  }
  assert.equal((await rows(userA)).length, 1, "nothing was written");
});

test("users can't write connections themselves", async () => {
  const insert = await fetch(`${SUPABASE_URL}/rest/v1/connections`, {
    method: "POST",
    headers: userHeaders(userA),
    body: JSON.stringify({ owner_id: userA.id, source: "paypal", settings: {}, secrets: {} }),
  });
  assert.equal(insert.status, 403);
  const update = await fetch(`${SUPABASE_URL}/rest/v1/connections?id=eq.${created.body.connection_id}`, {
    method: "PATCH",
    headers: { ...userHeaders(userA), prefer: "return=representation" },
    body: JSON.stringify({ settings: { mode: "live" } }),
  });
  assert.equal(update.status, 403);
  assert.deepEqual((await rows(userA))[0].settings, { mode: "sandbox" });
});

test("a sync reaches the data source with the stored credentials, never the user's token", async () => {
  const logStart = (await (await fetch(`${MOCK_URL}/_requests`)).json()).length;
  let r;
  for (let i = 0; i < 10 && !r?.done; i++) {
    r = await sync(userA, created.body.connection_id);
    assert.equal(r.error, undefined, JSON.stringify(r));
  }
  assert.equal(r.done, true);
  // The period's end is exclusive.
  const expected = transactionsBetween(accountA.client_id, Date.parse("2026-01-01T00:00:00Z"), Date.parse("2026-01-02T00:00:00Z") - 1);
  const stored = await (await fetch(
    `${SUPABASE_URL}/rest/v1/paypal_transactions?select=transaction_id&connection_id=eq.${created.body.connection_id}`,
    { headers: userHeaders(userA) },
  )).json();
  assert.deepEqual(stored.map((t) => t.transaction_id).sort(), expected.map((t) => t.transaction_info.transaction_id).sort());

  const seen = (await (await fetch(`${MOCK_URL}/_requests`)).json()).slice(logStart);
  assert.ok(seen.some((q) => q.path === "/v1/oauth2/token" && q.authorization.startsWith("Basic ")));
  const call = seen.find((q) => q.path === "/v1/reporting/transactions" && q.authorization?.startsWith(`Bearer mock-${accountA.client_id}-`));
  assert.ok(call, "the call reached the data source with the connection's own token");
  assert.ok(!seen.some((q) => q.authorization?.includes(userA.token)), "the user's token never reaches the data source");
});

test("a sync refuses other users' connections and calls without a token", async () => {
  const id = created.body.connection_id;
  const foreign = await sync(userB, id);
  assert.equal(foreign.status, 404);
  assert.equal(foreign.code, "connection_not_found");
  // Without a token, an entry point refuses the call before any step runs.
  const anonymous = await fetch(`${SUPABASE_URL}/functions/v1/export-run`, {
    method: "POST",
    headers: { apikey: PUBLISHABLE, "content-type": "application/json" },
    body: JSON.stringify({ export_job_id: id }),
  });
  assert.equal(anonymous.status, 401);
  assert.equal((await anonymous.json()).code, "unauthorized");
});

test("connect with a connection_id replaces that connection's credentials", async () => {
  const user = await newUser();
  const first = await connect({ owner_id: user.id, settings: { mode: "sandbox" }, credentials: { client_id: "e2e-wrong", client_secret: "nope" } });
  assert.equal(first.status, 201);
  const broken = await sync(user, first.body.connection_id);
  assert.equal(broken.status, 502, "PayPal refuses the credentials");
  assert.equal(broken.code, "upstream_auth_failed");

  const fixed = await connect({ owner_id: user.id, connection_id: first.body.connection_id, settings: { mode: "sandbox" }, credentials: paypalAccount() });
  assert.equal(fixed.status, 200, JSON.stringify(fixed.body));
  assert.equal(fixed.body.connection_id, first.body.connection_id);
  const ok = await sync(user, first.body.connection_id);
  assert.equal(ok.error, undefined, JSON.stringify(ok));

  const otherOwner = await connect({ owner_id: userB.id, connection_id: first.body.connection_id, settings: { mode: "sandbox" }, credentials: paypalAccount() });
  assert.equal(otherOwner.status, 404, "a connection_id only updates the owner's own connection");

  const otherSource = await connect({
    source: "stripe",
    owner_id: user.id,
    connection_id: first.body.connection_id,
    settings: { account_id: "acct_e2eOtherSource", mode: "sandbox" },
  });
  assert.equal(otherSource.status, 404, "nor turns it into another data source's connection");
  assert.equal(otherSource.error, "connection_not_found");
  assert.equal((await rows(user))[0].source, "paypal");
});

test("users can delete their connections, and Data - Delete All removes them", async () => {
  const user = await newUser();
  const a = await connect({ owner_id: user.id, settings: { mode: "sandbox" }, credentials: paypalAccount() });
  const b = await connect({ owner_id: user.id, settings: { mode: "sandbox" }, credentials: paypalAccount() });
  const del = await fetch(`${SUPABASE_URL}/rest/v1/connections?id=eq.${a.body.connection_id}`, {
    method: "DELETE",
    headers: userHeaders(user),
  });
  assert.equal(del.status, 204);
  assert.deepEqual((await rows(user)).map((r) => r.id), [b.body.connection_id]);

  const out = await callEngine("data-delete-all", user.token);
  assert.equal(out.error, undefined, JSON.stringify(out));
  assert.deepEqual(await rows(user), []);
  assert.equal((await rows(userA)).length, 1, "other users keep theirs");
});
