import { assertEquals } from "jsr:@std/assert@1";
import { noData } from "./paypal.ts";

Deno.test("PayPal's no-data answer is an empty page; other answers are not", () => {
  const empty = { transaction_details: [], total_pages: 1 };
  const message = "Data for the given start date is not available.";
  assertEquals(noData(404, { name: "INVALID_REQUEST", message }), empty);
  assertEquals(noData(404, { name: "RESOURCE_NOT_FOUND", message: "not found" }), undefined);
  assertEquals(noData(400, { name: "INVALID_REQUEST", message: "Date range is greater than 31 days" }), undefined);
  assertEquals(noData(401, { error: "invalid_token" }), undefined);
});
