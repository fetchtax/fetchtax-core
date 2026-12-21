// Mock PayPal REST API: OAuth2 client credentials and Transaction Search.
//
// Accounts: any client_id starting with "e2e-" and the secret "<client_id>-secret".
// Transactions: one every 6 hours from 2025-01-01 (one every 2 minutes for a
// client_id starting with "e2e-dense-", to test paging), generated from the
// time alone, so a range always yields the same rows. Each account's ids carry the
// client_id, so two accounts never share data.

export const PAGE_LIMIT = 500;
const stepMs = (clientId) => (clientId.startsWith("e2e-dense-") ? 120 * 1000 : 6 * 3600 * 1000);
const EPOCH = Date.parse("2025-01-01T00:00:00Z");
const tokens = new Map(); // token -> client_id

function err(status, name, message) {
  return { status, body: { name, message, debug_id: "mock" } };
}

export function transactionAt(clientId, ms) {
  const n = Math.round((ms - EPOCH) / stepMs(clientId));
  const gross = ((n % 17) + 1) * 1000 + (n % 100); // cents
  const fee = Math.round(gross * 0.0249) + 35;
  const refund = n % 11 === 5;
  const currency = n % 7 === 3 ? "USD" : "EUR";
  const value = (c) => (c / 100).toFixed(2);
  return {
    transaction_info: {
      paypal_account_id: `${clientId}-account`,
      transaction_id: `${clientId}-T${n}`,
      transaction_event_code: refund ? "T1107" : "T0006",
      transaction_initiation_date: new Date(ms).toISOString().replace(".000Z", "+0000"),
      transaction_updated_date: new Date(ms).toISOString().replace(".000Z", "+0000"),
      transaction_amount: { currency_code: currency, value: (refund ? "-" : "") + value(gross) },
      fee_amount: { currency_code: currency, value: (refund ? "" : "-") + value(fee) },
      transaction_status: "S",
      transaction_subject: `Order ${n}`,
      ending_balance: { currency_code: currency, value: value(100000 + n) },
      available_balance: { currency_code: currency, value: value(100000 + n) },
      protection_eligibility: "01",
    },
    payer_info: {
      account_id: `PAYER${n % 5}`,
      email_address: `buyer${n % 5}@example.test`,
      address_status: "Y",
      payer_status: "Y",
      payer_name: { alternate_full_name: `Buyer ${n % 5}` },
      country_code: ["DE", "AT", "FR", "US", "GB"][n % 5],
    },
    cart_info: { item_details: [{ item_name: `Item ${n % 3}`, item_quantity: "1" }] },
    store_info: {},
    auction_info: {},
    incentive_info: {},
  };
}

export function transactionsBetween(clientId, startMs, endMs) {
  const out = [];
  const step = stepMs(clientId);
  let ms = EPOCH + Math.ceil((startMs - EPOCH) / step) * step;
  for (; ms <= endMs; ms += step) out.push(transactionAt(clientId, ms));
  return out;
}

export function handle({ method, path, query, headers, body }) {
  if (method === "POST" && path === "/v1/oauth2/token") {
    const basic = (headers.authorization ?? "").replace(/^Basic /, "");
    const [id, secret] = Buffer.from(basic, "base64").toString().split(":");
    if (!id?.startsWith("e2e-") || secret !== `${id}-secret` || !body.includes("grant_type=client_credentials")) {
      return { status: 401, body: { error: "invalid_client", error_description: "Client Authentication failed" } };
    }
    const token = `mock-${id}-${tokens.size + 1}`;
    tokens.set(token, id);
    return { body: { access_token: token, token_type: "Bearer", expires_in: 32400, scope: "https://uri.paypal.com/services/reporting/search/read" } };
  }

  const clientId = tokens.get((headers.authorization ?? "").replace(/^Bearer /, ""));
  if (!clientId) return { status: 401, body: { error: "invalid_token" } };

  if (method === "GET" && path === "/v1/reporting/transactions") {
    const start = Date.parse(query.get("start_date") ?? "");
    const end = Date.parse(query.get("end_date") ?? "");
    if (!Number.isFinite(start) || !Number.isFinite(end) || end < start) {
      return err(400, "INVALID_REQUEST", "start_date and end_date are required");
    }
    if (end - start > 31 * 86400 * 1000) return err(400, "INVALID_REQUEST", "Date range is greater than 31 days");
    // Like PayPal: no data for a start date after the refresh point or more
    // than three years back.
    if (start > Date.now() - 3 * 3600 * 1000 || start < Date.now() - 3 * 365 * 86400 * 1000) {
      return err(404, "INVALID_REQUEST", "Data for the given start date is not available.");
    }
    const size = Math.min(Number(query.get("page_size") ?? 100), PAGE_LIMIT);
    const page = Number(query.get("page") ?? 1);
    const all = transactionsBetween(clientId, start, end);
    const pages = Math.max(1, Math.ceil(all.length / size));
    const details = all.slice((page - 1) * size, page * size);
    const refreshed = new Date(Date.now() - 3 * 3600 * 1000).toISOString().replace(/\.\d+Z$/, "+0000");
    return {
      body: {
        ...(details.length ? { transaction_details: details } : {}),
        account_number: `${clientId}-account`,
        start_date: query.get("start_date"),
        end_date: query.get("end_date"),
        last_refreshed_datetime: refreshed,
        page,
        total_items: all.length,
        total_pages: pages,
        links: [],
      },
    };
  }

  if (method === "GET" && path === "/v1/reporting/balances") {
    return { body: { balances: [{ currency: "EUR", primary: true, total_balance: { currency_code: "EUR", value: "1000.00" } }], account_id: `${clientId}-account` } };
  }

  return err(404, "RESOURCE_NOT_FOUND", `${method} ${path} is not mocked`);
}
