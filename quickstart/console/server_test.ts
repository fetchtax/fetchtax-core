// Unit tests of the console server, with a fake Supabase.
//   deno test --allow-read quickstart/console/

import { assert, assertEquals } from "jsr:@std/assert@1";
import { type Config, handler } from "./server.ts";

const USER = "11111111-1111-4111-8111-111111111111";
const CONN = "22222222-2222-4222-8222-222222222222";
const config: Config = {
  supabaseUrl: "http://supabase.test",
  publishableKey: "sb_publishable_test",
  secretKey: "sb_secret_test",
  sources: ["paypal", "shopify", "stripe"],
  publicDir: new URL("./public", import.meta.url).pathname,
};

type Call = { url: string; method: string; headers: Headers; body: string };

function fake(answer: (call: Call) => Response, overrides: Partial<Config> = {}) {
  const calls: Call[] = [];
  const fetchImpl = (async (input: string | URL | Request, init?: RequestInit) => {
    const body = init?.body ? await new Response(init.body).text() : "";
    const call = { url: String(input), method: init?.method ?? "GET", headers: new Headers(init?.headers), body };
    calls.push(call);
    return answer(call);
  }) as typeof fetch;
  return { calls, serve: handler({ ...config, ...overrides }, fetchImpl) };
}

const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: { "content-type": "application/json" } });

function supabase(call: Call): Response {
  if (call.url.endsWith("/auth/v1/user")) {
    return call.headers.get("authorization") === "Bearer user-token" ? json({ id: USER }) : json({ msg: "bad jwt" }, 401);
  }
  if (call.url.includes("/rest/v1/connections")) return json([{ source: "paypal" }]);
  if (call.url.endsWith("/functions/v1/source-connect")) return json({ connection_id: CONN }, 201);
  if (call.url.endsWith("/functions/v1/source-disconnect")) return json({ connection_id: CONN, status: "complete" });
  return json({ ok: true });
}

const post = (path: string, body: unknown, token = "user-token") =>
  new Request(`http://console.test${path}`, {
    method: "POST",
    headers: { authorization: `Bearer ${token}`, "content-type": "application/json" },
    body: JSON.stringify(body),
  });

Deno.test("proxied calls carry the user's token and the publishable key, never a key from the browser", async () => {
  const { calls, serve } = fake(supabase);
  const res = await serve(new Request("http://console.test/rest/v1/connections?select=id", {
    headers: { authorization: "Bearer user-token", apikey: "sb_secret_from_browser" },
  }));
  assertEquals(res.status, 200);
  assertEquals(calls[0].url, "http://supabase.test/rest/v1/connections?select=id");
  assertEquals(calls[0].headers.get("apikey"), "sb_publishable_test");
  assertEquals(calls[0].headers.get("authorization"), "Bearer user-token");
});

Deno.test("the browser can't call source-connect or source-disconnect", async () => {
  const { calls, serve } = fake(supabase);
  for (
    const path of [
      "/functions/v1/source-connect",
      "/functions/v1/source-disconnect/",
      "/functions/v1/source-connect/anything",
      "/functions/v1//Source-Connect",
      "/functions/v1/source%2Ddisconnect",
    ]
  ) {
    const res = await serve(post(path, { source: "paypal", owner_id: USER }));
    assertEquals(res.status, 403, path);
  }
  assertEquals(calls.length, 0);
});

Deno.test("connect stores the connection for the signed-in user with the secret key", async () => {
  const { calls, serve } = fake(supabase);
  const res = await serve(post("/console/connect", {
    source: "shopify",
    owner_id: "33333333-3333-4333-8333-333333333333",
    settings: { shop: "my-shop", app: "public" },
    credentials: { client_id: "id", client_secret: "secret" },
  }));
  assertEquals(res.status, 201);
  const connect = calls.find((c) => c.url.endsWith("/functions/v1/source-connect"));
  assert(connect);
  assertEquals(connect.headers.get("apikey"), "sb_secret_test");
  const body = JSON.parse(connect.body);
  assertEquals(body.source, "shopify");
  assertEquals(body.owner_id, USER); // from the token, not from the request
  assertEquals(body.settings, { shop: "my-shop", app: "custom" }); // never the deployment's public app
  assertEquals(body.credentials, { client_id: "id", client_secret: "secret" });
});

Deno.test("connect stores Stripe only with the account's own key, never a platform account id", async () => {
  const { calls, serve } = fake(supabase);
  const res = await serve(post("/console/connect", {
    source: "stripe",
    settings: { account_id: "acct_someone_else", mode: "live" },
    credentials: { api_key: "rk_test_e2eConsole1" },
  }));
  assertEquals(res.status, 201);
  const body = JSON.parse(calls.find((c) => c.url.endsWith("/source-connect"))!.body);
  assertEquals(body.settings, { mode: "live" });
  assertEquals(body.credentials, { api_key: "rk_test_e2eConsole1" });
});

Deno.test("connect needs a valid session and an offered source", async () => {
  const { serve } = fake(supabase);
  assertEquals((await serve(post("/console/connect", { source: "paypal" }, "expired"))).status, 401);
  assertEquals((await serve(post("/console/connect", { source: "mollie" }))).status, 400);
  assertEquals((await serve(post("/console/connect", { source: "stripe", settings: {} }))).status, 400);
});

