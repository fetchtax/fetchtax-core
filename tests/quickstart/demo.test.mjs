// The quickstart console's "Use demo data": the console reads the demo keys
// file (here the mock's, tests/mock/demo.mjs), connects every demo data
// source and the export of the demo period succeeds with the SKR03 defaults.
// Run by scripts/quickstart-e2e.sh.
import assert from "node:assert/strict";
import fs from "node:fs";
import { test } from "node:test";

const CONSOLE = process.env.CONSOLE_URL ?? "http://localhost:3000";
const template = JSON.parse(fs.readFileSync(new URL("../../quickstart/console/public/skr03.json", import.meta.url)));

async function call(pathname, { token, body, method = body === undefined ? "GET" : "POST" } = {}) {
  const res = await fetch(`${CONSOLE}${pathname}`, {
    method,
    headers: { ...(token ? { authorization: `Bearer ${token}` } : {}), "content-type": "application/json" },
    body: body === undefined ? undefined : JSON.stringify(body),
  });
  const text = await res.text();
  let data = text;
  try {
    data = JSON.parse(text);
  } catch { /* not JSON */ }
  return { status: res.status, data };
}

test("demo data: connect the demo sources and export the demo period", { timeout: 600_000 }, async () => {
  assert.equal((await call("/console/config")).data.demo, true);
  const email = `quickstart-demo-${Date.now()}@example.test`;
  const signup = await call("/auth/v1/signup", { body: { email, password: "correct-horse-battery" } });
  assert.equal(signup.status, 200, JSON.stringify(signup.data));
  const token = signup.data.access_token;

  const demo = await call("/console/connect-demo", { token, body: {} });
  assert.equal(demo.status, 200, JSON.stringify(demo.data));
  assert.deepEqual(demo.data.connected.map((c) => c.source), ["paypal", "shopify", "stripe"]);
  assert.deepEqual(demo.data.period, { from: "2025-03", to: "2025-03" });
  const list = await call("/rest/v1/connections?select=source,settings&order=source", { token });
  assert.deepEqual(list.data, [
    { source: "paypal", settings: { mode: "sandbox" } },
    { source: "shopify", settings: { shop: "e2e-demo", app: "custom" } },
    { source: "stripe", settings: { auth: "account_key", mode: "sandbox" } },
  ]);
  // A second click connects nothing new.
  assert.deepEqual((await call("/console/connect-demo", { token, body: {} })).data.connected, []);

  const created = await call("/functions/v1/export-create-job", {
    token,
    body: {
      period_start: "2025-03-01T00:00:00Z",
      period_end: "2025-04-01T00:00:00Z",
      connection_ids: demo.data.connected.map((c) => c.connection_id),
      datev: { consultant_number: 1001, client_number: 1, gl_account_length: template.datev.gl_account_length, fiscal_year_start_month: 1 },
      account_rules: template.account_rules,
      base_currency: "EUR",
    },
  });
  assert.equal(created.status, 200, JSON.stringify(created.data));
  let result;
  for (let i = 0; i < 500; i++) {
    const run = await call("/functions/v1/export-run", { token, body: { export_job_id: created.data.export_job_id } });
    assert.equal(run.status, 200, JSON.stringify(run.data));
    result = run.data;
    if (result.done) break;
    if (result.retry_after_seconds) await new Promise((r) => setTimeout(r, result.retry_after_seconds * 1000));
  }
  assert.equal(result.status, "complete");

  const deleted = await call("/console/delete-account", { token, body: {} });
  assert.deepEqual(deleted.data, { status: "complete" });
});
