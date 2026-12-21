// Checks docs/openapi.yaml on its own, without a running engine: every
// schema compiles, every operation has an example request and response, and
// every example matches its schema.
//
//   node --test tests/openapi/

import assert from "node:assert/strict";
import test from "node:test";
import { deref, operations, spec, validator } from "./spec.mjs";

test("the document is OpenAPI 3.1 with operations", () => {
  assert.match(spec.openapi, /^3\.1\.\d+$/);
  assert.ok(operations.length > 0);
});

test("every component schema compiles", () => {
  for (const name of Object.keys(spec.components.schemas)) {
    validator({ $ref: `#/components/schemas/${name}` }, name);
  }
});

function checkExamples(content, where) {
  const media = content?.["application/json"];
  assert.ok(media, `${where} has application/json content`);
  const validate = validator(media.schema, where);
  const examples = Object.entries(media.examples ?? {});
  for (const [name, example] of examples) {
    assert.ok(validate(deref(example).value), `${where} example ${name}: ${JSON.stringify(validate.errors)}`);
  }
  return examples.length;
}

for (const { key, op } of operations) {
  test(`${key}: documented, with examples that match`, () => {
    assert.ok(op.operationId && op.summary && op.description, `${key} has an operationId, summary and description`);
    assert.ok(op.requestBody, `${key} has a request body`);
    assert.ok(checkExamples(deref(op.requestBody).content, `${key} request`) > 0, `${key} has a request example`);

    let successExamples = 0;
    for (const [status, ref] of Object.entries(op.responses)) {
      const response = deref(ref);
      assert.ok(response.description, `${key} response ${status} has a description`);
      const count = checkExamples(response.content, `${key} response ${status}`);
      if (/^2/.test(status)) successExamples += count;
    }
    assert.ok(successExamples > 0, `${key} has a success example`);
    assert.ok(op.responses.default, `${key} documents other failures under default`);
  });
}
