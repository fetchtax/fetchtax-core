// fetchtax console, browser side. Plain JavaScript, no build step.
// Talks to Supabase through the console server on the same origin
// (/auth/v1, /rest/v1, /functions/v1, /storage/v1), always with the signed-in
// user's access token, and to /console/* for what needs the secret key.

const $ = (sel, root = document) => root.querySelector(sel);
const $$ = (sel, root = document) => [...root.querySelectorAll(sel)];

// The journal's internal accounts (docs/journal.md, "Accounts").
const INTERNAL_ACCOUNTS = [
  "accounts_receivable", "revenue", "voided_revenue", "credit_notes", "voided_credit_notes",
  "gift_card_liability", "revenue_marketplace_liable_vat", "contributions", "needs_clarification",
  "stripe_balance", "stripe_fees", "stripe_financing_liabilities", "stripe_reserved_funds",
  "transfer_stripe_payouts", "transfer_stripe_topups",
  "shopify_balance", "shopify_fees", "shopify_reserved_funds", "transfer_shopify_payouts",
  "paypal_balance", "paypal_fees", "paypal_reserved_funds", "transfer_paypal_payouts", "transfer_paypal_topups",
];
// export-run's steps in order (docs/export.md), for the progress bar.
const STEPS = [
  "sync", "build_journal", "exchange_rates", "map_accounts", "plan_files", "plan_documents", "write_file",
  "write_package_xml", "package_zip_create", "package_zip_build", "zip_create", "zip_build",
];
const STEP_LABELS = {
  sync: "Reading your data sources",
  build_journal: "Building the journal",
  exchange_rates: "Adding exchange rates",
  map_accounts: "Applying your account rules",
  plan_files: "Checking the bookings",
  plan_documents: "Collecting invoice PDFs",
  write_file: "Writing the DATEV files",
  write_package_xml: "Writing the document packages",
  package_zip_create: "Packing the documents",
  package_zip_build: "Packing the documents",
  zip_create: "Building the ZIP",
  zip_build: "Building the ZIP",
};
const SOURCE_NAMES = { paypal: "PayPal", shopify: "Shopify", stripe: "Stripe" };

// ------------------------------------------------------------------ state --

let session = JSON.parse(localStorage.getItem("ft.session") || "null");
let connections = [];
let running = null; // export job id being run

const store = {
  key: (name) => `ft.${name}.${session.user.id}`,
  get(name, fallback) {
    return JSON.parse(localStorage.getItem(this.key(name)) || "null") ?? fallback;
  },
  set(name, value) {
    localStorage.setItem(this.key(name), JSON.stringify(value));
  },
};

function toast(message, kind = "info") {
  const el = $("#toast");
  el.textContent = message;
  el.className = kind;
  el.hidden = false;
  clearTimeout(toast.timer);
  toast.timer = setTimeout(() => (el.hidden = true), kind === "error" ? 15000 : 5000);
}

// ---------------------------------------------------------------- session --

function saveSession(data) {
  session = {
    access_token: data.access_token,
    refresh_token: data.refresh_token,
    expires_at: data.expires_at ?? Math.floor(Date.now() / 1000) + data.expires_in,
    user: { id: data.user.id, email: data.user.email },
  };
  localStorage.setItem("ft.session", JSON.stringify(session));
}

async function authCall(path, body) {
  const res = await fetch(`/auth/v1/${path}`, {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify(body),
  });
  const data = await res.json().catch(() => ({}));
  if (!res.ok) throw new Error(data.msg || data.error_description || data.message || `sign-in failed (${res.status})`);
  return data;
}

// The engine needs a token that stays valid for 60 seconds after each call
// (ground rules 6.2), so refresh it when less than two minutes are left.
async function token() {
  if (!session) throw new Error("not signed in");
  if (session.expires_at - Date.now() / 1000 < 120) {
    try {
      saveSession(await authCall("token?grant_type=refresh_token", { refresh_token: session.refresh_token }));
    } catch (err) {
      signOut();
      throw err;
    }
  }
  return session.access_token;
}

function signOut() {
  session = null;
  localStorage.removeItem("ft.session");
  render();
}

// --------------------------------------------------------------- requests --

