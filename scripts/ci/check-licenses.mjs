#!/usr/bin/env node
// Bind CI license policy checker (T0.1.7, section 17, risk B9).
// Zero runtime dependencies; runs on Node 20+.
//
// Enforces:
//   1. Every JS/TS package.json with dependencies has a committed, up-to-date package-lock.json.
//   2. Every resolved dependency in every package-lock.json satisfies the SPDX allowlist.
//   3. Every Bind-owned file with an SPDX-License-Identifier header uses an allowed license.
//   4. No prohibited non-commercial or non-permissive dataset/corpus/source is stored in evals/
//      (while permitting score-only evidence from in-place-measured copyleft repos per section 17).
//
// Also supports `--list-rust-roots` to safely enumerate independent Cargo workspace/crate
// manifests under `native/` for `gate-licenses.sh`.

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
const RUST_EXCLUDED_DIRS = new Set(['target', 'vendor', '.git', 'node_modules']);
const NPM_DEP_SECTIONS = [
  'dependencies',
  'devDependencies',
  'optionalDependencies',
  'peerDependencies',
];
const EXACT_SEMVER_RE = /^\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?(?:\+[0-9A-Za-z.-]+)?$/;
const MAX_SCORE_EVIDENCE_BYTES = 64 * 1024;
const MAX_SCORE_STRING_LENGTH = 4096;
const DISALLOWED_IN_PLACE_SEGMENTS = new Set([
  'fixtures',
  'fixture',
  'corpus',
  'datasets',
  'dataset',
  'samples',
  'sample',
  'raw',
  'logs',
  'lines',
  'gold',
  'callsites',
  'repos',
  'clones',
  'src',
  'sources',
]);
const SCORE_EVIDENCE_TOKENS = new Set([
  'score',
  'scores',
  'result',
  'results',
  'evidence',
  'metrics',
  'summary',
  'report',
]);
const FORBIDDEN_SCORE_JSON_KEYS = new Set([
  'lines',
  'logs',
  'raw_lines',
  'rawlines',
  'records',
  'callsites',
  'call_sites',
  'templates',
  'source',
  'source_code',
  'sourcecode',
  'files',
  'gold',
  'labels',
  'samples',
  'corpus',
]);

function isPlainObject(val) {
  return Boolean(val) && typeof val === 'object' && !Array.isArray(val);
}

function asciiCompare(a, b) {
  return a < b ? -1 : a > b ? 1 : 0;
}

function parseArgs(argv) {
  let root = '.';
  let policyPath = path.join(SCRIPT_DIR, 'license-policy.json');
  let listRustRoots = false;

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
    } else if (arg === '--list-rust-roots') {
      listRustRoots = true;
    } else if (arg === '-h' || arg === '--help') {
      console.log(
        'Usage: node scripts/ci/check-licenses.mjs [--root DIR] [--policy FILE] [--list-rust-roots]'
      );
      process.exit(0);
    } else {
      throw new Error(`Unknown argument: ${arg}`);
    }
  }

  return {
    root: path.resolve(root),
    policyPath: path.resolve(policyPath),
    listRustRoots,
  };
}

// ---------------------------------------------------------------------------
// Cargo workspace root enumeration (safe against excluded/nested workspaces)
// ---------------------------------------------------------------------------

function stripTomlComment(line) {
  let inSingle = false;
  let inDouble = false;
  let escaped = false;
  for (let i = 0; i < line.length; i += 1) {
    const ch = line[i];
    if (inDouble) {
      if (escaped) {
        escaped = false;
      } else if (ch === '\\') {
        escaped = true;
      } else if (ch === '"') {
        inDouble = false;
      }
    } else if (inSingle) {
      if (ch === "'") {
        inSingle = false;
      }
    } else if (ch === '"') {
      inDouble = true;
    } else if (ch === "'") {
      inSingle = true;
    } else if (ch === '#') {
      return line.slice(0, i);
    }
  }
  return line;
}

