// Checks every call the end-to-end tests make to the engine against
// docs/openapi.yaml, so the spec can't drift from the code.
//
//   node --import ./tests/openapi/check.mjs --test tests/e2e/*.test.mjs
//
// It wraps fetch: a call to SUPABASE_URL/functions/v1/<path> that the spec
// describes is checked when its response arrives (spec.mjs, checkExchange),
// and a mismatch fails the test that made the call. Calls to paths the spec
// doesn't describe, such as the test-only test-step function, pass through.
// With OPENAPI_COVERAGE_FILE set, every checked call appends
// { "operation", "status" } to that file for coverage.mjs.

import { appendFileSync } from "node:fs";
import { checkExchange, findOperation } from "./spec.mjs";

const base = process.env.SUPABASE_URL ? `${process.env.SUPABASE_URL.replace(/\/+$/, "")}/functions/v1` : null;
const coverageFile = process.env.OPENAPI_COVERAGE_FILE;
const realFetch = globalThis.fetch;

function parseJson(text) {
  try {
    return JSON.parse(text);
  } catch {
    return undefined;
  }
}

globalThis.fetch = async function checkedFetch(input, init) {
  const request = new Request(input, init);
  const url = request.url.split("?")[0];
  const operation = base && url.startsWith(`${base}/`) ? findOperation(request.method, url.slice(base.length)) : null;
  if (!operation) return await realFetch(input, init);

  const requestText = await request.clone().text();
  const response = await realFetch(request);
  const responseText = await response.clone().text();
  const responseBody = parseJson(responseText);
  const problems = responseBody === undefined
    ? [`${operation.key} answered ${response.status} without JSON: ${responseText.slice(0, 200)}`]
    : checkExchange(operation, {
      requestHeaders: request.headers,
      requestBody: parseJson(requestText),
      status: response.status,
      responseHeaders: response.headers,
      responseBody,
    });
  if (coverageFile) {
    appendFileSync(coverageFile, `${JSON.stringify({ operation: operation.key, status: response.status })}\n`);
  }
  if (problems.length > 0) {
    throw new Error(`docs/openapi.yaml doesn't match the engine:\n- ${problems.join("\n- ")}`);
  }
  return response;
};
