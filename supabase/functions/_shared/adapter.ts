// The shared part of every adapter (docs/adapters.md, ground rules 2.12 to
// 2.15). An adapter supplies an AdapterSpec and registers it in
// sources/index.ts; this module does the rest:
//
// - `handleConnect` and `handleDisconnect` serve the two entry points that
//   store and remove a connection on behalf of the integration, for every
//   data source:
//
//     POST /functions/v1/source-connect
//       apikey: <secret key>   (only the integration calls this, ground rules 3.10)
//       { source, owner_id, connection_id?, settings?, credentials? }
//       -> { connection_id }
//
//     POST /functions/v1/source-disconnect
//       apikey: <secret key>
//       { owner_id, connection_id }
//       -> { connection_id, status: "complete" | "more", files_deleted, rows_deleted }
//       deletes the connection with its synchronised data and files, in
//       batches: call again while status is "more"
//
//   When they refuse a call, they answer with JSON { code, message } and the
//   header x-adapter-error: <code>.
//
// - `sourceFetch` is the signing module the syncs import: it reads the
//   connection with the caller's token, decrypts its secrets, adds the
//   authentication and sends the request to the data source. Sync code never
//   sees a credential (ground rules 2.13).

import { importKey, open, seal } from "./secrets.ts";
import { EngineError } from "./supabase.ts";
import type { Caller } from "./supabase.ts";

export type Json = Record<string, unknown>;

export type Connection = {
  id: string;
  owner_id: string;
  source: string;
  settings: Json;
  /** Decrypted secrets, or null if the connection has none. */
  secrets: Json | null;
};

export type Route = { method: string; path: RegExp };

export type Upstream = {
  /** Base URL of the data source's API, without a trailing slash. */
  baseUrl: string;
  /** Headers that authenticate the request. */
  headers: Record<string, string>;
};

export type Env = { get(name: string): string | undefined };

export interface AdapterSpec {
  source: string;
  /** Methods and paths the adapter's syncs use. Anything else is refused. */
  routes: Route[];
  /**
   * Checks and normalises what the integration sends to `connect`. Returns
   * what is stored: settings in clear, secrets encrypted (null for none).
   * Throws AdapterError for invalid input. It doesn't contact the data source.
   */
  connect(input: { settings: Json; credentials: Json | null }, env: Env): { settings: Json; secrets: Json | null };
  /** Authentication and base URL for one request on a connection. */
  authorize(connection: Connection, env: Env, fetcher: typeof fetch): Promise<Upstream>;
}

export class AdapterError extends EngineError {
  constructor(code: string, status: number, message: string) {
    super(code, status, message);
    this.name = "AdapterError";
  }
}

/** Request headers sync code may set; authentication always comes from the adapter. */
const CALLER_HEADERS = ["accept", "content-type", "idempotency-key", "prefer", "range"];

const METHODS = new Set(["GET", "POST", "PUT", "PATCH", "DELETE"]);

export function errorResponse(code: string, status: number, message: string): Response {
  return new Response(JSON.stringify({ code, message }), {
    status,
    headers: { "content-type": "application/json", "x-adapter-error": code },
  });
}

export type Deps = { env: Env; fetch: typeof fetch };

export type Sources = Readonly<Record<string, AdapterSpec>>;

const DEFAULT_DEPS = (): Deps => ({ env: Deno.env, fetch: globalThis.fetch.bind(globalThis) });

/** Serves source-connect for the registered data sources. */
export function serveConnect(sources: Sources): void {
  const deps = DEFAULT_DEPS();
  Deno.serve((req) => handleConnect(sources, req, deps));
}

/** Serves source-disconnect. */
export function serveDisconnect(): void {
  const deps = DEFAULT_DEPS();
  Deno.serve((req) => handleDisconnect(req, deps));
}

export function handleConnect(sources: Sources, req: Request, deps: Deps): Promise<Response> {
  return guard(req, () => connect(sources, req, deps));
}

export function handleDisconnect(req: Request, deps: Deps): Promise<Response> {
  return guard(req, () => disconnect(req, deps));
}

async function guard(req: Request, run: () => Promise<Response>): Promise<Response> {
  try {
    if (req.method !== "POST") throw new AdapterError("method_not_allowed", 405, "use POST");
    return await run();
  } catch (err) {
    if (err instanceof AdapterError) return errorResponse(err.code, err.status, err.message);
    console.error(err);
    return errorResponse("internal_error", 500, String(err));
  }
}

function supabaseUrl(env: Env): string {
  const url = env.get("SUPABASE_URL");
  if (!url) throw new AdapterError("misconfigured", 500, "SUPABASE_URL is not set");
  return url.replace(/\/+$/, "");
}