function parseTomlStringArray(rawExpr) {
  const s = rawExpr.trim();
  if (!s.startsWith('[') || !s.endsWith(']')) {
    return { ok: false, values: [] };
  }
  const inner = s.slice(1, -1);
  const values = [];
  let i = 0;
  let expectValueOrEnd = true;

  while (i < inner.length) {
    while (i < inner.length && /[\s,]/.test(inner[i])) {
      if (inner[i] === ',') {
        if (expectValueOrEnd) {
          return { ok: false, values: [] };
        }
        expectValueOrEnd = true;
      }
      i += 1;
    }
    if (i >= inner.length) {
      break;
    }
    if (!expectValueOrEnd) {
      return { ok: false, values: [] };
    }
    const quote = inner[i];
    if (quote !== '"' && quote !== "'") {
      return { ok: false, values: [] };
    }
    i += 1;
    let value = '';
    let closed = false;
    while (i < inner.length) {
      const ch = inner[i];
      if (quote === '"') {
        if (ch === '\\') {
          i += 1;
          if (i >= inner.length) {
            return { ok: false, values: [] };
          }
          value += inner[i];
          i += 1;
          continue;
        }
        if (ch === '"') {
          closed = true;
          i += 1;
          break;
        }
      } else if (ch === "'") {
        closed = true;
        i += 1;
        break;
      }
      value += ch;
      i += 1;
    }
    if (!closed) {
      return { ok: false, values: [] };
    }
    values.push(value);
    expectValueOrEnd = false;
  }

  return { ok: true, values };
}

function hasBalancedArrayBrackets(rawExpr) {
  let depth = 0;
  let inSingle = false;
  let inDouble = false;
  let escaped = false;
  let sawOpen = false;

  for (let i = 0; i < rawExpr.length; i += 1) {
    const ch = rawExpr[i];
    if (inDouble) {
      if (escaped) {
        escaped = false;
      } else if (ch === '\\') {
        escaped = true;
      } else if (ch === '"') {
        inDouble = false;
      }
    } else if (inSingle) {
      if (ch === "'") {
        inSingle = false;
      }
    } else if (ch === '"') {
      inDouble = true;
    } else if (ch === "'") {
      inSingle = true;
    } else if (ch === '[') {
      depth += 1;
      sawOpen = true;
    } else if (ch === ']') {
      depth -= 1;
      if (depth < 0) {
        return { balanced: false, invalid: true };
      }
    }
  }
  return { balanced: sawOpen && depth === 0 && !inSingle && !inDouble, invalid: false };
}

function parseCargoWorkspace(content) {
  const lines = content.split(/\r?\n/);
  let currentTable = '';
  let isWorkspace = false;
  let members = [];
  let exclude = [];
  let parseError = false;

  for (let i = 0; i < lines.length; i += 1) {
    const cleaned = stripTomlComment(lines[i]).trim();
    if (!cleaned) {
      continue;
    }

    const tableMatch = cleaned.match(/^\[\[?\s*([^\]]+?)\s*\]\]?$/);
    if (tableMatch) {
      currentTable = tableMatch[1].trim();
      if (currentTable === 'workspace' || currentTable.startsWith('workspace.')) {
        isWorkspace = true;
      }
      continue;
    }

    const assignMatch = cleaned.match(/^([A-Za-z0-9_.-]+)\s*=\s*(.*)$/);
    if (!assignMatch) {
      continue;
    }
    const key = assignMatch[1];
    let targetField = null;
    if (currentTable === 'workspace' && (key === 'members' || key === 'exclude')) {
      targetField = key;
    } else if (currentTable === '' && (key === 'workspace.members' || key === 'workspace.exclude')) {
      isWorkspace = true;
      targetField = key.slice('workspace.'.length);
    }
    if (!targetField) {
      continue;
    }

    let expr = assignMatch[2].trim();
    if (!expr.startsWith('[')) {
      parseError = true;
      continue;
    }

    let bracketState = hasBalancedArrayBrackets(expr);
    while (!bracketState.balanced && !bracketState.invalid && i + 1 < lines.length) {
      i += 1;
      const nextPart = stripTomlComment(lines[i]).trim();
      if (nextPart) {
        expr += ` ${nextPart}`;
      }
      bracketState = hasBalancedArrayBrackets(expr);
    }

    if (!bracketState.balanced || bracketState.invalid) {
      parseError = true;
      continue;
    }

    const parsed = parseTomlStringArray(expr);
    if (!parsed.ok) {
      parseError = true;
      continue;
    }
    if (targetField === 'members') {
      members = parsed.values;
    } else {
      exclude = parsed.values;
    }
  }

  return { isWorkspace, members, exclude, parseError };
}