async function call(path, { method = "GET", body, headers = {} } = {}) {
  const res = await fetch(path, {
    method,
    headers: { authorization: `Bearer ${await token()}`, ...(body !== undefined ? { "content-type": "application/json" } : {}), ...headers },
    body: body === undefined ? undefined : JSON.stringify(body),
  });
  const text = await res.text();
  let data = null;
  try {
    data = text ? JSON.parse(text) : null;
  } catch {
    data = { message: text };
  }
  if (!res.ok) {
    const err = new Error(data?.message || data?.msg || `request failed (${res.status})`);
    err.code = data?.code;
    throw err;
  }
  return data;
}

const engine = (name, input = {}) => call(`/functions/v1/${name}`, { method: "POST", body: input });

// ------------------------------------------------------------ connections --

function describeConnection(c) {
  const s = c.settings || {};
  if (c.source === "shopify") return `${s.shop}.myshopify.com`;
  if (c.source === "paypal") return s.mode === "sandbox" ? "Sandbox" : "Live";
  if (c.source === "stripe") return s.account_id ? `${s.account_id} (${s.mode})` : s.mode === "sandbox" ? "Sandbox key" : "Live key";
  return "";
}

async function loadConnections() {
  connections = await call("/rest/v1/connections?select=id,source,settings,created_at&order=created_at");
  const body = $("#connection-list tbody");
  body.replaceChildren();
  for (const c of connections) {
    const tr = document.createElement("tr");
    tr.innerHTML = `<td><b></b></td><td class="muted"></td><td class="muted"></td><td class="actions"><button type="button" class="link">Remove</button></td>`;
    tr.children[0].firstChild.textContent = SOURCE_NAMES[c.source] ?? c.source;
    tr.children[1].textContent = describeConnection(c);
    tr.children[2].textContent = `added ${new Date(c.created_at).toLocaleDateString()}`;
    $("button", tr).onclick = () => removeConnection(c);
    body.append(tr);
  }
  $("#no-connections").hidden = connections.length > 0;

  const boxes = $("#export-connections");
  const checked = new Set(store.get("export-connections", connections.map((c) => c.id)));
  boxes.replaceChildren();
  for (const c of connections) {
    const label = document.createElement("label");
    label.className = "check";
    label.innerHTML = `<input type="checkbox" name="connection" checked> <span></span>`;
    label.firstChild.value = c.id;
    label.firstChild.checked = checked.has(c.id);
    label.lastChild.textContent = `${SOURCE_NAMES[c.source]} · ${describeConnection(c)}`;
    boxes.append(label);
  }
  if (!connections.length) boxes.innerHTML = `<p class="muted">Connect a data source first.</p>`;
}

async function addConnection(source, form) {
  const input = { source, settings: {}, credentials: {} };
  for (const [name, value] of new FormData(form)) {
    const [group, key] = name.split(".");
    input[group][key] = String(value).trim();
  }
  if (source === "stripe") input.settings.mode = input.credentials.api_key.startsWith("rk_live_") ? "live" : "sandbox";
  const button = $("button[type=submit]", form);
  button.disabled = true;
  try {
    await call("/console/connect", { method: "POST", body: input });
    form.reset();
    form.closest("details").open = false;
    toast(`${SOURCE_NAMES[source]} connected. Keys are checked when the first export reads the account.`);
    await loadConnections();
  } catch (err) {
    toast(`Connecting ${SOURCE_NAMES[source]} failed: ${err.message}`, "error");
  } finally {
    button.disabled = false;
  }
}

// Demo accounts (sandboxes with made-up data): the console's server reads
// their keys and connects them; the keys never reach the browser.
async function useDemo() {
  const button = $("#use-demo");
  button.disabled = true;
  try {
    const result = await call("/console/connect-demo", { method: "POST", body: {} });
    const datev = $("#datev-form");
    if (!datev.consultant_number.value) datev.consultant_number.value = 1234567;
    if (!datev.client_number.value) datev.client_number.value = 12345;
    saveDatev();
    if (result.period) {
      $("#export-form").from.value = result.period.from;
      $("#export-form").to.value = result.period.to;
    }
    const names = result.connected.map((c) => SOURCE_NAMES[c.source]).join(", ");
    toast(names ? `Demo data connected: ${names}. Continue with step 3.` : "You already have a connection of every demo data source.");
    await loadConnections();
  } catch (err) {
    toast(`Connecting the demo data failed: ${err.message}`, "error");
  } finally {
    button.disabled = false;
  }
}

