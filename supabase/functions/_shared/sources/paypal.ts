// The PayPal adapter's signing module (docs/adapters/paypal.md, ground rules 2.12
// and 2.13), registered in index.ts.
//
// Connection
//   settings:    { "mode": "live" | "sandbox" }
//   credentials: { "client_id", "client_secret" }   a REST app of the user's
//                PayPal account with Transaction Search enabled (user key)
//
// The syncs' requests are signed with an OAuth2 access token from the client credentials
// grant, cached in memory per connection until shortly before it expires.

import { AdapterError, type AdapterSpec, baseUrl, type Connection, type Env, requireString } from "../adapter.ts";

const HOSTS = {
  live: "https://api-m.paypal.com",
  sandbox: "https://api-m.sandbox.paypal.com",
} as const;

type Mode = keyof typeof HOSTS;

function host(mode: Mode, env: Env): string {
  // ADAPTER_PAYPAL_BASE_URL points both modes at the mock server in tests.
  return baseUrl(env, "ADAPTER_PAYPAL_BASE_URL", HOSTS[mode]);
}

const tokens = new Map<string, { token: string; until: number; secret: string }>();

async function accessToken(connection: Connection, env: Env, fetcher: typeof fetch): Promise<string> {
  const mode = connection.settings.mode as Mode;
  const clientId = String(connection.secrets?.client_id ?? "");
  const clientSecret = String(connection.secrets?.client_secret ?? "");
  const cacheKey = `${connection.id}:${mode}`;
  const cached = tokens.get(cacheKey);
  // A changed secret (connect again) must not reuse the old token.
  const fingerprint = `${clientId}:${clientSecret.length}:${clientSecret.slice(-4)}`;
  if (cached && cached.secret === fingerprint && cached.until > Date.now()) return cached.token;

  const res = await fetcher(`${host(mode, env)}/v1/oauth2/token`, {
    method: "POST",
    headers: {
      authorization: `Basic ${btoa(`${clientId}:${clientSecret}`)}`,
      "content-type": "application/x-www-form-urlencoded",
      accept: "application/json",
    },
    body: "grant_type=client_credentials",
  });
  const text = await res.text();
  if (!res.ok) {
    throw new AdapterError("upstream_auth_failed", 502, `PayPal refused the client credentials (${res.status}): ${text.slice(0, 500)}`);
  }
  const json = JSON.parse(text);
  const token = String(json.access_token ?? "");
  const lifetime = Number(json.expires_in ?? 0);
  if (!token) throw new AdapterError("upstream_auth_failed", 502, "PayPal returned no access token");
  // Keep a margin of 5 minutes, so a token never expires during a request.
  tokens.set(cacheKey, { token, until: Date.now() + Math.max(0, lifetime - 300) * 1000, secret: fingerprint });
  return token;
}

export const paypal: AdapterSpec = {
  source: "paypal",
  routes: [
    { method: "GET", path: /^\/v1\/reporting\/transactions$/ },
    { method: "GET", path: /^\/v1\/reporting\/balances$/ },
  ],
  connect({ settings, credentials }) {
    const mode = settings.mode;
    if (mode !== "live" && mode !== "sandbox") {
      throw new AdapterError("bad_request", 400, "settings.mode must be live or sandbox");
    }
    return {
      settings: { mode },
      secrets: {
        client_id: requireString(credentials, "client_id", "credentials"),
        client_secret: requireString(credentials, "client_secret", "credentials"),
      },
    };
  },
  async authorize(connection, env, fetcher) {
    const mode = connection.settings.mode;
    if (mode !== "live" && mode !== "sandbox") {
      throw new AdapterError("connection_invalid", 409, "the connection has no valid mode; store it again with connect");
    }
    const token = await accessToken(connection, env, fetcher);
    return { baseUrl: host(mode, env), headers: { authorization: `Bearer ${token}`, accept: "application/json" } };
  },
};