let cachedKey: { text: string; key: Promise<CryptoKey> } | null = null;
function encryptionKey(env: Env): Promise<CryptoKey> {
  const text = env.get("ADAPTER_KEY_ENCRYPTION_KEY") ?? "";
  if (!text) throw new AdapterError("misconfigured", 500, "ADAPTER_KEY_ENCRYPTION_KEY is not set");
  if (cachedKey?.text !== text) cachedKey = { text, key: importKey(text) };
  return cachedKey.key;
}

async function readJson(req: Request): Promise<Json> {
  const text = await req.text();
  if (text.length > 1_048_576) throw new AdapterError("too_large", 413, "the request is larger than 1 MiB");
  try {
    const value = JSON.parse(text);
    if (value && typeof value === "object" && !Array.isArray(value)) return value;
  } catch {
    // fall through
  }
  throw new AdapterError("bad_request", 400, "the body must be a JSON object");
}

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

// ------------------------------------------------------- signing module --

/** A request to the data source, as sync code describes it. */
export type SourceRequest = {
  method?: string;
  /** Absolute path below the data source's API base URL, without a query. */
  path: string;
  query?: Record<string, unknown>;
  headers?: Record<string, string>;
  /** A string is sent as it is, anything else as JSON. */
  body?: unknown;
  /** Milliseconds before the request is abandoned (default 20 seconds). */
  timeoutMs?: number;
};

/**
 * Sends one request to the data source on a connection of the caller and
 * returns the data source's response unchanged (ground rules 2.13, 2.15). The
 * connection is read with the caller's token, so the caller must be allowed
 * to use it. Only the adapter's routes on its own API host are allowed.
 */
