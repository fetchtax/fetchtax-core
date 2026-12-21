import { assert, assertEquals, assertRejects, assertThrows } from "jsr:@std/assert@1";
import { AdapterError } from "../adapter.ts";
import { STRIPE_VERSION, stripe } from "./stripe.ts";

const env = (vars: Record<string, string>) => ({ get: (k: string) => vars[k] });
const conn = (settings: Record<string, unknown>, secrets: Record<string, unknown> | null = null) => ({
  id: "00000000-0000-4000-8000-0000000000c1",
  owner_id: "00000000-0000-4000-8000-00000000000a",
  source: "stripe",
  settings,
  secrets,
});

Deno.test("stripe connect: stores only the account id and mode, no secrets", () => {
  assertEquals(stripe.connect({ settings: { account_id: "acct_123", mode: "sandbox", x: 1 }, credentials: { k: "v" } }, env({})), {
    settings: { account_id: "acct_123", mode: "sandbox" },
    secrets: null,
  });
  assertThrows(() => stripe.connect({ settings: { account_id: "acct_123" }, credentials: null }, env({})), AdapterError);
  assertThrows(() => stripe.connect({ settings: { account_id: "acct_123", mode: "test" }, credentials: null }, env({})), AdapterError);
  assertThrows(() => stripe.connect({ settings: { account_id: "cus_1" }, credentials: null }, env({})), AdapterError);
  assertThrows(() => stripe.connect({ settings: {}, credentials: null }, env({})), AdapterError);
});

Deno.test("stripe connect: an account's own restricted key, encrypted, with the mode it implies", () => {
  assertEquals(stripe.connect({ settings: { account_id: "acct_x" }, credentials: { api_key: "rk_live_e2eAbc12345" } }, env({})), {
    settings: { auth: "account_key", mode: "live" },
    secrets: { api_key: "rk_live_e2eAbc12345" },
  });
  assertEquals(stripe.connect({ settings: {}, credentials: { api_key: "rk_test_e2eAbc12345" } }, env({})).settings, {
    auth: "account_key",
    mode: "sandbox",
  });
  // Secret keys can write, so only restricted keys are accepted.
  assertThrows(() => stripe.connect({ settings: {}, credentials: { api_key: "sk_" + "live_e2eAbc12345" } }, env({})), AdapterError);
  assertThrows(() => stripe.connect({ settings: {}, credentials: { api_key: "rk_live_" } }, env({})), AdapterError);
  assertThrows(() => stripe.connect({ settings: {}, credentials: { api_key: 42 } }, env({})), AdapterError);
});

Deno.test("stripe authorize: an account key signs as the account, without Stripe-Account", async () => {
  const up = await stripe.authorize(conn({ auth: "account_key", mode: "live" }, { api_key: "rk_live_e2eAbc12345" }), env({}), fetch);
  assertEquals(up.headers.authorization, "Bearer rk_live_e2eAbc12345");
  assertEquals(up.headers["stripe-account"], undefined);
  assertEquals(up.headers["stripe-version"], STRIPE_VERSION);
  await assertRejects(() => stripe.authorize(conn({ auth: "account_key", mode: "live" }), env({}), fetch), AdapterError);
});

const KEYS = { ADAPTER_STRIPE_LIVE_SECRET_KEY: "live-key", ADAPTER_STRIPE_SANDBOX_SECRET_KEY: "sandbox-key" };

Deno.test("stripe authorize: the platform key of the account's mode, Stripe-Account and pinned version", async () => {
  const up = await stripe.authorize(conn({ account_id: "acct_123", mode: "live" }), env(KEYS), fetch);
  assertEquals(up.baseUrl, "https://api.stripe.com");
  assertEquals(up.headers.authorization, "Bearer live-key");
  const sandbox = await stripe.authorize(conn({ account_id: "acct_123", mode: "sandbox" }), env(KEYS), fetch);
  assertEquals(sandbox.headers.authorization, "Bearer sandbox-key");
  assertEquals(up.headers["stripe-account"], "acct_123");
  assertEquals(up.headers["stripe-version"], STRIPE_VERSION);
  const mocked = await stripe.authorize(
    conn({ account_id: "acct_123", mode: "live" }),
    env({ ...KEYS, ADAPTER_STRIPE_BASE_URL: "http://mock/stripe/" }),
    fetch,
  );
  assertEquals(mocked.baseUrl, "http://mock/stripe");
  await assertRejects(
    () => stripe.authorize(conn({ account_id: "acct_123", mode: "live" }), env({ ADAPTER_STRIPE_SANDBOX_SECRET_KEY: "s" }), fetch),
    AdapterError,
    "ADAPTER_STRIPE_LIVE_SECRET_KEY",
  );
  await assertRejects(() => stripe.authorize(conn({ account_id: "acct_123" }), env(KEYS), fetch), AdapterError);
  await assertRejects(() => stripe.authorize(conn({ mode: "live" }), env(KEYS), fetch), AdapterError);
});

Deno.test("stripe routes: only the reads the syncs use", () => {
  const allowed = (method: string, path: string) => stripe.routes.some((r) => r.method === method && r.path.test(path));
  for (const p of ["/v1/invoices", "/v1/invoices/in_1", "/v1/invoices/in_1/lines", "/v1/credit_notes",
    "/v1/credit_notes/cn_1/lines", "/v1/invoice_payments", "/v1/balance_transactions", "/v1/tax_rates/txr_1"]) {
    assert(allowed("GET", p), p);
  }
  assert(!allowed("POST", "/v1/invoices"));
  assert(!allowed("GET", "/v1/customers"));
  assert(!allowed("GET", "/v1/invoices/in_1/pay"));
  assert(!allowed("GET", "/v1/accounts"));
});
