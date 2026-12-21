// fetchtax console: a minimal integration (ground rules, section 6) for
// trying fetchtax-core on your own Supabase. It is not part of the engine.
//
// It serves the web UI in ./public and does three things the browser can't:
//
// 1. It forwards the browser's Supabase calls (/auth/v1, /rest/v1,
//    /functions/v1, /storage/v1) to Supabase on the same origin, with the
//    publishable key. The user's own access token goes through unchanged, so
//    the engine sees the user exactly as if the browser had called it.
// 2. It stores and removes data-source connections through source-connect
//    and source-disconnect, which need the Supabase secret key (ground rules
//    2.14, 3.10). The secret key never leaves this server.
// 3. It deletes a user: data-delete-all with the user's token, then the user
//    in Supabase Auth with the secret key (ground rules 6.6).
// 4. Optionally, it connects demo data sources: read-only keys of sandbox
//    accounts with made-up data, read from CONSOLE_DEMO_KEYS_URL at the
//    moment someone asks for them. The keys aren't in the repository (ground
//    rules 1.5) and can be rotated without a release; they never reach the
//    browser either.
//
// Environment:
//   SUPABASE_URL              where this server reaches Supabase
//   SUPABASE_PUBLISHABLE_KEY  sb_publishable_...
//   SUPABASE_SECRET_KEY       sb_secret_..., used only for (2) and (3)
//   CONSOLE_SOURCES           data sources offered (default paypal,shopify,stripe)
//   CONSOLE_DEMO_KEYS_URL     optional: a JSON file with demo keys, see
//                             quickstart/README.md#demo-data
//   PORT                      default 3000

const env = (name: string, fallback?: string): string => {
  const value = Deno.env.get(name) ?? fallback;
  if (value === undefined || value === "") throw new Error(`${name} is required`);
  return value;
};

export type Config = {
  supabaseUrl: string;
  publishableKey: string;
  secretKey: string;
  sources: string[];
  publicDir: string;
  demoKeysUrl?: string;
};

/** The file at CONSOLE_DEMO_KEYS_URL. */
type DemoKeys = {
  period?: { from?: string; to?: string };
  sources?: Record<string, { settings?: Record<string, unknown>; credentials?: Record<string, unknown> }>;
};

const ALL_SOURCES = ["paypal", "shopify", "stripe"];
const PROXIED = ["/auth/v1/", "/rest/v1/", "/functions/v1/", "/storage/v1/"];
// Request headers passed on to Supabase. apikey is always the publishable
// key, whatever the browser sends.
const PASS_REQUEST = ["authorization", "content-type", "accept", "accept-profile", "content-profile", "prefer", "range", "x-upsert", "cache-control"];
const DROP_RESPONSE = ["content-encoding", "content-length", "transfer-encoding", "connection"];
// The engine's functions that only the integration's server calls, with the
// secret key (ground rules 3.10).
const SECRET_KEY_FUNCTIONS = new Set(["source-connect", "source-disconnect"]);
/** The function a /functions/v1/<name>/... path reaches. */
const functionName = (path: string): string => {
  const name = path.slice("/functions/v1/".length).replace(/^\/+/, "").split("/")[0];
  try {
    return decodeURIComponent(name).toLowerCase();
  } catch {
    return name.toLowerCase();
  }
};
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const CONTENT_TYPES: Record<string, string> = {
  ".html": "text/html; charset=utf-8",
  ".js": "text/javascript; charset=utf-8",
  ".css": "text/css; charset=utf-8",
  ".json": "application/json",
  ".svg": "image/svg+xml",
  ".woff2": "font/woff2",
};

class HttpError extends Error {
  constructor(readonly status: number, readonly code: string, message: string) {
    super(message);
  }
}

const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: { "content-type": "application/json" } });

