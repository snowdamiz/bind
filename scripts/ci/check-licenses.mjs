#!/usr/bin/env node
// Bind CI license policy checker (T0.1.7, section 17, risk B9).
// Zero runtime dependencies; runs on Node 20+.
//
// Enforces:
//   1. Every JS/TS package.json with dependencies has a committed package-lock.json.
//   2. Every resolved dependency in every package-lock.json satisfies the SPDX allowlist.
//   3. Every Bind-owned file with an SPDX-License-Identifier header uses an allowed license.
//   4. No prohibited non-commercial or copyleft research/benchmark dataset is stored in evals/.

import fs from 'node:fs';
import path from 'node:path';
import process from 'node:process';
import { fileURLToPath } from 'node:url';

const SCRIPT_DIR = path.dirname(fileURLToPath(import.meta.url));
const EXCLUDED_DIRS = new Set([
  '.git',
  '.mesh',
  '.audit',
  '.build',
  'vendor',
  'target',
  'node_modules',
  'dist',
  'build',
]);

function parseArgs(argv) {
  let root = '.';
  let policyPath = path.join(SCRIPT_DIR, 'license-policy.json');

  for (let i = 0; i < argv.length; i += 1) {
    const arg = argv[i];
    if (arg === '--root') {
      root = argv[++i];
      if (!root) {
        throw new Error('--root requires a directory argument');
      }
    } else if (arg === '--policy') {
      policyPath = argv[++i];
      if (!policyPath) {
        throw new Error('--policy requires a file argument');
      }
    } else if (arg === '-h' || arg === '--help') {
      console.log('Usage: node scripts/ci/check-licenses.mjs [--root DIR] [--policy FILE]');
      process.exit(0);
    } else {
      throw new Error(`Unknown argument: ${arg}`);
    }
  }

  return { root: path.resolve(root), policyPath: path.resolve(policyPath) };
}

// Recursive-descent SPDX expression evaluator supporting OR, AND, WITH, and parentheses.
function tokenizeSpdx(expr) {
  const tokens = [];
  let i = 0;
  while (i < expr.length) {
    const ch = expr[i];
    if (/\s/.test(ch)) {
      i += 1;
      continue;
    }
    if (ch === '(' || ch === ')') {
      tokens.push({ type: ch, value: ch });
      i += 1;
      continue;
    }
    let start = i;
    while (i < expr.length && !/[\s()]/.test(expr[i])) {
      i += 1;
    }
    const word = expr.slice(start, i);
    const upper = word.toUpperCase();
    if (upper === 'OR' || upper === 'AND' || upper === 'WITH') {
      tokens.push({ type: upper, value: upper });
    } else {
      tokens.push({ type: 'ID', value: word });
    }
  }
  return tokens;
}

function evaluateSpdxExpression(rawExpr, allowedSet) {
  if (typeof rawExpr !== 'string') {
    return { ok: false, reason: 'missing or non-string license' };
  }
  const trimmed = rawExpr.trim();
  if (!trimmed) {
    return { ok: false, reason: 'empty license expression' };
  }

  const tokens = tokenizeSpdx(trimmed);
  if (tokens.length === 0) {
    return { ok: false, reason: 'empty license expression' };
  }

  let pos = 0;
  const peek = () => tokens[pos];
  const consume = () => tokens[pos++];

  function parseOr() {
    let left = parseAnd();
    while (peek()?.type === 'OR') {
      consume();
      const right = parseAnd();
      if (left.ok || right.ok) {
        left = { ok: true };
      } else {
        left = { ok: false, reason: `${left.reason}; ${right.reason}` };
      }
    }
    return left;
  }

  function parseAnd() {
    let left = parsePrimary();
    while (peek()?.type === 'AND') {
      consume();
      const right = parsePrimary();
      if (left.ok && right.ok) {
        left = { ok: true };
      } else if (!left.ok && !right.ok) {
        left = { ok: false, reason: `${left.reason}; ${right.reason}` };
      } else {
        left = !left.ok ? left : right;
      }
    }
    return left;
  }

  function parsePrimary() {
    const tok = peek();
    if (!tok) {
      throw new Error(`Unexpected end of SPDX expression: "${trimmed}"`);
    }
    if (tok.type === '(') {
      consume();
      const inner = parseOr();
      if (peek()?.type !== ')') {
        throw new Error(`Unclosed parenthesis in SPDX expression: "${trimmed}"`);
      }
      consume();
      return inner;
    }
    if (tok.type !== 'ID') {
      throw new Error(`Unexpected token "${tok.value}" in SPDX expression: "${trimmed}"`);
    }
    let id = consume().value;
    if (peek()?.type === 'WITH') {
      consume();
      const exc = peek();
      if (!exc || exc.type !== 'ID') {
        throw new Error(`Expected exception identifier after WITH in "${trimmed}"`);
      }
      consume();
      id = `${id} WITH ${exc.value}`;
    }
    if (allowedSet.has(id)) {
      return { ok: true };
    }
    return { ok: false, reason: `disallowed license "${id}"` };
  }

  try {
    const result = parseOr();
    if (pos !== tokens.length) {
      return { ok: false, reason: `unexpected trailing token "${tokens[pos].value}" in "${trimmed}"` };
    }
    return result;
  } catch (err) {
    return { ok: false, reason: err.message };
  }
}

