// Mock Stripe API: the list and retrieve endpoints the Stripe adapter allows,
// and the invoice PDF links.
//
// Platform keys: "e2e-sandbox-platform-key" reaches sandbox accounts (any
// Stripe-Account starting with "acct_e2e"), "e2e-live-platform-key" reaches
// live accounts (starting with "acct_livee2e"). Like Stripe, neither key
// reaches the other mode's accounts. An account's own restricted key
// rk_test_e2e<x> (or rk_live_livee2e<x>) reaches only acct_e2e<x> (or
// acct_livee2e<x>), without a Stripe-Account header. All objects are generated from the account id and a counter, so
// a range always yields the same objects:
//
//   invoices          one every 8 hours from 2025-01-01, id in_<acct>_<n>.
//                     Every 9th (n % 9 == 4) is void. Every 10th (n % 10 == 7)
//                     has 25 lines, of which lists show only the first 10.
//                     Tax rates txr_<acct>_<n % 3>. invoice_pdf points at this
//                     server (MOCK_PUBLIC_URL). Finalised 10 minutes after
//                     creation, void ones voided 4 hours after. The first
//                     line has a 30-day service period.
//   credit_notes      one every 3 days, crediting the first line of the
//                     invoice before it
//   invoice_payments  one every 8 hours, 1 hour after its invoice; every 50th
//                     (n % 50 == 25) pays an invoice from 400 days earlier,
//                     which a short sync doesn't list (a missing reference);
//                     paid with payment intent pi_<acct>_<n>
//   balance_transactions
//                     one every 8 hours, 2 hours after its invoice, with
//                     `source` expanded on request (expand[]=data.source),
//                     the charge of payment intent pi_<acct>_<n>, with a fee
//
// Lists are newest first, at most `limit` (max 100) per page, continued with
// starting_after, like Stripe's.

const KEYS = { sandbox: "e2e-sandbox-platform-key", live: "e2e-live-platform-key" };
const EPOCH = Date.parse("2025-01-01T00:00:00Z") / 1000;
const H = 3600;
const PDF = Buffer.from("%PDF-1.4\n% mock invoice\n1 0 obj << >> endobj\ntrailer << >>\n%%EOF\n");

const series = {
  invoices: { step: 8 * H, offset: 0 },
  credit_notes: { step: 72 * H, offset: 4 * H },
  invoice_payments: { step: 8 * H, offset: H },
  balance_transactions: { step: 8 * H, offset: 2 * H },
};

const short = (acct) => acct.replace(/^acct_/, "");
const publicUrl = () => (process.env.MOCK_PUBLIC_URL ?? "http://fetchtax-e2e-mock:8080").replace(/\/+$/, "");

function line(acct, n, i) {
  const created = EPOCH + n * series.invoices.step;
  return {
    object: "line_item",
    id: `il_${short(acct)}_${n}_${i}`,
    amount: 1000 + i,
    currency: "eur",
    description: `Item ${i}`,
    quantity: 1,
    // The first line is a 30-day service starting when the invoice is created.
    period: i === 0 ? { start: created, end: created + 30 * 24 * H } : { start: created, end: created },
    taxes: [{ amount: 190, tax_behavior: "exclusive", taxability_reason: "standard_rated",
      tax_rate_details: { tax_rate: `txr_${short(acct)}_${n % 3}` }, taxable_amount: 1000 + i, type: "tax_rate_details" }],
  };
}

export function invoice(acct, n, { full = false } = {}) {
  const created = EPOCH + n * series.invoices.step;
  const lineCount = n % 10 === 7 ? 25 : 2;
  const lines = Array.from({ length: full ? lineCount : Math.min(lineCount, 10) }, (_, i) => line(acct, n, i));
  const subtotal = Array.from({ length: lineCount }, (_, i) => 1000 + i).reduce((a, b) => a + b, 0);
  const tax = 190 * lineCount;
  return {
    object: "invoice",
    id: `in_${short(acct)}_${n}`,
    number: `E2E-${n}`,
    created,
    status: n % 9 === 4 ? "void" : "paid",
    status_transitions: { finalized_at: created + 600, paid_at: n % 9 === 4 ? null : created + H,
      voided_at: n % 9 === 4 ? created + 4 * H : null },
    currency: "eur",
    customer: `cus_${short(acct)}_${n % 5}`,
    customer_name: `Customer ${n % 5}`,
    customer_address: { country: ["DE", "AT", "FR", "US", "GB"][n % 5] },
    customer_tax_ids: n % 5 === 1 ? [{ type: "eu_vat", value: `ATU${10000000 + n}` }] : [],
    subtotal,
    total_excluding_tax: subtotal,
    total: subtotal + tax,
    total_taxes: [{ amount: tax, tax_behavior: "exclusive", taxability_reason: "standard_rated",
      tax_rate_details: { tax_rate: `txr_${short(acct)}_${n % 3}` }, taxable_amount: subtotal, type: "tax_rate_details" }],
    shipping_cost: null,
    invoice_pdf: `${publicUrl()}/stripe/pdf/${acct}/in_${short(acct)}_${n}`,
    lines: { object: "list", data: lines, has_more: !full && lineCount > 10, total_count: lineCount,
      url: `/v1/invoices/in_${short(acct)}_${n}/lines` },
  };
}

