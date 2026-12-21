import { assert, assertEquals } from "jsr:@std/assert@1";
import { type Ctx, EngineError, handle, numberSetting, upstreamError } from "./engine.ts";

const env = (values: Record<string, string>) => ({ get: (n: string) => values[n] });
const ENV = env({ SUPABASE_URL: "http://supabase.test/" });

type Seen = { method: string; url: string; body: unknown };

/**
 * Runs fn with a stand-in for the Data API that accepts every write and
 * remembers it, or answers `status` with `body` to every request.
 */
async function withSupabase(fn: (seen: Seen[]) => Promise<void>, status = 201, body: unknown = null) {
  const seen: Seen[] = [];
  const real = globalThis.fetch;
  globalThis.fetch = (async (input: Request | URL | string, init?: RequestInit) => {
    const text = typeof init?.body === "string" ? init.body : "";
    seen.push({ method: init?.method ?? "GET", url: String(input), body: text ? JSON.parse(text) : null });
    return status === 201 ? new Response(null, { status: init?.method === "PATCH" ? 204 : 201 }) : Response.json(body, { status });
  }) as typeof fetch;
  try {
    await fn(seen);
  } finally {
    globalThis.fetch = real;
  }
}

const post = (body: unknown, headers: Record<string, string> = { authorization: "Bearer t", apikey: "sb_publishable_x" }) =>
  new Request("http://localhost/fn", { method: "POST", headers, body: JSON.stringify(body) });

Deno.test("entry point: passes the inputs and the caller's token, and returns the result", () => withSupabase(async () => {
  let seen: Ctx | null = null;
  const res = await handle(async (ctx, input) => {
    seen = ctx;
    return await Promise.resolve({ echo: input.a });
  }, post({ a: 1 }), ENV, { setting: "X_BUDGET_MS", defaultMs: 5000 });
  assertEquals(res.status, 200);
  assertEquals(await res.json(), { echo: 1 });
  const ctx = seen as unknown as Ctx;
  assertEquals(ctx.api.caller, { token: "t", apikey: "sb_publishable_x" });
  assertEquals(ctx.api.baseUrl, "http://supabase.test");
  assertEquals(ctx.deadline - ctx.started, 5000);
}));

Deno.test("entry point: the budget is a setting", () => withSupabase(async () => {
  let budget = 0;
  await handle((ctx) => {
    budget = ctx.deadline - ctx.started;
    return Promise.resolve({});
  }, post({}), env({ SUPABASE_URL: "http://s", X_BUDGET_MS: "1000" }), { setting: "X_BUDGET_MS", defaultMs: 5000 });
  assertEquals(budget, 1000);
}));

Deno.test("entry point: refuses calls without a token or with a body that isn't an object", async () => {
  const handler = () => Promise.resolve({});
  let res = await handle(handler, post({}, { apikey: "sb_publishable_x" }), ENV);
  assertEquals(res.status, 401);
  assertEquals((await res.json()).code, "unauthorized");
  res = await handle(handler, post([1]), ENV);
  assertEquals(res.status, 400);
  res = await handle(handler, new Request("http://localhost/fn", { method: "GET" }), ENV);
  assertEquals(res.status, 405);
  await res.body?.cancel();
});

Deno.test("entry point: a failure answers with its code and message", () => withSupabase(async () => {
  let res = await handle(() => Promise.reject(new EngineError("FT139", 400, "period must be whole months")), post({}), ENV);
  assertEquals(res.status, 400);
  assertEquals(await res.json(), { code: "FT139", message: "period must be whole months" });
  res = await handle(() => Promise.reject(new Error("boom")), post({}), ENV);
  assertEquals(res.status, 500);
  assertEquals((await res.json()).code, "internal_error");
}));

Deno.test("entry point: records the call, its inputs and how it ended", () => withSupabase(async (seen) => {
  const res = await handle(
    () => Promise.resolve({ export_job_id: "j1", status: "building", step: "sync", done: false, files: [1, 2] }),
    new Request("http://localhost/export-run", {
      method: "POST",
      headers: { authorization: "Bearer t", apikey: "sb_publishable_x" },
      body: JSON.stringify({ export_job_id: "j1" }),
    }),
    ENV,
  );
  assertEquals(res.status, 200);
  await res.body?.cancel();
  assertEquals(seen.map((s) => `${s.method} ${s.url.replace(/\?.*$/, "")}`), [
    "POST http://supabase.test/rest/v1/engine_calls",
    "PATCH http://supabase.test/rest/v1/engine_calls",
  ]);
  const [row] = seen[0].body as Array<Record<string, unknown>>;
  assertEquals(row.function_name, "export-run");
  assertEquals(row.inputs, { export_job_id: "j1" });
  assert(seen[1].url.endsWith(`id=eq.${row.id}`));
  const done = seen[1].body as Record<string, unknown>;
  assertEquals(done.http_status, 200);
  assertEquals(done.result, { export_job_id: "j1", status: "building", step: "sync", done: false, files_count: 2 });
}));

Deno.test("entry point: records a failure with its code and message", () => withSupabase(async (seen) => {
  const res = await handle(() => Promise.reject(new EngineError("FT147", 400, "too many entries")), post({}), ENV);
  assertEquals(res.status, 400);
  await res.body?.cancel();
  const done = seen[1].body as Record<string, unknown>;
  assertEquals([done.http_status, done.error_code, done.error_message, done.result], [400, "FT147", "too many entries", null]);
}));

Deno.test("entry point: a call that can't be recorded fails before it runs", () => withSupabase(async () => {
  let ran = false;
  const res = await handle(() => {
    ran = true;
    return Promise.resolve({});
  }, post({}), ENV);
  assertEquals(res.status, 401);
  assertEquals((await res.json()).code, "unauthorized");
  assertEquals(ran, false);
}, 401, { code: "PGRST301", message: "JWT expired" }));

Deno.test("settings: numbers outside their range are a deployment error", () => {
  assertEquals(numberSetting(env({}), "N", 7, 1, 10), 7);
  assertEquals(numberSetting(env({ N: "3" }), "N", 7, 1, 10), 3);
  let failed = false;
  try {
    numberSetting(env({ N: "30" }), "N", 7, 1, 10);
  } catch (err) {
    failed = err instanceof EngineError && err.code === "misconfigured";
  }
  assert(failed);
});

Deno.test("upstream errors keep the data source's code and message", async () => {
  const stripe = await upstreamError(
    "GET /v1/invoices at stripe",
    Response.json({ error: { code: "account_invalid", message: "No such account" } }, { status: 403 }),
  );
  assertEquals(stripe.code, "account_invalid");
  assert(stripe.message.includes("No such account"));
  const paypal = await upstreamError("x", Response.json({ name: "INVALID_REQUEST", message: "bad" }, { status: 400 }));
  assertEquals(paypal.code, "INVALID_REQUEST");
  const plain = await upstreamError("x", new Response("down", { status: 503 }));
  assertEquals(plain.code, "http_503");
});
