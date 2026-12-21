// Reads docs/openapi.yaml and checks requests and responses against it.
// Used by check.mjs (during the end-to-end tests) and examples.test.mjs.
//
// Schemas are JSON Schema 2020-12, as in OpenAPI 3.1. Every schema in a path
// is a $ref to components/schemas, so one Ajv instance resolves them all.

import { readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import Ajv2020 from "ajv/dist/2020.js";
import addFormats from "ajv-formats";
import { parse } from "yaml";

export const SPEC_PATH = fileURLToPath(new URL("../../docs/openapi.yaml", import.meta.url));
export const spec = parse(readFileSync(SPEC_PATH, "utf8"));

const METHODS = ["get", "put", "post", "delete", "options", "head", "patch", "trace"];

const ajv = new Ajv2020({ strict: true, allErrors: true });
addFormats(ajv);
// Keywords OpenAPI adds to JSON Schema, and the document's own sections.
ajv.addVocabulary(["components", "discriminator", "xml", "externalDocs", "example"]);
ajv.addSchema({ $id: "openapi", components: { schemas: spec.components.schemas } });

/** Follows a local $ref ("#/components/...") in the document. */
export function deref(node) {
  let seen = 0;
  while (node && typeof node.$ref === "string" && !node.$ref.startsWith("#/components/schemas/")) {
    if (++seen > 10) throw new Error(`$ref loop at ${node.$ref}`);
    node = node.$ref.slice(2).split("/").map((p) => p.replace(/~1/g, "/").replace(/~0/g, "~"))
      .reduce((n, key) => n?.[key], spec);
  }
  return node;
}

const compiled = new Map();
/** A validator for a schema in a path, which must be a $ref to components/schemas. */
export function validator(schema, where) {
  const ref = schema?.$ref;
  if (typeof ref !== "string" || !ref.startsWith("#/components/schemas/") || Object.keys(schema).length !== 1) {
    throw new Error(`${where}: a schema in a path must be only a $ref to #/components/schemas/...`);
  }
  if (!compiled.has(ref)) {
    const fn = ajv.getSchema(`openapi${ref}`);
    if (!fn) throw new Error(`${where}: ${ref} doesn't exist`);
    compiled.set(ref, fn);
  }
  return compiled.get(ref);
}

/** Every operation: { key: "POST /export-run", method, path, regex, op }. */
export const operations = Object.entries(spec.paths).flatMap(([path, item]) =>
  METHODS.filter((m) => item[m]).map((m) => ({
    key: `${m.toUpperCase()} ${path}`,
    method: m.toUpperCase(),
    path,
    // "/a/{id}/b" -> ^/a/[^/]+/b$
    regex: new RegExp(`^${path.split(/\{[^}]+\}/).map((s) => s.replace(/[.*+?^$()|[\]\\]/g, "\\$&")).join("[^/]+")}$`),
    op: item[m],
  }))
);

/** The operation for a path below the functions URL, such as "/export-run", or null. */
export function findOperation(method, path) {
  return operations.find((o) => o.method === method && o.regex.test(path)) ?? null;
}

const errorsText = (errors) =>
  (errors ?? []).map((e) => `${e.instancePath || "(body)"} ${e.message}${e.params ? ` ${JSON.stringify(e.params)}` : ""}`).join("; ");

/** Checks a value against the schema of a media type; returns a problem or null. */
function checkMedia(content, value, where) {
  const media = content?.["application/json"];
  if (!media) return `${where} has no application/json content`;
  const validate = validator(media.schema, where);
  return validate(value) ? null : `${where} doesn't match: ${errorsText(validate.errors)}`;
}

/**
 * Checks one call against the operation. Returns a list of problems.
 *
 * A successful call's request must match the spec too: the spec may not be
 * stricter than the engine. A failed call's request isn't checked, because
 * tests send invalid inputs on purpose.
 */
export function checkExchange(operation, { requestHeaders, requestBody, status, responseHeaders, responseBody }) {
  const { op, key } = operation;
  const problems = [];
  const responses = op.responses ?? {};
  const documented = responses[String(status)] ?? responses[`${String(status)[0]}XX`] ?? responses.default;
  if (!documented) {
    problems.push(`${key} answered ${status}, which the spec doesn't list`);
  } else {
    const response = deref(documented);
    const p = checkMedia(response.content, responseBody, `${key} response ${status}`);
    if (p) problems.push(p);
    for (const [name, header] of Object.entries(response.headers ?? {})) {
      if (deref(header).required && responseHeaders.get(name) === null) {
        problems.push(`${key} response ${status} lacks the header ${name}`);
      }
    }
  }
  if (status >= 200 && status < 300) {
    if (!responses[String(status)]) {
      // A success must be listed by its own status, not fall to "default".
      problems.push(`${key} succeeded with ${status}, which the spec doesn't list`);
    }
    if (op.requestBody) {
      const p = checkMedia(deref(op.requestBody).content, requestBody, `${key} request`);
      if (p) problems.push(p);
    }
    const requirements = op.security ?? spec.security ?? [];
    const satisfied = requirements.length === 0 || requirements.some((req) =>
      Object.keys(req).every((name) => {
        const scheme = spec.components.securitySchemes[name];
        if (scheme.type === "http" && scheme.scheme === "bearer") {
          return /^Bearer\s+\S/i.test(requestHeaders.get("authorization") ?? "");
        }
        if (scheme.type === "apiKey" && scheme.in === "header") return Boolean(requestHeaders.get(scheme.name));
        throw new Error(`security scheme ${name} isn't supported by tests/openapi`);
      })
    );
    if (!satisfied) problems.push(`${key} succeeded without the credentials its security requirement names`);
  }
  return problems;
}
