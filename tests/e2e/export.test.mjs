// End-to-end tests for export-create-job and export-run: from a Stripe
// connection to one ZIP with the DATEV EXTF files, the PRAP file and the
// DXSO document packages, against the Stripe mock
// (tests/mock/stripe.mjs). No test reaches Stripe.
//
// Environment (scripts/e2e.sh sets all of it):
//   SUPABASE_URL, SUPABASE_PUBLISHABLE_KEY, SUPABASE_SECRET_KEY
//
// scripts/e2e.sh sets EXPORT_TIME_BUDGET_MS=1000 and
// short budgets for the syncs it calls, so a job takes many requests.

import { test } from "node:test";
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { mkdtempSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { randomBytes, randomUUID } from "node:crypto";
import { callEngine } from "./engine.mjs";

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
  return await callEngine(path.replace("/", "-"), user?.token ?? "", inputs);
}

async function rpc(user, fn, args) {
  const res = await fetch(`${SUPABASE_URL}/rest/v1/rpc/${fn}`, { method: "POST", headers: userHeaders(user), body: JSON.stringify(args) });
  return { status: res.status, body: await res.json() };
}

async function select(user, query) {
  const res = await fetch(`${SUPABASE_URL}/rest/v1/${query}`, { headers: userHeaders(user) });
  assert.equal(res.status, 200, await res.clone().text());
  return res.json();
}

const DATEV = { consultant_number: 1234567, client_number: 12345, gl_account_length: 4, fiscal_year_start_month: 1 };
// Every internal account a Stripe, Shopify or PayPal journal can post to.
const RULES = [
  { internal_account: "revenue", vat_rate: 19, external_account: "8400", external_tax_code: "3" },
  { internal_account: "revenue", external_account: "8200" },
  { internal_account: "voided_revenue", external_account: "8401" },
  { internal_account: "credit_notes", external_account: "8402" },
  { internal_account: "voided_credit_notes", external_account: "8403" },
  { internal_account: "accounts_receivable", external_account: "10000" },
  { internal_account: "stripe_balance", external_account: "1360" },
  { internal_account: "stripe_fees", external_account: "4970" },
  { internal_account: "stripe_reserved_funds", external_account: "1361" },
  { internal_account: "stripe_financing_liabilities", external_account: "3560" },
  { internal_account: "transfer_stripe_payouts", external_account: "1460" },
  { internal_account: "transfer_stripe_topups", external_account: "1461" },
  { internal_account: "contributions", external_account: "6300" },
  { internal_account: "gift_card_liability", external_account: "3272" },
  { internal_account: "revenue_marketplace_liable_vat", external_account: "8338" },
  { internal_account: "needs_clarification", external_account: "9999" },
  { internal_account: "shopify_balance", external_account: "1362" },
  { internal_account: "shopify_fees", external_account: "4971" },
  { internal_account: "shopify_reserved_funds", external_account: "1363" },
  { internal_account: "transfer_shopify_payouts", external_account: "1462" },
  { internal_account: "paypal_balance", external_account: "1364" },
  { internal_account: "paypal_fees", external_account: "4972" },
  { internal_account: "paypal_reserved_funds", external_account: "1365" },
  { internal_account: "transfer_paypal_payouts", external_account: "1463" },
  { internal_account: "transfer_paypal_topups", external_account: "1464" },
];
const JANUARY = { period_start: "2025-01-01T00:00:00Z", period_end: "2025-02-01T00:00:00Z" };

async function runUntilDone(user, jobId, max = 400) {
  const steps = new Set();
  for (let i = 0; i < max; i++) {
    const r = await call("export/run", user, { export_job_id: jobId });
    assert.equal(r.error, undefined, JSON.stringify(r));
    steps.add(r.step);
    if (r.done) return { result: r, steps };
  }
  throw new Error(`export not done after ${max} requests`);
}

