import { assert, assertEquals } from "jsr:@std/assert@1";
import { type AdapterSpec, AdapterError, handleConnect, handleDisconnect, sourceFetch, type SourceRequest } from "./adapter.ts";
import { importKey, open, seal } from "./secrets.ts";
import { paypal } from "./sources/paypal.ts";
import { SOURCES } from "./sources/index.ts";

const KEY = btoa(String.fromCharCode(...new Uint8Array(32).map((_, i) => i + 1)));
const OWNER = "00000000-0000-4000-8000-00000000000a";
const CONN = "00000000-0000-4000-8000-0000000000c1";

Deno.test("secrets: sealed values open only for their own connection", async () => {
  const key = await importKey(KEY);
  const sealed = await seal(key, CONN, OWNER, { api_key: "k" });
  assertEquals(await open(key, CONN, OWNER, sealed), { api_key: "k" });
  assertEquals(await open(key, "00000000-0000-4000-8000-0000000000c2", OWNER, sealed), null);
  assertEquals(await open(key, CONN, "00000000-0000-4000-8000-00000000000b", sealed), null);
  assertEquals(await open(key, CONN, OWNER, { ...sealed, ct: btoa("tampered") }), null);
  assertEquals(await open(key, CONN, OWNER, null), null);
});

Deno.test("secrets: the key must be 32 bytes", async () => {
  let failed = false;
  try {
    await importKey(btoa("short"));
  } catch {
    failed = true;
  }
  assert(failed);
});

// A fake Supabase and data source behind one fetch.
type Call = { url: string; method: string; headers: Headers; body: string | null };

async function harness(opts: { secrets?: unknown; source?: string; upstream?: (c: Call) => Response } = {}) {
  const key = await importKey(KEY);
  const sealed = opts.secrets === undefined
    ? await seal(key, CONN, OWNER, { client_id: "id", client_secret: "secret" })
    : opts.secrets;
  const calls: Call[] = [];
  const fetcher = (async (input: string | URL | Request, init?: RequestInit) => {
    const call: Call = {
      url: String(input),
      method: init?.method ?? "GET",
      headers: new Headers(init?.headers),
      body: typeof init?.body === "string" ? init.body : null,
    };
    calls.push(call);
    const url = new URL(call.url);
    if (url.host === "supabase.test" && url.pathname === "/rest/v1/connections") {
      if (call.method === "GET") {
        if (call.headers.get("authorization") !== "Bearer user-token") return new Response("{}", { status: 401 });
        return Response.json([{
          id: CONN,
          owner_id: OWNER,
          source: opts.source ?? "paypal",
          settings: { mode: "sandbox" },
          secrets: sealed,
        }]);
      }
      if (call.headers.get("apikey") !== "sb_secret_test") return new Response("{}", { status: 401 });
      const row = JSON.parse(call.body ?? "{}");
      return Response.json([{ id: row.id ?? url.searchParams.get("id")?.replace("eq.", "") }], { status: 201 });
    }
    if (url.host === "supabase.test" && url.pathname === "/rest/v1/rpc/connection_files") return Response.json([]);
    if (url.host === "supabase.test" && url.pathname === "/rest/v1/rpc/connection_disconnect") {
      return Response.json({ rows_deleted: 3, done: true });
    }
    if (url.pathname.endsWith("/v1/oauth2/token")) {
      return Response.json({ access_token: "pp-token", expires_in: 32400 });
    }
    return opts.upstream?.(call) ??
      new Response(JSON.stringify({ ok: true }), {
        status: 200,
        headers: { "content-type": "application/json", "paypal-debug-id": "d1", "set-cookie": "x=y" },
      });
  }) as typeof fetch;
  const env = new Map([
    ["SUPABASE_URL", "http://supabase.test"],
    ["ADAPTER_KEY_ENCRYPTION_KEY", KEY],
    ["ADAPTER_PAYPAL_BASE_URL", "http://mock.test/paypal"],
  ]);
  const deps = { env: { get: (n: string) => env.get(n) }, fetch: fetcher };
  const call = (fn: "connect" | "disconnect", body: unknown, headers: Record<string, string>, method = "POST") => {
    const req = new Request(`http://localhost/source-${fn}`, {
      method,
      headers,
      body: method === "POST" ? JSON.stringify(body) : undefined,
    });
    return fn === "connect" ? handleConnect(SOURCES, req, deps) : handleDisconnect(req, deps);
  };
  const send = (request: SourceRequest, caller = { token: "user-token", apikey: "sb_publishable_test" }, spec = paypal) =>
    sourceFetch(spec, caller, CONN, request, { env: { get: (n) => env.get(n) }, fetch: fetcher });
  return { calls, call, send, key };
}

