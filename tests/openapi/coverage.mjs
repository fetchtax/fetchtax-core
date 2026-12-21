// After a full end-to-end run with check.mjs: fails unless every operation in
// docs/openapi.yaml was called successfully at least once, so no part of the
// spec goes unchecked.
//
//   node tests/openapi/coverage.mjs <coverage file>

import { readFileSync } from "node:fs";
import { operations } from "./spec.mjs";

const file = process.argv[2];
if (!file) throw new Error("usage: node tests/openapi/coverage.mjs <coverage file>");

const calls = readFileSync(file, "utf8").split("\n").filter(Boolean).map((line) => JSON.parse(line));
const missing = operations.filter((o) => !calls.some((c) => c.operation === o.key && c.status >= 200 && c.status < 300));

console.log(`docs/openapi.yaml: ${calls.length} calls checked, ${operations.length - missing.length} of ${operations.length} operations succeeded at least once`);
if (missing.length > 0) {
  console.error(`No end-to-end test calls these successfully, so their spec is unchecked:\n${missing.map((o) => `- ${o.key}`).join("\n")}`);
  process.exit(1);
}