test("an export job synchronises, builds, checks and renders a Stripe month into one ZIP", async () => {
  const { user, connectionId } = await connected();
  const job = await call("export/create-job", user, { ...JANUARY, connection_ids: [connectionId], datev: DATEV, account_rules: RULES });
  assert.equal(job.error, undefined, JSON.stringify(job));
  assert.equal(job.step, "sync");

  const { result, steps } = await runUntilDone(user, job.export_job_id);
  assert.ok(steps.size > 2, `resumed across requests: ${[...steps]}`);
  assert.equal(result.status, "complete");
  assert.equal(result.archive_bucket, "zip-archives");
  const pkg = `documents_${DATEV.consultant_number}_${DATEV.client_number}_001.zip`;
  assert.deepEqual(result.files.map((f) => [f.file_name, f.kind, f.stored]),
    [["README.txt", "readme", true], ["EXTF_Buchungsstapel_202501.csv", "extf", true], ["PRAP_202501.csv", "prap", true], [pkg, "dxso", true]]);

  // The month's file holds every entry of January with an amount.
  const entries = await select(user, `journal_entries?run_id=eq.${job.journal_run_id}&occurred_at=gte.2025-01-01&occurred_at=lt.2025-02-01&presentment_amount=neq.0&select=connection_entity_id&limit=100000`);
  assert.equal(result.files[1].entry_count, entries.length);
  assert.ok(entries.length > 200, `${entries.length} entries`);

  const res = await fetch(`${SUPABASE_URL}/storage/v1/object/${result.archive_bucket}/${result.archive_path}`, { headers: userHeaders(user) });
  assert.equal(res.status, 200);
  const dir = mkdtempSync(join(tmpdir(), "export-"));
  const zip = join(dir, "export.zip");
  writeFileSync(zip, Buffer.from(await res.arrayBuffer()));
  execFileSync("unzip", ["-t", zip]);
  const listing = execFileSync("unzip", ["-Z1", zip]).toString().trim().split("\n");
  assert.deepEqual(listing, ["README.txt", "EXTF_Buchungsstapel_202501.csv", "PRAP_202501.csv", pkg]);

  const extf = execFileSync("unzip", ["-p", zip, "EXTF_Buchungsstapel_202501.csv"], { maxBuffer: 64 * 1024 * 1024 }).toString("utf8");
  assert.ok(extf.startsWith("\uFEFF\"EXTF\";700;21;\"Buchungsstapel\";13;"), extf.slice(0, 80));
  const lines = extf.split("\r\n").filter((l) => l !== "");
  assert.equal(lines.length, 2 + entries.length, "header, captions, one line per entry");
  assert.ok(lines.slice(2).every((l) => l.split(";").length === 125));
  assert.ok(lines.slice(2).some((l) => /;10000;8400;"3";/.test(l)), "19% revenue on 8400 with tax code 3");
  assert.ok(lines.slice(2).some((l) => /;1360;10000;"";/.test(l)), "payments into the Stripe balance");

  const readme = execFileSync("unzip", ["-p", zip, "README.txt"]).toString("utf8");
  assert.match(readme, new RegExp(`EXTF_Buchungsstapel_202501\\.csv  ${entries.length} Buchungen`));

  // The DXSO package holds document.xml and one PDF per linked document, named
  // exactly as the Beleglinks (field 20) of the booking file name them.
  const links = new Set(lines.slice(2).map((l) => l.split(";")[19]).filter((f) => f !== '""')
    .map((f) => /^"BEDI ""([0-9A-F-]{36})"""$/.exec(f)?.[1]));
  assert.ok(links.size > 0, "invoices link their documents");
  assert.ok(!links.has(undefined), 'every Beleglink is BEDI "<GUID>"');
  assert.equal(result.files[3].entry_count, links.size);
  const inner = join(dir, pkg);
  writeFileSync(inner, execFileSync("unzip", ["-p", zip, pkg], { maxBuffer: 256 * 1024 * 1024 }));
  execFileSync("unzip", ["-t", inner]);
  const members = execFileSync("unzip", ["-Z1", inner]).toString().trim().split("\n");
  assert.equal(members[0], "document.xml");
  assert.deepEqual(new Set(members.slice(1)), new Set([...links].map((g) => `${g}.pdf`)));
  const xml = execFileSync("unzip", ["-p", inner, "document.xml"]).toString("utf8");
  assert.ok(xml.startsWith('<?xml version="1.0" encoding="utf-8"?>\n<archive xmlns="http://xml.datev.de/bedi/tps/document/v06.0"'));
  for (const g of links) assert.ok(xml.includes(`<document guid="${g}" type="2" processID="1">`), g);
  const pdf = execFileSync("unzip", ["-p", inner, members[1]]);
  assert.equal(pdf.subarray(0, 5).toString("latin1"), "%PDF-", "the archived PDF");
  assert.ok(readme.includes(`${pkg}  ${links.size} Belege`), "the README lists the package");

  // The PRAP file: the January invoices whose 30-day service period runs into
  // February, each with its shares of 24 months from January on.
  const prap = execFileSync("unzip", ["-p", zip, "PRAP_202501.csv"]).toString("utf8").split("\r\n").filter((l) => l !== "");
  assert.ok(prap[0].startsWith("\uFEFFEreignis;Rechnungsnr.;Geschäftspartner;GP-Land;Erlöskonto;Debitorkonto;Datum;Startdatum;Enddatum;Laufzeit;Netto;Rest;01.2025;02.2025;"));
  assert.equal(prap.length - 1, result.files[2].entry_count);
  assert.ok(result.files[2].entry_count > 0);
  for (const line of prap.slice(1)) {
    const f = line.split(";");
    assert.equal(f.length, 12 + 24);
    const cents = (v) => Math.round(Number(v.replace(",", ".")) * 100);
    assert.equal(f.slice(12).reduce((n, v) => n + cents(v), 0), cents(f[10]), `shares add up to Netto: ${line}`);
    assert.equal(cents(f[11]), f.slice(13).reduce((n, v) => n + cents(v), 0), `Rest is what follows January: ${line}`);
  }
  assert.ok(readme.includes(`PRAP_202501.csv  ${prap.length - 1} Positionen`), "the README lists the PRAP file");

  const again = await call("export/run", user, { export_job_id: job.export_job_id });
  assert.deepEqual({ ...again, expires_at: undefined }, { ...result, expires_at: undefined }, "a complete job returns the same result");

  for (let i = 0; i < 20 && (await call("data/delete-all", user, {})).status !== "complete"; i++);
  assert.deepEqual(await select(user, "export_jobs?select=id"), []);
  const gone = await fetch(`${SUPABASE_URL}/storage/v1/object/${result.archive_bucket}/${result.archive_path}`, { headers: userHeaders(user) });
  assert.notEqual(gone.status, 200);
});

