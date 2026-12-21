// The journal's steps (docs/journal.md), which export-run runs after
// export_job_create has created the journal run:
//
//   journalBuildRun          { journal_run_id }  -> { ..., done }, run again until done
//   journalAddExchangeRates  { journal_run_id }

import { type Ctx, EngineError, type Input, str, timeLeft, urlSetting } from "./engine.ts";

type Run = { journal_run_id: string; entry_count: number; connections: Array<{ connection_id: string }> };

/**
 * Builds a run one connection and one calendar month (UTC) per step, until
 * it is complete or the time budget has passed.
 */
export async function journalBuildRun(ctx: Ctx, input: Input): Promise<Record<string, unknown>> {
  const runId = str(input, "journal_run_id");
  for (;;) {
    const step = await ctx.api.rpc<Record<string, unknown>>("journal_run_step", { p_run_id: runId });
    if (step.done || !timeLeft(ctx)) return step;
  }
}

type Gap = { base_currency: string; quote_currency: string; from_date: string; to_date: string };
type RateRow = { base_currency: string; quote_currency: string; rate_date: string; rate: number; source: string };

/**
 * Prices every journal entry of a complete run in the run's base currency:
 * numbers the entries of all connections in one order, applies the one-hour
 * rule, fetches the official rates the cache doesn't have yet (the ECB,
 * falling back to frankfurter.dev, ground rules 2.11), and prices every
 * remaining entry with the latest rate on or before its day.
 */
export async function journalAddExchangeRates(ctx: Ctx, input: Input): Promise<Record<string, unknown>> {
  const runId = str(input, "journal_run_id");
  const ecb = urlSetting(ctx.env, "ECB_BASE_URL", "https://data-api.ecb.europa.eu");
  const frankfurter = urlSetting(ctx.env, "FRANKFURTER_BASE_URL", "https://api.frankfurter.dev");

  await ctx.api.rpc("journal_merge_sequence_numbers", { p_run_id: runId });
  const run = await ctx.api.rpc<Run>("journal_run_summary", { p_run_id: runId });

  let implied = 0;
  for (const c of run.connections) {
    const r = await ctx.api.rpc<{ implied: number }>("journal_merge_implied_exchange_rates", {
      p_run_id: runId,
      p_connection_id: c.connection_id,
    });
    implied += Number(r.implied ?? 0);
  }

  const gaps = await ctx.api.rpc<Gap[]>("journal_exchange_rate_gaps", { p_run_id: runId });
  let fromFallback = 0;
  let stored = 0;
  for (const gap of gaps.filter((g) => g.quote_currency)) {
    let rows = await ecbRates(ecb, gap);
    if (rows.length === 0) {
      // The ECB is unavailable or has no rates: expected, not a bug.
      rows = await fallbackRates(frankfurter, gap);
      fromFallback++;
    }
    const r = await ctx.api.rpc<{ stored: number }>("exchange_rates_upsert", { p_rows: rows });
    stored += Number(r.stored ?? 0);
  }

  let priced = 0;
  for (const c of run.connections) {
    const r = await ctx.api.rpc<{ priced: number }>("journal_apply_official_exchange_rates", {
      p_run_id: runId,
      p_connection_id: c.connection_id,
    });
    priced += Number(r.priced ?? 0);
  }
  return {
    journal_run_id: runId,
    entry_count: run.entry_count,
    implied,
    currencies_fetched: gaps.filter((g) => g.quote_currency).length,
    currencies_from_fallback: fromFallback,
    rates_stored: stored,
    priced,
  };
}

const DATE = /^\d{4}-\d{2}-\d{2}$/;

/**
 * The ECB's daily reference rates for one currency, stored as base units per
 * quote unit like every exchange rate in the engine. Any failure, or no
 * observations, gives no rows.
 */
async function ecbRates(base: string, gap: Gap): Promise<RateRow[]> {
  const url = new URL(`${base}/service/data/EXR/D.${gap.quote_currency}.${gap.base_currency}.SP00.A`);
  url.search = new URLSearchParams({
    startPeriod: gap.from_date,
    endPeriod: gap.to_date,
    format: "csvdata",
    detail: "dataonly",
  }).toString();
  let text = "";
  try {
    const res = await fetch(url, { headers: { accept: "text/csv" }, signal: AbortSignal.timeout(16_000) });
    if (!res.ok) {
      await res.body?.cancel();
      return [];
    }
    text = await res.text();
  } catch {
    return [];
  }
  const lines = text.split(/\r?\n/).filter((l) => l.trim() !== "");
  const cells = (line: string) => line.split(",").map((c) => c.trim().replace(/^"|"$/g, ""));
  const header = cells(lines[0] ?? "");
  const d = header.indexOf("TIME_PERIOD");
  const v = header.indexOf("OBS_VALUE");
  const rows: RateRow[] = [];
  for (const line of lines.slice(1)) {
    const c = cells(line);
    const quotePerBase = Number(c[v]);
    if (!DATE.test(c[d] ?? "") || !(quotePerBase > 0)) continue;
    rows.push({ ...pair(gap), rate_date: c[d], rate: 1 / quotePerBase, source: "ecb" });
  }
  return rows;
}

/** frankfurter.dev republishes the ECB's reference rates. Its failure fails the request. */
async function fallbackRates(base: string, gap: Gap): Promise<RateRow[]> {
  const url = new URL(`${base}/v1/${gap.from_date}..${gap.to_date}`);
  url.search = new URLSearchParams({ base: gap.base_currency, symbols: gap.quote_currency }).toString();
  let res: Response;
  try {
    res = await fetch(url, { headers: { accept: "application/json" }, signal: AbortSignal.timeout(16_000) });
  } catch (err) {
    throw new EngineError("network_error", 502, `the request to frankfurter.dev failed: ${String(err)}`);
  }
  if (!res.ok) {
    const text = await res.text().catch(() => "");
    throw new EngineError(`http_${res.status}`, 502, `frankfurter.dev failed (${res.status}): ${text.slice(0, 500)}`);
  }
  const body = await res.json() as { rates?: Record<string, Record<string, number>> };
  const rows: RateRow[] = [];
  for (const [date, quotes] of Object.entries(body.rates ?? {})) {
    const quotePerBase = Number((quotes ?? {})[gap.quote_currency]);
    if (!DATE.test(date) || !(quotePerBase > 0)) continue;
    rows.push({ ...pair(gap), rate_date: date, rate: 1 / quotePerBase, source: "frankfurter_dev" });
  }
  return rows;
}

const pair = (gap: Gap) => ({ base_currency: gap.base_currency, quote_currency: gap.quote_currency });
