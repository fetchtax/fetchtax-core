// The Shopify adapter's signing module (docs/adapters/shopify.md, ground rules 2.12
// and 2.13), registered in index.ts.
//
// Connection
//   settings:    { "shop": "<myshopify.com subdomain>", "app": "custom" | "public" }
//   credentials: custom: { "client_id", "client_secret" } of a custom app the
//                merchant created in their shop (user key)
//                public: none; the deployment's public app, whose key is an
//                edge function secret (platform key)
//
// The syncs' requests are Admin GraphQL API calls, signed with an access token from the
// client credentials grant: with the custom app's secret, or with a client
// assertion signed by the public app's private key (edge function secrets
// ADAPTER_SHOPIFY_APP_CLIENT_ID, ADAPTER_SHOPIFY_APP_PRIVATE_KEY,
// ADAPTER_SHOPIFY_APP_KEY_ID). Tokens are cached in memory per connection
// until shortly before they expire.

import { AdapterError, type AdapterSpec, type Connection, type Env, requireString } from "../adapter.ts";

/** The Admin API version the syncs and the normaliser are written against. */
export const SHOPIFY_API_VERSION = "2026-07";
export const GRAPHQL_PATH = `/admin/api/${SHOPIFY_API_VERSION}/graphql.json`;

// The shop's myshopify.com subdomain, as Shopify allows it.
const SHOP = /^[a-z0-9][a-z0-9-]{0,62}$/;

type App = "custom" | "public";
const isApp = (a: unknown): a is App => a === "custom" || a === "public";

/** The shop's base URL; ADAPTER_SHOPIFY_BASE_URL points every shop at the mock server in tests. */
export function shopUrl(shop: string, env: Env): string {
  const base = (env.get("ADAPTER_SHOPIFY_BASE_URL") ?? "").replace(/\/+$/, "");
  return base ? `${base}/${shop}` : `https://${shop}.myshopify.com`;
}

// ------------------------------------------------------------- tokens --

const tokens = new Map<string, { token: string; until: number }>();

function b64url(bytes: Uint8Array | string): string {
  const raw = typeof bytes === "string" ? new TextEncoder().encode(bytes) : bytes;
  let s = "";
  for (const b of raw) s += String.fromCharCode(b);
  return btoa(s).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
}

let cachedKey: { pem: string; key: Promise<CryptoKey> } | null = null;
function signingKey(pem: string): Promise<CryptoKey> {
  if (cachedKey?.pem !== pem) {
    const body = pem.replace(/-----(BEGIN|END) PRIVATE KEY-----/g, "").replace(/\s+/g, "");
    let der: Uint8Array<ArrayBuffer>;
    try {
      der = Uint8Array.from(atob(body), (c) => c.charCodeAt(0));
    } catch {
      throw new AdapterError("not_configured", 500, "ADAPTER_SHOPIFY_APP_PRIVATE_KEY is not a PKCS #8 PEM key");
    }
    cachedKey = {
      pem,
      key: crypto.subtle.importKey("pkcs8", der, { name: "RSASSA-PKCS1-v1_5", hash: "SHA-256" }, false, ["sign"]),
    };
  }
  return cachedKey.key;
}

/**
 * A client assertion for the public app: an RS256 JWT that Shopify checks
 * against the public key registered for the app under `kid`. Shopify accepts
 * each jti only once, so every token request signs a new one.
 */
export async function clientAssertion(env: Env, tokenUrl: string, now = Date.now()): Promise<string> {
  const clientId = env.get("ADAPTER_SHOPIFY_APP_CLIENT_ID") ?? "";
  const pem = env.get("ADAPTER_SHOPIFY_APP_PRIVATE_KEY") ?? "";
  const kid = env.get("ADAPTER_SHOPIFY_APP_KEY_ID") ?? "";
  if (!clientId || !pem || !kid) {
    throw new AdapterError(
      "not_configured",
      500,
      "ADAPTER_SHOPIFY_APP_CLIENT_ID, ADAPTER_SHOPIFY_APP_PRIVATE_KEY and ADAPTER_SHOPIFY_APP_KEY_ID must be set for public app connections",
    );
  }
  const iat = Math.floor(now / 1000);
  const header = b64url(JSON.stringify({ alg: "RS256", typ: "JWT", kid }));
  const claims = b64url(JSON.stringify({
    iss: clientId,
    sub: clientId,
    aud: tokenUrl,
    iat,
    exp: iat + 60,
    jti: crypto.randomUUID(),
  }));
  const signature = await crypto.subtle.sign(
    "RSASSA-PKCS1-v1_5",
    await signingKey(pem),
    new TextEncoder().encode(`${header}.${claims}`),
  );
  return `${header}.${claims}.${b64url(new Uint8Array(signature))}`;
}

