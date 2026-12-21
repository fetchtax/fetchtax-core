// What the syncs share: calling a data source through its adapter's signing
// module, with a few retries for transient failures (ground rules 2.11), and
// the sync coverage RPCs.

import { type AdapterSpec, sourceFetch, type SourceRequest } from "../adapter.ts";
import { type Ctx, EngineError, type Input, sleep, str, upstreamError } from "../engine.ts";
import { bodyForLog, linkOrigin, type SourceRequestRow } from "../request_log.ts";

/** A sync's inputs: one connection and, for most, a period. */
export type SyncInput = { connection_id: string; period_start: string; period_end: string };

export type SyncResult = {
  connection_id: string;
  entity?: string;
  done: boolean;
  rows_written?: number;
  synced_until?: string;
  /** Seconds to wait before calling again (0: call again right away). */
  retry_after_seconds?: number;
};

export type Sync = (ctx: Ctx, input: Input) => Promise<SyncResult>;

export const connectionOf = (input: Input) => str(input, "connection_id");

export type Range = { range_start: string; range_end: string };

// A request may take 60 seconds (ground rules 2.7): a retry is only started
// while the request has run for less than this.
const RETRY_UNTIL_MS = 35_000;
const ATTEMPTS = 3;

/** Whether a failed request may be retried: a network error, a 429 or a 5xx. */
const transient = (status: number) => status === 429 || status >= 500;

/**
 * An answer other than 2xx that the data source documents as a normal result
 * of the request, such as PayPal's 404 for a period it holds no data for: it
 * gets the status and the parsed body and returns the result to use, or
 * undefined for any other answer, which stays a failure (ground rules 2.11).
 */
export type Expected<T> = (status: number, body: Record<string, unknown>) => T | undefined;

/**
 * What the request log records about a parsed answer (docs/request-log.md):
 * the number of records it holds, and an error the data source reports in a
 * 2xx answer (a GraphQL error), with whether the caller tries again.
 */
export type Inspection = { records?: number; error?: { code: string; message: string; retry: boolean } };

export type SourceOptions<T> = {
  expected?: Expected<T>;
  inspect?: (body: T) => Inspection;
};

/** Where a request to a link goes in the request log. */
export type LinkOf = { source: string; connectionId: string };

/**
 * The data source's JSON answer to one request on the connection. A failure
 * is retried a few times if it is transient; any other failure, or the last
 * one, throws with the data source's own code and message. An answer that
 * `expected` accepts is not a failure. Every attempt is recorded in the
 * request log.
 */
export async function sourceJson<T = Record<string, unknown>>(
  spec: AdapterSpec,
  ctx: Ctx,
  connectionId: string,
  request: SourceRequest,
  options: SourceOptions<T> = {},
): Promise<T> {
  const method = String(request.method ?? "GET").toUpperCase();
  const what = `${method} ${request.path} at ${spec.source}`;
  for (let attempt = 1;; attempt++) {
    const retry = attempt < ATTEMPTS && Date.now() - ctx.started < RETRY_UNTIL_MS;
    const began = Date.now();
    const record = (row: Omit<SourceRequestRow, "connection_id" | "source" | "requested_at" | "duration_ms" | "attempt" | "method" | "path" | "query" | "body">) =>
      ctx.log?.request({
        connection_id: connectionId,
        source: spec.source,
        requested_at: new Date(began).toISOString(),
        duration_ms: Date.now() - began,
        attempt,
        method,
        path: request.path,
        query: request.query ?? null,
        body: method === "GET" ? null : bodyForLog(request.body),
        ...row,
      });
    let res: Response;
    try {
      res = await sourceFetch(spec, ctx.api.caller, connectionId, request);
    } catch (err) {
      // An EngineError is the adapter refusing the request or the
      // connection; anything else a network error.
      const again = !(err instanceof EngineError) && retry;
      const failure = networkError(spec.source, err);
      await record({
        status: null,
        outcome: again ? "retry" : "failed",
        records: null,
        bytes: null,
        error_code: failure.code,
        error_message: failure.message,
      });
      if (!again) throw failure;
      await sleep(1000 * attempt);
      continue;
    }
    const bytes = new Uint8Array(await res.arrayBuffer());
    const text = new TextDecoder().decode(bytes);
    if (res.ok) {
      let body: T;
      try {
        body = JSON.parse(text) as T;
      } catch (err) {
        const message = `${what}: the answer isn't JSON (${err instanceof Error ? err.message : String(err)})`;
        await record({ status: res.status, outcome: "failed", records: null, bytes: bytes.length, error_code: "invalid_json", error_message: message });
        throw new EngineError("invalid_json", 502, message);
      }
      const seen = options.inspect?.(body) ?? {};
      await record({
        status: res.status,
        outcome: seen.error ? (seen.error.retry ? "retry" : "failed") : "ok",
        records: seen.records ?? null,
        bytes: bytes.length,
        error_code: seen.error?.code ?? null,
        error_message: seen.error?.message ?? null,
      });
      return body;
    }
    const failure = await upstreamError(what, new Response(text, { status: res.status }));
    if (retry && transient(res.status)) {
      await record({ status: res.status, outcome: "retry", records: null, bytes: bytes.length, error_code: failure.code, error_message: failure.message });
      const after = Number(res.headers.get("retry-after"));
      await sleep(Number.isFinite(after) && after > 0 ? Math.min(after, 5) * 1000 : 1000 * attempt);
      continue;
    }
    let parsed: unknown = null;
    try {
      parsed = JSON.parse(text);
    } catch { /* not JSON */ }
    const result = options.expected && parsed && typeof parsed === "object"
      ? options.expected(res.status, parsed as Record<string, unknown>)
      : undefined;
    if (result !== undefined) {
      await record({
        status: res.status,
        outcome: "expected",
        records: options.inspect?.(result).records ?? null,
        bytes: bytes.length,
        error_code: failure.code,
        error_message: failure.message,
      });
      return result;
    }
    await record({ status: res.status, outcome: "failed", records: null, bytes: bytes.length, error_code: failure.code, error_message: failure.message });
    throw failure;
  }
}

