// End-to-end tests: call the engine's edge functions the way an integration
// would (tests/e2e/engine.mjs), against a local Supabase stack in Docker.
//
//   node --test tests/e2e/
//
// Environment (scripts/e2e.sh sets all of it):
//   SUPABASE_URL, SUPABASE_PUBLISHABLE_KEY, SUPABASE_SECRET_KEY
//
// The secret key plays the integration's part only: creating test users and
// checking from outside that nothing is left behind (ground rules 6.1).
// Source files live in the test-only bucket e2e-sources (tests/e2e/fixtures.sql),
// standing in for files that the integration stored.

import { test } from "node:test";
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { mkdtempSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { randomBytes, randomUUID } from "node:crypto";
import { callEngine, callStep } from "./engine.mjs";

const SUPABASE_URL = must("SUPABASE_URL");
const PUBLISHABLE = must("SUPABASE_PUBLISHABLE_KEY");
const SECRET = must("SUPABASE_SECRET_KEY");

function must(name) {
  const v = process.env[name];
  if (!v) throw new Error(`${name} is required`);
  return v.replace(/\/+$/, "");
}

const MIB = 1024 * 1024;

async function newUser() {
  const email = `e2e-${randomUUID()}@example.test`;
  const password = randomBytes(18).toString("base64url");
  const admin = { apikey: SECRET, authorization: `Bearer ${SECRET}`, "content-type": "application/json" };
  let res = await fetch(`${SUPABASE_URL}/auth/v1/admin/users`, {
    method: "POST",
    headers: admin,
    body: JSON.stringify({ email, password, email_confirm: true }),
  });
  const created = await res.json();
  assert.equal(res.status, 200, JSON.stringify(created));
  const { id } = created;
  res = await fetch(`${SUPABASE_URL}/auth/v1/token?grant_type=password`, {
    method: "POST",
    headers: { apikey: PUBLISHABLE, "content-type": "application/json" },
    body: JSON.stringify({ email, password }),
  });
  assert.equal(res.status, 200);
  const { access_token } = await res.json();
  return { id, token: access_token };
}

/**
 * Calls an entry point, named like "data/delete-all" for data-delete-all, or
 * runs a ZIP step on its own, "zip/create-job" for zip-create-job. A call
 * that fails comes back as { error, code, status }.
 */
async function call(name, user, inputs = {}) {
  const token = user?.token ?? "";
  if (name.startsWith("zip/")) return await callStep(name.replace("/", "-"), token, inputs);
  return await callEngine(name.replace("/", "-"), token, inputs);
}

/**
 * A failed call passes on the failed Supabase request's code and message
 * (ground rules 2.11). The tests also check why by sending the same request
 * to Supabase directly.
 */
function assertFailed(res, label = "") {
  assert.equal(typeof res.error, "string", `${label} should fail: ${JSON.stringify(res)}`);
}

async function createDirect(user, files) {
  const res = await rest(user, "rpc/zip_job_create", {
    method: "POST",
    body: JSON.stringify({ p_files: files, p_file_name: null }),
  });
  assert.ok(res.status >= 400, `zip_job_create should fail: ${JSON.stringify(res.body)}`);
  return res.body;
}

async function buildDirect(user, jobId) {
  const res = await fetch(`${SUPABASE_URL}/functions/v1/test-step/zip-build-job`, {
    method: "POST",
    headers: { apikey: PUBLISHABLE, authorization: `Bearer ${user.token}`, "content-type": "application/json" },
    body: JSON.stringify({ job_id: jobId }),
  });
  return res.json();
}

async function upload(user, bucket, path, bytes) {
  const res = await fetch(`${SUPABASE_URL}/storage/v1/object/${bucket}/${path}`, {
    method: "POST",
    headers: {
      apikey: PUBLISHABLE,
      authorization: `Bearer ${user.token}`,
      "content-type": "application/octet-stream",
      "x-upsert": "true",
    },
    body: bytes,
  });
  return { status: res.status, body: await res.text() };
}

async function rest(user, path, init = {}) {
  const res = await fetch(`${SUPABASE_URL}/rest/v1/${path}`, {
    ...init,
    headers: {
      apikey: PUBLISHABLE,
      authorization: `Bearer ${user.token}`,
      "content-type": "application/json",
      ...(init.headers ?? {}),
    },
  });
  const text = await res.text();
  return { status: res.status, body: text ? JSON.parse(text) : null };
}

const admin = { apikey: SECRET, authorization: `Bearer ${SECRET}`, "content-type": "application/json" };

/** Every file under a user's prefix in a bucket, as the integration's admin sees it. */
async function listFiles(bucket, userId) {
  const files = [];
  const queue = [userId];
  while (queue.length) {
    const prefix = queue.pop();
    const res = await fetch(`${SUPABASE_URL}/storage/v1/object/list/${bucket}`, {
      method: "POST",
      headers: admin,
      body: JSON.stringify({ prefix, limit: 1000 }),
    });
    for (const o of await res.json()) {
      if (o.id === null) queue.push(`${prefix}/${o.name}`);
      else files.push(`${bucket}/${prefix}/${o.name}`);
    }
  }
  return files.sort();
}

/** What is left of a user in the engine's bucket and tables. */
async function leftovers(userId) {
  const rows = [];
  for (const table of ["zip_jobs", "zip_job_members", "engine_calls", "source_requests"]) {
    const res = await fetch(`${SUPABASE_URL}/rest/v1/${table}?owner_id=eq.${userId}&select=owner_id`, { headers: admin });
    rows.push(...(await res.json()).map(() => table));
  }
  return { files: await listFiles("zip-archives", userId), rows };
}

/** Stores source files the way the integration would, under the user's prefix. */
async function storeSources(user, files) {
  const dir = randomUUID();
  const refs = [];
  for (const f of files) {
    const path = `${user.id}/${dir}/${f.path ?? f.name}`;
    const r = await upload(user, "e2e-sources", path, f.data);
    assert.equal(r.status, 200, r.body);
    refs.push({ bucket: "e2e-sources", path, name: f.name });
  }
  return refs;
}

async function createJob(user, files, fileName) {
  const created = await call("zip/create-job", user, { files: await storeSources(user, files), file_name: fileName });
  assert.equal(created.error, undefined, JSON.stringify(created));
  return created;
}

async function buildUntilDone(user, jobId) {
  const phases = [];
  for (let i = 0; i < 100; i++) {
    const res = await call("zip/build-job", user, { job_id: jobId });
    if (res.error || res.status === "complete") return { res, phases };
    phases.push(res.phase);
  }
  throw new Error("build did not finish");
}

const userA = await newUser();
const userB = await newUser();

test("calls without a valid access token fail", async () => {
  // The functions don't validate the token themselves (ground rules 2.5):
  // without one they refuse the call, and an invalid one makes the first
  // Supabase request fail.
  const inputs = {
    "zip/create-job": { files: [{ bucket: "e2e-sources", path: "x/a.txt" }] },
    "zip/build-job": { job_id: randomUUID() },
    "data/purge-expired": {},
    "data/delete-all": {},
  };
  for (const [fn, input] of Object.entries(inputs)) {
    for (const user of [null, { token: "not-a-token" }]) {
      const res = await call(fn, user, input);
      assert.equal(res.status, 401, `${fn}: ${JSON.stringify(res)}`);
    }
  }
});

test("builds a ZIP from stored files across resumable requests and it unpacks intact", async () => {
  const files = [
    { name: "readme.txt", data: Buffer.from("hello from fetchtax-core\n") },
    { name: "invoices/2026/big.bin", path: "big.bin", data: randomBytes(15 * MIB + 123) },
    { name: "invoices/2026/Rechnung März.pdf", path: "rechnung.pdf", data: randomBytes(70_000) },
    { name: "empty.txt", data: Buffer.alloc(0) },
  ];
  const job = await createJob(userA, files, "export.zip");
  assert.equal(job.status, "building");
  assert.equal(job.member_count, files.length);

  const { res, phases } = await buildUntilDone(userA, job.job_id);
  assert.equal(res.error, undefined, JSON.stringify(res));
  assert.equal(res.status, "complete");
  assert.equal(res.member_count, files.length);
  // With 6 MiB steps the 15 MiB file takes several checksum steps, then the
  // archive takes several write steps, each in its own request.
  assert.ok(phases.filter((p) => p === "checksum").length >= 3, `phases: ${phases}`);
  assert.ok(phases.filter((p) => p === "write").length >= 2, `phases: ${phases}`);
  assert.equal(phases.lastIndexOf("checksum") < phases.indexOf("write"), true, `phases: ${phases}`);

  // The engine hands back where the archive is; other features read it from
  // Storage with the user's token. There is no download link.
  assert.equal(res.download_url, undefined);
  assert.equal(res.archive_bucket, "zip-archives");
  assert.equal(res.archive_path, `${userA.id}/${job.job_id}.zip`);
  assert.equal(res.file_name, "export.zip");
  const download = await fetch(`${SUPABASE_URL}/storage/v1/object/authenticated/${res.archive_bucket}/${res.archive_path}`, {
    headers: { apikey: PUBLISHABLE, authorization: `Bearer ${userA.token}` },
  });
  assert.equal(download.status, 200);
  const zip = Buffer.from(await download.arrayBuffer());
  assert.equal(zip.length, res.archive_size);

  const dir = mkdtempSync(join(tmpdir(), "zip-e2e-"));
  const path = join(dir, "export.zip");
  writeFileSync(path, zip);
  execFileSync("unzip", ["-t", path]);
  for (const f of files) {
    const content = execFileSync("unzip", ["-p", path, f.name.replace(/[[\]*?]/g, "\\$&")], { maxBuffer: 64 * MIB });
    assert.ok(content.equals(f.data), `content of ${f.name}`);
  }

  // Building again is safe and returns the same archive.
  const again = await call("zip/build-job", userA, { job_id: job.job_id });
  assert.equal(again.error, undefined);
  assert.equal(again.status, "complete");
  assert.equal(again.archive_size, res.archive_size);
  assert.equal(again.archive_path, res.archive_path);
});

test("a name defaults to the last segment of the source path", async () => {
  const [ref] = await storeSources(userA, [{ name: "x", path: "folder/report.pdf", data: Buffer.from("r") }]);
  const created = await call("zip/create-job", userA, { files: [{ bucket: ref.bucket, path: ref.path }] });
  assert.equal(created.error, undefined, JSON.stringify(created));
  const members = await rest(userA, `zip_job_members?job_id=eq.${created.job_id}&select=name`);
  assert.deepEqual(members.body, [{ name: "report.pdf" }]);
});

test("one user can never reach another user's jobs or files", async () => {
  const job = await createJob(userA, [{ name: "secret.txt", data: Buffer.from("A only") }]);
  const built = await buildUntilDone(userA, job.job_id);
  assert.equal(built.res.error, undefined);

  assertFailed(await call("zip/build-job", userB, { job_id: job.job_id }));
  assert.equal((await buildDirect(userB, job.job_id)).code, "job_not_found");

  assert.deepEqual((await rest(userB, `zip_jobs?id=eq.${job.job_id}`)).body, []);
  assert.deepEqual((await rest(userB, `zip_job_members?job_id=eq.${job.job_id}`)).body, []);
  const patch = await rest(userB, `zip_jobs?id=eq.${job.job_id}`, {
    method: "PATCH",
    body: JSON.stringify({ file_name: "pwned.zip" }),
    headers: { prefer: "return=representation" },
  });
  assert.deepEqual(patch.body, []);

  const archive = await fetch(`${SUPABASE_URL}/storage/v1/object/authenticated/zip-archives/${job.archive_path}`, {
    headers: { apikey: PUBLISHABLE, authorization: `Bearer ${userB.token}` },
  });
  assert.ok(archive.status >= 400, "another user's archive must not be readable");

  // B can't zip A's source files: they look like missing files to B.
  const [members] = [(await rest(userA, `zip_job_members?job_id=eq.${job.job_id}&select=source_bucket,source_path`)).body];
  const files = members.map((m) => ({ bucket: m.source_bucket, path: m.source_path }));
  assertFailed(await call("zip/create-job", userB, { files }));
  assert.equal((await createDirect(userB, files)).code, "ZIP07");
});

test("a job can't be created from files that don't exist", async () => {
  const [ref] = await storeSources(userA, [{ name: "a", data: Buffer.from("a") }]);
  const files = [ref, { bucket: "e2e-sources", path: `${userA.id}/nope/missing.pdf` }];
  assertFailed(await call("zip/create-job", userA, { files }));
  const err = await createDirect(userA, files);
  assert.equal(err.code, "ZIP07");
  assert.match(err.details, /missing\.pdf/);
});

test("a source file that changes during the build fails the job", async () => {
  const sources = await storeSources(userA, [
    { name: "a.bin", data: randomBytes(1000) },
    { name: "b.bin", data: randomBytes(1000) },
  ]);
  const created = await call("zip/create-job", userA, { files: sources });
  assert.equal(created.error, undefined);
  // The integration replaces b.bin with different content of the same size.
  assert.equal((await upload(userA, "e2e-sources", sources[1].path, randomBytes(1000))).status, 200);

  const { res } = await buildUntilDone(userA, created.job_id);
  assertFailed(res);
  const [job] = (await rest(userA, `zip_jobs?id=eq.${created.job_id}&select=status,error_code`)).body;
  assert.deepEqual(job, { status: "failed", error_code: "source_changed" });
});

test("limits and invalid requests fail, with the documented errors from Supabase", async () => {
  const [one] = await storeSources(userA, [{ name: "one", data: Buffer.from("1") }]);
  const [huge, max] = await storeSources(userA, [
    { name: "huge.bin", data: Buffer.alloc(100 * MIB + 1) },
    { name: "max.bin", data: Buffer.alloc(100 * MIB) },
  ]);
  const cases = [
    // The same stored file may appear under many names; 20001 members is one too many.
    ["too many files", Array.from({ length: 20001 }, (_, i) => ({ ...one, name: `f${i}` })), "23514", /zip_job_members_count_limit/],
    ["invalid name", [{ ...one, name: "../etc/passwd" }], "23514", /zip_job_members_name_valid/],
    ["duplicate name", [{ ...one, name: "a" }, { ...one, name: "a" }], "23505", /zip_job_members_name_unique/],
    ["no files", [], "ZIP01"],
    ["no path", [{ name: "x" }], "ZIP01"],
    ["file too big", [huge], "23514", /zip_job_members_size_limit/],
    // 36 x 100 MiB is more than the 3.5 GiB an archive may have.
    ["archive too large", Array.from({ length: 36 }, (_, i) => ({ ...max, name: `part-${i}.bin` })), "23514", /zip_jobs_archive_size_limit/],
  ];
  for (const [label, files, code, pattern] of cases) {
    assertFailed(await call("zip/create-job", userA, { files }), label);
    const err = await createDirect(userA, files);
    assert.equal(err.code, code, `${label}: ${JSON.stringify(err)}`);
    if (pattern) assert.match(err.message, pattern, label);
  }
});

test("Data - Purge Expired removes expired jobs and their archives, and never the sources", async () => {
  const user = await newUser();
  const keep = await createJob(user, [{ name: "keep.txt", data: Buffer.from("keep") }]);
  const expire = await createJob(user, [{ name: "old.txt", data: Buffer.from("old") }]);
  assert.equal((await buildUntilDone(user, expire.job_id)).res.error, undefined);
  const sources = await listFiles("e2e-sources", user.id);
  assert.equal(sources.length, 2);

  // Let time pass: the test moves expires_at into the past as admin. Users
  // can't do that themselves, because an update may not hide the row.
  const past = new Date(Date.now() - 60_000).toISOString();
  const patched = await fetch(`${SUPABASE_URL}/rest/v1/zip_jobs?id=eq.${expire.job_id}`, {
    method: "PATCH",
    headers: admin,
    body: JSON.stringify({ expires_at: past }),
  });
  assert.equal(patched.status, 204);
  // Expired rows are hidden at once, before anything is deleted.
  assert.deepEqual((await rest(user, `zip_jobs?id=eq.${expire.job_id}`)).body, []);

  const res = await call("data/purge-expired", user);
  assert.equal(res.error, undefined, JSON.stringify(res));
  assert.equal(res.status, "complete");
  assert.equal(res.files_deleted, 1);
  assert.equal(res.rows_deleted, 1);

  const left = await leftovers(user.id);
  assert.deepEqual(left.files, []);
  assert.deepEqual(left.rows.filter((t) => t.startsWith("zip_")).sort(), ["zip_job_members", "zip_jobs"]);
  assert.ok(left.rows.includes("engine_calls"), "the request log hasn't expired yet");
  assert.equal((await rest(user, `zip_jobs?id=eq.${keep.job_id}&select=id`)).body.length, 1);
  assert.deepEqual(await listFiles("e2e-sources", user.id), sources, "source files are not the engine's to delete");

  const again = await call("data/purge-expired", user);
  assert.equal(again.error, undefined);
  assert.equal(again.files_deleted, 0);
});

test("Data - Delete All leaves nothing of the user in the engine, and never touches the sources", async () => {
  const user = await newUser();
  const job = await createJob(user, [{ name: "a.txt", data: Buffer.from("a") }, { name: "b.txt", data: Buffer.from("b") }]);
  assert.equal((await buildUntilDone(user, job.job_id)).res.error, undefined);
  await createJob(user, [{ name: "c.txt", data: Buffer.from("c") }]);
  const sources = await listFiles("e2e-sources", user.id);
  const other = await leftovers(userB.id);
  // The request log holds one row per engine call, the delete itself included.
  const calls = (await leftovers(user.id)).rows.filter((t) => t === "engine_calls").length;
  assert.ok(calls >= 3, "the calls so far are recorded");

  const res = await call("data/delete-all", user);
  assert.equal(res.error, undefined, JSON.stringify(res));
  assert.equal(res.status, "complete");
  assert.equal(res.files_deleted, 1);
  assert.equal(res.rows_deleted, 2 + calls + 1, "the two jobs and every recorded call");
  assert.deepEqual(await leftovers(user.id), { files: [], rows: [] });
  assert.deepEqual(await leftovers(userB.id), other, "another user's data is untouched");
  assert.deepEqual(await listFiles("e2e-sources", user.id), sources, "source files are not the engine's to delete");
});