async function removeConnection(c) {
  if (!confirm(`Remove ${SOURCE_NAMES[c.source]} (${describeConnection(c)}) and everything read from it?`)) return;
  try {
    let result;
    do {
      result = await call("/console/disconnect", { method: "POST", body: { connection_id: c.id } });
    } while (result.status === "more");
    toast("Data source removed.");
  } catch (err) {
    toast(`Removing failed: ${err.message}`, "error");
  }
  await loadConnections();
}

// ---------------------------------------------------------- account rules --

const RULE_FIELDS = ["internal_account", "external_account", "vat_rate", "region_scope", "country_codes", "business_partner_vat_id_provided", "external_tax_code", "eu_treatment"];

function ruleRow(rule = {}) {
  const tr = $("#rule-row").content.firstElementChild.cloneNode(true);
  const select = $("[name=internal_account]", tr);
  for (const account of INTERNAL_ACCOUNTS) select.add(new Option(account, account));
  for (const field of RULE_FIELDS) {
    const el = $(`[name=${field}]`, tr);
    const value = rule[field];
    if (value === undefined || value === null) continue;
    el.value = Array.isArray(value) ? value.join(", ") : String(value);
  }
  $(".remove", tr).onclick = () => (tr.remove(), saveRules());
  $(".up", tr).onclick = () => (tr.previousElementSibling?.before(tr), saveRules());
  $(".down", tr).onclick = () => (tr.nextElementSibling?.after(tr), saveRules());
  tr.addEventListener("change", saveRules);
  return tr;
}

function readRules() {
  return $$("#rules tbody tr").map((tr) => {
    const rule = {};
    for (const field of RULE_FIELDS) {
      const value = $(`[name=${field}]`, tr).value.trim();
      if (value === "") continue;
      if (field === "vat_rate") rule[field] = Number(value);
      else if (field === "business_partner_vat_id_provided") rule[field] = value === "true";
      else if (field === "country_codes") rule[field] = value.split(/[\s,;]+/).filter(Boolean).map((c) => c.toUpperCase());
      else rule[field] = value;
    }
    return rule;
  });
}

function showRules(rules) {
  $("#rules tbody").replaceChildren(...rules.map(ruleRow));
  saveRules();
}

function saveRules() {
  const rules = readRules();
  store.set("rules", rules);
  const mapped = new Set(rules.map((r) => r.internal_account));
  const missing = INTERNAL_ACCOUNTS.filter((a) => !mapped.has(a));
  $("#rules-note").textContent = rules.length === 0
    ? "No rules. Add your own or import them; reload the page to start again from the SKR03 defaults."
    : missing.length
    ? `${rules.length} rules. Without a rule: ${missing.join(", ")}. An export fails (FT140) only if it has bookings on one of them.`
    : `${rules.length} rules.`;
}

// The SKR03 default rules are the starting point whenever there
// are no rules yet, so a first export works without any setup.
async function loadDefaultRules() {
  const template = await (await fetch("/skr03.json")).json();
  showRules(template.account_rules);
  const datev = $("#datev-form");
  if (!store.get("datev", {}).gl_account_length) {
    datev.gl_account_length.value = template.datev.gl_account_length;
    saveDatev();
  }
}

function saveDatev() {
  store.set("datev", Object.fromEntries(new FormData($("#datev-form"))));
}

function readDatev() {
  const form = $("#datev-form");
  if (!form.reportValidity()) throw new Error("Fill in the DATEV settings in step 2 first.");
  return {
    consultant_number: Number(form.consultant_number.value),
    client_number: Number(form.client_number.value),
    gl_account_length: Number(form.gl_account_length.value),
    fiscal_year_start_month: Number(form.fiscal_year_start_month.value),
  };
}

// ---------------------------------------------------------------- exports --

const monthStart = (month) => `${month}-01T00:00:00Z`;
function monthAfter(month) {
  const [y, m] = month.split("-").map(Number);
  return m === 12 ? `${y + 1}-01-01T00:00:00Z` : `${y}-${String(m + 1).padStart(2, "0")}-01T00:00:00Z`;
}
const label = (job) => job.from === job.to ? job.from : `${job.from} to ${job.to}`;

function saveJob(job) {
  const jobs = store.get("jobs", []).filter((j) => j.id !== job.id);
  jobs.unshift(job);
  store.set("jobs", jobs.slice(0, 50));
  renderJobs();
}

