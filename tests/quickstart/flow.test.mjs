// The quickstart's path to a first DATEV export, through the console's HTTP
// API exactly as its web UI calls it: sign up, connect PayPal and Stripe (the mock),
// export a month with the SKR03 example rules, download the ZIP, remove the
// connection and delete the account. Run by scripts/quickstart-e2e.sh.
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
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

test("first DATEV export through the console", { timeout: 600_000 }, async () => {
  const email = `quickstart-${Date.now()}@example.test`;
  const password = "correct-horse-battery";
  const signup = await call("/auth/v1/signup", { body: { email, password } });
  assert.equal(signup.status, 200, JSON.stringify(signup.data));
  const token = signup.data.access_token;
  assert.ok(token, "sign-up without email confirmation returns a session");

  // The browser can't call source-connect, only the console can.
  assert.equal((await call("/functions/v1/source-connect", { token, body: {} })).status, 403);

  const connected = await call("/console/connect", {
    token,
    body: { source: "paypal", settings: { mode: "sandbox" }, credentials: { client_id: "e2e-quickstart", client_secret: "e2e-quickstart-secret" } },
  });
  assert.equal(connected.status, 201, JSON.stringify(connected.data));
  const connectionId = connected.data.connection_id;
  // Stripe with the account's own restricted key (the mock's account acct_e2e<x>).
  const stripe = await call("/console/connect", {
    token,
    body: { source: "stripe", credentials: { api_key: `rk_test_e2eqs${Date.now()}` } },
  });
  assert.equal(stripe.status, 201, JSON.stringify(stripe.data));
  const list = await call("/rest/v1/connections?select=id,source&order=source", { token });
  assert.deepEqual(list.data, [{ id: connectionId, source: "paypal" }, { id: stripe.data.connection_id, source: "stripe" }]);

  const created = await call("/functions/v1/export-create-job", {
    token,
    body: {
      period_start: "2025-03-01T00:00:00Z",
      period_end: "2025-04-01T00:00:00Z",
      connection_ids: [connectionId, stripe.data.connection_id],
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

  const signed = await call(`/storage/v1/object/sign/${result.archive_bucket}/${result.archive_path}`, { token, body: { expiresIn: 600 } });
  assert.equal(signed.status, 200, JSON.stringify(signed.data));
  const zip = await fetch(`${CONSOLE}/storage/v1${signed.data.signedURL}&download=export.zip`);
  assert.equal(zip.status, 200);
  const file = path.join(fs.mkdtempSync(path.join(os.tmpdir(), "quickstart-")), "export.zip");
  fs.writeFileSync(file, Buffer.from(await zip.arrayBuffer()));
  execFileSync("unzip", ["-tq", file]);
  const names = execFileSync("unzip", ["-Z1", file], { encoding: "utf8" }).split("\n").filter(Boolean);
  for (const name of ["EXTF_Buchungsstapel_202503.csv", "README.txt"]) assert.ok(names.includes(name), `${name} in ${names}`);
  assert.ok(names.some((n) => /^documents_1001_1_\d{3}\.zip$/.test(n)), `a document package with the Stripe invoices in ${names}`);

  for (const id of [connectionId, stripe.data.connection_id]) {
    const removed = await call("/console/disconnect", { token, body: { connection_id: id } });
    assert.equal(removed.status, 200, JSON.stringify(removed.data));
    assert.equal(removed.data.status, "complete");
  }
  assert.deepEqual((await call("/rest/v1/connections?select=id", { token })).data, []);

  const deleted = await call("/console/delete-account", { token, body: {} });
  assert.deepEqual(deleted.data, { status: "complete" });
  assert.equal((await call("/auth/v1/token?grant_type=password", { body: { email, password } })).status, 400);
});
