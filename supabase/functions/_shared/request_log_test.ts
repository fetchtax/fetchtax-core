import { assertEquals } from "jsr:@std/assert@1";
import { bodyForLog, functionName, linkOrigin, RequestLog, scalars, type SourceRequestRow, summarize } from "./request_log.ts";
import type { Api } from "./supabase.ts";

Deno.test("request log: the function name comes from the path", () => {
  assertEquals(functionName("http://localhost/export-run"), "export-run");
  assertEquals(functionName("https://x.supabase.co/functions/v1/sync-paypal-transactions?x=1"), "sync-paypal-transactions");
  assertEquals(functionName("http://localhost/"), "unknown");
  assertEquals(functionName("http://localhost/Bad_Name!"), "unknown");
});

Deno.test("request log: long inputs are summarized, scalars of the result kept", () => {
  const rules = Array.from({ length: 500 }, (_, i) => ({ internal_account: "revenue", external_account: String(8000 + i) }));
  assertEquals(summarize({ export_job_id: "j", account_rules: rules, datev: { client_number: 1 } }), {
    export_job_id: "j",
    account_rules: { summarized: "array", length: 500 },
    datev: { client_number: 1 },
  });
  assertEquals(scalars({ done: true, step: "zip_build", n: 3, files: [{}, {}], nested: { a: 1 } }), {
    done: true,
    step: "zip_build",
    n: 3,
    files_count: 2,
  });
  assertEquals(scalars([1]), {});
});

Deno.test("request log: a link is recorded by its origin only", () => {
  assertEquals(linkOrigin("https://storage.googleapis.com/bulk/abc?X-Goog-Signature=secret"), "https://storage.googleapis.com");
  assertEquals(linkOrigin("nonsense"), "invalid-url");
  assertEquals(bodyForLog('{"query":"q"}'), { query: "q" });
  assertEquals(bodyForLog("a=b"), { summarized: "text", length: 3 });
  assertEquals(bodyForLog(undefined), null);
});

Deno.test("request log: requests are written in batches and when the call ends", async () => {
  const writes: Array<{ table: string; rows: unknown[] }> = [];
  const updates: string[] = [];
  const api = {
    insert: (table: string, rows: unknown[]) => Promise.resolve(void writes.push({ table, rows })),
    update: (table: string, filter: string) => Promise.resolve(void updates.push(`${table}?${filter}`)),
  } as unknown as Api;
  const log = new RequestLog(api, "c1", "sync-paypal-transactions");
  await log.start({ connection_id: "x" });
  const row: SourceRequestRow = {
    connection_id: "x",
    source: "paypal",
    requested_at: new Date().toISOString(),
    duration_ms: 5,
    attempt: 1,
    method: "GET",
    path: "/v1/reporting/transactions",
    query: { page: 1 },
    body: null,
    status: 200,
    outcome: "ok",
    records: 3,
    bytes: 100,
    error_code: null,
    error_message: "x".repeat(5000),
  };
  for (let i = 0; i < 51; i++) await log.request(row);
  assertEquals(writes.map((w) => [w.table, w.rows.length]), [["engine_calls", 1], ["source_requests", 50]]);
  const first = writes[1].rows[0] as Record<string, unknown>;
  assertEquals(first.call_id, "c1");
  assertEquals(String(first.error_message).length, 1500);
  await log.finish(Date.now(), { status: 200, result: { done: true } });
  assertEquals(writes.map((w) => [w.table, w.rows.length]).at(-1), ["source_requests", 1]);
  assertEquals(updates, ["engine_calls?id=eq.c1"]);
});