function normalizeRelPosix(relPath) {
  let normalized = relPath.split(path.sep).join('/');
  while (normalized.startsWith('./')) {
    normalized = normalized.slice(2);
  }
  while (normalized.endsWith('/') && normalized.length > 1) {
    normalized = normalized.slice(0, -1);
  }
  return normalized === '.' ? '' : normalized;
}

function cargoGlobToRegExp(rawPattern) {
  const pattern = normalizeRelPosix(rawPattern);
  let regex = '^';
  for (let i = 0; i < pattern.length; i += 1) {
    const ch = pattern[i];
    if (ch === '*' && pattern[i + 1] === '*') {
      if (pattern[i + 2] === '/') {
        regex += '(?:.*/)?';
        i += 2;
      } else {
        regex += '.*';
        i += 1;
      }
    } else if (ch === '*') {
      regex += '[^/]*';
    } else if (ch === '?') {
      regex += '[^/]';
    } else if (ch === '[') {
      const closeIdx = pattern.indexOf(']', i + 1);
      if (closeIdx !== -1) {
        let cls = pattern.slice(i + 1, closeIdx);
        if (cls.startsWith('!')) {
          cls = `^${cls.slice(1)}`;
        }
        regex += `[${cls}]`;
        i = closeIdx;
      } else {
        regex += '\\[';
      }
    } else if (/[.+^${}()|\\]/.test(ch)) {
      regex += `\\${ch}`;
    } else {
      regex += ch;
    }
  }
  regex += '$';
  return new RegExp(regex);
}

function matchesCargoGlob(relDir, pattern) {
  const normDir = normalizeRelPosix(relDir);
  const normPat = normalizeRelPosix(pattern);
  if (!normPat) {
    return normDir === '';
  }
  return cargoGlobToRegExp(normPat).test(normDir);
}

function isExcludedByWorkspace(relDir, excludePatterns) {
  if (!excludePatterns || excludePatterns.length === 0) {
    return false;
  }
  const normDir = normalizeRelPosix(relDir);
  const segments = normDir ? normDir.split('/') : [];
  for (let len = 1; len <= segments.length; len += 1) {
    const prefix = segments.slice(0, len).join('/');
    if (excludePatterns.some((pat) => matchesCargoGlob(prefix, pat))) {
      return true;
    }
  }
  return false;
}

function discoverRustWorkspaceRoots(rootDir) {
  const nativeDir = path.join(rootDir, 'native');
  if (!fs.existsSync(nativeDir) || !fs.statSync(nativeDir).isDirectory()) {
    return [];
  }

  const manifests = [];
  function walk(currentDir) {
    const entries = fs.readdirSync(currentDir, { withFileTypes: true });
    entries.sort((a, b) => asciiCompare(a.name, b.name));
    for (const entry of entries) {
      if (RUST_EXCLUDED_DIRS.has(entry.name)) {
        continue;
      }
      const fullPath = path.join(currentDir, entry.name);
      if (entry.isDirectory()) {
        walk(fullPath);
      } else if (entry.isFile() && entry.name === 'Cargo.toml') {
        let meta;
        try {
          meta = parseCargoWorkspace(fs.readFileSync(fullPath, 'utf8'));
        } catch {
          meta = { isWorkspace: false, members: [], exclude: [], parseError: true };
        }
        manifests.push({
          fullPath,
          dir: currentDir,
          meta,
        });
      }
    }
  }
  walk(nativeDir);

  const workspaceByDir = new Map();
  for (const manifest of manifests) {
    if (manifest.meta.isWorkspace) {
      workspaceByDir.set(manifest.dir, manifest);
    }
  }

  const roots = [];
  for (const manifest of manifests) {
    if (manifest.meta.isWorkspace) {
      roots.push(manifest.fullPath);
      continue;
    }

    if (fs.existsSync(path.join(manifest.dir, 'Cargo.lock'))) {
      roots.push(manifest.fullPath);
      continue;
    }

    let ancestorWorkspace = null;
    let cursor = path.dirname(manifest.dir);
    while (cursor.length >= nativeDir.length) {
      if (workspaceByDir.has(cursor)) {
        ancestorWorkspace = workspaceByDir.get(cursor);
        break;
      }
      if (cursor === nativeDir) {
        break;
      }
      const parent = path.dirname(cursor);
      if (parent === cursor) {
        break;
      }
      cursor = parent;
    }

    if (!ancestorWorkspace || ancestorWorkspace.meta.parseError) {
      roots.push(manifest.fullPath);
      continue;
    }

    const relFromWs = normalizeRelPosix(path.relative(ancestorWorkspace.dir, manifest.dir));
    const excluded = isExcludedByWorkspace(relFromWs, ancestorWorkspace.meta.exclude);
    const matchedMember = ancestorWorkspace.meta.members.some((pat) =>
      matchesCargoGlob(relFromWs, pat)
    );

    if (excluded || !matchedMember) {
      roots.push(manifest.fullPath);
    }
  }

  roots.sort(asciiCompare);
  return roots;
}