test("a long-running Shopify bulk operation is checked less often, and Export - Run says when to call again", async () => {
  const user = await newUser();
  const shop = `e2e-stuck${randomUUID().replace(/-/g, "").slice(0, 10)}`;
  const res = await fetch(`${SUPABASE_URL}/functions/v1/source-connect`, {
    method: "POST",
    headers: { apikey: SECRET, "content-type": "application/json" },
    body: JSON.stringify({ source: "shopify", owner_id: user.id, settings: { shop, app: "public" } }),
  });
  const { connection_id: connectionId } = await res.json();
  assert.equal(res.status, 201);
  const job = await call("export/create-job", user, { period_start: "2026-11-01T00:00:00Z", period_end: "2026-12-01T00:00:00Z", connection_ids: [connectionId], datev: DATEV, account_rules: RULES });
  assert.equal(job.error, undefined, JSON.stringify(job));

  const first = await call("export/run", user, { export_job_id: job.export_job_id });
  assert.equal(first.done, false);
  assert.equal(first.retry_after_seconds, 0, "in its first hour the operation is checked every 5 seconds, within the run");

  // The operation has now run for two hours and was just checked.
  const now = Date.now();
  const patch = await fetch(`${SUPABASE_URL}/rest/v1/shopify_bulk_operations?connection_id=eq.${connectionId}&status=eq.RUNNING`, {
    method: "PATCH",
    headers: { ...userHeaders(user), prefer: "return=representation" },
    body: JSON.stringify({ submitted_at: new Date(now - 2 * 3600 * 1000).toISOString(), checked_at: new Date(now).toISOString() }),
  });
  assert.equal(patch.status, 200, await patch.clone().text());
  assert.equal((await patch.json()).length, 1);

  const started = Date.now();
  const second = await call("export/run", user, { export_job_id: job.export_job_id });
  assert.equal(second.done, false);
  assert.ok(second.retry_after_seconds > 10 && second.retry_after_seconds <= 60, `retry after ${second.retry_after_seconds} s`);
  assert.ok(Date.now() - started < 20000, "the run returns instead of waiting");
});