function renderJobs() {
  const now = Date.now();
  const jobs = store.get("jobs", []).filter((j) => !j.expires_at || Date.parse(j.expires_at) > now);
  store.set("jobs", jobs);
  const body = $("#jobs tbody");
  body.replaceChildren();
  for (const job of jobs) {
    const tr = document.createElement("tr");
    tr.innerHTML = `<td><b></b></td><td class="muted"></td><td class="muted"></td><td class="actions"></td>`;
    tr.children[0].firstChild.textContent = label(job);
    tr.children[1].textContent = `started ${new Date(job.created_at).toLocaleString()}`;
    const actions = tr.children[3];
    if (job.status === "complete") {
      tr.children[2].textContent = `ready until ${new Date(job.expires_at).toLocaleDateString()}`;
      const button = document.createElement("button");
      button.textContent = "Download ZIP";
      button.onclick = () => download(job);
      actions.append(button);
    } else if (job.status === "failed") {
      tr.children[2].textContent = `failed: ${job.error}`;
      tr.children[2].className = "error";
    } else {
      tr.children[2].textContent = running === job.id ? "running…" : "interrupted";
      if (running !== job.id) {
        const button = document.createElement("button");
        button.className = "secondary";
        button.textContent = "Continue";
        button.onclick = () => runJob(job);
        actions.append(button);
      }
    }
    body.append(tr);
  }
  $("#no-jobs").hidden = jobs.length > 0;
}

function progress(step, text) {
  $("#progress").hidden = false;
  const index = Math.max(0, STEPS.indexOf(step));
  $("#progress .bar div").style.width = `${Math.round(((index + 0.5) / STEPS.length) * 100)}%`;
  $("#progress-text").textContent = text;
}

async function startExport(event) {
  event.preventDefault();
  if (running) return;
  try {
    const form = $("#export-form");
    const from = form.from.value, to = form.to.value;
    if (!from || !to || to < from) throw new Error("Choose a period: the last month can't be before the first.");
    const connectionIds = $$("input[name=connection]:checked").map((el) => el.value);
    store.set("export-connections", connectionIds);
    if (!connectionIds.length) throw new Error("Choose at least one data source.");
    const rules = readRules();
    if (!rules.length) throw new Error("Define your account rules in step 2 first.");
    const datev = readDatev();
    const created = await engine("export-create-job", {
      period_start: monthStart(from),
      period_end: monthAfter(to),
      connection_ids: connectionIds,
      datev,
      account_rules: rules,
      base_currency: "EUR",
    });
    const job = { id: created.export_job_id, from, to, created_at: new Date().toISOString(), status: "building", expires_at: created.expires_at };
    saveJob(job);
    await runJob(job);
  } catch (err) {
    toast(err.message, "error");
  }
}

// Calls export-run until it is done (ground rules 6.3), waiting as long as
// it asks between calls.
async function runJob(job) {
  running = job.id;
  $("#start-export").disabled = true;
  renderJobs();
  try {
    progress("sync", "Starting…");
    for (;;) {
      const result = await engine("export-run", { export_job_id: job.id });
      if (result.done) {
        Object.assign(job, { status: "complete", archive_bucket: result.archive_bucket, archive_path: result.archive_path, expires_at: result.expires_at });
        saveJob(job);
        progress("zip_build", "Done. Your export is ready.");
        $("#progress .bar div").style.width = "100%";
        toast(`Export ${label(job)} is ready.`);
        break;
      }
      const wait = Number(result.retry_after_seconds || 0);
      progress(result.step, `${STEP_LABELS[result.step] ?? result.step}${wait ? ` (waiting ${wait} s for the data source)` : ""}…`);
      if (wait) await new Promise((r) => setTimeout(r, wait * 1000));
    }
  } catch (err) {
    Object.assign(job, { status: "failed", error: err.code ? `${err.code}: ${err.message}` : err.message });
    saveJob(job);
    $("#progress").hidden = true;
    toast(`Export failed. ${job.error}`, "error");
  } finally {
    running = null;
    $("#start-export").disabled = false;
    renderJobs();
  }
}

// A signed link lets the browser stream the ZIP straight to disk.
async function download(job) {
  try {
    const signed = await call(`/storage/v1/object/sign/${job.archive_bucket}/${job.archive_path}`, { method: "POST", body: { expiresIn: 600 } });
    const name = `fetchtax-datev-${job.from}${job.to !== job.from ? `-${job.to}` : ""}.zip`;
    const url = `/storage/v1${signed.signedURL}&download=${encodeURIComponent(name)}`;
    window.location.assign(url);
  } catch (err) {
    toast(`Download failed: ${err.message}`, "error");
  }
}