Deno.test("disconnect removes the connection for the signed-in user, without its data source", async () => {
  const { calls, serve } = fake(supabase);
  const res = await serve(post("/console/disconnect", { connection_id: CONN, owner_id: "33333333-3333-4333-8333-333333333333" }));
  assertEquals(res.status, 200);
  assertEquals(calls.length, 2); // the user, then source-disconnect
  const disconnect = calls[1];
  assertEquals(disconnect.url, "http://supabase.test/functions/v1/source-disconnect");
  assertEquals(disconnect.headers.get("apikey"), "sb_secret_test");
  assertEquals(JSON.parse(disconnect.body), { owner_id: USER, connection_id: CONN }); // owner from the token
});

Deno.test("disconnect passes on the refusal for a connection the user doesn't have", async () => {
  const { serve } = fake((call) =>
    call.url.endsWith("/source-disconnect") ? json({ code: "connection_not_found", message: "no connection" }, 404) : supabase(call)
  );
  const res = await serve(post("/console/disconnect", { connection_id: CONN }));
  assertEquals(res.status, 404);
  assertEquals((await res.json()).code, "connection_not_found");
});

Deno.test("delete-account deletes the data with the user's token, then the user", async () => {
  let rounds = 0;
  const { calls, serve } = fake((call) => {
    if (call.url.endsWith("/functions/v1/data-delete-all")) return json({ status: ++rounds < 2 ? "more" : "complete" });
    return supabase(call);
  });
  const res = await serve(post("/console/delete-account", {}));
  assertEquals(res.status, 200);
  const deletes = calls.filter((c) => c.url.endsWith("/data-delete-all"));
  assertEquals(deletes.length, 2);
  assertEquals(deletes[0].headers.get("authorization"), "Bearer user-token");
  const admin = calls.at(-1)!;
  assertEquals(admin.method, "DELETE");
  assertEquals(admin.url, `http://supabase.test/auth/v1/admin/users/${USER}`);
  assertEquals(admin.headers.get("apikey"), "sb_secret_test");
});

Deno.test("serves the UI and nothing outside public/", async () => {
  const { serve } = fake(supabase);
  const index = await serve(new Request("http://console.test/"));
  assertEquals(index.status, 200);
  assert((await index.text()).includes("fetchtax"));
  assertEquals((await serve(new Request("http://console.test/../server.ts"))).status, 404);
  assertEquals((await serve(new Request("http://console.test/%2e%2e/server.ts"))).status, 404);
});

// ------------------------------------------------------------- demo keys --

const DEMO_URL = "https://demo.test/demo-keys.json";
const demoFile = {
  period: { from: "2026-01", to: "2026-03" },
  sources: {
    paypal: { settings: { mode: "live" }, credentials: { client_id: "demo-id", client_secret: "demo-secret" } },
    shopify: { settings: { shop: "fetchtax-demo" }, credentials: { client_id: "demo-id", client_secret: "demo-secret" } },
    stripe: { credentials: { api_key: "rk_test_e2edemo01" } },
  },
};

function demoSupabase(file: unknown, existing: Array<{ source: string }> = []) {
  return (call: Call): Response => {
    if (call.url === DEMO_URL) return json(file);
    if (call.url.includes("/rest/v1/connections")) return json(existing);
    return supabase(call);
  };
}

Deno.test("config says whether demo keys are available", async () => {
  for (const [overrides, demo] of [[{}, false], [{ demoKeysUrl: DEMO_URL }, true]] as const) {
    const { serve } = fake(supabase, overrides);
    assertEquals(await (await serve(new Request("http://console.test/console/config"))).json(), { sources: config.sources, demo });
  }
});

Deno.test("connect-demo connects the demo sources the user doesn't have yet, sandbox only", async () => {
  const { calls, serve } = fake(demoSupabase(demoFile, [{ source: "shopify" }]), { demoKeysUrl: DEMO_URL });
  const res = await serve(post("/console/connect-demo", {}));
  assertEquals(res.status, 200);
  assertEquals(await res.json(), {
    connected: [{ source: "paypal", connection_id: CONN }, { source: "stripe", connection_id: CONN }],
    period: { from: "2026-01", to: "2026-03" },
  });
  const connects = calls.filter((c) => c.url.endsWith("/source-connect"));
  assertEquals(connects.map((c) => JSON.parse(c.body).source), ["paypal", "stripe"]);
  for (const c of connects) assertEquals(c.headers.get("apikey"), "sb_secret_test");
  assertEquals(JSON.parse(connects[0].body), {
    source: "paypal",
    owner_id: USER,
    settings: { mode: "sandbox" },
    credentials: { client_id: "demo-id", client_secret: "demo-secret" },
  });
  // The demo file is read without the user's token.
  assertEquals(calls.find((c) => c.url === DEMO_URL)?.headers.get("authorization"), null);
});

Deno.test("connect-demo refuses a live Stripe key and works only with a demo URL and a user", async () => {
  const live = { sources: { stripe: { credentials: { api_key: "rk_live_livee2edemo" } } } };
  const { calls, serve } = fake(demoSupabase(live), { demoKeysUrl: DEMO_URL });
  const res = await serve(post("/console/connect-demo", {}));
  assertEquals(res.status, 502);
  assertEquals((await res.json()).code, "demo_unavailable");
  assert(!calls.some((c) => c.url.endsWith("/connect")));

  assertEquals((await fake(supabase).serve(post("/console/connect-demo", {}))).status, 404);
  const anonymous = fake(demoSupabase(demoFile), { demoKeysUrl: DEMO_URL });
  assertEquals((await anonymous.serve(post("/console/connect-demo", {}, "bad"))).status, 401);
  assert(!anonymous.calls.some((c) => c.url === DEMO_URL));
});