export function handler(config: Config, fetchImpl: typeof fetch = fetch) {
  const base = config.supabaseUrl.replace(/\/+$/, "");

  async function proxy(req: Request, url: URL): Promise<Response> {
    // source-connect and source-disconnect need the secret key; the browser
    // never calls them.
    if (url.pathname.startsWith("/functions/v1/") && SECRET_KEY_FUNCTIONS.has(functionName(url.pathname))) {
      throw new HttpError(403, "forbidden", "use /console/connect and /console/disconnect");
    }
    const headers = new Headers({ apikey: config.publishableKey });
    for (const name of PASS_REQUEST) {
      const value = req.headers.get(name);
      if (value !== null) headers.set(name, value);
    }
    const hasBody = req.method !== "GET" && req.method !== "HEAD";
    const res = await fetchImpl(`${base}${url.pathname}${url.search}`, {
      method: req.method,
      headers,
      body: hasBody ? req.body : undefined,
      redirect: "manual",
      // @ts-ignore: Deno needs this to stream a request body
      duplex: hasBody ? "half" : undefined,
    });
    const out = new Headers(res.headers);
    for (const name of DROP_RESPONSE) out.delete(name);
    return new Response(res.body, { status: res.status, headers: out });
  }

  /** The signed-in user, from the caller's access token. */
  async function currentUser(req: Request): Promise<{ id: string; token: string }> {
    const auth = req.headers.get("authorization") ?? "";
    const token = auth.replace(/^Bearer\s+/i, "").trim();
    if (!token) throw new HttpError(401, "unauthorized", "sign in first");
    const res = await fetchImpl(`${base}/auth/v1/user`, {
      headers: { apikey: config.publishableKey, authorization: `Bearer ${token}` },
    });
    if (!res.ok) throw new HttpError(401, "unauthorized", "the session has expired, sign in again");
    const user = await res.json();
    if (!UUID.test(String(user?.id ?? ""))) throw new HttpError(401, "unauthorized", "no user");
    return { id: user.id, token };
  }

  /** Calls source-connect or source-disconnect with the secret key. */
  const withSecretKey = (fn: "source-connect" | "source-disconnect", body: unknown) =>
    fetchImpl(`${base}/functions/v1/${fn}`, {
      method: "POST",
      headers: { apikey: config.secretKey, "content-type": "application/json" },
      body: JSON.stringify(body),
    });

  async function readBody(req: Request): Promise<Record<string, unknown>> {
    try {
      const body = await req.json();
      if (body && typeof body === "object" && !Array.isArray(body)) return body;
    } catch { /* below */ }
    throw new HttpError(400, "bad_request", "the body must be a JSON object");
  }

  /** Stores a connection for the user through source-connect. */
  async function storeConnection(
    user: { id: string; token: string },
    source: string,
    settingsIn: unknown,
    credentials: unknown,
    connectionId?: string,
  ): Promise<Response> {
    if (!config.sources.includes(source)) throw new HttpError(400, "bad_request", `source must be one of ${config.sources.join(", ")}`);
    const settings = { ...(settingsIn as Record<string, unknown> ?? {}) };
    // This console only offers what a user can prove with their own key: a
    // Shopify custom app (not the deployment's public app), and a restricted
    // key of the user's own Stripe account (not a Connect platform account).
    if (source === "shopify") settings.app = "custom";
    if (source === "stripe") {
      delete settings.account_id;
      const c = credentials as Record<string, unknown> | null | undefined;
      if (typeof c?.api_key !== "string") throw new HttpError(400, "bad_request", "a Stripe restricted key is required");
    }
    // Replacing a connection of another data source or user fails in
    // source-connect with connection_not_found.
    return await withSecretKey("source-connect", {
      source,
      owner_id: user.id,
      connection_id: connectionId,
      settings,
      credentials: credentials ?? null,
    });
  }

  // POST /console/connect { source, settings, credentials, connection_id? }
  async function connect(req: Request): Promise<Response> {
    const user = await currentUser(req);
    const body = await readBody(req);
    const connectionId = body.connection_id ? String(body.connection_id) : undefined;
    const res = await storeConnection(user, String(body.source ?? ""), body.settings, body.credentials, connectionId);
    return new Response(await res.text(), { status: res.status, headers: { "content-type": "application/json" } });
  }

  // POST /console/connect-demo: connects every demo data source the user
  // has no connection of yet. Responds { connected: [{ source,
  // connection_id }], period? }, period being the months with demo data.
  async function connectDemo(req: Request): Promise<Response> {
    if (!config.demoKeysUrl) throw new HttpError(404, "demo_unavailable", "this console has no demo keys (CONSOLE_DEMO_KEYS_URL)");
    const user = await currentUser(req);
    const res = await fetchImpl(config.demoKeysUrl, { headers: { accept: "application/json" } });
    if (!res.ok) throw new HttpError(502, "demo_unavailable", `reading the demo keys failed (${res.status})`);
    let demo: DemoKeys;
    try {
      demo = await res.json();
    } catch {
      throw new HttpError(502, "demo_unavailable", "the demo keys file isn't JSON");
    }
    const existing = await fetchImpl(`${base}/rest/v1/connections?select=source`, {
      headers: { apikey: config.publishableKey, authorization: `Bearer ${user.token}` },
    });
    if (!existing.ok) throw new HttpError(502, "supabase_error", `reading the connections failed (${existing.status})`);
    const have = new Set((await existing.json() as Array<{ source: string }>).map((c) => c.source));
    const connected: Array<{ source: string; connection_id: string }> = [];
    for (const source of config.sources) {
      const entry = demo.sources?.[source];
      if (!entry || have.has(source)) continue;
      const settings = { ...(entry.settings ?? {}) };
      // Demo keys are for sandboxes only, never for a live account.
      if (source === "paypal") settings.mode = "sandbox";
      if (source === "stripe" && !String(entry.credentials?.api_key ?? "").startsWith("rk_test_")) {
        throw new HttpError(502, "demo_unavailable", "the Stripe demo key must be a sandbox key (rk_test_)");
      }
      const out = await storeConnection(user, source, settings, entry.credentials ?? null);
      const result = await out.json();
      if (!out.ok) return json(result, out.status);
      connected.push({ source, connection_id: result.connection_id });
    }
    const month = /^\d{4}-\d{2}$/;
    const period = month.test(demo.period?.from ?? "") && month.test(demo.period?.to ?? "")
      ? { from: demo.period!.from, to: demo.period!.to }
      : undefined;
    return json({ connected, period });
  }

  // POST /console/disconnect { connection_id }: repeats source-disconnect
  // until it is complete or 50 seconds have passed. source-disconnect only
  // finds the connection among the signed-in user's own.
  async function disconnect(req: Request): Promise<Response> {
    const user = await currentUser(req);
    const body = await readBody(req);
    const connectionId = String(body.connection_id ?? "");
    const deadline = Date.now() + 50_000;
    for (;;) {
      const res = await withSecretKey("source-disconnect", { owner_id: user.id, connection_id: connectionId });
      const result = await res.json();
      if (!res.ok || result.status !== "more" || Date.now() > deadline) return json(result, res.status);
    }
  }

  // POST /console/delete-account: deletes all of the user's data, then the user.
  async function deleteAccount(req: Request): Promise<Response> {
    const user = await currentUser(req);
    const deadline = Date.now() + 50_000;
    for (;;) {
      const res = await fetchImpl(`${base}/functions/v1/data-delete-all`, {
        method: "POST",
        headers: { apikey: config.publishableKey, authorization: `Bearer ${user.token}`, "content-type": "application/json" },
        body: "{}",
      });
      const result = await res.json();
      if (!res.ok) return json(result, res.status);
      if (result.status !== "more") break;
      if (Date.now() > deadline) return json({ status: "more" });
    }
    const res = await fetchImpl(`${base}/auth/v1/admin/users/${user.id}`, {
      method: "DELETE",
      headers: { apikey: config.secretKey, authorization: `Bearer ${config.secretKey}` },
    });
    if (!res.ok) throw new HttpError(502, "supabase_error", `deleting the user failed (${res.status}): ${await res.text()}`);
    return json({ status: "complete" });
  }

  async function serveStatic(url: URL): Promise<Response> {
    const path = url.pathname === "/" ? "/index.html" : url.pathname;
    if (path.includes("..") || !/^\/[A-Za-z0-9._\-\/]+$/.test(path)) throw new HttpError(404, "not_found", "not found");
    const ext = path.slice(path.lastIndexOf("."));
    try {
      const file = await Deno.readFile(`${config.publicDir}${path}`);
      return new Response(file, {
        headers: { "content-type": CONTENT_TYPES[ext] ?? "application/octet-stream", "cache-control": "no-cache" },
      });
    } catch {
      throw new HttpError(404, "not_found", "not found");
    }
  }

  return async (req: Request): Promise<Response> => {
    const url = new URL(req.url);
    try {
      if (PROXIED.some((p) => url.pathname.startsWith(p))) return await proxy(req, url);
      if (url.pathname === "/console/config" && req.method === "GET") return json({ sources: config.sources, demo: !!config.demoKeysUrl });
      if (url.pathname.startsWith("/console/")) {
        if (req.method !== "POST") throw new HttpError(405, "method_not_allowed", "use POST");
        if (url.pathname === "/console/connect") return await connect(req);
        if (url.pathname === "/console/connect-demo") return await connectDemo(req);
        if (url.pathname === "/console/disconnect") return await disconnect(req);
        if (url.pathname === "/console/delete-account") return await deleteAccount(req);
        throw new HttpError(404, "not_found", "not found");
      }
      if (req.method !== "GET") throw new HttpError(405, "method_not_allowed", "use GET");
      return await serveStatic(url);
    } catch (err) {
      if (err instanceof HttpError) return json({ code: err.code, message: err.message }, err.status);
      // Never log tokens or keys: only the error's own message.
      console.error(err instanceof Error ? `${err.name}: ${err.message}` : String(err));
      return json({ code: "console_error", message: "the console failed, see its log" }, 500);
    }
  };
}

if (import.meta.main) {
  const sources = env("CONSOLE_SOURCES", ALL_SOURCES.join(",")).split(",").map((s) => s.trim()).filter((s) => ALL_SOURCES.includes(s));
  const config: Config = {
    supabaseUrl: env("SUPABASE_URL"),
    publishableKey: env("SUPABASE_PUBLISHABLE_KEY"),
    secretKey: env("SUPABASE_SECRET_KEY"),
    sources,
    publicDir: new URL("./public", import.meta.url).pathname,
    demoKeysUrl: Deno.env.get("CONSOLE_DEMO_KEYS_URL") || undefined,
  };
  if (!config.secretKey.startsWith("sb_secret_")) throw new Error("SUPABASE_SECRET_KEY must be a secret key (sb_secret_...)");
  Deno.serve({ port: Number(env("PORT", "3000")), hostname: "0.0.0.0" }, handler(config));
}
