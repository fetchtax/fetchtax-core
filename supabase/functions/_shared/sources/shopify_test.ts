import { assert, assertEquals, assertRejects, assertThrows } from "jsr:@std/assert@1";
import { AdapterError } from "../adapter.ts";
import { clientAssertion, GRAPHQL_PATH, shopify, shopUrl } from "./shopify.ts";

const env = (vars: Record<string, string>) => ({ get: (k: string) => vars[k] });
const conn = (settings: Record<string, unknown>, secrets: Record<string, unknown> | null = null, id = "00000000-0000-4000-8000-0000000000c1") => ({
  id,
  owner_id: "00000000-0000-4000-8000-00000000000a",
  source: "shopify",
  settings,
  secrets,
});

Deno.test("shopify connect: custom app stores the client credentials as secrets", () => {
  assertEquals(
    shopify.connect({ settings: { shop: " My-Shop ", app: "custom", x: 1 }, credentials: { client_id: "id", client_secret: "s" } }, env({})),
    { settings: { shop: "my-shop", app: "custom" }, secrets: { client_id: "id", client_secret: "s" } },
  );
  assertThrows(() => shopify.connect({ settings: { shop: "my-shop", app: "custom" }, credentials: null }, env({})), AdapterError);
  assertThrows(() => shopify.connect({ settings: { shop: "my-shop.myshopify.com", app: "custom" }, credentials: { client_id: "a", client_secret: "b" } }, env({})), AdapterError);
  assertThrows(() => shopify.connect({ settings: { shop: "my-shop" }, credentials: { client_id: "a", client_secret: "b" } }, env({})), AdapterError);
});

Deno.test("shopify connect: public app stores no secrets", () => {
  assertEquals(
    shopify.connect({ settings: { shop: "my-shop", app: "public" }, credentials: { client_secret: "ignored" } }, env({})),
    { settings: { shop: "my-shop", app: "public" }, secrets: null },
  );
});

Deno.test("shopify: shop URL, or the mock server", () => {
  assertEquals(shopUrl("my-shop", env({})), "https://my-shop.myshopify.com");
  assertEquals(shopUrl("my-shop", env({ ADAPTER_SHOPIFY_BASE_URL: "http://mock/shopify/" })), "http://mock/shopify/my-shop");
});

Deno.test("shopify authorize: custom app token from the client credentials grant, cached", async () => {
  const calls: Array<{ url: string; body: string; redirect?: string }> = [];
  const fetcher = (async (input: string | URL | Request, init?: RequestInit) => {
    calls.push({ url: String(input), body: String(init?.body), redirect: init?.redirect });
    return Response.json({ access_token: "token-1", scope: "read_orders", expires_in: 86399 });
  }) as typeof fetch;
  const c = conn({ shop: "my-shop", app: "custom" }, { client_id: "cid", client_secret: "csecret" }, "00000000-0000-4000-8000-0000000000d1");
  const up = await shopify.authorize(c, env({}), fetcher);
  assertEquals(up.baseUrl, "https://my-shop.myshopify.com");
  assertEquals(up.headers["x-shopify-access-token"], "token-1");
  await shopify.authorize(c, env({}), fetcher);
  assertEquals(calls.length, 1);
  assertEquals(calls[0].url, "https://my-shop.myshopify.com/admin/oauth/access_token");
  assertEquals(calls[0].redirect, "manual");
  const form = new URLSearchParams(calls[0].body);
  assertEquals(form.get("grant_type"), "client_credentials");
  assertEquals(form.get("client_id"), "cid");
  assertEquals(form.get("client_secret"), "csecret");
  // A new secret gets a new token.
  await shopify.authorize({ ...c, secrets: { client_id: "cid", client_secret: "other" } }, env({}), fetcher);
  assertEquals(calls.length, 2);
});

Deno.test("shopify authorize: a refused token request fails", async () => {
  const fetcher = (async () => new Response('{"error":"invalid_client"}', { status: 401 })) as typeof fetch;
  await assertRejects(
    () => shopify.authorize(conn({ shop: "my-shop", app: "custom" }, { client_id: "a", client_secret: "b" }, "00000000-0000-4000-8000-0000000000d2"), env({}), fetcher),
    AdapterError,
    "invalid_client",
  );
  await assertRejects(() => shopify.authorize(conn({ shop: "my-shop", app: "custom" }), env({}), fetcher), AdapterError, "no credentials");
  await assertRejects(() => shopify.authorize(conn({ shop: "my-shop" }), env({}), fetcher), AdapterError);
});