function creditNote(acct, n) {
  const created = EPOCH + series.credit_notes.offset + n * series.credit_notes.step;
  const inv = Math.floor((created - EPOCH) / series.invoices.step);
  return {
    object: "credit_note",
    id: `cn_${short(acct)}_${n}`,
    created,
    number: `E2E-CN-${n}`,
    invoice: `in_${short(acct)}_${inv}`,
    currency: "eur",
    total: 1190,
    total_excluding_tax: 1000,
    total_taxes: [{ amount: 190, tax_rate_details: { tax_rate: `txr_${short(acct)}_${inv % 3}` }, type: "tax_rate_details" }],
    voided_at: null,
    lines: { object: "list", data: [{ object: "credit_note_line_item", id: `cnli_${short(acct)}_${n}`, amount: 1000,
      invoice_line_item: `il_${short(acct)}_${inv}_0`,
      taxes: [{ amount: 190, tax_behavior: "exclusive", taxability_reason: "standard_rated",
        tax_rate_details: { tax_rate: `txr_${short(acct)}_${inv % 3}` }, taxable_amount: 1000, type: "tax_rate_details" }] }],
      has_more: false, total_count: 1 },
  };
}

function invoicePayment(acct, n) {
  const created = EPOCH + series.invoice_payments.offset + n * series.invoice_payments.step;
  const inv = n % 50 === 25 ? Math.max(0, n - 1200) : n;
  return { object: "invoice_payment", id: `inpay_${short(acct)}_${n}`, created, invoice: `in_${short(acct)}_${inv}`,
    amount_paid: 2380, currency: "eur", status: "paid", payment: { type: "payment_intent", payment_intent: `pi_${short(acct)}_${n}` } };
}

function balanceTransaction(acct, n, expand) {
  const created = EPOCH + series.balance_transactions.offset + n * series.balance_transactions.step;
  const charge = `ch_${short(acct)}_${n}`;
  return { object: "balance_transaction", id: `txn_${short(acct)}_${n}`, created, type: "charge", reporting_category: "charge",
    amount: 2380, fee: 59, net: 2321, currency: "eur",
    fee_details: [{ amount: 59, currency: "eur", description: "Stripe processing fees", type: "stripe_fee" }],
    source: expand ? { object: "charge", id: charge, amount: 2380, currency: "eur", payment_intent: `pi_${short(acct)}_${n}`,
      billing_details: { name: `Customer ${n % 5}`, address: { country: ["DE", "AT", "FR", "US", "GB"][n % 5] } } } : charge };
}

function taxRate(acct, id) {
  const k = Number(id.split("_").pop());
  return { object: "tax_rate", id, percentage: [19, 7, 20][k] ?? 19, country: ["DE", "DE", "AT"][k] ?? "DE",
    inclusive: false, display_name: "VAT", created: EPOCH };
}

const build = {
  invoices: (acct, n) => invoice(acct, n),
  credit_notes: creditNote,
  invoice_payments: invoicePayment,
  balance_transactions: (acct, n, expand) => balanceTransaction(acct, n, expand),
};

/** Every object of a list endpoint created in [gte, lt), oldest first. */
export function between(endpoint, acct, gte, lt, { expand = false, status } = {}) {
  const { step, offset } = series[endpoint];
  const out = [];
  for (let n = Math.max(0, Math.ceil((gte - EPOCH - offset) / step)); EPOCH + offset + n * step < lt; n++) {
    const o = build[endpoint](acct, n, expand);
    if (!status || o.status === status) out.push(o);
  }
  return out;
}

