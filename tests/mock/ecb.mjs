// Mock ECB Data Portal: the daily euro reference rates
// (GET /service/data/EXR/D.<CUR>.EUR.SP00.A?startPeriod=&endPeriod=&format=csvdata).
//
// Rates are made up and deterministic: on weekdays, USD is 1 + day of month /
// 100 per euro, JPY 150 + day of month, CHF 0.9 + day of month / 1000.
// Weekends have no observation, like the ECB. CHF is always "Service
// Unavailable" (503), so the tests reach the frankfurter.dev fallback
// (frankfurter.mjs serves the same rates). Other currencies, and any base but
// EUR, are "No results found" (404), like an unknown series.

const BASE_RATES = { USD: (day) => 1 + day / 100, JPY: (day) => 150 + day, CHF: (day) => 0.9 + day / 1000 };
const UNAVAILABLE = new Set(["CHF"]);

/** The mock's rate for a currency on a date (quote units per euro), or undefined. */
export function rate(currency, date) {
  const d = new Date(`${date}T00:00:00Z`);
  const dow = d.getUTCDay();
  if (dow === 0 || dow === 6 || !BASE_RATES[currency]) return undefined;
  return BASE_RATES[currency](d.getUTCDate());
}

export function handle({ method, path, query }) {
  const m = path.match(/^\/service\/data\/EXR\/D\.([A-Z]{3})\.([A-Z]{3})\.SP00\.A$/);
  if (method !== "GET" || !m) return { status: 404, body: "No results found.", headers: { "content-type": "text/plain" } };
  const [, currency, base] = m;
  if (UNAVAILABLE.has(currency)) return { status: 503, body: "Service Unavailable", headers: { "content-type": "text/plain" } };
  const from = query.get("startPeriod");
  const to = query.get("endPeriod");
  if (base !== "EUR" || !BASE_RATES[currency] || !from || !to) {
    return { status: 404, body: "No results found.", headers: { "content-type": "text/plain" } };
  }
  const lines = ["KEY,FREQ,CURRENCY,CURRENCY_DENOM,EXR_TYPE,EXR_SUFFIX,TIME_PERIOD,OBS_VALUE"];
  for (let t = Date.parse(`${from}T00:00:00Z`); t <= Date.parse(`${to}T00:00:00Z`); t += 86400000) {
    const date = new Date(t).toISOString().slice(0, 10);
    const r = rate(currency, date);
    if (r !== undefined) lines.push(`EXR.D.${currency}.EUR.SP00.A,D,${currency},EUR,SP00,A,${date},${r}`);
  }
  return { status: 200, body: lines.join("\n") + "\n", headers: { "content-type": "text/csv" } };
}