function extractLicenseField(pkgObj) {
  if (!pkgObj || typeof pkgObj !== 'object') {
    return null;
  }
  if (typeof pkgObj.license === 'string') {
    return pkgObj.license;
  }
  if (pkgObj.license && typeof pkgObj.license === 'object' && typeof pkgObj.license.type === 'string') {
    return pkgObj.license.type;
  }
  if (Array.isArray(pkgObj.licenses) && pkgObj.licenses.length > 0) {
    const parts = pkgObj.licenses
      .map((entry) => (typeof entry === 'string' ? entry : entry?.type))
      .filter((entry) => typeof entry === 'string' && entry.trim().length > 0);
    if (parts.length > 0) {
      return parts.join(' OR ');
    }
  }
  return null;
}

function walkFiles(rootDir, callback) {
  function recurse(currentDir) {
    const entries = fs.readdirSync(currentDir, { withFileTypes: true });
    entries.sort((a, b) => a.name.localeCompare(b.name));
    for (const entry of entries) {
      if (EXCLUDED_DIRS.has(entry.name)) {
        continue;
      }
      const fullPath = path.join(currentDir, entry.name);
      const relPath = path.relative(rootDir, fullPath).split(path.sep).join('/');
      if (entry.isDirectory()) {
        recurse(fullPath);
      } else if (entry.isFile()) {
        callback(fullPath, relPath);
      }
    }
  }
  recurse(rootDir);
}

function hasObjectEntries(obj) {
  return obj && typeof obj === 'object' && Object.keys(obj).length > 0;
}

function findAncestorLockfile(pkgDir, rootDir) {
  let current = pkgDir;
  while (true) {
    const candidate = path.join(current, 'package-lock.json');
    if (fs.existsSync(candidate)) {
      return candidate;
    }
    if (current === rootDir) {
      return null;
    }
    const parent = path.dirname(current);
    if (parent === current) {
      return null;
    }
    current = parent;
  }
}

function checkNpmWorkspaces(rootDir, allowedSet, packageOverrides, failures) {
  const packageJsons = [];
  const lockfiles = [];

  walkFiles(rootDir, (fullPath, relPath) => {
    const base = path.basename(fullPath);
    if (base === 'package.json') {
      packageJsons.push({ fullPath, relPath });
    } else if (base === 'package-lock.json') {
      lockfiles.push({ fullPath, relPath });
    }
  });

  for (const { fullPath, relPath } of packageJsons) {
    let manifest;
    try {
      manifest = JSON.parse(fs.readFileSync(fullPath, 'utf8'));
    } catch (err) {
      failures.push(`[npm] failed to parse ${relPath}: ${err.message}`);
      continue;
    }
    const needsLockfile =
      hasObjectEntries(manifest.dependencies) ||
      hasObjectEntries(manifest.devDependencies) ||
      hasObjectEntries(manifest.optionalDependencies);

    if (needsLockfile && !findAncestorLockfile(path.dirname(fullPath), rootDir)) {
      failures.push(
        `[npm] ${relPath} declares dependencies without a committed package-lock.json (required by section 14)`
      );
    }
  }

  let checkedPackages = 0;
  for (const { fullPath, relPath } of lockfiles) {
    let lock;
    try {
      lock = JSON.parse(fs.readFileSync(fullPath, 'utf8'));
    } catch (err) {
      failures.push(`[npm] failed to parse ${relPath}: ${err.message}`);
      continue;
    }

    if (!lock.packages || typeof lock.packages !== 'object') {
      failures.push(
        `[npm] ${relPath} uses unsupported lockfile format (expected lockfileVersion 2/3 with "packages" map)`
      );
      continue;
    }

    const lockDir = path.dirname(fullPath);
    for (const [pkgKey, pkgInfo] of Object.entries(lock.packages)) {
      if (pkgKey === '' || !pkgInfo || typeof pkgInfo !== 'object') {
        continue;
      }
      if (pkgInfo.link === true) {
        continue;
      }

      const inferredName =
        pkgInfo.name ||
        (pkgKey.includes('node_modules/')
          ? pkgKey.slice(pkgKey.lastIndexOf('node_modules/') + 'node_modules/'.length)
          : pkgKey);
      const version = pkgInfo.version || 'unknown';
      const exactKey = `${inferredName}@${version}`;

      if (packageOverrides[exactKey] || packageOverrides[inferredName]) {
        checkedPackages += 1;
        continue;
      }

      let licenseExpr = extractLicenseField(pkgInfo);
      if (!licenseExpr) {
        const installedManifest = path.join(lockDir, pkgKey, 'package.json');
        if (fs.existsSync(installedManifest)) {
          try {
            const installedPkg = JSON.parse(fs.readFileSync(installedManifest, 'utf8'));
            licenseExpr = extractLicenseField(installedPkg);
          } catch {
            // Fall through to missing-license failure below.
          }
        }
      }

      checkedPackages += 1;
      const verdict = evaluateSpdxExpression(licenseExpr, allowedSet);
      if (!verdict.ok) {
        failures.push(
          `[npm] ${relPath}: package ${exactKey} (${pkgKey}) failed license policy: ${verdict.reason}`
        );
      }
    }
  }

  return { lockfileCount: lockfiles.length, checkedPackages };
}

