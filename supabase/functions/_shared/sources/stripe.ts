// The Stripe adapter's signing module (docs/adapters/stripe.md, ground rules 2.12
// and 2.13), registered in index.ts.
//
// Connection, either
//   credentials: { "api_key": "rk_live_..." | "rk_test_..." }
//                a restricted key of the account itself (a user key), stored
//                encrypted; requests are signed with it, without Stripe-Account
// or
//   settings:    { "account_id": "acct_...", "mode": "live" | "sandbox" }
//                an account connected to the deployment's Stripe Connect
//                platform; requests are signed with the platform key for the
//                mode (edge function secrets ADAPTER_STRIPE_LIVE_SECRET_KEY and
//                ADAPTER_STRIPE_SANDBOX_SECRET_KEY) and the Stripe-Account header
//
// Every request carries the pinned Stripe-Version.

import { AdapterError, type AdapterSpec, baseUrl, type Upstream } from "../adapter.ts";

/** The API version the syncs and normalisers are written against. */
export const STRIPE_VERSION = "2026-07-29.dahlia";

const ACCOUNT = /^acct_[A-Za-z0-9_]{1,64}$/;

// Live mode and sandboxes are separate: a sandbox's keys can't reach live
// connected accounts and a live key can't reach a sandbox's accounts. So the
// deployment holds one platform key per mode, and each connection says which
// mode its account is in.
const KEYS = { live: "ADAPTER_STRIPE_LIVE_SECRET_KEY", sandbox: "ADAPTER_STRIPE_SANDBOX_SECRET_KEY" } as const;
type Mode = keyof typeof KEYS;
const isMode = (m: unknown): m is Mode => m === "live" || m === "sandbox";
const ID = "[A-Za-z0-9_]{1,128}";
// A restricted key of the account itself (a user key, ground rules 2.14):
// rk_live_ or rk_test_. Secret keys (sk_) are refused, because they can write
// (ground rules 2.15); the user gives a restricted key with read access only.
const ACCOUNT_KEY = /^rk_(live|test)_[A-Za-z0-9]{8,512}$/;

export const stripe: AdapterSpec = {
  source: "stripe",
  routes: [
    { method: "GET", path: /^\/v1\/invoices$/ },
    { method: "GET", path: new RegExp(`^/v1/invoices/${ID}$`) },
    { method: "GET", path: new RegExp(`^/v1/invoices/${ID}/lines$`) },
    { method: "GET", path: /^\/v1\/credit_notes$/ },
    { method: "GET", path: new RegExp(`^/v1/credit_notes/${ID}/lines$`) },
    { method: "GET", path: /^\/v1\/invoice_payments$/ },
    { method: "GET", path: /^\/v1\/balance_transactions$/ },
    { method: "GET", path: new RegExp(`^/v1/tax_rates/${ID}$`) },
  ],
  connect({ settings, credentials }) {
    // A user key (ground rules 2.14): the account's own restricted key,
    // stored encrypted. Its mode follows from the key.
    if (credentials !== null && credentials.api_key !== undefined) {
      const key = credentials.api_key;
      if (typeof key !== "string" || !ACCOUNT_KEY.test(key)) {
        throw new AdapterError("bad_request", 400, "credentials.api_key must be a restricted key (rk_live_... or rk_test_...)");
      }
      return {
        settings: { auth: "account_key", mode: key.startsWith("rk_live_") ? "live" : "sandbox" },
        secrets: { api_key: key },
      };
    }
    // A platform key: the integration connected the account through Stripe
    // Connect and vouches for its id.
    const account = settings.account_id;
    if (typeof account !== "string" || !ACCOUNT.test(account)) {
      throw new AdapterError("bad_request", 400, "settings.account_id must be a Stripe account id (acct_...), or credentials.api_key a restricted key");
    }
    if (!isMode(settings.mode)) {
      throw new AdapterError("bad_request", 400, "settings.mode must be live or sandbox");
    }
    return { settings: { account_id: account, mode: settings.mode }, secrets: null };
  },
  // deno-lint-ignore require-await
  async authorize(connection, env): Promise<Upstream> {
    const base = baseUrl(env, "ADAPTER_STRIPE_BASE_URL", "https://api.stripe.com");
    if (connection.settings.auth === "account_key") {
      const key = (connection.secrets as { api_key?: unknown } | null)?.api_key;
      if (typeof key !== "string" || !ACCOUNT_KEY.test(key)) {
        throw new AdapterError("connection_invalid", 409, "the connection has no valid key; store it again with connect");
      }
      // The account's own key: no Stripe-Account header.
      return {
        baseUrl: base,
        headers: { authorization: `Bearer ${key}`, "stripe-version": STRIPE_VERSION, accept: "application/json" },
      };
    }
    const account = connection.settings.account_id;
    if (typeof account !== "string" || !ACCOUNT.test(account)) {
      throw new AdapterError("connection_invalid", 409, "the connection has no valid account_id; store it again with connect");
    }
    const mode = connection.settings.mode;
    if (!isMode(mode)) {
      throw new AdapterError("connection_invalid", 409, "the connection has no valid mode; store it again with connect");
    }
    const key = env.get(KEYS[mode]);
    if (!key) throw new AdapterError("not_configured", 500, `${KEYS[mode]} is not set`);
    return {
      baseUrl: base,
      headers: {
        authorization: `Bearer ${key}`,
        "stripe-account": account,
        "stripe-version": STRIPE_VERSION,
        accept: "application/json",
      },
    };
  },
};