/**
 * A request to a public link outside the data source's API, such as a
 * pre-signed download link (ground rules 2.13): fetched directly, with the
 * same retries. With `link`, every attempt is recorded in the request log,
 * by the link's origin only.
 */
export async function fetchPublic(
  ctx: Ctx,
  url: string,
  init: RequestInit = {},
  what = url,
  link?: LinkOf,
): Promise<Response> {
  for (let attempt = 1;; attempt++) {
    const retry = attempt < ATTEMPTS && Date.now() - ctx.started < RETRY_UNTIL_MS;
    const began = Date.now();
    const record = (row: Pick<SourceRequestRow, "status" | "outcome" | "bytes" | "error_code" | "error_message">) =>
      link && ctx.log?.request({
        connection_id: link.connectionId,
        source: link.source,
        requested_at: new Date(began).toISOString(),
        duration_ms: Date.now() - began,
        attempt,
        method: String(init.method ?? "GET").toUpperCase(),
        path: linkOrigin(url),
        query: null,
        body: null,
        records: null,
        ...row,
      });
    let res: Response;
    try {
      res = await fetch(url, { ...init, signal: AbortSignal.timeout(20_000) });
    } catch (err) {
      const failure = networkError(what, err);
      await record({ status: null, outcome: retry ? "retry" : "failed", bytes: null, error_code: failure.code, error_message: failure.message });
      if (!retry) throw failure;
      await sleep(1000 * attempt);
      continue;
    }
    if (res.ok) {
      const length = Number(res.headers.get("content-length"));
      await record({ status: res.status, outcome: "ok", bytes: Number.isFinite(length) && length > 0 ? length : null, error_code: null, error_message: null });
      return res;
    }
    const text = await res.text().catch(() => "");
    const failure = await upstreamError(`GET ${what}`, new Response(text, { status: res.status }));
    if (retry && transient(res.status)) {
      await record({ status: res.status, outcome: "retry", bytes: text.length, error_code: failure.code, error_message: failure.message });
      await sleep(1000 * attempt);
      continue;
    }
    await record({ status: res.status, outcome: "failed", bytes: text.length, error_code: failure.code, error_message: failure.message });
    throw failure;
  }
}

function networkError(what: string, err: unknown): EngineError {
  if (err instanceof EngineError) return err;
  const message = err instanceof Error ? `${err.name}: ${err.message}` : String(err);
  return new EngineError("network_error", 502, `the request to ${what} failed: ${message}`);
}

/** The parts of [start, end) of an entity that aren't synchronised yet. */
export function pendingRanges(
  ctx: Ctx,
  connectionId: string,
  entity: string,
  start: unknown,
  end: unknown,
  maxHours: number,
): Promise<Range[]> {
  // Invalid periods go to Supabase unchanged, which rejects them with its own
  // error (ground rules 2.11).
  return ctx.api.rpc<Range[]>("sync_pending_ranges", {
    p_connection_id: connectionId,
    p_entity: entity,
    p_start: start ?? null,
    p_end: end ?? null,
    p_max_hours: maxHours,
  });
}

export async function markCovered(ctx: Ctx, connectionId: string, entity: string, range: Range): Promise<void> {
  await ctx.api.rpc("sync_mark_covered", {
    p_connection_id: connectionId,
    p_entity: entity,
    p_start: range.range_start,
    p_end: range.range_end,
  });
}
