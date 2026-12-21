// Calls one of the engine's entry-point edge functions like an integration
// would (ground rules 2.4, 8.4): POST /functions/v1/<name> with the user's
// access token and the publishable key.
//
// Returns the function's JSON result. A failure (a non-2xx status with
// { code, message }) comes back as { error: message, code, status }, so a
// test can assert either outcome.

const SUPABASE_URL = process.env.SUPABASE_URL;
const PUBLISHABLE = process.env.SUPABASE_PUBLISHABLE_KEY;

export async function callEngine(name, token, inputs = {}) {
  const res = await fetch(`${SUPABASE_URL}/functions/v1/${name}`, {
    method: "POST",
    headers: { "content-type": "application/json", apikey: PUBLISHABLE, authorization: `Bearer ${token}` },
    body: JSON.stringify(inputs),
  });
  const text = await res.text();
  let body;
  try {
    body = JSON.parse(text);
  } catch {
    throw new Error(`${name} answered ${res.status} without JSON: ${text.slice(0, 500)}`);
  }
  if (res.ok) return body;
  return { error: String(body.message ?? text), code: body.code, status: res.status };
}

// Runs one step of the engine on its own, such as "sync-paypal-transactions"
// or "zip-build-job", through the test-only function tests/functions/test-step
// (ground rules 2.3, 8.4). An integration can't do this: it calls export-run,
// which runs these steps as part of an export.
export async function callStep(step, token, inputs = {}) {
  return await callEngine(`test-step/${step}`, token, inputs);
}