test("an export job synchronises a Shopify shop through its bulk operations into one ZIP", async () => {
  const user = await newUser();
  const shop = `e2e-${randomUUID().replace(/-/g, "").slice(0, 10)}`;
  const res = await fetch(`${SUPABASE_URL}/functions/v1/source-connect`, {
    method: "POST",
    headers: { apikey: SECRET, "content-type": "application/json" },
    body: JSON.stringify({ source: "shopify", owner_id: user.id, settings: { shop, app: "public" } }),
  });
  const { connection_id: connectionId } = await res.json();
  assert.equal(res.status, 201);
  const NOVEMBER = { period_start: "2026-11-01T00:00:00Z", period_end: "2026-12-01T00:00:00Z" };
  const job = await call("export/create-job", user, { ...NOVEMBER, connection_ids: [connectionId], datev: DATEV, account_rules: RULES });
  assert.equal(job.error, undefined, JSON.stringify(job));

  const { result } = await runUntilDone(user, job.export_job_id, 600);
  assert.equal(result.status, "complete");
  assert.deepEqual(result.files.map((f) => f.file_name), ["README.txt", "EXTF_Buchungsstapel_202611.csv"]);
  const ops = await select(user, `shopify_bulk_operations?select=status&connection_id=eq.${connectionId}`);
  assert.ok(ops.length >= 13 && ops.every((o) => o.status === "LOADED"), "orders updated from 12 months back up to now, 31 days per operation");

  const entries = await select(user, `journal_entries?run_id=eq.${job.journal_run_id}&occurred_at=gte.2026-11-01&occurred_at=lt.2026-12-01&presentment_amount=neq.0&select=connection_entity_type,exchange_rate_source&limit=100000`);
  assert.equal(result.files[1].entry_count, entries.length);
  assert.ok(entries.some((e) => e.connection_entity_type === "shopify_agreement"));
  assert.ok(entries.some((e) => e.connection_entity_type === "shopify_balance_transaction" && e.exchange_rate_source === "shopify"),
    "a USD payment carries Shopify's settlement rate");

  const zipRes = await fetch(`${SUPABASE_URL}/storage/v1/object/${result.archive_bucket}/${result.archive_path}`, { headers: userHeaders(user) });
  assert.equal(zipRes.status, 200);
  const dir = mkdtempSync(join(tmpdir(), "export-"));
  const zip = join(dir, "export.zip");
  writeFileSync(zip, Buffer.from(await zipRes.arrayBuffer()));
  const extf = execFileSync("unzip", ["-p", zip, "EXTF_Buchungsstapel_202611.csv"], { maxBuffer: 64 * 1024 * 1024 }).toString("utf8");
  const lines = extf.split("\r\n").filter((l) => l !== "").slice(2);
  assert.equal(lines.length, entries.length);
  assert.ok(lines.some((l) => /;10000;8400;"3";/.test(l)), "19% revenue");
  assert.ok(lines.some((l) => /;10000;3272;"";/.test(l)), "gift cards to the gift card liability");
  assert.ok(lines.some((l) => /;1362;10000;"";/.test(l)), "payments into the Shopify balance");
  assert.ok(lines.some((l) => /;(1362;4971|4971;1362);"";/.test(l)), "Shopify fees");
});

