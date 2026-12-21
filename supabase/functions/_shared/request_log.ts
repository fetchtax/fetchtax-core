// The request log (docs/request-log.md): one engine_calls row per call of an
// entry point, and one source_requests row per request to a data source made
// during that call. Both are written with the caller's token, like every
// other row (ground rules 3.1, 3.10).
//
// Nothing here may record a credential or the content of a user's data
// (ground rules 2.9): inputs and results are cut down to what identifies the
// work (ids, dates, counts, status), and a pre-signed link is recorded only
// by its origin.

import type { Api } from "./supabase.ts";

/** One request to a data source, as source_requests stores it. */
export type SourceRequestRow = {
  connection_id: string;
  source: string;
  requested_at: string;
  duration_ms: number;
  attempt: number;
  method: string;
  path: string;
  query: unknown;
  body: unknown;
  status: number | null;
  /** ok: 2xx; expected: a non-2xx answer the data source documents as a normal result; retry: a transient failure that is tried again; failed: the call stops. */
  outcome: "ok" | "expected" | "retry" | "failed";
  records: number | null;
  bytes: number | null;
  error_code: string | null;
  error_message: string | null;
};

/** Requests are written in batches of this many, and when the call ends. */
const FLUSH_AT = 50;
/** An input or result value whose JSON is longer than this is replaced by a summary. */
const VALUE_MAX = 2048;
/** The stored inputs and result stay below this (the tables allow 16 KiB). */
const TOTAL_MAX = 12_000;
const MESSAGE_MAX = 1500;

export class RequestLog {
  private pending: Array<SourceRequestRow & { call_id: string }> = [];

  constructor(private readonly api: Api, readonly callId: string, readonly functionName: string) {}

  /** Records the start of the call. Its failure is the call's failure, like any first Supabase request. */
  async start(inputs: Record<string, unknown>): Promise<void> {
    await this.api.insert("engine_calls", [{ id: this.callId, function_name: this.functionName, inputs: summarize(inputs) }]);
  }

  /** Queues one data source request; every FLUSH_AT requests are written. */
  async request(row: SourceRequestRow): Promise<void> {
    this.pending.push({
      ...row,
      error_message: row.error_message === null ? null : row.error_message.slice(0, MESSAGE_MAX),
      call_id: this.callId,
    });
    if (this.pending.length >= FLUSH_AT) await this.flush();
  }

  /** Writes the queued requests. */
  async flush(): Promise<void> {
    if (this.pending.length === 0) return;
    const rows = this.pending;
    this.pending = [];
    await this.api.insert("source_requests", rows);
  }

  /** Writes the queued requests and how the call ended. */
  async finish(started: number, outcome: { status: number; result?: unknown; code?: string; message?: string }) {
    await this.flush();
    await this.api.update("engine_calls", `id=eq.${this.callId}`, {
      finished_at: new Date().toISOString(),
      duration_ms: Date.now() - started,
      http_status: outcome.status,
      error_code: outcome.code ?? null,
      error_message: outcome.message === undefined ? null : outcome.message.slice(0, MESSAGE_MAX),
      result: outcome.result === undefined ? null : scalars(outcome.result),
    });
  }
}

/**
 * The entry point's name from the request URL: `/<name>` on the edge
 * runtime, `/functions/v1/<name>` through the API gateway.
 */
export function functionName(url: string): string {
  let segments: string[] = [];
  try {
    segments = new URL(url).pathname.split("/").filter(Boolean);
  } catch { /* not a URL */ }
  if (segments[0] === "functions" && segments[1] === "v1") segments = segments.slice(2);
  const name = (segments[0] ?? "").toLowerCase();
  return /^[a-z][a-z0-9-]{0,62}$/.test(name) ? name : "unknown";
}

/**
 * The inputs as they are, except that a long value (an array of account
 * rules, ZIP members, ...) is replaced by its kind and length.
 */
export function summarize(inputs: Record<string, unknown>): Record<string, unknown> {
  const out: Record<string, unknown> = {};
  for (const [key, value] of Object.entries(inputs)) {
    const text = JSON.stringify(value) ?? "null";
    out[key] = text.length <= VALUE_MAX ? value : Array.isArray(value)
      ? { summarized: "array", length: value.length }
      : { summarized: typeof value, json_length: text.length };
  }
  if (JSON.stringify(out).length > TOTAL_MAX) return { summarized: "inputs", keys: Object.keys(inputs).slice(0, 100) };
  return out;
}

/** The scalar fields of a result (status, step, done, ids, counts), and the length of each array. */
export function scalars(result: unknown): Record<string, unknown> {
  if (!result || typeof result !== "object" || Array.isArray(result)) return {};
  const out: Record<string, unknown> = {};
  for (const [key, value] of Object.entries(result as Record<string, unknown>)) {
    if (value === null || typeof value === "number" || typeof value === "boolean") out[key] = value;
    else if (typeof value === "string") out[key] = value.slice(0, 500);
    else if (Array.isArray(value)) out[`${key}_count`] = value.length;
  }
  return out;
}

/** The origin of a link: its path and query may be a credential (a pre-signed link). */
export function linkOrigin(url: string): string {
  try {
    return new URL(url).origin;
  } catch {
    return "invalid-url";
  }
}

/** The request body as JSON for the log: GraphQL query and variables, or nothing. */
export function bodyForLog(body: unknown): unknown {
  if (body === undefined || body === null) return null;
  if (typeof body !== "string") return body;
  try {
    return JSON.parse(body);
  } catch {
    return { summarized: "text", length: body.length };
  }
}