/** The AdapterError a call throws. */
async function refusal(p: Promise<unknown>): Promise<AdapterError> {
  try {
    await p;
  } catch (err) {
    if (err instanceof AdapterError) return err;
    throw err;
  }
  throw new Error("expected the request to be refused");
}

const USER = { authorization: "Bearer user-token", apikey: "sb_publishable_test" };

Deno.test("signing: signs and sends an allowed request, passing only selected headers", async () => {
  const h = await harness();
  const res = await h.send({
    method: "GET",
    path: "/v1/reporting/transactions",
    query: { start_date: "2026-01-01T00:00:00Z", page: 2, fields: ["all"] },
    headers: { Accept: "application/json", Authorization: "Bearer injected" },
  });
  assertEquals(res.status, 200);
  assertEquals(await res.json(), { ok: true });
  const upstream = h.calls.at(-1)!;
  assertEquals(
    upstream.url,
    "http://mock.test/paypal/v1/reporting/transactions?start_date=2026-01-01T00%3A00%3A00Z&page=2&fields=all",
  );
  assertEquals(upstream.headers.get("authorization"), "Bearer pp-token");
});

Deno.test("signing: paths outside the allowlist are refused before anything is read", async () => {
  const h = await harness();
  for (const path of ["/v1/payments/payouts", "/v1/reporting/transactions/../x", "/v1//reporting/transactions"]) {
    const err = await refusal(h.send({ method: "GET", path }));
    assert([400, 403].includes(err.status), `${path}: ${err.status}`);
  }
  const post = await refusal(h.send({ method: "POST", path: "/v1/reporting/transactions" }));
  assertEquals(post.code, "path_not_allowed");
  assertEquals(h.calls.length, 0);
});

Deno.test("signing: needs the user's token, and refuses unknown or foreign connections", async () => {
  const h = await harness();
  const other = await refusal(h.send({ path: "/v1/reporting/balances" }, { token: "someone-else", apikey: "sb_publishable_test" }));
  assertEquals(other.status, 401);

  const stripe = await harness({ source: "stripe" });
  const foreign = await refusal(stripe.send({ path: "/v1/reporting/balances" }));
  assertEquals(foreign.code, "connection_not_found");
});

Deno.test("signing: secrets that don't decrypt are refused", async () => {
  const h = await harness({ secrets: { v: 1, iv: "AAAAAAAAAAAAAAAA", ct: "AAAA" } });
  const err = await refusal(h.send({ path: "/v1/reporting/balances" }));
  assertEquals(err.code, "secrets_invalid");
});

Deno.test("signing: the data source's response comes back unchanged", async () => {
  const h = await harness({ upstream: () => new Response('{"name":"RATE_LIMIT_REACHED"}', { status: 429, headers: { "retry-after": "2" } }) });
  const res = await h.send({ path: "/v1/reporting/balances" });
  assertEquals(res.status, 429);
  assertEquals(res.headers.get("retry-after"), "2");
  assertEquals(await res.json(), { name: "RATE_LIMIT_REACHED" });
});

Deno.test("source-connect and source-disconnect take only POST", async () => {
  const h = await harness();
  for (const fn of ["connect", "disconnect"] as const) {
    const res = await h.call(fn, null, { apikey: "sb_secret_test" }, "GET");
    assertEquals(res.status, 405);
    assertEquals(res.headers.get("x-adapter-error"), "method_not_allowed");
  }
});

Deno.test("the registry lists every data source under its own name", () => {
  assertEquals(Object.keys(SOURCES).sort(), ["paypal", "shopify", "stripe"]);
  for (const [name, spec] of Object.entries(SOURCES)) assertEquals(spec.source, name);
});

