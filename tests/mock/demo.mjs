// Mock demo keys file (quickstart/README.md#demo-data): what the quickstart
// console reads from CONSOLE_DEMO_KEYS_URL, pointing at the mock's own
// accounts instead of real sandboxes.
//
//   GET /demo/keys.json

export function handle({ method, path }) {
  if (method !== "GET" || path !== "/keys.json") return { status: 404, body: { error: "not found" } };
  return {
    body: {
      period: { from: "2025-03", to: "2025-03" },
      sources: {
        paypal: { settings: { mode: "sandbox" }, credentials: { client_id: "e2e-demo", client_secret: "e2e-demo-secret" } },
        shopify: { settings: { shop: "e2e-demo" }, credentials: { client_id: "e2e-shopify-client", client_secret: "e2e-shopify-secret" } },
        stripe: { credentials: { api_key: "rk_test_e2edemo01" } },
      },
    },
  };
}