async function accessToken(connection: Connection, env: Env, fetcher: typeof fetch): Promise<string> {
  const shop = String(connection.settings.shop);
  const app = connection.settings.app as App;
  const form = new URLSearchParams({ grant_type: "client_credentials" });
  let fingerprint: string;
  const tokenUrl = `${shopUrl(shop, env)}/admin/oauth/access_token`;
  if (app === "custom") {
    const clientId = String(connection.secrets?.client_id ?? "");
    const clientSecret = String(connection.secrets?.client_secret ?? "");
    // A changed secret (connect again) must not reuse the old token.
    fingerprint = `${clientId}:${clientSecret.length}:${clientSecret.slice(-4)}`;
  } else {
    fingerprint = `public:${env.get("ADAPTER_SHOPIFY_APP_CLIENT_ID") ?? ""}:${env.get("ADAPTER_SHOPIFY_APP_KEY_ID") ?? ""}`;
  }
  const cacheKey = `${connection.id}:${shop}:${fingerprint}`;
  const cached = tokens.get(cacheKey);
  if (cached && cached.until > Date.now()) return cached.token;

  if (app === "custom") {
    form.set("client_id", String(connection.secrets?.client_id ?? ""));
    form.set("client_secret", String(connection.secrets?.client_secret ?? ""));
  } else {
    form.set("client_id", env.get("ADAPTER_SHOPIFY_APP_CLIENT_ID") ?? "");
    form.set("client_assertion_type", "urn:ietf:params:oauth:client-assertion-type:jwt-bearer");
    form.set("client_assertion", await clientAssertion(env, tokenUrl));
  }
  // Redirects are not followed, so the client secret or assertion can't be
  // sent on to another host.
  const res = await fetcher(tokenUrl, {
    method: "POST",
    headers: { "content-type": "application/x-www-form-urlencoded", accept: "application/json" },
    body: form.toString(),
    redirect: "manual",
  });
  const text = await res.text();
  if (!res.ok) {
    throw new AdapterError("upstream_auth_failed", 502, `Shopify refused the token request (${res.status}): ${text.slice(0, 500)}`);
  }
  let json: Record<string, unknown> = {};
  try {
    json = JSON.parse(text);
  } catch { /* handled below */ }
  const token = typeof json.access_token === "string" ? json.access_token : "";
  if (!token) throw new AdapterError("upstream_auth_failed", 502, "Shopify returned no access token");
  // Keep a margin of 5 minutes, so a token never expires during a request.
  const lifetime = Number(json.expires_in ?? 0);
  tokens.set(cacheKey, { token, until: Date.now() + Math.max(0, lifetime - 300) * 1000 });
  return token;
}

// ------------------------------------------------------------ adapter --

export const shopify: AdapterSpec = {
  source: "shopify",
  routes: [{ method: "POST", path: new RegExp(`^${GRAPHQL_PATH.replaceAll(".", "\\.")}$`) }],
  connect({ settings, credentials }) {
    const shop = typeof settings.shop === "string" ? settings.shop.trim().toLowerCase() : "";
    if (!SHOP.test(shop)) {
      throw new AdapterError("bad_request", 400, "settings.shop must be the shop's myshopify.com subdomain");
    }
    if (!isApp(settings.app)) {
      throw new AdapterError("bad_request", 400, "settings.app must be custom or public");
    }
    if (settings.app === "public") {
      // A platform key (ground rules 2.14): the integration vouches that the
      // shop installed the deployment's public app for this user.
      return { settings: { shop, app: "public" }, secrets: null };
    }
    return {
      settings: { shop, app: "custom" },
      secrets: {
        client_id: requireString(credentials, "client_id", "credentials"),
        client_secret: requireString(credentials, "client_secret", "credentials"),
      },
    };
  },
  async authorize(connection, env, fetcher) {
    const shop = connection.settings.shop;
    if (typeof shop !== "string" || !SHOP.test(shop) || !isApp(connection.settings.app)) {
      throw new AdapterError("connection_invalid", 409, "the connection has no valid shop or app; store it again with connect");
    }
    if (connection.settings.app === "custom" && !connection.secrets) {
      throw new AdapterError("connection_invalid", 409, "the custom app connection has no credentials; store it again with connect");
    }
    const token = await accessToken(connection, env, fetcher);
    return {
      baseUrl: shopUrl(shop, env),
      headers: { "x-shopify-access-token": token, accept: "application/json", "content-type": "application/json" },
    };
  },
};