export async function sourceFetch(
  spec: AdapterSpec,
  caller: Caller,
  connectionId: string,
  request: SourceRequest,
  deps: Deps = { env: Deno.env, fetch: globalThis.fetch.bind(globalThis) },
): Promise<Response> {
  const method = String(request.method ?? "GET").toUpperCase();
  const path = String(request.path ?? "");
  if (!UUID.test(connectionId)) throw new AdapterError("bad_request", 400, "connection_id must be a uuid");
  if (!METHODS.has(method)) throw new AdapterError("bad_request", 400, `method ${method} is not supported`);
  if (!/^\/[A-Za-z0-9._~!$&'()*+,;=:@%\/-]*$/.test(path) || path.includes("//") || /(^|\/)\.\.?(\/|$)/.test(path)) {
    throw new AdapterError("bad_request", 400, "path must be an absolute path without query, '.' or '..' segments");
  }
  if (!spec.routes.some((r) => r.method === method && r.path.test(path))) {
    throw new AdapterError("path_not_allowed", 403, `${method} ${path} is not allowed for ${spec.source}`);
  }

  const connection = await loadConnection(spec, connectionId, caller, deps);
  const upstream = await spec.authorize(connection, deps.env, deps.fetch);

  const url = new URL(upstream.baseUrl + path);
  appendQuery(url, request.query);

  const headers = new Headers();
  for (const [name, value] of Object.entries(request.headers ?? {})) {
    if (CALLER_HEADERS.includes(name.toLowerCase()) && typeof value === "string") headers.set(name, value);
  }
  for (const [name, value] of Object.entries(upstream.headers)) headers.set(name, value);

  let payload: BodyInit | undefined;
  if (request.body !== undefined && request.body !== null && method !== "GET") {
    if (typeof request.body === "string") {
      payload = request.body;
    } else {
      payload = JSON.stringify(request.body);
      if (!headers.has("content-type")) headers.set("content-type", "application/json");
    }
  }
  // Redirects are not followed, so credentials never reach another host.
  return await deps.fetch(url, {
    method,
    headers,
    body: payload,
    redirect: "manual",
    signal: AbortSignal.timeout(request.timeoutMs ?? 20_000),
  });
}

function appendQuery(url: URL, query: unknown): void {
  if (query === undefined || query === null) return;
  if (typeof query !== "object" || Array.isArray(query)) {
    throw new AdapterError("bad_request", 400, "query must be an object");
  }
  for (const [name, value] of Object.entries(query as Json)) {
    const values = Array.isArray(value) ? value : [value];
    for (const v of values) {
      if (v === undefined || v === null) continue;
      if (!["string", "number", "boolean"].includes(typeof v)) {
        throw new AdapterError("bad_request", 400, `query parameter ${name} must be a string, number or boolean`);
      }
      url.searchParams.append(name, String(v));
    }
  }
}

async function loadConnection(spec: AdapterSpec, id: string, caller: Caller, deps: Deps): Promise<Connection> {
  // Row level security decides: the caller only sees their own connections.
  const res = await deps.fetch(
    `${supabaseUrl(deps.env)}/rest/v1/connections?id=eq.${id}&select=id,owner_id,source,settings,secrets`,
    { headers: { apikey: caller.apikey, authorization: `Bearer ${caller.token}` } },
  );
  if (res.status === 401 || res.status === 403) {
    await res.body?.cancel();
    throw new AdapterError("unauthorized", 401, "the access token is not valid");
  }
  if (!res.ok) {
    throw new AdapterError("supabase_error", 502, `reading the connection failed with ${res.status}: ${await res.text()}`);
  }
  const rows = await res.json() as Array<Json>;
  const row = rows[0];
  if (!row || row.source !== spec.source) {
    throw new AdapterError("connection_not_found", 404, `no ${spec.source} connection ${id} for this user`);
  }
  let secrets: Json | null = null;
  if (row.secrets !== null && row.secrets !== undefined) {
    secrets = await open(await encryptionKey(deps.env), String(row.id), String(row.owner_id), row.secrets);
    if (!secrets) {
      throw new AdapterError("secrets_invalid", 409, "the connection's secrets don't decrypt; store it again with connect");
    }
  }
  return {
    id: String(row.id),
    owner_id: String(row.owner_id),
    source: String(row.source),
    settings: (row.settings ?? {}) as Json,
    secrets,
  };
}

// --------------------------------------------------------------- connect --

async function connect(sources: Sources, req: Request, deps: Deps): Promise<Response> {
  // Only the integration calls this, with the secret key (ground rules 3.10).
  // The function doesn't know the secret key; it passes the caller's key on,
  // and the write succeeds only for service_role, because users have no
  // insert or update privilege on connections. It never stores the key.
  const apikey = req.headers.get("apikey") ?? "";
  if (!apikey.startsWith("sb_secret_")) {
    throw new AdapterError("forbidden", 403, "connect needs the Supabase secret key in the apikey header");
  }
  const body = await readJson(req);
  const names = Object.keys(sources).sort();
  const source = typeof body.source === "string" ? body.source : "";
  if (!Object.hasOwn(sources, source)) {
    throw new AdapterError("bad_request", 400, `source must be one of ${names.join(", ")}`);
  }
  const spec = sources[source];
  const ownerId = String(body.owner_id ?? "");
  if (!UUID.test(ownerId)) throw new AdapterError("bad_request", 400, "owner_id must be a uuid");
  const existing = body.connection_id === undefined || body.connection_id === null ? null : String(body.connection_id);
  if (existing !== null && !UUID.test(existing)) throw new AdapterError("bad_request", 400, "connection_id must be a uuid");
  const settingsIn = body.settings ?? {};
  const credentialsIn = body.credentials ?? null;
  if (typeof settingsIn !== "object" || Array.isArray(settingsIn)) {
    throw new AdapterError("bad_request", 400, "settings must be an object");
  }
  if (credentialsIn !== null && (typeof credentialsIn !== "object" || Array.isArray(credentialsIn))) {
    throw new AdapterError("bad_request", 400, "credentials must be an object");
  }

  const { settings, secrets } = spec.connect(
    { settings: settingsIn as Json, credentials: credentialsIn as Json | null },
    deps.env,
  );
  const id = existing ?? crypto.randomUUID();
  const sealed = secrets === null ? null : await seal(await encryptionKey(deps.env), id, ownerId, secrets);

  const base = supabaseUrl(deps.env);
  const headers = {
    apikey,
    "content-type": "application/json",
    prefer: "return=representation",
  };
  const res = existing === null
    ? await deps.fetch(`${base}/rest/v1/connections?select=id`, {
      method: "POST",
      headers,
      body: JSON.stringify({ id, owner_id: ownerId, source: spec.source, settings, secrets: sealed }),
    })
    : await deps.fetch(
      `${base}/rest/v1/connections?id=eq.${id}&owner_id=eq.${ownerId}&source=eq.${spec.source}&select=id`,
      { method: "PATCH", headers, body: JSON.stringify({ settings, secrets: sealed }) },
    );
  const text = await res.text();
  if (res.status === 401 || res.status === 403) {
    throw new AdapterError("forbidden", 403, "connect needs the Supabase secret key in the apikey header");
  }
  if (!res.ok) {
    let detail: Json = {};
    try {
      detail = JSON.parse(text);
    } catch { /* not JSON */ }
    const code = typeof detail.code === "string" ? detail.code : String(res.status);
    throw new AdapterError("store_failed", res.status >= 500 ? 502 : 400, `storing the connection failed (${code}): ${detail.message ?? text}`);
  }
  const rows = JSON.parse(text) as Array<{ id: string }>;
  if (rows.length !== 1) {
    throw new AdapterError("connection_not_found", 404, `no ${spec.source} connection ${id} for owner ${ownerId}`);
  }
  return new Response(JSON.stringify({ connection_id: rows[0].id }), {
    status: existing === null ? 201 : 200,
    headers: { "content-type": "application/json" },
  });
}

// ------------------------------------------------------------ disconnect --

/** Files deleted per request; if that many were listed, there may be more. */
const DISCONNECT_FILE_BATCH = 1000;
/** Rows deleted per request (the authenticated statement timeout is 8 s). */
const DISCONNECT_ROW_BATCH = 20_000;

async function disconnect(req: Request, deps: Deps): Promise<Response> {
  // Like connect, only the integration calls this, with the secret key
  // (ground rules 3.10): it ends a connection it vouched for, also when no
  // user is signed in. The key is passed on, never stored.
  const apikey = req.headers.get("apikey") ?? "";
  if (!apikey.startsWith("sb_secret_")) {
    throw new AdapterError("forbidden", 403, "disconnect needs the Supabase secret key in the apikey header");
  }
  const body = await readJson(req);
  const ownerId = String(body.owner_id ?? "");
  const connectionId = String(body.connection_id ?? "");
  if (!UUID.test(ownerId)) throw new AdapterError("bad_request", 400, "owner_id must be a uuid");
  if (!UUID.test(connectionId)) throw new AdapterError("bad_request", 400, "connection_id must be a uuid");

  const base = supabaseUrl(deps.env);
  const headers = { apikey, "content-type": "application/json" };
  const call = async (what: string, url: string, init: RequestInit): Promise<string> => {
    const res = await deps.fetch(url, { ...init, headers });
    const text = await res.text();
    if (res.status === 401 || res.status === 403) {
      throw new AdapterError("forbidden", 403, "disconnect needs the Supabase secret key in the apikey header");
    }
    if (!res.ok) {
      let detail: Json = {};
      try {
        detail = JSON.parse(text);
      } catch { /* not JSON */ }
      if (detail.code === "FT105") {
        throw new AdapterError("connection_not_found", 404, `no connection ${connectionId} for owner ${ownerId}`);
      }
      throw new AdapterError("supabase_error", 502, `${what} failed with ${res.status}: ${detail.message ?? text}`);
    }
    return text;
  };

  // Files first: deleting rows doesn't delete files, and the listing needs
  // the connection.
  const files = JSON.parse(await call("listing the connection's files", `${base}/rest/v1/rpc/connection_files?limit=${DISCONNECT_FILE_BATCH}`, {
    method: "POST",
    body: JSON.stringify({ p_connection_id: connectionId, p_owner_id: ownerId }),
  })) as Array<{ bucket: string; path: string }>;
  const byBucket = new Map<string, string[]>();
  for (const f of files) byBucket.set(f.bucket, [...(byBucket.get(f.bucket) ?? []), f.path]);
  for (const [bucket, paths] of byBucket) {
    for (let i = 0; i < paths.length; i += 100) {
      await call("deleting the connection's files", `${base}/storage/v1/object/${encodeURIComponent(bucket)}`, {
        method: "DELETE",
        body: JSON.stringify({ prefixes: paths.slice(i, i + 100) }),
      });
    }
  }
  const reply = (status: string, rows: number) =>
    new Response(JSON.stringify({ connection_id: connectionId, status, files_deleted: files.length, rows_deleted: rows }), {
      status: 200,
      headers: { "content-type": "application/json" },
    });
  if (files.length >= DISCONNECT_FILE_BATCH) return reply("more", 0);

  const rows = JSON.parse(await call("deleting the connection", `${base}/rest/v1/rpc/connection_disconnect`, {
    method: "POST",
    body: JSON.stringify({ p_connection_id: connectionId, p_owner_id: ownerId, p_limit: DISCONNECT_ROW_BATCH }),
  })) as { rows_deleted: number; done: boolean };
  return reply(rows.done ? "complete" : "more", Number(rows.rows_deleted));
}

// --------------------------------------------------------------- helpers --

/** A required, non-empty string field of an object, or AdapterError 400. */
export function requireString(obj: Json | null, field: string, where: string, max = 1024): string {
  const v = obj?.[field];
  if (typeof v !== "string" || v.trim() === "" || v.length > max) {
    throw new AdapterError("bad_request", 400, `${where}.${field} must be a non-empty string`);
  }
  return v.trim();
}

/** Base URL from the environment override, for the mock server in tests, or the default. */
export function baseUrl(env: Env, variable: string, fallback: string): string {
  return (env.get(variable) || fallback).replace(/\/+$/, "");
}