async function rsaKey() {
  const pair = await crypto.subtle.generateKey(
    { name: "RSASSA-PKCS1-v1_5", modulusLength: 2048, publicExponent: new Uint8Array([1, 0, 1]), hash: "SHA-256" },
    true,
    ["sign", "verify"],
  ) as CryptoKeyPair;
  const der = new Uint8Array(await crypto.subtle.exportKey("pkcs8", pair.privateKey));
  const pem = `-----BEGIN ${"PRIVATE"} KEY-----\n${btoa(String.fromCharCode(...der)).replace(/.{64}/g, "$&\n")}\n-----END ${"PRIVATE"} KEY-----\n`;
  return { pem, publicKey: pair.publicKey };
}

const fromB64url = (s: string) => Uint8Array.from(atob(s.replace(/-/g, "+").replace(/_/g, "/") + "===".slice((s.length + 3) % 4)), (c) => c.charCodeAt(0));

Deno.test("shopify public app: a signed client assertion with a fresh jti each time", async () => {
  const { pem, publicKey } = await rsaKey();
  const e = env({ ADAPTER_SHOPIFY_APP_CLIENT_ID: "app123", ADAPTER_SHOPIFY_APP_PRIVATE_KEY: pem, ADAPTER_SHOPIFY_APP_KEY_ID: "key-1" });
  const url = "https://my-shop.myshopify.com/admin/oauth/access_token";
  const a = await clientAssertion(e, url, Date.parse("2026-12-18T10:00:00Z"));
  const b = await clientAssertion(e, url, Date.parse("2026-12-18T10:00:00Z"));
  const [h, c, s] = a.split(".");
  assertEquals(JSON.parse(new TextDecoder().decode(fromB64url(h))), { alg: "RS256", typ: "JWT", kid: "key-1" });
  const claims = JSON.parse(new TextDecoder().decode(fromB64url(c)));
  assertEquals([claims.iss, claims.sub, claims.aud, claims.exp - claims.iat], ["app123", "app123", url, 60]);
  assertEquals(claims.iat, Date.parse("2026-12-18T10:00:00Z") / 1000);
  assert(claims.jti !== JSON.parse(new TextDecoder().decode(fromB64url(b.split(".")[1]))).jti);
  assert(await crypto.subtle.verify("RSASSA-PKCS1-v1_5", publicKey, fromB64url(s), new TextEncoder().encode(`${h}.${c}`)));
  await assertRejects(() => clientAssertion(env({}), url), AdapterError, "ADAPTER_SHOPIFY_APP_CLIENT_ID");
});

Deno.test("shopify authorize: public app posts the assertion, not a secret", async () => {
  const { pem } = await rsaKey();
  const e = env({ ADAPTER_SHOPIFY_APP_CLIENT_ID: "app123", ADAPTER_SHOPIFY_APP_PRIVATE_KEY: pem, ADAPTER_SHOPIFY_APP_KEY_ID: "key-1" });
  let form = new URLSearchParams();
  const fetcher = (async (_: unknown, init?: RequestInit) => {
    form = new URLSearchParams(String(init?.body));
    return Response.json({ access_token: "token-app", expires_in: 86399 });
  }) as typeof fetch;
  const up = await shopify.authorize(conn({ shop: "other-shop", app: "public" }, null, "00000000-0000-4000-8000-0000000000d3"), e, fetcher);
  assertEquals(up.headers["x-shopify-access-token"], "token-app");
  assertEquals(form.get("client_id"), "app123");
  assertEquals(form.get("client_assertion_type"), "urn:ietf:params:oauth:client-assertion-type:jwt-bearer");
  assert((form.get("client_assertion") ?? "").split(".").length === 3);
  assertEquals(form.get("client_secret"), null);
});

Deno.test("shopify routes: only the GraphQL endpoint of the pinned version, by POST", () => {
  const allowed = (method: string, path: string) => shopify.routes.some((r) => r.method === method && r.path.test(path));
  assert(allowed("POST", GRAPHQL_PATH));
  assert(!allowed("GET", GRAPHQL_PATH));
  assert(!allowed("POST", "/admin/api/2025-01/graphql.json"));
  assert(!allowed("POST", "/admin/oauth/access_token"));
  assert(!allowed("GET", "/admin/api/2026-07/orders.json"));
});