Deno.test("connect: needs the secret key and stores encrypted credentials", async () => {
  const h = await harness();
  let res = await h.call("connect", { source: "paypal", owner_id: OWNER, credentials: { client_id: "a", client_secret: "b" } }, USER);
  assertEquals(res.status, 403);

  res = await h.call(
    "connect",
    { source: "paypal", owner_id: OWNER, settings: { mode: "sandbox", extra: 1 }, credentials: { client_id: "a", client_secret: "b" } },
    { apikey: "sb_secret_test" },
  );
  assertEquals(res.status, 201);
  const { connection_id } = await res.json();
  const insert = h.calls.at(-1)!;
  const row = JSON.parse(insert.body!);
  assertEquals(row.id, connection_id);
  assertEquals(row.source, "paypal");
  assertEquals(row.settings, { mode: "sandbox" });
  assert(!insert.body!.includes('"b"'), "the client secret must not be stored in clear");
  assertEquals(await open(h.key, connection_id, OWNER, row.secrets), { client_id: "a", client_secret: "b" });
});

Deno.test("connect: invalid input is refused", async () => {
  const h = await harness();
  const secret = { apikey: "sb_secret_test" };
  for (const body of [
    { source: "paypal", owner_id: "nope", credentials: { client_id: "a", client_secret: "b" } },
    { source: "paypal", owner_id: OWNER, credentials: { client_id: "a" } },
    { source: "paypal", owner_id: OWNER, settings: { mode: "prod" }, credentials: { client_id: "a", client_secret: "b" } },
    { owner_id: OWNER, settings: { mode: "sandbox" }, credentials: { client_id: "a", client_secret: "b" } },
    { source: "PayPal", owner_id: OWNER, settings: { mode: "sandbox" }, credentials: { client_id: "a", client_secret: "b" } },
    { source: "toString", owner_id: OWNER },
    { source: ["paypal"], owner_id: OWNER },
  ]) {
    const res = await h.call("connect", body, secret);
    assertEquals(res.status, 400, JSON.stringify(body));
    assertEquals(res.headers.get("x-adapter-error"), "bad_request", JSON.stringify(body));
  }
  assertEquals(h.calls.length, 0, "nothing is stored");
});

Deno.test("connect: the data source in the body picks the adapter", async () => {
  const h = await harness();
  const res = await h.call(
    "connect",
    { source: "stripe", owner_id: OWNER, settings: { account_id: "acct_1", mode: "live" } },
    { apikey: "sb_secret_test" },
  );
  assertEquals(res.status, 201);
  const row = JSON.parse(h.calls.at(-1)!.body!);
  assertEquals([row.source, row.settings, row.secrets], ["stripe", { account_id: "acct_1", mode: "live" }, null]);
});

Deno.test("connect: replacing a connection filters on its data source", async () => {
  const h = await harness();
  const res = await h.call(
    "connect",
    { source: "stripe", owner_id: OWNER, connection_id: CONN, settings: { account_id: "acct_1", mode: "live" } },
    { apikey: "sb_secret_test" },
  );
  assertEquals(res.status, 200);
  const patch = h.calls.at(-1)!;
  assertEquals(patch.method, "PATCH");
  assert(patch.url.includes(`id=eq.${CONN}&owner_id=eq.${OWNER}&source=eq.stripe`), patch.url);
});

Deno.test("AdapterSpec errors keep their code", () => {
  const spec: Pick<AdapterSpec, "source"> = { source: "x" };
  const err = new AdapterError("bad_request", 400, spec.source);
  assertEquals(err.code, "bad_request");
});

Deno.test("disconnect: needs the secret key and valid ids", async () => {
  const h = await harness();
  let res = await h.call("disconnect", { owner_id: OWNER, connection_id: CONN }, USER);
  assertEquals(res.status, 403);
  assertEquals(res.headers.get("x-adapter-error"), "forbidden");
  res = await h.call("disconnect", { owner_id: OWNER, connection_id: "nope" }, { apikey: "sb_secret_test" });
  assertEquals(res.status, 400);
  assertEquals(res.headers.get("x-adapter-error"), "bad_request");
});

Deno.test("disconnect: needs no data source", async () => {
  const h = await harness();
  const res = await h.call("disconnect", { owner_id: OWNER, connection_id: CONN }, { apikey: "sb_secret_test" });
  assertEquals(res.status, 200);
  assertEquals(await res.json(), { connection_id: CONN, status: "complete", files_deleted: 0, rows_deleted: 3 });
  const rpc = h.calls.find((c) => c.url.includes("/rpc/connection_disconnect"))!;
  assertEquals(JSON.parse(rpc.body!), { p_connection_id: CONN, p_owner_id: OWNER, p_limit: 20000 });
});
