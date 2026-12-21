// Mock frankfurter.dev, the fallback for the ECB reference rates
// (GET /v1/<from>..<to>?base=EUR&symbols=<CUR>).
//
// Serves the same made-up rates as the ECB mock (ecb.mjs), including the
// currencies the ECB mock refuses as unavailable. Unknown currencies and any
// base but EUR are 404 {"message":"not found"}, like frankfurter.dev.

import { rate } from "./ecb.mjs";

export function handle({ method, path, query }) {
  const m = path.match(/^\/v1\/(\d{4}-\d{2}-\d{2})\.\.(\d{4}-\d{2}-\d{2})$/);
  const base = query.get("base");
  const currency = query.get("symbols");
  const notFound = { status: 404, body: { message: "not found" } };
  if (method !== "GET" || !m || base !== "EUR" || !/^[A-Z]{3}$/.test(currency ?? "")) return notFound;
  const [, from, to] = m;
  const rates = {};
  for (let t = Date.parse(`${from}T00:00:00Z`); t <= Date.parse(`${to}T00:00:00Z`); t += 86400000) {
    const date = new Date(t).toISOString().slice(0, 10);
    const r = rate(currency, date);
    if (r !== undefined) rates[date] = { [currency]: r };
  }
  // A currency without any rate is not one frankfurter.dev knows.
  if (Object.keys(rates).length === 0 && rate(currency, "2026-01-05") === undefined) return notFound;
  return { status: 200, body: { amount: 1, base: "EUR", start_date: from, end_date: to, rates } };
}