// ---------------------------------------------------------------------------
// SPDX expression evaluation
// ---------------------------------------------------------------------------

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
    const start = i;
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
  if (!isPlainObject(pkgObj)) {
    return null;
  }
  if (typeof pkgObj.license === 'string') {
    return pkgObj.license;
  }
  if (isPlainObject(pkgObj.license) && typeof pkgObj.license.type === 'string') {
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
    entries.sort((a, b) => asciiCompare(a.name, b.name));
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
  return isPlainObject(obj) && Object.keys(obj).length > 0;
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

function findResolvedLockPackage(lockPackages, pkgRelDir, depName) {
  let prefix = pkgRelDir;
  while (true) {
    const candidate = prefix ? `${prefix}/node_modules/${depName}` : `node_modules/${depName}`;
    if (Object.hasOwn(lockPackages, candidate) && isPlainObject(lockPackages[candidate])) {
      const entry = lockPackages[candidate];
      if (entry.link === true) {
        if (
          typeof entry.resolved === 'string' &&
          Object.hasOwn(lockPackages, entry.resolved) &&
          isPlainObject(lockPackages[entry.resolved])
        ) {
          return { key: entry.resolved, entry: lockPackages[entry.resolved] };
        }
        return null;
      }
      return { key: candidate, entry };
    }
    if (prefix === '') {
      return null;
    }
    const slash = prefix.lastIndexOf('/');
    prefix = slash === -1 ? '' : prefix.slice(0, slash);
  }
}

function validateManifestLockCoverage(manifest, relPath, pkgDir, lockRecord, failures) {
  const lockPackages = lockRecord.lock.packages;
  const pkgRelDir = normalizeRelPosix(path.relative(lockRecord.lockDir, pkgDir));
  const needsLockfile =
    hasObjectEntries(manifest.dependencies) ||
    hasObjectEntries(manifest.devDependencies) ||
    hasObjectEntries(manifest.optionalDependencies);

  if (pkgRelDir !== '' && !needsLockfile && !Object.hasOwn(lockPackages, pkgRelDir)) {
    return;
  }

  const lockPkg = Object.hasOwn(lockPackages, pkgRelDir) ? lockPackages[pkgRelDir] : null;
  if (!isPlainObject(lockPkg)) {
    failures.push(
      `[npm] ${relPath} is not covered by ${lockRecord.relPath} (missing packages["${pkgRelDir}"] entry)`
    );
    return;
  }

  for (const section of NPM_DEP_SECTIONS) {
    const manifestDeps = isPlainObject(manifest[section]) ? manifest[section] : {};
    const lockDeps = isPlainObject(lockPkg[section]) ? lockPkg[section] : {};

    for (const [depName, depSpec] of Object.entries(manifestDeps)) {
      if (!Object.hasOwn(lockDeps, depName)) {
        failures.push(
          `[npm] ${relPath} ${section}.${depName} (${depSpec}) is missing from ${lockRecord.relPath} (stale lockfile)`
        );
        continue;
      }
      if (lockDeps[depName] !== depSpec) {
        failures.push(
          `[npm] ${relPath} ${section}.${depName} (${depSpec}) does not match ${lockRecord.relPath} (${lockDeps[depName]}) (stale lockfile)`
        );
        continue;
      }
      if (section !== 'peerDependencies') {
        const resolved = findResolvedLockPackage(lockPackages, pkgRelDir, depName);
        if (!resolved) {
          failures.push(
            `[npm] ${relPath} ${section}.${depName} (${depSpec}) has no resolved package entry in ${lockRecord.relPath} (stale lockfile)`
          );
          continue;
        }
        if (
          typeof depSpec === 'string' &&
          EXACT_SEMVER_RE.test(depSpec) &&
          typeof resolved.entry.version === 'string' &&
          resolved.entry.version !== depSpec
        ) {
          failures.push(
            `[npm] ${relPath} ${section}.${depName} pins ${depSpec}, but ${lockRecord.relPath} resolves ${resolved.entry.version} (stale lockfile)`
          );
        }
      }
    }

    for (const depName of Object.keys(lockDeps)) {
      if (!Object.hasOwn(manifestDeps, depName)) {
        failures.push(
          `[npm] ${lockRecord.relPath} still records ${section}.${depName} not declared in ${relPath} (stale lockfile)`
        );
      }
    }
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

  const lockByPath = new Map();
  for (const { fullPath, relPath } of lockfiles) {
    let lock;
    try {
      lock = JSON.parse(fs.readFileSync(fullPath, 'utf8'));
    } catch (err) {
      failures.push(`[npm] failed to parse ${relPath}: ${err.message}`);
      lockByPath.set(fullPath, { fullPath, relPath, lockDir: path.dirname(fullPath), lock: null, valid: false });
      continue;
    }

    if (!isPlainObject(lock) || !isPlainObject(lock.packages)) {
      failures.push(
        `[npm] ${relPath} uses unsupported lockfile format (expected lockfileVersion 2/3 with "packages" map)`
      );
      lockByPath.set(fullPath, { fullPath, relPath, lockDir: path.dirname(fullPath), lock: null, valid: false });
      continue;
    }

    lockByPath.set(fullPath, {
      fullPath,
      relPath,
      lockDir: path.dirname(fullPath),
      lock,
      valid: true,
    });
  }

  // Validate manifest-lock coverage before applying license policy.
  for (const { fullPath, relPath } of packageJsons) {
    let manifest;
    try {
      manifest = JSON.parse(fs.readFileSync(fullPath, 'utf8'));
    } catch (err) {
      failures.push(`[npm] failed to parse ${relPath}: ${err.message}`);
      continue;
    }
    if (!isPlainObject(manifest)) {
      failures.push(`[npm] ${relPath} must contain a JSON object`);
      continue;
    }

    const needsLockfile =
      hasObjectEntries(manifest.dependencies) ||
      hasObjectEntries(manifest.devDependencies) ||
      hasObjectEntries(manifest.optionalDependencies);
    const pkgDir = path.dirname(fullPath);
    const lockPath = findAncestorLockfile(pkgDir, rootDir);

    if (needsLockfile && !lockPath) {
      failures.push(
        `[npm] ${relPath} declares dependencies without a committed package-lock.json (required by section 14)`
      );
      continue;
    }

    if (lockPath) {
      const lockRecord = lockByPath.get(lockPath);
      if (lockRecord && lockRecord.valid) {
        validateManifestLockCoverage(manifest, relPath, pkgDir, lockRecord, failures);
      }
    }
  }

  let checkedPackages = 0;
  for (const lockRecord of lockByPath.values()) {
    if (!lockRecord.valid) {
      continue;
    }
    const { relPath, lockDir, lock } = lockRecord;
    for (const [pkgKey, pkgInfo] of Object.entries(lock.packages)) {
      if (pkgKey === '' || !isPlainObject(pkgInfo)) {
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

      if (Object.hasOwn(packageOverrides, exactKey) || Object.hasOwn(packageOverrides, inferredName)) {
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

function matchesPathToken(lowerPath, token) {
  const tokenRe = new RegExp(
    `(^|[^a-z0-9])${token.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')}([^a-z0-9]|$)`
  );
  return tokenRe.test(lowerPath);
}

function containsForbiddenScorePayload(value, depth = 0) {
  if (depth > 8) {
    return true;
  }
  if (typeof value === 'string') {
    return value.length > MAX_SCORE_STRING_LENGTH;
  }
  if (Array.isArray(value)) {
    if (value.length > 256) {
      return true;
    }
    return value.some((item) => containsForbiddenScorePayload(item, depth + 1));
  }
  if (isPlainObject(value)) {
    for (const [key, child] of Object.entries(value)) {
      if (FORBIDDEN_SCORE_JSON_KEYS.has(key.toLowerCase())) {
        return true;
      }
      if (containsForbiddenScorePayload(child, depth + 1)) {
        return true;
      }
    }
  }
  return false;
}

function isPermittedInPlaceScoreEvidence(fullPath, relInsideEvals) {
  const lowerPath = relInsideEvals.toLowerCase();
  const ext = path.extname(lowerPath);
  if (ext !== '.json' && ext !== '.md') {
    return false;
  }

  const segments = lowerPath.split('/');
  const pathTokens = segments.flatMap((seg) =>
    seg
      .replace(/\.[^.]+$/, '')
      .split(/[^a-z0-9]+/)
      .filter(Boolean)
  );

  if (pathTokens.some((tok) => DISALLOWED_IN_PLACE_SEGMENTS.has(tok))) {
    return false;
  }
  if (!pathTokens.some((tok) => SCORE_EVIDENCE_TOKENS.has(tok))) {
    return false;
  }

  let stat;
  try {
    stat = fs.statSync(fullPath);
  } catch {
    return false;
  }
  if (stat.size === 0 || stat.size > MAX_SCORE_EVIDENCE_BYTES) {
    return false;
  }

  let buf;
  try {
    buf = fs.readFileSync(fullPath);
  } catch {
    return false;
  }
  if (isLikelyBinary(buf)) {
    return false;
  }

  if (ext === '.json') {
    let parsed;
    try {
      parsed = JSON.parse(buf.toString('utf8'));
    } catch {
      return false;
    }
    if (!isPlainObject(parsed)) {
      return false;
    }
    if (containsForbiddenScorePayload(parsed)) {
      return false;
    }
  }

  return true;
}

function checkEvalCorpusHygiene(rootDir, forbiddenTokens, inPlaceTokens, failures) {
  const evalsDir = path.join(rootDir, 'evals');
  if (!fs.existsSync(evalsDir) || !fs.statSync(evalsDir).isDirectory()) {
    return { evalFilesChecked: 0 };
  }

  let evalFilesChecked = 0;
  walkFiles(evalsDir, (fullPath, relInsideEvals) => {
    evalFilesChecked += 1;
    const lowerPath = relInsideEvals.toLowerCase();
    for (const token of forbiddenTokens) {
      if (matchesPathToken(lowerPath, token)) {
        failures.push(
          `[eval-license-hygiene] evals/${relInsideEvals} matches prohibited non-permissive/research dataset token "${token}" (section 17 / risk B9)`
        );
      }
    }
    for (const token of inPlaceTokens) {
      if (matchesPathToken(lowerPath, token) && !isPermittedInPlaceScoreEvidence(fullPath, relInsideEvals)) {
        failures.push(
          `[eval-license-hygiene] evals/${relInsideEvals} matches in-place-only copyleft repo token "${token}" and is not permitted score-only evidence (section 17 / risk B9)`
        );
      }
    }
  });

  return { evalFilesChecked };
}

function main() {
  const { root, policyPath, listRustRoots } = parseArgs(process.argv.slice(2));
  if (!fs.existsSync(root) || !fs.statSync(root).isDirectory()) {
    console.error(`ERROR [license-check]: root directory does not exist: ${root}`);
    process.exit(2);
  }

  if (listRustRoots) {
    const roots = discoverRustWorkspaceRoots(root);
    for (const manifestPath of roots) {
      console.log(manifestPath);
    }
    return;
  }

  if (!fs.existsSync(policyPath)) {
    console.error(`ERROR [license-check]: policy file does not exist: ${policyPath}`);
    process.exit(2);
  }

  const policy = JSON.parse(fs.readFileSync(policyPath, 'utf8'));
  const allowedSet = new Set(policy.allowedSpdx || []);
  const packageOverrides = Object.create(null);
  if (isPlainObject(policy.packageOverrides)) {
    for (const [key, value] of Object.entries(policy.packageOverrides)) {
      if (value) {
        packageOverrides[key] = value;
      }
    }
  }
  const forbiddenTokens = (policy.forbiddenEvalPathTokens || []).map((t) => t.toLowerCase());
  const inPlaceTokens = (policy.inPlaceMeasuredEvalTokens || []).map((t) => t.toLowerCase());

  const failures = [];
  const npmStats = checkNpmWorkspaces(root, allowedSet, packageOverrides, failures);
  const spdxStats = checkSpdxHeaders(root, allowedSet, failures);
  const evalStats = checkEvalCorpusHygiene(root, forbiddenTokens, inPlaceTokens, failures);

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
