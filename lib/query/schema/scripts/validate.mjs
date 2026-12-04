#!/usr/bin/env node
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import Ajv2020 from "ajv/dist/2020.js";
import addFormats from "ajv-formats";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
export const SCHEMA_ROOT = path.resolve(__dirname, "..");
export const SCHEMAS_DIR = path.join(SCHEMA_ROOT, "schemas");

export const SCHEMA_IDS = {
  common: "https://schemas.bind.dev/v1/query-common.schema.json",
  queryIr: "https://schemas.bind.dev/v1/query-ir.schema.json",
  itemSpec: "https://schemas.bind.dev/v1/item-spec.schema.json",
};

function readJson(filePath) {
  return JSON.parse(fs.readFileSync(filePath, "utf8"));
}

export function loadDocument(filePath) {
  const ext = path.extname(filePath).toLowerCase();
  if (ext !== ".json") {
    throw new Error(`Unsupported file extension "${ext}" for ${filePath} (expected .json)`);
  }
  return readJson(filePath);
}

export function createValidator() {
  const ajv = new Ajv2020({
    allErrors: true,
    strict: true,
    allowUnionTypes: true,
  });
  addFormats(ajv);

  const commonSchema = readJson(path.join(SCHEMAS_DIR, "query-common.schema.json"));
  const queryIrSchema = readJson(path.join(SCHEMAS_DIR, "query-ir.schema.json"));
  const itemSpecSchema = readJson(path.join(SCHEMAS_DIR, "item-spec.schema.json"));

  ajv.addSchema(commonSchema);
  ajv.addSchema(queryIrSchema);
  const validateQueryIrFn = ajv.getSchema(SCHEMA_IDS.queryIr);
  const validateItemSpecFn = ajv.compile(itemSpecSchema);
  const validatePersistedItemSpecFn = ajv.getSchema(
    `${SCHEMA_IDS.itemSpec}#/$defs/PersistedItemSpec`
  );
  const validateBuiltinRollupFn = ajv.getSchema(
    `${SCHEMA_IDS.queryIr}#/$defs/BuiltinRollupQuery`
  );

  function wrap(validateFn) {
    return (doc) => {
      const valid = validateFn(doc);
      const errors = valid ? [] : (validateFn.errors ?? []);
      return {
        valid,
        errors,
        formattedErrors: formatAjvErrors(errors),
      };
    };
  }

  return {
    ajv,
    schemas: {
      common: commonSchema,
      queryIr: queryIrSchema,
      itemSpec: itemSpecSchema,
    },
    validateQueryIr: wrap(validateQueryIrFn),
    validateItemSpec: wrap(validateItemSpecFn),
    validatePersistedItemSpec: wrap(validatePersistedItemSpecFn),
    validateBuiltinRollup: wrap(validateBuiltinRollupFn),
  };
}

function formatSingleError(err) {
  const loc = err.instancePath || "/";
  switch (err.keyword) {
    case "additionalProperties":
      return `${loc}: unknown property "${err.params.additionalProperty}" is not allowed`;
    case "required":
      return `${loc}: missing required property "${err.params.missingProperty}"`;
    case "enum":
      return `${loc}: must be one of [${err.params.allowedValues.join(", ")}]`;
    case "const":
      return `${loc}: must equal ${JSON.stringify(err.params.allowedValue)}`;
    case "not":
      return `${loc}: contains a disallowed property or combination`;
    default:
      return `${loc}: ${err.message}`;
  }
}

export function formatAjvErrors(errors) {
  const filtered = errors.filter((err) => err.keyword !== "if");
  const messages = [];
  const seen = new Set();
  for (const err of filtered.length > 0 ? filtered : errors) {
    const msg = formatSingleError(err);
    if (!seen.has(msg)) {
      seen.add(msg);
      messages.push(msg);
    }
  }
  return messages;
}

function runCli(argv) {
  const args = argv.slice(2);
  let schemaKind = null;
  const files = [];

  for (let i = 0; i < args.length; i += 1) {
    if (args[i] === "--schema" && i + 1 < args.length) {
      schemaKind = args[i + 1];
      i += 1;
    } else if (args[i] === "--help" || args[i] === "-h") {
      console.log(
        "Usage: node scripts/validate.mjs --schema <query-ir|item-spec|builtin-rollup> <file...>"
      );
      process.exit(0);
    } else {
      files.push(args[i]);
    }
  }

  if (
    !schemaKind ||
    !["query-ir", "item-spec", "builtin-rollup"].includes(schemaKind) ||
    files.length === 0
  ) {
    console.error(
      "Usage: node scripts/validate.mjs --schema <query-ir|item-spec|builtin-rollup> <file...>"
    );
    process.exit(2);
  }

  const validator = createValidator();
  const validateFn =
    schemaKind === "query-ir"
      ? validator.validateQueryIr
      : schemaKind === "item-spec"
        ? validator.validateItemSpec
        : validator.validateBuiltinRollup;

  let failed = 0;
  for (const file of files) {
    const doc = loadDocument(file);
    const result = validateFn(doc);
    if (result.valid) {
      console.log(`PASS ${file}`);
    } else {
      failed += 1;
      console.error(`FAIL ${file}`);
      for (const msg of result.formattedErrors) {
        console.error(`  - ${msg}`);
      }
    }
  }

  if (failed > 0) {
    process.exit(1);
  }
}

if (process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  runCli(process.argv);
}