function isLikelyBinary(buf) {
  const limit = Math.min(buf.length, 4096);
  for (let i = 0; i < limit; i += 1) {
    if (buf[i] === 0) {
      return true;
    }
  }
  return false;
}

function checkSpdxHeaders(rootDir, allowedSet, failures) {
  const headerRe =
    /^\s*(?:\/\/|#|\/\*+|\*|;|--|<!--)?\s*SPDX-License-Identifier:\s*([^\r\n]+?)(?:\s*(?:\*\/|-->))?\s*$/;
  let headersChecked = 0;

  walkFiles(rootDir, (fullPath, relPath) => {
    if (relPath.startsWith('docs/plan/')) {
      return;
    }
    const stat = fs.statSync(fullPath);
    if (stat.size === 0 || stat.size > 2 * 1024 * 1024) {
      return;
    }
    const buf = fs.readFileSync(fullPath);
    if (isLikelyBinary(buf)) {
      return;
    }
    const lines = buf.toString('utf8').split(/\r?\n/, 50);
    for (let idx = 0; idx < lines.length; idx += 1) {
      const match = lines[idx].match(headerRe);
      if (!match) {
        continue;
      }
      const expr = match[1].trim();
      headersChecked += 1;
      const verdict = evaluateSpdxExpression(expr, allowedSet);
      if (!verdict.ok) {
        failures.push(
          `[spdx-header] ${relPath}:${idx + 1} declares "${expr}": ${verdict.reason}`
        );
      }
    }
  });

  return { headersChecked };
}

function checkEvalCorpusHygiene(rootDir, forbiddenTokens, failures) {
  const evalsDir = path.join(rootDir, 'evals');
  if (!fs.existsSync(evalsDir) || !fs.statSync(evalsDir).isDirectory()) {
    return { evalFilesChecked: 0 };
  }

  let evalFilesChecked = 0;
  walkFiles(evalsDir, (_fullPath, relInsideEvals) => {
    evalFilesChecked += 1;
    const lowerPath = relInsideEvals.toLowerCase();
    for (const token of forbiddenTokens) {
      const tokenRe = new RegExp(`(^|[^a-z0-9])${token.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')}([^a-z0-9]|$)`);
      if (tokenRe.test(lowerPath)) {
        failures.push(
          `[eval-license-hygiene] evals/${relInsideEvals} matches prohibited non-permissive/research dataset token "${token}" (section 17 / risk B9)`
        );
      }
    }
  });

  return { evalFilesChecked };
}

function main() {
  const { root, policyPath } = parseArgs(process.argv.slice(2));
  if (!fs.existsSync(root) || !fs.statSync(root).isDirectory()) {
    console.error(`ERROR [license-check]: root directory does not exist: ${root}`);
    process.exit(2);
  }
  if (!fs.existsSync(policyPath)) {
    console.error(`ERROR [license-check]: policy file does not exist: ${policyPath}`);
    process.exit(2);
  }

  const policy = JSON.parse(fs.readFileSync(policyPath, 'utf8'));
  const allowedSet = new Set(policy.allowedSpdx || []);
  const packageOverrides = policy.packageOverrides || {};
  const forbiddenTokens = (policy.forbiddenEvalPathTokens || []).map((t) => t.toLowerCase());

  const failures = [];
  const npmStats = checkNpmWorkspaces(root, allowedSet, packageOverrides, failures);
  const spdxStats = checkSpdxHeaders(root, allowedSet, failures);
  const evalStats = checkEvalCorpusHygiene(root, forbiddenTokens, failures);

  if (failures.length > 0) {
    for (const msg of failures) {
      console.error(`FAIL ${msg}`);
    }
    console.error(`FAIL [license-check]: ${failures.length} license policy violation(s) found`);
    process.exit(1);
  }

  console.log(
    `PASS [license-check]: npm_lockfiles=${npmStats.lockfileCount} npm_packages=${npmStats.checkedPackages} spdx_headers=${spdxStats.headersChecked} eval_files=${evalStats.evalFilesChecked}`
  );
}

main();