function err(status, type, message, code) {
  return { status, body: { error: { type, message, ...(code ? { code } : {}) } } };
}

export function handle({ method, path, query, headers }) {
  const pdf = path.match(/^\/pdf\/(acct_[A-Za-z0-9_]*)\/(in_[A-Za-z0-9_]+)$/);
  if (method === "GET" && pdf) {
    // Public, unauthenticated link, like Stripe's hosted invoice PDF.
    return { status: 200, body: PDF, headers: { "content-type": "application/pdf" } };
  }

  let acct;
  const own = (headers.authorization ?? "").match(/^Bearer rk_(live|test)_((?:livee2e|e2e)[A-Za-z0-9]*)$/);
  if (own) {
    // An account's own restricted key: rk_test_e2e<x> is the sandbox account
    // acct_e2e<x>, rk_live_livee2e<x> the live account acct_livee2e<x>. Like
    // Stripe, an account that isn't a platform can't use Stripe-Account.
    if (headers["stripe-account"]) {
      return err(400, "invalid_request_error", "Only Stripe Connect platforms can work with other accounts.");
    }
    if ((own[1] === "live") !== own[2].startsWith("livee2e")) return err(401, "invalid_request_error", "Invalid API Key provided");
    acct = `acct_${own[2]}`;
  } else {
    const mode = Object.keys(KEYS).find((m) => headers.authorization === `Bearer ${KEYS[m]}`);
    if (!mode) return err(401, "invalid_request_error", "Invalid API Key provided");
    acct = headers["stripe-account"] ?? "";
    if (!acct.startsWith(mode === "live" ? "acct_livee2e" : "acct_e2e")) {
      return err(403, "invalid_request_error", "The provided key does not have access to account", "account_invalid");
    }
  }
  if (!headers["stripe-version"]) return err(400, "invalid_request_error", "Stripe-Version is required by this mock");
  if (method !== "GET") return err(405, "invalid_request_error", "only GET is mocked");

  const list = path.match(/^\/v1\/(invoices|credit_notes|invoice_payments|balance_transactions)$/);
  if (list) {
    const endpoint = list[1];
    const gte = Number(query.get("created[gte]") ?? EPOCH);
    const lt = Number(query.get("created[lt]") ?? Math.floor(Date.now() / 1000));
    const limit = Math.min(Number(query.get("limit") ?? 10), 100);
    const expand = query.getAll("expand[]").concat(query.getAll("expand[0]")).includes("data.source");
    const all = between(endpoint, acct, gte, lt, { expand, status: query.get("status") ?? undefined }).reverse();
    const after = query.get("starting_after");
    const start = after ? all.findIndex((o) => o.id === after) + 1 : 0;
    if (after && start === 0) return err(400, "invalid_request_error", `No such object: '${after}'`, "resource_missing");
    const data = all.slice(start, start + limit);
    return { body: { object: "list", url: `/v1/${endpoint}`, has_more: start + limit < all.length, data } };
  }

  const inv = path.match(/^\/v1\/invoices\/in_([A-Za-z0-9]+)_(\d+)(\/lines)?$/);
  if (inv && `acct_${inv[1]}` === acct) {
    const n = Number(inv[2]);
    if (!inv[3]) return { body: invoice(acct, n) };
    const all = invoice(acct, n, { full: true }).lines.data;
    const after = query.get("starting_after");
    const start = after ? all.findIndex((l) => l.id === after) + 1 : 0;
    const limit = Math.min(Number(query.get("limit") ?? 10), 100);
    return { body: { object: "list", data: all.slice(start, start + limit), has_more: start + limit < all.length } };
  }
  const cn = path.match(/^\/v1\/credit_notes\/cn_([A-Za-z0-9]+)_(\d+)\/lines$/);
  if (cn && `acct_${cn[1]}` === acct) {
    return { body: { object: "list", data: creditNote(acct, Number(cn[2])).lines.data, has_more: false } };
  }
  const txr = path.match(/^\/v1\/tax_rates\/(txr_([A-Za-z0-9]+)_\d+)$/);
  if (txr && `acct_${txr[2]}` === acct) return { body: taxRate(acct, txr[1]) };

  return err(404, "invalid_request_error", `No such object: ${path}`, "resource_missing");
}
