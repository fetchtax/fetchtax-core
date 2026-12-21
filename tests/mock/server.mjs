// Mock data sources for the end-to-end tests (ground rules 8.4).
//
// Stands in for Stripe, Shopify, PayPal and the exchange rates (ECB, frankfurter.dev), so CI never needs an account at
// any of them and never touches real data. The adapter edge functions are
// pointed here with ADAPTER_<SOURCE>_BASE_URL (scripts/e2e.sh). All data is
// made up and generated deterministically from the request, so a test can
// compute what it expects.
//
//   http://<host>:8080/<source>/...   the source's API, see ./<source>.mjs
//   GET    /_requests                 every request received so far
//
// Runs with plain Node, no dependencies: node tests/mock/server.mjs

import { createServer } from "node:http";
import * as demo from "./demo.mjs";
import * as ecb from "./ecb.mjs";
import * as frankfurter from "./frankfurter.mjs";
import * as paypal from "./paypal.mjs";
import * as shopify from "./shopify.mjs";
import * as stripe from "./stripe.mjs";

const sources = { demo, ecb, frankfurter, paypal, shopify, stripe };
const log = [];

function send(res, status, body, headers = {}) {
  const text = typeof body === "string" || Buffer.isBuffer(body) ? body : JSON.stringify(body);
  res.writeHead(status, { "content-type": "application/json", ...headers });
  res.end(text);
}

const server = createServer(async (req, res) => {
  const url = new URL(req.url, "http://mock");
  let body = "";
  for await (const chunk of req) body += chunk;

  // Test files run at the same time, so the log is never cleared: a test
  // filters it by account and by its position before the calls it checks.
  if (url.pathname === "/_requests") return send(res, 200, log);
  if (url.pathname === "/_health") return send(res, 200, { ok: true });

  const [, source, ...rest] = url.pathname.split("/");
  log.push({
    method: req.method,
    source,
    path: "/" + rest.join("/"),
    query: Object.fromEntries(url.searchParams),
    authorization: req.headers.authorization ?? null,
    stripe_account: req.headers["stripe-account"] ?? null,
  });
  const handler = sources[source];
  if (!handler) return send(res, 404, { error: `no mock for ${source}` });
  try {
    const out = handler.handle({ method: req.method, path: "/" + rest.join("/"), query: url.searchParams, headers: req.headers, body });
    send(res, out.status ?? 200, out.body, out.headers);
  } catch (err) {
    send(res, 500, { error: String(err) });
  }
});

server.listen(Number(process.env.PORT ?? 8080), () => console.log("mock data sources listening"));