test("an export job synchronises a PayPal account into one ZIP", async () => {
  const user = await newUser();
  const clientId = `e2e-${randomUUID().slice(0, 8)}`;
  const res = await fetch(`${SUPABASE_URL}/functions/v1/source-connect`, {
    method: "POST",
    headers: { apikey: SECRET, "content-type": "application/json" },
    body: JSON.stringify({ source: "paypal", owner_id: user.id, settings: { mode: "sandbox" }, credentials: { client_id: clientId, client_secret: `${clientId}-secret` } }),
  });
  const { connection_id: connectionId } = await res.json();
  assert.equal(res.status, 201);
  const job = await call("export/create-job", user, { ...JANUARY, connection_ids: [connectionId], datev: DATEV, account_rules: RULES });
  assert.equal(job.error, undefined, JSON.stringify(job));

  const { result } = await runUntilDone(user, job.export_job_id);
  assert.equal(result.status, "complete");
  assert.deepEqual(result.files.map((f) => f.file_name), ["README.txt", "EXTF_Buchungsstapel_202501.csv"]);
  // The mock has one transaction every 6 hours, each with a fee.
  const entries = await select(user, `journal_entries?run_id=eq.${job.journal_run_id}&select=event_type,presentment_currency,exchange_rate_source&limit=100000`);
  assert.equal(entries.length, 31 * 4 * 2);
  assert.equal(result.files[1].entry_count, entries.length);
  assert.ok(entries.some((e) => e.event_type === "paypal_transaction.t1107"), "refunds");
  assert.ok(entries.filter((e) => e.presentment_currency === "USD").every((e) => e.exchange_rate_source !== null), "USD is priced");

  const zipRes = await fetch(`${SUPABASE_URL}/storage/v1/object/${result.archive_bucket}/${result.archive_path}`, { headers: userHeaders(user) });
  assert.equal(zipRes.status, 200);
  const dir = mkdtempSync(join(tmpdir(), "export-"));
  const zip = join(dir, "export.zip");
  writeFileSync(zip, Buffer.from(await zipRes.arrayBuffer()));
  const csv = execFileSync("unzip", ["-p", zip, "EXTF_Buchungsstapel_202501.csv"], { maxBuffer: 64 * 1024 * 1024 }).toString("utf8");
  assert.match(csv, /;1364;/, "the PayPal clearing account");
  assert.match(csv, /;4972;/, "PayPal fees");
});

test("an entry without an external account stops the job before any file is written", async () => {
  const { user, connectionId } = await connected();
  const job = await call("export/create-job", user, { ...JANUARY, connection_ids: [connectionId], datev: DATEV,
    account_rules: RULES.filter((r) => r.internal_account !== "stripe_fees") });
  let failed;
  for (let i = 0; i < 400 && !failed; i++) {
    const r = await call("export/run", user, { export_job_id: job.export_job_id });
    if (r.error) failed = r;
    else assert.ok(!r.done);
  }
  assert.ok(failed, "the job fails");
  const plan = await rpc(user, "export_job_plan_files", { p_job_id: job.export_job_id });
  assert.equal(plan.body.code, "FT140", JSON.stringify(plan.body));
  assert.deepEqual(await select(user, `export_job_files?job_id=eq.${job.export_job_id}&select=file_name`), []);

  const other = await newUser();
  assert.deepEqual(await select(other, `export_jobs?id=eq.${job.export_job_id}&select=id`), [], "other users never see a job");
  const bad = await call("export/create-job", user, { ...JANUARY, period_start: "2025-01-15T00:00:00Z", connection_ids: [connectionId],
    datev: DATEV, account_rules: RULES });
  assert.ok(bad.error, "whole months only");
});
