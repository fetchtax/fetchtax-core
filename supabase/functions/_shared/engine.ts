// What every entry-point edge function shares (ground rules 2.3 to 2.11):
// reading the request, the caller's Supabase access, the time budget,
// settings, and the error response.
//
//   POST /functions/v1/<area>-<action>
//   Authorization: Bearer <user access token>
//   apikey: <publishable key>
//   { ...inputs }
//
//   200 { ...result }
//   4xx/5xx { "code", "message" }
//
// The function makes every Supabase request with the caller's token and key
// and doesn't check the token itself: an invalid token makes the first
// Supabase request fail (ground rules 2.5).

import { Api, EngineError } from "./supabase.ts";
import { functionName, RequestLog } from "./request_log.ts";

export { EngineError };

export type Input = Record<string, unknown>;
export type Env = { get(name: string): string | undefined };

export type Ctx = {
  api: Api;
  /** When the request started (ms since the epoch). */
  started: number;
  /**
   * When to stop starting new steps (ms since the epoch). A step started
   * before it may still finish; the response then says that work remains.
   */
  deadline: number;
  env: Env;
  /**
   * The request log of this call (docs/request-log.md): data source requests
   * are recorded here. Absent where a handler runs outside an entry point,
   * as in unit tests.
   */
  log?: RequestLog;
};

export type Handler = (ctx: Ctx, input: Input) => Promise<unknown>;

/**
 * How long a request may keep starting steps, as a deployment setting
 * (ground rules 2.7, 2.10). The defaults leave room for one more step and its
 * retries within the 60 seconds a request may take.
 */
export type Budget = { setting: string; defaultMs: number };

export const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: { "content-type": "application/json" } });

/** Serves an entry point. */
export function serve(handler: Handler, budget?: Budget): void {
  Deno.serve((req) => handle(handler, req, Deno.env, budget));
}

export async function handle(handler: Handler, req: Request, env: Env, budget?: Budget): Promise<Response> {
  let log: RequestLog | undefined;
  let started = Date.now();
  try {
    if (req.method !== "POST") throw new EngineError("method_not_allowed", 405, "use POST");
    const auth = req.headers.get("authorization") ?? "";
    const token = /^Bearer\s+/i.test(auth) ? auth.replace(/^Bearer\s+/i, "").trim() : "";
    const apikey = req.headers.get("apikey") ?? "";
    if (!token || !apikey) {
      throw new EngineError("unauthorized", 401, "the Authorization (user access token) and apikey headers are required");
    }
    let input: unknown = null;
    try {
      input = await req.json();
    } catch { /* handled below */ }
    if (!input || typeof input !== "object" || Array.isArray(input)) {
      throw new EngineError("bad_request", 400, "the body must be a JSON object");
    }
    started = Date.now();
    const api = new Api(supabaseUrl(env), { apikey, token });
    const ctx: Ctx = {
      api,
      started,
      deadline: started + (budget ? numberSetting(env, budget.setting, budget.defaultMs, 1, 50_000) : 0),
      env,
    };
    // The call is recorded first: an invalid token fails here, like at any
    // first Supabase request (ground rules 2.5).
    const callLog = new RequestLog(api, crypto.randomUUID(), functionName(req.url));
    await callLog.start(input as Input);
    log = ctx.log = callLog;
    const result = await handler(ctx, input as Input);
    await callLog.finish(started, { status: 200, result });
    return json(result);
  } catch (err) {
    const known = err instanceof EngineError;
    const code = known ? err.code : "internal_error";
    const status = known ? err.status : 500;
    const message = err instanceof Error ? err.message : String(err);
    // An error the engine didn't expect: its message, never a token or data.
    if (!known) console.error(err instanceof Error ? `${err.name}: ${err.message}` : String(err));
    if (log) {
      // Recording how the call ended must not hide why it failed.
      await log.finish(started, { status, code, message }).catch((e) =>
        console.error(`recording the call failed: ${e instanceof Error ? e.message : String(e)}`)
      );
    }
    return json({ code, message }, status);
  }
}

export function supabaseUrl(env: Env): string {
  const url = env.get("SUPABASE_URL");
  if (!url) throw new EngineError("misconfigured", 500, "SUPABASE_URL is not set");
  return url.replace(/\/+$/, "");
}

/** A setting from the edge function secrets, or its default. */
export function setting(env: Env, name: string, fallback: string): string {
  const value = (env.get(name) ?? "").trim();
  return value === "" ? fallback : value;
}

export function numberSetting(env: Env, name: string, fallback: number, min: number, max: number): number {
  const raw = setting(env, name, "");
  if (raw === "") return fallback;
  const n = Number(raw);
  if (!Number.isInteger(n) || n < min || n > max) {
    throw new EngineError("misconfigured", 500, `${name} must be a whole number from ${min} to ${max}`);
  }
  return n;
}

/** A URL setting without a trailing slash. */
export function urlSetting(env: Env, name: string, fallback: string): string {
  const value = setting(env, name, fallback).replace(/\/+$/, "");
  if (!/^https?:\/\/[^/]+/.test(value)) throw new EngineError("misconfigured", 500, `${name} must be an http(s) URL`);
  return value;
}

/** A URL prefix setting; it must name a host and end with a slash. */
export function prefixSetting(env: Env, name: string, fallback: string): string {
  const value = setting(env, name, fallback);
  if (!/^https?:\/\/[^/]+\/.*$/.test(value) || !value.endsWith("/")) {
    throw new EngineError("misconfigured", 500, `${name} must be an http(s) URL that ends with /`);
  }
  return value;
}

export const timeLeft = (ctx: Ctx) => Date.now() < ctx.deadline;

export const sleep = (ms: number) => new Promise((resolve) => setTimeout(resolve, ms));

/** A required string input, passed on as it is: Supabase checks the value. */
export function str(input: Input, name: string): string {
  const v = input[name];
  if (typeof v !== "string" || v === "") throw new EngineError("bad_request", 400, `${name} must be a non-empty string`);
  return v;
}

/** An optional string input. */
export function optStr(input: Input, name: string): string | null {
  const v = input[name];
  return typeof v === "string" && v !== "" ? v : null;
}

/**
 * A failed request to an outside service (a data source or a public source),
 * with its own error code and message (ground rules 2.11).
 */
export async function upstreamError(what: string, res: Response): Promise<EngineError> {
  const text = await res.text().catch(() => "");
  let body: Record<string, unknown> = {};
  try {
    body = JSON.parse(text);
  } catch { /* not JSON */ }
  const nested = body.error && typeof body.error === "object" ? body.error as Record<string, unknown> : {};
  const code = [nested.code, nested.type, body.name, body.code, body.error]
    .find((v) => typeof v === "string" && v !== "") as string | undefined;
  const message = [nested.message, body.message, body.error_description]
    .find((v) => typeof v === "string" && v !== "") as string | undefined;
  return new EngineError(
    code ?? `http_${res.status}`,
    502,
    `${what} failed (${res.status}): ${(message ?? text).slice(0, 1000)}`,
  );
}