async function deleteAccount() {
  if (!confirm("Delete your account and all of its data? This can't be undone.")) return;
  try {
    let result;
    do {
      result = await call("/console/delete-account", { method: "POST", body: {} });
    } while (result.status === "more");
    for (const key of Object.keys(localStorage)) if (key.endsWith(`.${session.user.id}`)) localStorage.removeItem(key);
    signOut();
    toast("Your account and all of its data are deleted.");
  } catch (err) {
    toast(`Deleting failed: ${err.message}`, "error");
  }
}

// ----------------------------------------------------------------- render --

async function render() {
  const signedIn = !!session;
  $("#auth").hidden = signedIn;
  $("#app").hidden = !signedIn;
  $("#who").hidden = !signedIn;
  if (!signedIn) return;
  $("#who-email").textContent = session.user.email;

  const config = await (await fetch("/console/config")).json();
  for (const el of $$("details.add")) el.hidden = !config.sources.includes(el.dataset.source);
  $("#demo").hidden = !config.demo;

  const datev = store.get("datev", {});
  for (const [name, value] of Object.entries(datev)) if ($("#datev-form")[name]) $("#datev-form")[name].value = value;
  const rules = store.get("rules", []);
  if (rules.length) showRules(rules);
  else await loadDefaultRules().catch((err) => toast(`Loading the SKR03 defaults failed: ${err.message}`, "error"));

  const now = new Date();
  const last = new Date(Date.UTC(now.getUTCFullYear(), now.getUTCMonth() - 1, 1)).toISOString().slice(0, 7);
  $("#export-form").from.value ||= last;
  $("#export-form").to.value ||= last;

  renderJobs();
  try {
    await loadConnections();
    // Expired data is cleaned up whenever someone signs in (ground rules 6.5).
    engine("data-purge-expired").catch(() => {});
  } catch (err) {
    toast(err.message, "error");
  }
}

$("#auth-form").addEventListener("submit", async (event) => {
  event.preventDefault();
  const form = event.target;
  const mode = event.submitter?.value ?? "signin";
  const credentials = { email: form.email.value.trim(), password: form.password.value };
  try {
    let data = mode === "signup" ? await authCall("signup", credentials) : await authCall("token?grant_type=password", credentials);
    if (mode === "signup" && !data.access_token) {
      // Email confirmation is on: sign in after confirming.
      if (!data.user && !data.id) throw new Error("sign-up failed");
      toast("Check your inbox to confirm your email, then sign in.");
      return;
    }
    saveSession(data);
    form.reset();
    await render();
  } catch (err) {
    toast(err.message, "error");
  }
});
$("#sign-out").onclick = async () => {
  try {
    await call("/auth/v1/logout", { method: "POST", body: {} });
  } catch { /* signed out locally either way */ }
  signOut();
};
for (const details of $$("details.add")) {
  $("form", details).addEventListener("submit", (event) => {
    event.preventDefault();
    addConnection(details.dataset.source, event.target);
  });
}
$("#datev-form").addEventListener("change", saveDatev);
$("#use-demo").onclick = useDemo;
$("#add-rule").onclick = () => {
  $("#rules tbody").append(ruleRow({ internal_account: "revenue" }));
  saveRules();
};
$("#export-rules").onclick = () => {
  const blob = new Blob([JSON.stringify({ datev: store.get("datev", {}), account_rules: readRules() }, null, 2)], { type: "application/json" });
  const a = document.createElement("a");
  a.href = URL.createObjectURL(blob);
  a.download = "fetchtax-account-rules.json";
  a.click();
  URL.revokeObjectURL(a.href);
};
$("#import-rules").onchange = async (event) => {
  const file = event.target.files[0];
  event.target.value = "";
  if (!file) return;
  try {
    const data = JSON.parse(await file.text());
    const rules = Array.isArray(data) ? data : data.account_rules;
    if (!Array.isArray(rules)) throw new Error("expected an array of rules or { account_rules: [...] }");
    showRules(rules);
    if (data.datev) {
      for (const [name, value] of Object.entries(data.datev)) if ($("#datev-form")[name]) $("#datev-form")[name].value = value;
      saveDatev();
    }
    toast(`${rules.length} rules imported.`);
  } catch (err) {
    toast(`Import failed: ${err.message}`, "error");
  }
};
$("#export-form").addEventListener("submit", startExport);
$("#delete-account").onclick = deleteAccount;

render();
