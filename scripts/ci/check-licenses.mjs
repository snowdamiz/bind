#!/usr/bin/env node
// Bind CI license policy checker (T0.1.7, section 17, risk B9).
// Zero runtime dependencies; runs on Node 20+.
//
// Enforces:
//   1. Every JS/TS package.json with dependencies (including peerDependencies) has a
//      committed, up-to-date package-lock.json validated via script-disabled, offline
//      no-side-effect `npm ci --dry-run` PLUS source-aware lockfile coverage (detecting
//      changed same-name/version `file:` archives, in-place archive mutations via SRI
//      integrity + embedded manifest checks, removed workspaces, and orphan lockfiles).
//   2. `npm-shrinkwrap.json` is rejected fail-closed by default so it can never take
//      precedence over and shadow `package-lock.json`.
//   3. Every resolved external dependency in every package-lock.json satisfies the SPDX
//      allowlist (or explicit own-property packageOverrides), with a distinct policy for
//      verified private internal npm workspace packages and validated `link: true` entries.
//   4. Every Bind-owned file with an SPDX-License-Identifier header uses an allowed license.
//   5. No prohibited non-commercial or non-permissive dataset/corpus/source is stored in evals/
//      (while permitting score-only evidence from in-place-measured copyleft repos per section 17).
//
// Also supports `--list-rust-roots` by delegating to the shared authoritative Cargo
// workspace resolver (`scripts/ci/cargo-workspaces.sh`).

import { spawnSync } from 'node:child_process';
import crypto from 'node:crypto';
import fs from 'node:fs';
import { createRequire } from 'node:module';
import os from 'node:os';
import path from 'node:path';
import process from 'node:process';
import { fileURLToPath } from 'node:url';
import zlib from 'node:zlib';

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
const NPM_DEP_SECTIONS = [
  'dependencies',
  'devDependencies',
  'optionalDependencies',
  'peerDependencies',
];
const NPM_MANIFEST_OR_LOCK_NAMES = new Set([
  'package.json',
  'package-lock.json',
  'npm-shrinkwrap.json',
]);
const SUPPORTED_SRI_ALGOS = new Set(['sha512', 'sha384', 'sha256', 'sha1']);
const MAX_TAR_UNCOMPRESSED_BYTES = 64 * 1024 * 1024;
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
// Authoritative Cargo workspace root delegation
// ---------------------------------------------------------------------------

function listRustWorkspaceRootsViaCargo(rootDir) {
  const helperPath = path.join(SCRIPT_DIR, 'cargo-workspaces.sh');
  const res = spawnSync('bash', [helperPath, '--root', rootDir, '--roots'], {
    encoding: 'utf8',
    env: process.env,
  });
  if (res.error) {
    console.error(`FAIL [license-check/rust]: failed to invoke ${helperPath}: ${res.error.message}`);
    process.exit(1);
  }
  if (res.stderr) {
    process.stderr.write(res.stderr);
  }
  if (res.status !== 0) {
    process.exit(res.status || 1);
  }
  if (res.stdout) {
    process.stdout.write(res.stdout);
  }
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

function walkFiles(rootDir, callback, symlinkCallback = null) {
  function recurse(currentDir) {
    const entries = fs.readdirSync(currentDir, { withFileTypes: true });
    entries.sort((a, b) => asciiCompare(a.name, b.name));
    for (const entry of entries) {
      if (entry.name === '.git') {
        continue;
      }
      const fullPath = path.join(currentDir, entry.name);
      const relPath = path.relative(rootDir, fullPath).split(path.sep).join('/');
      if (entry.isSymbolicLink()) {
        if (symlinkCallback) {
          symlinkCallback(fullPath, relPath, entry.name);
        }
        continue;
      }
      if (EXCLUDED_DIRS.has(entry.name)) {
        continue;
      }
      if (entry.isDirectory()) {
        recurse(fullPath);
      } else if (entry.isFile()) {
        callback(fullPath, relPath);
      }
    }
  }
  recurse(rootDir);
}

function findNpmFilesInSymlinkedDir(rootReal, startRealDir) {
  const visitedRealDirs = new Set();
  const found = [];

  function recurse(realDir, relPrefix) {
    if (!isWithinOrEqualDir(rootReal, realDir)) {
      throw new Error('directory target is outside the scan root');
    }
    if (visitedRealDirs.has(realDir)) {
      return;
    }
    visitedRealDirs.add(realDir);

    const entries = fs.readdirSync(realDir, { withFileTypes: true });
    entries.sort((a, b) => asciiCompare(a.name, b.name));
    for (const entry of entries) {
      if (entry.name === '.git') {
        continue;
      }
      const entryPath = path.join(realDir, entry.name);
      const relPath = relPrefix ? `${relPrefix}/${entry.name}` : entry.name;
      if (NPM_MANIFEST_OR_LOCK_NAMES.has(entry.name)) {
        found.push(relPath);
        continue;
      }
      if (entry.isSymbolicLink()) {
        let nestedReal;
        try {
          nestedReal = fs.realpathSync(entryPath);
        } catch (err) {
          if (err && err.code === 'ELOOP') {
            throw new Error(`cyclic symbolic link at ${relPath}`);
          }
          continue;
        }
        if (!isWithinOrEqualDir(rootReal, nestedReal)) {
          let nestedIsDir = true;
          try {
            nestedIsDir = fs.statSync(nestedReal).isDirectory();
          } catch {
            nestedIsDir = true;
          }
          if (nestedIsDir) {
            throw new Error(`directory target at ${relPath} is outside the scan root`);
          }
          continue;
        }
        let nestedIsDir = false;
        try {
          nestedIsDir = fs.statSync(nestedReal).isDirectory();
        } catch {
          nestedIsDir = false;
        }
        if (nestedIsDir) {
          recurse(nestedReal, relPath);
        }
        continue;
      }
      if (EXCLUDED_DIRS.has(entry.name)) {
        continue;
      }
      if (entry.isDirectory()) {
        recurse(entryPath, relPath);
      }
    }
  }

  recurse(startRealDir, '');
  return found;
}

function hasObjectEntries(obj) {
  return isPlainObject(obj) && Object.keys(obj).length > 0;
}

function manifestNeedsLockfile(manifest) {
  return (
    hasObjectEntries(manifest.dependencies) ||
    hasObjectEntries(manifest.devDependencies) ||
    hasObjectEntries(manifest.optionalDependencies) ||
    hasObjectEntries(manifest.peerDependencies)
  );
}

function findAncestorLockfile(pkgDir, rootDir, lockByPath) {
  let current = pkgDir;
  while (true) {
    const candidate = path.join(current, 'package-lock.json');
    if (lockByPath.has(candidate)) {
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

function resolveNpmBin() {
  const configured = process.env.NPM_BIN;
  if (configured) {
    try {
      fs.accessSync(configured, fs.constants.X_OK);
      return { ok: true, bin: configured };
    } catch {
      return { ok: false, error: `NPM_BIN is not executable: ${configured}` };
    }
  }
  const probe = spawnSync('npm', ['--version'], {
    encoding: 'utf8',
    stdio: 'ignore',
  });
  if (probe.error || probe.status !== 0) {
    return { ok: false, error: "'npm' binary not found in PATH (or set NPM_BIN)" };
  }
  return { ok: true, bin: 'npm' };
}

function isPathWithinDir(parentDir, targetPath, { allowEqual = false } = {}) {
  const rel = path.relative(parentDir, targetPath);
  if (rel === '') {
    return allowEqual;
  }
  if (path.isAbsolute(rel)) {
    return false;
  }
  return rel !== '..' && !rel.startsWith(`..${path.sep}`);
}

function isInsideDir(parentDir, targetPath) {
  return isPathWithinDir(parentDir, targetPath, { allowEqual: false });
}

function isWithinOrEqualDir(parentDir, targetPath) {
  return isPathWithinDir(parentDir, targetPath, { allowEqual: true });
}

function isWorkspacePatternSafe(rawPattern) {
  if (typeof rawPattern !== 'string') {
    return false;
  }
  let pattern = rawPattern.trim();
  if (!pattern) {
    return false;
  }
  if (pattern.startsWith('!')) {
    pattern = pattern.slice(1).trim();
  }
  if (!pattern || pattern.startsWith('/') || /^[a-zA-Z]:/.test(pattern)) {
    return false;
  }
  const normalized = pattern.replace(/\\/g, '/');
  for (const seg of normalized.split('/')) {
    if (seg === '..') {
      return false;
    }
    if (seg.includes('{') && /(?:^|[{,])\.\.(?:[,}]|$)/.test(seg)) {
      return false;
    }
  }
  return true;
}

function isSafeRelativeLockPath(lockDir, relKey) {
  if (typeof relKey !== 'string' || relKey.length === 0) {
    return false;
  }
  if (/^[a-zA-Z][a-zA-Z0-9+.-]*:/.test(relKey) || path.isAbsolute(relKey)) {
    return false;
  }
  const segments = relKey.split('/');
  if (segments.some((seg) => seg === '' || seg === '.' || seg === '..')) {
    return false;
  }
  const resolved = path.resolve(lockDir, relKey);
  return isInsideDir(lockDir, resolved);
}

function extractWorkspacePatterns(rootManifest) {
  if (!isPlainObject(rootManifest)) {
    return [];
  }
  if (Array.isArray(rootManifest.workspaces)) {
    return rootManifest.workspaces.filter((p) => typeof p === 'string' && p.trim().length > 0);
  }
  if (isPlainObject(rootManifest.workspaces) && Array.isArray(rootManifest.workspaces.packages)) {
    return rootManifest.workspaces.packages.filter((p) => typeof p === 'string' && p.trim().length > 0);
  }
  return [];
}

function normalizeWorkspacePatternSegs(rawPattern) {
  const trimmed = rawPattern.trim();
  if (!trimmed || trimmed.startsWith('!')) {
    return null;
  }
  const normalized = normalizeRelPosix(trimmed);
  if (!normalized) {
    return null;
  }
  const segs = normalized.split('/').filter((seg) => seg.length > 0 && seg !== '.');
  if (segs.length === 0) {
    return null;
  }
  return {
    segs,
    explicitNodeModules: segs.includes('node_modules'),
  };
}

// Conservative reachability predicate: returns true whenever a workspace glob pattern
// might match dirSegs or any descendant of dirSegs (zero false negatives).
function patternMayReach(patSegs, dirSegs) {
  for (let i = 0; i < dirSegs.length; i += 1) {
    if (i >= patSegs.length) {
      return false;
    }
    const pat = patSegs[i];
    if (pat.includes('**') || pat.includes('{') || pat.includes('}')) {
      return true;
    }
    if (/[*?[\]()!+@]/.test(pat)) {
      continue;
    }
    if (pat !== dirSegs[i]) {
      return false;
    }
  }
  return true;
}

// ---------------------------------------------------------------------------
// Authoritative npm dependency spec classification (before spawning npm)
// ---------------------------------------------------------------------------

let cachedNpmPackageArg;
function loadNpmPackageArg() {
  if (cachedNpmPackageArg !== undefined) {
    return cachedNpmPackageArg;
  }

  const candidateDirs = [];
  const seenCandidates = new Set();
  const addCandidate = (candidatePath) => {
    const resolved = path.resolve(candidatePath);
    if (!seenCandidates.has(resolved)) {
      seenCandidates.add(resolved);
      candidateDirs.push(resolved);
    }
  };

  const addCandidatesFromExecutable = (exePath) => {
    if (!exePath) {
      return;
    }
    let realExe;
    try {
      realExe = fs.realpathSync(exePath);
    } catch {
      return;
    }
    const exeDir = path.dirname(realExe);
    addCandidate(path.join(exeDir, '..', 'node_modules', 'npm-package-arg'));
    addCandidate(path.join(exeDir, '..', 'lib', 'node_modules', 'npm', 'node_modules', 'npm-package-arg'));
    addCandidate(path.join(exeDir, 'node_modules', 'npm', 'node_modules', 'npm-package-arg'));
  };

  if (process.env.NPM_BIN) {
    addCandidatesFromExecutable(process.env.NPM_BIN);
  }
  const pathEnv = process.env.PATH || '';
  for (const dir of pathEnv.split(path.delimiter)) {
    if (!dir) {
      continue;
    }
    const candidate = path.join(dir, process.platform === 'win32' ? 'npm.cmd' : 'npm');
    if (fs.existsSync(candidate)) {
      addCandidatesFromExecutable(candidate);
    }
  }
  addCandidatesFromExecutable(process.execPath);

  const req = createRequire(import.meta.url);
  for (const candidate of candidateDirs) {
    if (!fs.existsSync(candidate)) {
      continue;
    }
    try {
      const mod = req(candidate);
      if (mod && typeof mod.resolve === 'function') {
        cachedNpmPackageArg = mod;
        return cachedNpmPackageArg;
      }
    } catch {
      // Try next candidate
    }
  }

  cachedNpmPackageArg = null;
  return null;
}

function hasRootDepDeclaration(rootManifest, depName) {
  if (!isPlainObject(rootManifest) || typeof depName !== 'string' || !depName) {
    return false;
  }
  return NPM_DEP_SECTIONS.some(
    (section) => isPlainObject(rootManifest[section]) && Object.hasOwn(rootManifest[section], depName)
  );
}

// Strict positive proof of allowed sources used only if bundled npm-package-arg is absent on disk.
function classifyNpmSpecFallback(depName, spec, baseDir) {
  if (spec === '' || spec === '*') {
    return { kind: 'registry', subType: 'range' };
  }
  if (/^https?:\/\//i.test(spec)) {
    return { kind: 'remote', url: spec };
  }
  if (spec.startsWith('npm:')) {
    const rest = spec.slice('npm:'.length);
    const atIdx = rest.startsWith('@')
      ? rest.indexOf('@', rest.indexOf('/') + 1)
      : rest.indexOf('@');
    const targetName = atIdx === -1 ? rest : rest.slice(0, atIdx);
    const targetSpec = atIdx === -1 ? '' : rest.slice(atIdx + 1);
    if (!/^(?:@[a-z0-9][a-z0-9._-]*\/)?[a-z0-9][a-z0-9._-]*$/i.test(targetName)) {
      return { kind: 'unsafe', reason: `invalid npm alias target "${spec}"` };
    }
    const inner = classifyNpmSpecFallback(targetName, targetSpec, baseDir);
    if (inner.kind === 'registry') {
      return { kind: 'registry', subType: 'alias' };
    }
    return { kind: 'unsafe', reason: `disallowed npm alias spec "${spec}"` };
  }
  if (spec.startsWith('file:')) {
    const rawPath = spec.slice('file:'.length);
    if (
      !rawPath ||
      rawPath.startsWith('/') ||
      rawPath.startsWith('~') ||
      /^[a-zA-Z]:/.test(rawPath) ||
      /^\/\//.test(rawPath)
    ) {
      return { kind: 'unsafe', reason: `non-relative local file spec "${spec}"` };
    }
    return {
      kind: 'local',
      subType: /\.(?:tgz|tar\.gz|tar)$/i.test(rawPath) ? 'file' : 'directory',
      targetAbs: path.resolve(baseDir, rawPath),
    };
  }
  if (
    !/[\\/:]/.test(spec) &&
    !spec.startsWith('.') &&
    !spec.startsWith('~') &&
    !/\.(?:tgz|tar\.gz|tar)$/i.test(spec) &&
    /^[0-9a-zA-Z.*^~<>=|\s+-]+$/.test(spec)
  ) {
    return { kind: 'registry', subType: 'range' };
  }
  if (/^~[0-9][0-9a-zA-Z.*<>=|\s+-]*$/.test(spec) && !/[\\/:]/.test(spec)) {
    return { kind: 'registry', subType: 'range' };
  }
  return { kind: 'unsafe', reason: `unrecognized or non-registry dependency spec "${spec}"` };
}

function classifyNpmSpec(depName, rawSpec, baseDir, { isOverride = false, rootManifest = null } = {}) {
  if (typeof rawSpec !== 'string') {
    return { kind: 'unsafe', reason: `non-string dependency spec (${typeof rawSpec})` };
  }
  const spec = rawSpec.trim();

  // In package.json overrides, "$pkg" / "$@scope/pkg" references a dependency spec from the root manifest.
  if (isOverride && spec.startsWith('$')) {
    const refName = spec.slice(1);
    if (!refName || /\s/.test(refName) || refName.startsWith('$') || refName.startsWith('.')) {
      return { kind: 'unsafe', reason: `invalid override reference "${rawSpec}"` };
    }
    if (!hasRootDepDeclaration(rootManifest, refName)) {
      return {
        kind: 'unsafe',
        reason: `override reference "${rawSpec}" does not match any root dependency`,
      };
    }
    return { kind: 'override-ref', refName };
  }

  const npa = loadNpmPackageArg();
  if (!npa) {
    return classifyNpmSpecFallback(depName, spec, baseDir);
  }

  let parsed;
  try {
    parsed = npa.resolve(depName, spec, baseDir);
  } catch (err) {
    return {
      kind: 'unsafe',
      reason: err && err.message ? err.message : `invalid npm spec "${rawSpec}"`,
    };
  }

  if (parsed.type === 'version' || parsed.type === 'range' || parsed.type === 'tag') {
    return { kind: 'registry', subType: parsed.type };
  }
  if (parsed.type === 'alias') {
    const subType = parsed.subSpec?.type;
    if (subType === 'version' || subType === 'range' || subType === 'tag') {
      return { kind: 'registry', subType: 'alias' };
    }
    return {
      kind: 'unsafe',
      reason: `disallowed npm alias target type "${subType || 'unknown'}" in "${rawSpec}"`,
    };
  }
  if (parsed.type === 'remote') {
    if (
      typeof parsed.fetchSpec === 'string' &&
      (parsed.fetchSpec.startsWith('https://') || parsed.fetchSpec.startsWith('http://'))
    ) {
      return { kind: 'remote', url: parsed.fetchSpec };
    }
    return { kind: 'unsafe', reason: `disallowed remote spec "${rawSpec}"` };
  }
  if (parsed.type === 'file' || parsed.type === 'directory') {
    if (typeof parsed.fetchSpec !== 'string' || !parsed.fetchSpec) {
      return { kind: 'unsafe', reason: `unresolvable local spec "${rawSpec}"` };
    }
    return {
      kind: 'local',
      subType: parsed.type,
      targetAbs: path.resolve(parsed.fetchSpec),
    };
  }
  return {
    kind: 'unsafe',
    reason: `disallowed npm dependency source type "${parsed.type}" in "${rawSpec}"`,
  };
}

// ---------------------------------------------------------------------------
// Local file: tarball integrity + embedded package.json inspection
// ---------------------------------------------------------------------------

function verifySriIntegrity(bytes, integrityStr) {
  if (typeof integrityStr !== 'string' || !integrityStr.trim()) {
    return { ok: false, reason: 'missing SRI integrity digest' };
  }
  const tokens = integrityStr.trim().split(/\s+/);
  let verifiedCount = 0;
  for (const token of tokens) {
    const dash = token.indexOf('-');
    if (dash <= 0 || dash === token.length - 1) {
      return { ok: false, reason: `malformed SRI integrity token "${token}"` };
    }
    const algo = token.slice(0, dash).toLowerCase();
    const expected = token.slice(dash + 1);
    if (!SUPPORTED_SRI_ALGOS.has(algo)) {
      return { ok: false, reason: `unsupported SRI integrity algorithm "${algo}"` };
    }
    const actual = crypto.createHash(algo).update(bytes).digest('base64');
    if (actual !== expected) {
      return { ok: false, reason: `${algo} integrity mismatch (archive modified or stale lockfile)` };
    }
    verifiedCount += 1;
  }
  if (verifiedCount === 0) {
    return { ok: false, reason: 'no SRI integrity digests present' };
  }
  return { ok: true };
}

function parseTarOctal(buf, start, length) {
  const raw = buf
    .subarray(start, start + length)
    .toString('utf8')
    .replace(/\0.*$/, '')
    .trim();
  if (!raw) {
    return 0;
  }
  return Number.parseInt(raw, 8);
}

function parsePaxPath(paxContent) {
  let offset = 0;
  while (offset < paxContent.length) {
    const space = paxContent.indexOf(' ', offset);
    if (space === -1) {
      break;
    }
    const recLen = Number.parseInt(paxContent.slice(offset, space), 10);
    if (!Number.isFinite(recLen) || recLen <= 0 || offset + recLen > paxContent.length) {
      break;
    }
    const record = paxContent.slice(space + 1, offset + recLen - 1);
    if (record.startsWith('path=')) {
      return record.slice('path='.length);
    }
    offset += recLen;
  }
  return null;
}

function extractPackageJsonFromTarball(archiveBytes) {
  let tarBuf = archiveBytes;
  if (archiveBytes.length >= 2 && archiveBytes[0] === 0x1f && archiveBytes[1] === 0x8b) {
    try {
      tarBuf = zlib.gunzipSync(archiveBytes, { maxOutputLength: MAX_TAR_UNCOMPRESSED_BYTES });
    } catch (err) {
      return { ok: false, reason: `failed to gunzip archive: ${err.message}` };
    }
  }

  let offset = 0;
  let pendingPaxPath = null;
  let pendingLongName = null;

  while (offset + 512 <= tarBuf.length) {
    const header = tarBuf.subarray(offset, offset + 512);
    let allZero = true;
    for (let i = 0; i < 512; i += 1) {
      if (header[i] !== 0) {
        allZero = false;
        break;
      }
    }
    if (allZero) {
      break;
    }

    const rawName = header.subarray(0, 100).toString('utf8').replace(/\0.*$/, '');
    const rawPrefix = header.subarray(345, 500).toString('utf8').replace(/\0.*$/, '');
    const typeFlag = String.fromCharCode(header[156]);
    const fileSize = parseTarOctal(header, 124, 12);
    if (!Number.isFinite(fileSize) || fileSize < 0) {
      return { ok: false, reason: 'malformed tar entry size' };
    }

    const dataStart = offset + 512;
    const dataEnd = dataStart + fileSize;
    if (dataEnd > tarBuf.length) {
      return { ok: false, reason: 'truncated tar archive' };
    }

    const entryData = tarBuf.subarray(dataStart, dataEnd);
    const paddedSize = Math.ceil(fileSize / 512) * 512;
    offset = dataStart + paddedSize;

    if (typeFlag === 'x') {
      pendingPaxPath = parsePaxPath(entryData.toString('utf8'));
      continue;
    }
    if (typeFlag === 'L') {
      pendingLongName = entryData.toString('utf8').replace(/\0.*$/, '');
      continue;
    }

    let entryPath =
      pendingPaxPath ||
      pendingLongName ||
      (rawPrefix ? `${rawPrefix}/${rawName}` : rawName);
    pendingPaxPath = null;
    pendingLongName = null;

    entryPath = normalizeRelPosix(entryPath);
    const isRegularFile = typeFlag === '0' || typeFlag === '\0';
    if (isRegularFile && (entryPath === 'package.json' || /^[^/]+\/package\.json$/.test(entryPath))) {
      try {
        const parsed = JSON.parse(entryData.toString('utf8'));
        if (!isPlainObject(parsed)) {
          return { ok: false, reason: 'archive package.json is not a JSON object' };
        }
        return { ok: true, manifest: parsed };
      } catch (err) {
        return { ok: false, reason: `failed to parse archive package.json: ${err.message}` };
      }
    }
  }

  return { ok: false, reason: 'no package.json found inside local archive' };
}

function inspectLocalFileArchive(lockDir, lockDirReal, pkgInfo) {
  const cls = classifyNpmSpec('pkg', pkgInfo.resolved, lockDir);
  if (cls.kind !== 'local' || !isInsideDir(lockDir, cls.targetAbs)) {
    return { ok: false, reason: `unsafe local file path "${pkgInfo.resolved}"` };
  }
  const relPath = normalizeRelPosix(path.relative(lockDir, cls.targetAbs));
  if (!isSafeRelativeLockPath(lockDir, relPath)) {
    return { ok: false, reason: `unsafe local file path "${pkgInfo.resolved}"` };
  }
  const absPath = cls.targetAbs;
  if (!fs.existsSync(absPath)) {
    return { ok: false, reason: `local archive "${pkgInfo.resolved}" does not exist on disk` };
  }
  let realPath;
  try {
    realPath = fs.realpathSync(absPath);
  } catch (err) {
    return { ok: false, reason: `unable to resolve local archive "${pkgInfo.resolved}": ${err.message}` };
  }
  if (!isInsideDir(lockDirReal, realPath)) {
    return { ok: false, reason: `local archive "${pkgInfo.resolved}" escapes lockfile root` };
  }
  const stat = fs.statSync(realPath);
  if (!stat.isFile()) {
    return { ok: false, reason: `local archive "${pkgInfo.resolved}" is not a regular file` };
  }

  const archiveBytes = fs.readFileSync(realPath);
  const sri = verifySriIntegrity(archiveBytes, pkgInfo.integrity);
  if (!sri.ok) {
    return { ok: false, reason: sri.reason };
  }

  const extracted = extractPackageJsonFromTarball(archiveBytes);
  if (!extracted.ok) {
    return { ok: false, reason: extracted.reason };
  }

  if (
    typeof pkgInfo.version === 'string' &&
    typeof extracted.manifest.version === 'string' &&
    extracted.manifest.version !== pkgInfo.version
  ) {
    return {
      ok: false,
      reason: `archive version "${extracted.manifest.version}" does not match lockfile version "${pkgInfo.version}"`,
    };
  }

  const archOptDeps = isPlainObject(extracted.manifest.optionalDependencies)
    ? extracted.manifest.optionalDependencies
    : {};
  const lockOptDeps = isPlainObject(pkgInfo.optionalDependencies)
    ? pkgInfo.optionalDependencies
    : {};
  for (const section of ['dependencies', 'optionalDependencies', 'peerDependencies']) {
    const archDeps = isPlainObject(extracted.manifest[section]) ? extracted.manifest[section] : {};
    const lockDeps = isPlainObject(pkgInfo[section]) ? pkgInfo[section] : {};
    for (const [depName, depSpec] of Object.entries(archDeps)) {
      if (section === 'dependencies' && Object.hasOwn(archOptDeps, depName)) {
        if (!Object.hasOwn(lockOptDeps, depName)) {
          return {
            ok: false,
            reason: `archive optionalDependencies.${depName} is missing from lockfile entry`,
          };
        }
        continue;
      }
      if (!Object.hasOwn(lockDeps, depName) || lockDeps[depName] !== depSpec) {
        return {
          ok: false,
          reason: `archive ${section}.${depName} (${depSpec}) does not match lockfile entry (${lockDeps[depName] ?? 'missing'})`,
        };
      }
    }
  }

  return { ok: true, manifest: extracted.manifest };
}

// ---------------------------------------------------------------------------
// Active npm workspace / link graph & source-aware lockfile validation
// ---------------------------------------------------------------------------

function extractOverridePkgName(rawKey) {
  if (typeof rawKey !== 'string' || !rawKey.trim()) {
    return null;
  }
  const trimmed = rawKey.trim();
  if (trimmed === '.') {
    return null;
  }
  if (trimmed.startsWith('@')) {
    const slash = trimmed.indexOf('/');
    if (slash === -1) {
      return trimmed;
    }
    const at = trimmed.indexOf('@', slash + 1);
    return at === -1 ? trimmed : trimmed.slice(0, at);
  }
  const at = trimmed.indexOf('@');
  return at === -1 ? trimmed : trimmed.slice(0, at);
}

function collectOverrideEntries(overridesObj, ancestorChain, results) {
  if (!isPlainObject(overridesObj)) {
    return;
  }
  for (const [key, value] of Object.entries(overridesObj)) {
    if (key === '.') {
      if (ancestorChain.length === 0) {
        results.push({ pkgName: '.', spec: value, ancestorChain });
      }
      continue;
    }
    const pkgName = extractOverridePkgName(key);
    if (typeof value === 'string') {
      results.push({ pkgName: pkgName || key, spec: value, ancestorChain });
    } else if (isPlainObject(value)) {
      if (Object.hasOwn(value, '.')) {
        results.push({ pkgName: pkgName || key, spec: value['.'], ancestorChain });
      }
      const nextChain = pkgName ? [...ancestorChain, pkgName] : ancestorChain;
      collectOverrideEntries(value, nextChain, results);
    } else {
      results.push({ pkgName: pkgName || key, spec: value, ancestorChain });
    }
  }
}

function resolveWorkspacesWithNpm(lockRecord, npmBin, failures) {
  const workspaceDirs = new Set();
  const npmCacheDir = fs.mkdtempSync(path.join(os.tmpdir(), 'bind-npm-ws-cache-'));
  try {
    const childEnv = { ...process.env };
    delete childEnv.NODE_ENV;
    childEnv.npm_config_omit = '';
    childEnv.npm_config_ignore_scripts = 'true';
    childEnv.npm_config_offline = 'true';
    childEnv.npm_config_audit = 'false';
    childEnv.npm_config_fund = 'false';
    childEnv.npm_config_update_notifier = 'false';

    const res = spawnSync(
      npmBin,
      [
        'query',
        '.workspace',
        '--package-lock-only',
        '--ignore-scripts',
        '--offline',
        '--no-audit',
        '--no-fund',
        '--cache',
        npmCacheDir,
      ],
      {
        cwd: lockRecord.lockDir,
        encoding: 'utf8',
        env: childEnv,
      }
    );

    if (res.error) {
      failures.push(
        `[npm] failed to resolve workspaces via npm for ${lockRecord.relPath}: ${res.error.message}`
      );
      return workspaceDirs;
    }

    if (res.status !== 0) {
      const detail = (res.stderr || res.stdout || '')
        .split(/\r?\n/)
        .map((line) => line.trim())
        .filter((line) => line.length > 0 && !line.startsWith('npm error A complete log'))
        .slice(0, 6)
        .join(' | ');
      failures.push(
        `[npm] ${lockRecord.relPath} failed npm workspace resolution${detail ? `: ${detail}` : ''}`
      );
      return workspaceDirs;
    }

    let entries;
    try {
      entries = JSON.parse(res.stdout || '[]');
    } catch (err) {
      failures.push(
        `[npm] failed to parse npm workspace query output for ${lockRecord.relPath}: ${err.message}`
      );
      return workspaceDirs;
    }

    if (!Array.isArray(entries)) {
      failures.push(
        `[npm] unexpected non-array npm workspace query output for ${lockRecord.relPath}`
      );
      return workspaceDirs;
    }

    const lockDirReal = fs.realpathSync(lockRecord.lockDir);
    for (const entry of entries) {
      if (!isPlainObject(entry) || typeof entry.location !== 'string') {
        continue;
      }
      const loc = normalizeRelPosix(entry.location);
      if (!loc || !isSafeRelativeLockPath(lockRecord.lockDir, loc)) {
        failures.push(
          `[npm] ${lockRecord.relPath} resolved unsafe workspace location "${entry.location}"`
        );
        continue;
      }
      const absWsDir = path.resolve(lockRecord.lockDir, loc);
      try {
        const realWsDir = fs.realpathSync(absWsDir);
        if (!isInsideDir(lockDirReal, realWsDir)) {
          failures.push(
            `[npm] ${lockRecord.relPath} resolved workspace "${loc}" escaping lockfile root`
          );
          continue;
        }
      } catch {
        failures.push(
          `[npm] ${lockRecord.relPath} resolved missing workspace directory "${loc}"`
        );
        continue;
      }
      workspaceDirs.add(loc);
    }
  } finally {
    fs.rmSync(npmCacheDir, { recursive: true, force: true });
  }
  return workspaceDirs;
}

function computeActiveGraphDirs(lockRecord, workspaceDirs, manifestByDir) {
  const { lockDir } = lockRecord;
  const activeDirs = new Set(['']);
  const queue = [''];

  for (const wsRelDir of workspaceDirs) {
    if (wsRelDir && !activeDirs.has(wsRelDir)) {
      activeDirs.add(wsRelDir);
      queue.push(wsRelDir);
    }
  }

  while (queue.length > 0) {
    const curRelDir = queue.shift();
    const curAbsDir = curRelDir ? path.resolve(lockDir, curRelDir) : lockDir;
    const curRecord = manifestByDir.get(curAbsDir);
    if (!curRecord) {
      continue;
    }
    const curManifest = curRecord.manifest;
    const localTargets = [];
    for (const section of NPM_DEP_SECTIONS) {
      if (isPlainObject(curManifest[section])) {
        for (const [depName, spec] of Object.entries(curManifest[section])) {
          const cls = classifyNpmSpec(depName, spec, curAbsDir);
          if (cls.kind === 'local') {
            localTargets.push(cls.targetAbs);
          }
        }
      }
    }
    if (curRelDir === '' && isPlainObject(curManifest.overrides)) {
      const overrideEntries = [];
      collectOverrideEntries(curManifest.overrides, [], overrideEntries);
      for (const item of overrideEntries) {
        const cls = classifyNpmSpec(item.pkgName, item.spec, curAbsDir, {
          isOverride: true,
          rootManifest: curManifest,
        });
        if (cls.kind === 'local') {
          localTargets.push(cls.targetAbs);
        }
      }
    }

    for (const targetAbs of localTargets) {
      if (isInsideDir(lockDir, targetAbs) && manifestByDir.has(targetAbs)) {
        const targetRel = normalizeRelPosix(path.relative(lockDir, targetAbs));
        if (targetRel && !activeDirs.has(targetRel)) {
          activeDirs.add(targetRel);
          queue.push(targetRel);
        }
      }
    }
  }

  return activeDirs;
}

function normalizeWorkspacePattern(raw) {
  const trimmed = raw.trim();
  if (trimmed.startsWith('!')) {
    return `!${normalizeRelPosix(trimmed.slice(1))}`;
  }
  return normalizeRelPosix(trimmed);
}

function findResolvedLockEntry(lockPackages, pkgRelDir, depName) {
  let cur = pkgRelDir;
  while (true) {
    const candidate = cur ? `${cur}/node_modules/${depName}` : `node_modules/${depName}`;
    if (Object.hasOwn(lockPackages, candidate) && isPlainObject(lockPackages[candidate])) {
      return { key: candidate, info: lockPackages[candidate] };
    }
    if (!cur) {
      return null;
    }
    const slash = cur.lastIndexOf('/');
    cur = slash === -1 ? '' : cur.slice(0, slash);
  }
}

function hasRootOverrideForPackage(rootManifest, depName) {
  if (!isPlainObject(rootManifest) || !isPlainObject(rootManifest.overrides)) {
    return false;
  }
  for (const key of Object.keys(rootManifest.overrides)) {
    if (extractOverridePkgName(key) === depName) {
      return true;
    }
  }
  return false;
}

function validateManifestLockSources(
  manifest,
  relPath,
  pkgRelDir,
  lockRecord,
  rootManifest,
  failures
) {
  const lockPackages = lockRecord.lock.packages;
  const lockPkg = Object.hasOwn(lockPackages, pkgRelDir) ? lockPackages[pkgRelDir] : null;
  if (!isPlainObject(lockPkg)) {
    failures.push(
      `[npm] ${relPath} is not covered by ${lockRecord.relPath} (missing packages["${pkgRelDir}"] entry)`
    );
    return;
  }

  // Validate workspaces declaration synchronization on root manifest so removed workspaces
  // cannot leave stale workspace metadata in package-lock.json.
  if (pkgRelDir === '') {
    const manifestWs = extractWorkspacePatterns(manifest).map(normalizeWorkspacePattern);
    const lockWs = extractWorkspacePatterns(lockPkg).map(normalizeWorkspacePattern);
    if (
      lockWs.length !== manifestWs.length ||
      lockWs.some((pattern, idx) => pattern !== manifestWs[idx])
    ) {
      failures.push(
        `[npm] ${lockRecord.relPath} workspaces declaration does not match ${relPath} (stale lockfile)`
      );
    }

    // Verify local path overrides (root-level and nested) match resolved entries when the target package is present.
    if (isPlainObject(manifest.overrides)) {
      const overrideEntries = [];
      collectOverrideEntries(manifest.overrides, [], overrideEntries);
      for (const { pkgName, spec, ancestorChain } of overrideEntries) {
        const cls = classifyNpmSpec(pkgName, spec, lockRecord.lockDir, {
          isOverride: true,
          rootManifest: manifest,
        });
        if (cls.kind !== 'local' || !isInsideDir(lockRecord.lockDir, cls.targetAbs)) {
          continue;
        }
        const expectedRel = normalizeRelPosix(path.relative(lockRecord.lockDir, cls.targetAbs));
        const expectedPathSuffix =
          ancestorChain.length === 0
            ? `node_modules/${pkgName}`
            : `node_modules/${ancestorChain.join('/node_modules/')}/node_modules/${pkgName}`;
        const matchedEntries = [];
        for (const [pkgKey, pkgInfo] of Object.entries(lockPackages)) {
          if (!isPlainObject(pkgInfo)) {
            continue;
          }
          if (pkgKey === expectedPathSuffix || pkgKey.endsWith(`/${expectedPathSuffix}`)) {
            matchedEntries.push({ key: pkgKey, info: pkgInfo });
          } else if (ancestorChain.length > 0) {
            const parentSuffix = `node_modules/${ancestorChain.join('/node_modules/')}`;
            if (pkgKey === parentSuffix || pkgKey.endsWith(`/${parentSuffix}`)) {
              const parentHasDep =
                (isPlainObject(pkgInfo.dependencies) && Object.hasOwn(pkgInfo.dependencies, pkgName)) ||
                (isPlainObject(pkgInfo.optionalDependencies) &&
                  Object.hasOwn(pkgInfo.optionalDependencies, pkgName));
              if (parentHasDep) {
                const resolved = findResolvedLockEntry(lockPackages, pkgKey, pkgName);
                if (resolved) {
                  matchedEntries.push(resolved);
                }
              }
            }
          }
        }
        for (const { key: matchedKey, info: pkgInfo } of matchedEntries) {
          const actualResolved = typeof pkgInfo.resolved === 'string' ? pkgInfo.resolved : '';
          const matchesArchive =
            actualResolved.startsWith('file:') &&
            normalizeRelPosix(actualResolved.slice('file:'.length)) === expectedRel;
          const matchesLink =
            pkgInfo.link === true && normalizeRelPosix(actualResolved) === expectedRel;
          if (!matchesArchive && !matchesLink) {
            failures.push(
              `[npm] ${relPath} overrides.${[...ancestorChain, pkgName].join('.')} (${spec}) does not match ${lockRecord.relPath} ${matchedKey} resolved "${actualResolved}" (stale lockfile)`
            );
          }
        }
      }
    }
  }

  const manifestOptDeps = isPlainObject(manifest.optionalDependencies)
    ? manifest.optionalDependencies
    : {};
  const lockOptDeps = isPlainObject(lockPkg.optionalDependencies)
    ? lockPkg.optionalDependencies
    : {};

  for (const section of NPM_DEP_SECTIONS) {
    const manifestDeps = isPlainObject(manifest[section]) ? manifest[section] : {};
    const lockDeps = isPlainObject(lockPkg[section]) ? lockPkg[section] : {};

    for (const [depName, depSpec] of Object.entries(manifestDeps)) {
      // npm promotes dependencies duplicated in optionalDependencies into lockPkg.optionalDependencies
      // and omits them from lockPkg.dependencies.
      if (section === 'dependencies' && Object.hasOwn(manifestOptDeps, depName)) {
        if (!Object.hasOwn(lockOptDeps, depName)) {
          failures.push(
            `[npm] ${relPath} optionalDependencies.${depName} (${manifestOptDeps[depName]}) is missing from ${lockRecord.relPath} (stale lockfile)`
          );
        }
        if (Object.hasOwn(lockDeps, depName) && lockDeps[depName] !== depSpec) {
          failures.push(
            `[npm] ${relPath} ${section}.${depName} (${depSpec}) does not match ${lockRecord.relPath} (${lockDeps[depName]}) (stale lockfile)`
          );
        }
        continue;
      }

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
      }

      const pkgAbsDir = pkgRelDir
        ? path.resolve(lockRecord.lockDir, pkgRelDir)
        : lockRecord.lockDir;
      const depCls = classifyNpmSpec(depName, depSpec, pkgAbsDir);
      if (depCls.kind === 'local' && !hasRootOverrideForPackage(rootManifest, depName)) {
        const targetAbs = depCls.targetAbs;
        if (!isInsideDir(lockRecord.lockDir, targetAbs)) {
          failures.push(
            `[npm] ${relPath} ${section}.${depName} (${depSpec}) escapes lockfile root ${lockRecord.relPath}`
          );
          continue;
        }
        const expectedRel = normalizeRelPosix(path.relative(lockRecord.lockDir, targetAbs));
        const resolved = findResolvedLockEntry(lockPackages, pkgRelDir, depName);
        if (resolved) {
          const actualResolved =
            typeof resolved.info.resolved === 'string' ? resolved.info.resolved : '';
          const matchesArchive =
            actualResolved.startsWith('file:') &&
            normalizeRelPosix(actualResolved.slice('file:'.length)) === expectedRel;
          const matchesLink =
            resolved.info.link === true && normalizeRelPosix(actualResolved) === expectedRel;
          if (!matchesArchive && !matchesLink) {
            failures.push(
              `[npm] ${relPath} ${section}.${depName} (${depSpec}) does not match ${lockRecord.relPath} ${resolved.key} resolved "${actualResolved}" (stale lockfile)`
            );
          }
        } else {
          const isOptionalPeer =
            section === 'peerDependencies' &&
            isPlainObject(manifest.peerDependenciesMeta) &&
            isPlainObject(manifest.peerDependenciesMeta[depName]) &&
            manifest.peerDependenciesMeta[depName].optional === true;
          if (section !== 'optionalDependencies' && !isOptionalPeer) {
            failures.push(
              `[npm] ${relPath} ${section}.${depName} (${depSpec}) has no resolved entry in ${lockRecord.relPath} (stale lockfile)`
            );
          }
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

function validateLockfileWithNpm(lockRecord, npmBin, failures) {
  const npmCacheDir = fs.mkdtempSync(path.join(os.tmpdir(), 'bind-npm-cache-'));
  try {
    const childEnv = { ...process.env };
    delete childEnv.NODE_ENV;
    childEnv.npm_config_omit = '';
    childEnv.npm_config_ignore_scripts = 'true';
    childEnv.npm_config_offline = 'true';
    childEnv.npm_config_audit = 'false';
    childEnv.npm_config_fund = 'false';
    childEnv.npm_config_update_notifier = 'false';

    const res = spawnSync(
      npmBin,
      [
        'ci',
        '--dry-run',
        '--include=dev',
        '--ignore-scripts',
        '--offline',
        '--no-audit',
        '--no-fund',
        '--cache',
        npmCacheDir,
      ],
      {
        cwd: lockRecord.lockDir,
        encoding: 'utf8',
        env: childEnv,
      }
    );

    if (res.error) {
      failures.push(
        `[npm] failed to invoke npm lockfile validation for ${lockRecord.relPath}: ${res.error.message}`
      );
      return;
    }

    if (res.status !== 0) {
      const detail = (res.stderr || res.stdout || '')
        .split(/\r?\n/)
        .map((line) => line.trim())
        .filter((line) => line.length > 0 && !line.startsWith('npm error A complete log'))
        .slice(0, 6)
        .join(' | ');
      failures.push(
        `[npm] ${lockRecord.relPath} failed npm ci --dry-run lockfile validation${detail ? `: ${detail}` : ''}`
      );
    }
  } finally {
    fs.rmSync(npmCacheDir, { recursive: true, force: true });
  }
}

function resolvePrivateWorkspaceManifest(lockDir, lockDirReal, pkgKey, pkgInfo, workspaceDirs) {
  if (pkgKey.startsWith('node_modules/') || pkgKey.includes('/node_modules/')) {
    return null;
  }
  if (!isSafeRelativeLockPath(lockDir, pkgKey)) {
    return null;
  }
  if (typeof pkgInfo.resolved === 'string' || typeof pkgInfo.integrity === 'string') {
    return null;
  }
  if (!workspaceDirs || !workspaceDirs.has(normalizeRelPosix(pkgKey))) {
    return null;
  }
  const wsManifestPath = path.join(lockDir, pkgKey, 'package.json');
  if (!fs.existsSync(wsManifestPath)) {
    return null;
  }
  try {
    const wsManifestReal = fs.realpathSync(wsManifestPath);
    if (!isInsideDir(lockDirReal, wsManifestReal)) {
      return null;
    }
    const wsManifest = JSON.parse(fs.readFileSync(wsManifestReal, 'utf8'));
    if (isPlainObject(wsManifest) && wsManifest.private === true) {
      return wsManifest;
    }
  } catch {
    return null;
  }
  return null;
}

function checkNpmWorkspaces(
  rootDir,
  allowedSet,
  packageOverrides,
  privateWorkspacesPolicy,
  disallowShrinkwrap,
  failures
) {
  const rootReal = fs.realpathSync(rootDir);
  const packageJsons = [];
  const lockfiles = [];
  const shrinkwraps = [];
  let hasUnsafeSymlinkInventory = false;

  walkFiles(
    rootDir,
    (fullPath, relPath) => {
      const base = path.basename(fullPath);
      if (base === 'package.json') {
        packageJsons.push({ fullPath, relPath });
      } else if (base === 'package-lock.json') {
        lockfiles.push({ fullPath, relPath });
      } else if (base === 'npm-shrinkwrap.json') {
        shrinkwraps.push({ fullPath, relPath });
      }
    },
    (fullPath, relPath, entryName) => {
      if (NPM_MANIFEST_OR_LOCK_NAMES.has(entryName)) {
        hasUnsafeSymlinkInventory = true;
        failures.push(
          `[npm] ${relPath} is a symbolic link; symlinked npm manifests and lockfiles are disallowed`
        );
        return;
      }
      let targetReal;
      try {
        targetReal = fs.realpathSync(fullPath);
      } catch (err) {
        if (err && err.code === 'ELOOP') {
          hasUnsafeSymlinkInventory = true;
          failures.push(
            `[npm] ${relPath} is a cyclic symbolic link (ELOOP) and cannot be inspected`
          );
        }
        return;
      }
      if (!isWithinOrEqualDir(rootReal, targetReal)) {
        let isDir = true;
        try {
          isDir = fs.statSync(targetReal).isDirectory();
        } catch {
          isDir = true;
        }
        if (isDir) {
          hasUnsafeSymlinkInventory = true;
          failures.push(
            `[npm] ${relPath} has a directory link outside the scan root or cannot be inspected`
          );
        }
        return;
      }
      let targetStat = null;
      try {
        targetStat = fs.statSync(targetReal);
      } catch {
        hasUnsafeSymlinkInventory = true;
        failures.push(`[npm] ${relPath} points to an uninspectable target`);
        return;
      }
      if (targetStat.isDirectory()) {
        let hiddenNpmFiles;
        try {
          hiddenNpmFiles = findNpmFilesInSymlinkedDir(rootReal, targetReal);
        } catch (err) {
          hasUnsafeSymlinkInventory = true;
          failures.push(
            `[npm] ${relPath} has a directory link outside the scan root or cannot be inspected (${err.message})`
          );
          return;
        }
        if (hiddenNpmFiles.length > 0) {
          hasUnsafeSymlinkInventory = true;
          for (const nestedRel of hiddenNpmFiles) {
            failures.push(
              `[npm] ${relPath} is a symlinked directory containing ${nestedRel}; symlinked npm package directories are disallowed`
            );
          }
        }
      }
    }
  );

  if (disallowShrinkwrap) {
    for (const { relPath } of shrinkwraps) {
      failures.push(
        `[npm] ${relPath} is disallowed by Bind supply-chain policy (npm-shrinkwrap.json takes precedence over package-lock.json; commit package-lock.json only)`
      );
    }
  }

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

  const manifestByDir = new Map();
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
    const pkgDir = path.dirname(fullPath);
    manifestByDir.set(pkgDir, { fullPath, relPath, pkgDir, manifest });
  }

  // Reject lockfiles without a corresponding sibling package.json.
  const locksToValidateWithNpm = [];
  for (const lockRecord of lockByPath.values()) {
    const rootManifestRec = manifestByDir.get(lockRecord.lockDir);
    if (!rootManifestRec) {
      failures.push(
        `[npm] ${lockRecord.relPath} has no corresponding package.json (orphan lockfile)`
      );
      continue;
    }
    if (!lockRecord.valid) {
      continue;
    }
    locksToValidateWithNpm.push(lockRecord);
  }

  const shrinkwrapDirs = new Set(shrinkwraps.map((s) => path.dirname(s.fullPath)));

  function lockfileHasUnsafePaths(lockRecord, rootManifestRec) {
    let unsafe = false;
    const lockDir = lockRecord.lockDir;
    const lockDirReal = fs.realpathSync(lockDir);

    if (disallowShrinkwrap && shrinkwrapDirs.has(lockDir)) {
      unsafe = true;
    }

    const rawWsPatterns = extractWorkspacePatterns(rootManifestRec.manifest);
    const positiveWsPatterns = [];
    for (const pattern of rawWsPatterns) {
      if (!isWorkspacePatternSafe(pattern)) {
        failures.push(
          `[npm] ${rootManifestRec.relPath} declares unsafe workspace pattern "${pattern}" escaping lockfile root`
        );
        unsafe = true;
        continue;
      }
      const parsedPat = normalizeWorkspacePatternSegs(pattern);
      if (parsedPat) {
        positiveWsPatterns.push(parsedPat);
      }
    }

    function registerManifestFromDisk(manifestPath, pkgDir) {
      if (manifestByDir.has(pkgDir)) {
        return manifestByDir.get(pkgDir);
      }
      const relPath = path.relative(rootDir, manifestPath).split(path.sep).join('/');
      let manifest;
      try {
        manifest = JSON.parse(fs.readFileSync(manifestPath, 'utf8'));
      } catch (err) {
        failures.push(`[npm] failed to parse ${relPath}: ${err.message}`);
        unsafe = true;
        return null;
      }
      if (!isPlainObject(manifest)) {
        failures.push(`[npm] ${relPath} must contain a JSON object`);
        unsafe = true;
        return null;
      }
      const rec = { fullPath: manifestPath, relPath, pkgDir, manifest };
      manifestByDir.set(pkgDir, rec);
      return rec;
    }

    function inspectExistingPathContainment(absPath, labelDesc) {
      let cur = absPath;
      while (true) {
        let lstat;
        try {
          lstat = fs.lstatSync(cur);
        } catch (err) {
          if (err && err.code === 'ENOENT') {
            if (cur === lockDir) {
              return { ok: true, exists: false, realPath: null, lstat: null };
            }
            const parent = path.dirname(cur);
            if (parent === cur) {
              return { ok: true, exists: false, realPath: null, lstat: null };
            }
            cur = parent;
            continue;
          }
          failures.push(`[npm] ${labelDesc} cannot be inspected safely (${err.message})`);
          unsafe = true;
          return { ok: false, exists: false, realPath: null, lstat: null };
        }

        let curReal;
        try {
          curReal = fs.realpathSync(cur);
        } catch (err) {
          failures.push(
            `[npm] ${labelDesc} cannot be resolved safely (${err && err.code ? err.code : 'error'})`
          );
          unsafe = true;
          return { ok: false, exists: cur === absPath, realPath: null, lstat };
        }

        const withinBound =
          cur === absPath
            ? isInsideDir(lockDirReal, curReal) && isWithinOrEqualDir(rootReal, curReal)
            : isWithinOrEqualDir(lockDirReal, curReal) && isWithinOrEqualDir(rootReal, curReal);
        if (!withinBound) {
          failures.push(
            `[npm] ${labelDesc} resolves outside lockfile root ${lockRecord.relPath}`
          );
          unsafe = true;
          return { ok: false, exists: cur === absPath, realPath: curReal, lstat };
        }
        return { ok: true, exists: cur === absPath, realPath: curReal, lstat };
      }
    }

    // Inspect npm workspace-reachable directories and links even when generic inventory
    // skips excluded generated directory names (e.g. dist/, build/, vendor/).
    if (positiveWsPatterns.length > 0 && !unsafe) {
      const visitedRealDirs = new Set();
      const reportedShrinkwraps = new Set(shrinkwraps.map((s) => s.fullPath));

      const inspectWsDir = (currentDir, dirSegs) => {
        let curReal;
        try {
          curReal = fs.realpathSync(currentDir);
        } catch {
          unsafe = true;
          return;
        }
        if (!isWithinOrEqualDir(lockDirReal, curReal) || !isWithinOrEqualDir(rootReal, curReal)) {
          unsafe = true;
          return;
        }
        if (visitedRealDirs.has(curReal)) {
          return;
        }
        visitedRealDirs.add(curReal);

        let entries;
        try {
          entries = fs.readdirSync(currentDir, { withFileTypes: true });
        } catch {
          return;
        }
        entries.sort((a, b) => asciiCompare(a.name, b.name));

        for (const entry of entries) {
          if (entry.name === '.git') {
            continue;
          }
          const entryPath = path.join(currentDir, entry.name);
          const relFromRoot = path.relative(rootDir, entryPath).split(path.sep).join('/');

          if (NPM_MANIFEST_OR_LOCK_NAMES.has(entry.name)) {
            if (entry.isSymbolicLink()) {
              hasUnsafeSymlinkInventory = true;
              unsafe = true;
              failures.push(
                `[npm] ${relFromRoot} is a symbolic link; symlinked npm manifests and lockfiles are disallowed`
              );
              continue;
            }
            if (entry.name === 'npm-shrinkwrap.json' && disallowShrinkwrap) {
              unsafe = true;
              if (!reportedShrinkwraps.has(entryPath)) {
                reportedShrinkwraps.add(entryPath);
                failures.push(
                  `[npm] ${relFromRoot} is disallowed by Bind supply-chain policy (npm-shrinkwrap.json takes precedence over package-lock.json; commit package-lock.json only)`
                );
              }
              continue;
            }
            if (entry.name === 'package.json' && entry.isFile() && dirSegs.length > 0) {
              registerManifestFromDisk(entryPath, currentDir);
            }
            continue;
          }

          const childSegs = [...dirSegs, entry.name];
          const reachable = positiveWsPatterns.some((pat) => {
            if (!entry.isSymbolicLink() && entry.name === 'node_modules' && !pat.explicitNodeModules) {
              return false;
            }
            return patternMayReach(pat.segs, childSegs);
          });
          if (!reachable) {
            continue;
          }

          if (entry.isSymbolicLink()) {
            let targetReal;
            try {
              targetReal = fs.realpathSync(entryPath);
            } catch (err) {
              if (err && err.code === 'ELOOP') {
                hasUnsafeSymlinkInventory = true;
                unsafe = true;
                failures.push(
                  `[npm] ${relFromRoot} is a cyclic symbolic link (ELOOP) and cannot be inspected`
                );
                continue;
              }
              let rawTargetOutside = true;
              try {
                const rawTarget = path.resolve(currentDir, fs.readlinkSync(entryPath));
                rawTargetOutside =
                  !isWithinOrEqualDir(lockDir, rawTarget) || !isWithinOrEqualDir(rootReal, rawTarget);
              } catch {
                rawTargetOutside = true;
              }
              if (rawTargetOutside) {
                hasUnsafeSymlinkInventory = true;
                unsafe = true;
                failures.push(
                  `[npm] ${relFromRoot} is a symbolic link targeting outside the lockfile root`
                );
              }
              continue;
            }
            if (!isWithinOrEqualDir(lockDirReal, targetReal) || !isWithinOrEqualDir(rootReal, targetReal)) {
              let isDir = true;
              try {
                isDir = fs.statSync(targetReal).isDirectory();
              } catch {
                isDir = true;
              }
              if (isDir) {
                hasUnsafeSymlinkInventory = true;
                unsafe = true;
                failures.push(
                  `[npm] ${relFromRoot} has a directory link outside the scan root or lockfile root`
                );
              }
              continue;
            }
            let targetStat = null;
            try {
              targetStat = fs.statSync(targetReal);
            } catch {
              hasUnsafeSymlinkInventory = true;
              unsafe = true;
              failures.push(`[npm] ${relFromRoot} points to an uninspectable target`);
              continue;
            }
            if (targetStat.isDirectory()) {
              let hiddenNpmFiles;
              try {
                hiddenNpmFiles = findNpmFilesInSymlinkedDir(lockDirReal, targetReal);
              } catch (err) {
                hasUnsafeSymlinkInventory = true;
                unsafe = true;
                failures.push(
                  `[npm] ${relFromRoot} has a directory link outside the scan root or cannot be inspected (${err.message})`
                );
                continue;
              }
              if (hiddenNpmFiles.length > 0) {
                hasUnsafeSymlinkInventory = true;
                unsafe = true;
                for (const nestedRel of hiddenNpmFiles) {
                  failures.push(
                    `[npm] ${relFromRoot} is a symlinked directory containing ${nestedRel}; symlinked npm package directories are disallowed`
                  );
                }
              }
            }
            continue;
          }

          if (entry.isDirectory()) {
            inspectWsDir(entryPath, childSegs);
          }
        }
      };

      inspectWsDir(lockDir, []);
    }

    // Validate every dependency and override spec across all manifests under lockDir,
    // plus any transitively referenced local directory manifests (even inside excluded dir names).
    const manifestQueue = [];
    const checkedManifestDirs = new Set();
    for (const manifestRec of manifestByDir.values()) {
      if (isWithinOrEqualDir(lockDir, manifestRec.pkgDir)) {
        manifestQueue.push(manifestRec);
      }
    }

    while (manifestQueue.length > 0) {
      const manifestRec = manifestQueue.shift();
      if (checkedManifestDirs.has(manifestRec.pkgDir)) {
        continue;
      }
      checkedManifestDirs.add(manifestRec.pkgDir);

      const specsToCheck = [];
      for (const section of NPM_DEP_SECTIONS) {
        if (isPlainObject(manifestRec.manifest[section])) {
          for (const [depName, spec] of Object.entries(manifestRec.manifest[section])) {
            specsToCheck.push({
              depName,
              label: `${section}.${depName}`,
              spec,
              isOverride: false,
            });
          }
        }
      }
      if (manifestRec.pkgDir === lockDir && isPlainObject(manifestRec.manifest.overrides)) {
        const overrideEntries = [];
        collectOverrideEntries(manifestRec.manifest.overrides, [], overrideEntries);
        for (const item of overrideEntries) {
          specsToCheck.push({
            depName: item.pkgName,
            label: `overrides.${[...item.ancestorChain, item.pkgName].join('.')}`,
            spec: item.spec,
            isOverride: true,
          });
        }
      }

      for (const { depName, label, spec, isOverride } of specsToCheck) {
        const cls = classifyNpmSpec(depName, spec, manifestRec.pkgDir, {
          isOverride,
          rootManifest: rootManifestRec.manifest,
        });
        if (cls.kind === 'unsafe') {
          failures.push(
            `[npm] ${manifestRec.relPath} ${label} (${typeof spec === 'string' ? spec : String(spec)}) has disallowed or unsafe dependency spec: ${cls.reason}`
          );
          unsafe = true;
          continue;
        }
        if (cls.kind !== 'local') {
          continue;
        }

        const targetAbs = cls.targetAbs;
        if (!isInsideDir(lockDir, targetAbs)) {
          failures.push(
            `[npm] ${manifestRec.relPath} ${label} (${spec}) escapes lockfile root ${lockRecord.relPath}`
          );
          unsafe = true;
          continue;
        }

        const containment = inspectExistingPathContainment(
          targetAbs,
          `${manifestRec.relPath} ${label} (${spec})`
        );
        if (!containment.ok || !containment.exists || !containment.realPath) {
          continue;
        }

        let targetStat;
        try {
          targetStat = fs.statSync(containment.realPath);
        } catch {
          failures.push(
            `[npm] ${manifestRec.relPath} ${label} (${spec}) cannot be inspected safely`
          );
          unsafe = true;
          continue;
        }
        if (targetStat.isDirectory()) {
          if (containment.lstat && containment.lstat.isSymbolicLink()) {
            hasUnsafeSymlinkInventory = true;
            unsafe = true;
            failures.push(
              `[npm] ${manifestRec.relPath} ${label} (${spec}) targets a symlinked npm package directory; symlinked npm package directories are disallowed`
            );
            continue;
          }
          const nestedShrinkwrap = path.join(containment.realPath, 'npm-shrinkwrap.json');
          try {
            fs.lstatSync(nestedShrinkwrap);
            if (disallowShrinkwrap) {
              unsafe = true;
              const swRel = path.relative(rootDir, nestedShrinkwrap).split(path.sep).join('/');
              failures.push(
                `[npm] ${swRel} is disallowed by Bind supply-chain policy (npm-shrinkwrap.json takes precedence over package-lock.json; commit package-lock.json only)`
              );
            }
          } catch {
            // No nested shrinkwrap
          }
          const nestedManifestPath = path.join(containment.realPath, 'package.json');
          let nestedManifestLstat = null;
          try {
            nestedManifestLstat = fs.lstatSync(nestedManifestPath);
          } catch {
            nestedManifestLstat = null;
          }
          if (nestedManifestLstat) {
            if (nestedManifestLstat.isSymbolicLink()) {
              hasUnsafeSymlinkInventory = true;
              unsafe = true;
              const nmRel = path.relative(rootDir, nestedManifestPath).split(path.sep).join('/');
              failures.push(
                `[npm] ${nmRel} is a symbolic link; symlinked npm manifests and lockfiles are disallowed`
              );
              continue;
            }
            if (nestedManifestLstat.isFile()) {
              const nestedRec = registerManifestFromDisk(nestedManifestPath, containment.realPath);
              if (nestedRec && !checkedManifestDirs.has(nestedRec.pkgDir)) {
                manifestQueue.push(nestedRec);
              }
            }
          }
        }
      }
    }

    for (const [pkgKey, pkgInfo] of Object.entries(lockRecord.lock.packages)) {
      if (pkgKey === '' || !isPlainObject(pkgInfo)) {
        continue;
      }
      if (!isSafeRelativeLockPath(lockDir, pkgKey)) {
        failures.push(
          `[npm] ${lockRecord.relPath}: package entry key "${pkgKey}" escapes lockfile root`
        );
        unsafe = true;
        continue;
      }
      const isNodeModulesKey =
        pkgKey.startsWith('node_modules/') || pkgKey.includes('/node_modules/');
      if (pkgInfo.link === true) {
        if (!isSafeRelativeLockPath(lockDir, pkgInfo.resolved)) {
          failures.push(
            `[npm] ${lockRecord.relPath}: linked package entry "${pkgKey}" has unsafe target "${typeof pkgInfo.resolved === 'string' ? pkgInfo.resolved : ''}"`
          );
          unsafe = true;
        } else {
          inspectExistingPathContainment(
            path.resolve(lockDir, pkgInfo.resolved),
            `${lockRecord.relPath}: linked package entry "${pkgKey}" target "${pkgInfo.resolved}"`
          );
        }
      } else if (typeof pkgInfo.resolved === 'string') {
        if (!pkgInfo.resolved.startsWith('https://') && !pkgInfo.resolved.startsWith('http://')) {
          const resCls = classifyNpmSpec('pkg', pkgInfo.resolved, lockDir);
          if (resCls.kind !== 'local' || !isInsideDir(lockDir, resCls.targetAbs)) {
            failures.push(
              `[npm] ${lockRecord.relPath}: package entry "${pkgKey}" has unsafe resolved source "${pkgInfo.resolved}"`
            );
            unsafe = true;
          } else {
            const relArchive = normalizeRelPosix(path.relative(lockDir, resCls.targetAbs));
            if (!isSafeRelativeLockPath(lockDir, relArchive)) {
              failures.push(
                `[npm] ${lockRecord.relPath}: package entry "${pkgKey}" has unsafe local file path "${pkgInfo.resolved}"`
              );
              unsafe = true;
            } else {
              inspectExistingPathContainment(
                resCls.targetAbs,
                `${lockRecord.relPath}: package entry "${pkgKey}" local path "${pkgInfo.resolved}"`
              );
            }
          }
        }
      } else if (!isNodeModulesKey) {
        inspectExistingPathContainment(
          path.resolve(lockDir, pkgKey),
          `${lockRecord.relPath}: local package entry "${pkgKey}"`
        );
      }
    }

    return unsafe;
  }

  // Stop delegated npm subprocesses before running npm query / npm ci if inventory is unsafe.
  const safeLocksToValidate = [];
  if (!hasUnsafeSymlinkInventory) {
    for (const lockRecord of locksToValidateWithNpm) {
      const rootManifestRec = manifestByDir.get(lockRecord.lockDir);
      if (!lockfileHasUnsafePaths(lockRecord, rootManifestRec)) {
        safeLocksToValidate.push(lockRecord);
      }
    }
  }
  if (hasUnsafeSymlinkInventory) {
    safeLocksToValidate.length = 0;
  }

  // Resolve workspaces and validate safe lockfiles using npm's own workspace/lockfile resolver
  // via script-disabled, offline, no-side-effect `npm query .workspace` and `npm ci --dry-run`.
  const workspaceDirsByLock = new Map();
  const activeDirsByLock = new Map();
  if (safeLocksToValidate.length > 0) {
    const npmResolution = resolveNpmBin();
    if (!npmResolution.ok) {
      failures.push(`[npm] unable to validate package-lock.json: ${npmResolution.error}`);
    } else {
      for (const lockRecord of safeLocksToValidate) {
        const rootManifestRec = manifestByDir.get(lockRecord.lockDir);
        const workspaceDirs =
          extractWorkspacePatterns(rootManifestRec.manifest).length > 0
            ? resolveWorkspacesWithNpm(lockRecord, npmResolution.bin, failures)
            : new Set();
        workspaceDirsByLock.set(lockRecord.fullPath, workspaceDirs);
        activeDirsByLock.set(
          lockRecord.fullPath,
          computeActiveGraphDirs(lockRecord, workspaceDirs, manifestByDir)
        );
        validateLockfileWithNpm(lockRecord, npmResolution.bin, failures);
      }
    }
  }

  // Validate coverage and source-aware manifest specs for every discovered package.json,
  // using ONLY scanned authoritative lockfiles in lockByPath.
  for (const { relPath, pkgDir, manifest } of manifestByDir.values()) {
    const needsLockfile = manifestNeedsLockfile(manifest);
    const lockPath = findAncestorLockfile(pkgDir, rootDir, lockByPath);

    if (needsLockfile && !lockPath) {
      failures.push(
        `[npm] ${relPath} declares dependencies without a committed package-lock.json (required by section 14)`
      );
      continue;
    }

    if (!lockPath) {
      continue;
    }

    const lockRecord = lockByPath.get(lockPath);
    if (!lockRecord || !lockRecord.valid) {
      continue;
    }

    const activeDirs = activeDirsByLock.get(lockPath);
    if (!activeDirs) {
      continue;
    }

    const pkgRelDir = normalizeRelPosix(path.relative(lockRecord.lockDir, pkgDir));
    const inActiveGraph = activeDirs.has(pkgRelDir);

    if (pkgRelDir !== '' && !inActiveGraph) {
      if (needsLockfile) {
        failures.push(
          `[npm] ${relPath} declares dependencies outside ${lockRecord.relPath}'s active workspace/link graph and has no committed package-lock.json`
        );
      }
      continue;
    }

    const rootManifestRec = manifestByDir.get(lockRecord.lockDir);
    validateManifestLockSources(
      manifest,
      relPath,
      pkgRelDir,
      lockRecord,
      rootManifestRec ? rootManifestRec.manifest : null,
      failures
    );
  }

  const allowUnlicensedPrivateWorkspaces = privateWorkspacesPolicy.allowUnlicensed !== false;
  let checkedPackages = 0;
  let privateWorkspacePackages = 0;

  for (const lockRecord of lockByPath.values()) {
    if (!lockRecord.valid) {
      continue;
    }
    const { relPath, lockDir, lock } = lockRecord;
    const lockDirReal = fs.realpathSync(lockDir);
    const activeDirs = activeDirsByLock.get(lockRecord.fullPath);
    const workspaceDirs = workspaceDirsByLock.get(lockRecord.fullPath) || new Set();

    for (const [pkgKey, pkgInfo] of Object.entries(lock.packages)) {
      if (pkgKey === '' || !isPlainObject(pkgInfo)) {
        continue;
      }

      if (pkgInfo.link === true) {
        const target = pkgInfo.resolved;
        if (
          !isSafeRelativeLockPath(lockDir, target) ||
          !Object.hasOwn(lock.packages, target) ||
          !isPlainObject(lock.packages[target]) ||
          lock.packages[target].link === true
        ) {
          failures.push(
            `[npm] ${relPath}: linked package entry "${pkgKey}" has invalid or unresolved target "${typeof target === 'string' ? target : ''}"`
          );
        } else if (activeDirs && !activeDirs.has(normalizeRelPosix(target))) {
          failures.push(
            `[npm] ${relPath}: linked package entry "${pkgKey}" points to "${target}" outside active workspace/link graph (stale lockfile)`
          );
        }
        continue;
      }

      const isNodeModulesEntry =
        pkgKey.startsWith('node_modules/') || pkgKey.includes('/node_modules/');
      if (!isNodeModulesEntry && activeDirs && !activeDirs.has(normalizeRelPosix(pkgKey))) {
        failures.push(
          `[npm] ${relPath}: stale local package entry "${pkgKey}" is outside active workspace/link graph`
        );
        continue;
      }

      // Distinct policy for verified private internal workspace packages vs external third-party packages.
      const privateWsManifest = resolvePrivateWorkspaceManifest(
        lockDir,
        lockDirReal,
        pkgKey,
        pkgInfo,
        workspaceDirs
      );
      if (privateWsManifest) {
        const declaredLicenses = [
          extractLicenseField(privateWsManifest),
          extractLicenseField(pkgInfo),
        ].filter((expr) => typeof expr === 'string' && expr.trim().length > 0);
        const nonUnlicensed = declaredLicenses.filter(
          (expr) => expr.trim().toUpperCase() !== 'UNLICENSED'
        );
        if (allowUnlicensedPrivateWorkspaces && nonUnlicensed.length === 0) {
          privateWorkspacePackages += 1;
          continue;
        }
        const exprsToCheck = nonUnlicensed.length > 0 ? nonUnlicensed : [null];
        checkedPackages += 1;
        for (const expr of exprsToCheck) {
          const verdict = evaluateSpdxExpression(expr, allowedSet);
          if (!verdict.ok) {
            failures.push(
              `[npm] ${relPath}: private workspace package "${pkgKey}" failed license policy: ${verdict.reason}`
            );
          }
        }
        continue;
      }

      const inferredName =
        pkgInfo.name ||
        (pkgKey.includes('node_modules/')
          ? pkgKey.slice(pkgKey.lastIndexOf('node_modules/') + 'node_modules/'.length)
          : pkgKey);
      const version = pkgInfo.version || 'unknown';
      const exactKey = `${inferredName}@${version}`;
      const hasOverride =
        Object.hasOwn(packageOverrides, exactKey) || Object.hasOwn(packageOverrides, inferredName);

      // For local file: archives, always verify SRI integrity and inspect the embedded package.json
      // so changed or tampered same-name/version archives cannot bypass lock or license checks.
      let archiveManifest = null;
      if (
        typeof pkgInfo.resolved === 'string' &&
        !pkgInfo.resolved.startsWith('https://') &&
        !pkgInfo.resolved.startsWith('http://')
      ) {
        const archiveCheck = inspectLocalFileArchive(lockDir, lockDirReal, pkgInfo);
        if (!archiveCheck.ok) {
          failures.push(
            `[npm] ${relPath}: package ${exactKey} (${pkgKey}) failed local archive verification: ${archiveCheck.reason}`
          );
          checkedPackages += 1;
          continue;
        }
        archiveManifest = archiveCheck.manifest;
      }

      if (hasOverride) {
        checkedPackages += 1;
        continue;
      }

      const licenseCandidates = [];
      const lockLicense = extractLicenseField(pkgInfo);
      if (lockLicense) {
        licenseCandidates.push({ source: 'lockfile', expr: lockLicense });
      }
      if (archiveManifest) {
        const archiveLicense = extractLicenseField(archiveManifest);
        licenseCandidates.push({ source: 'archive package.json', expr: archiveLicense });
      } else if (!isNodeModulesEntry) {
        if (!isSafeRelativeLockPath(lockDir, pkgKey)) {
          failures.push(
            `[npm] ${relPath}: local package entry "${pkgKey}" has unsafe path`
          );
          checkedPackages += 1;
          continue;
        }
        const installedManifest = path.join(lockDir, pkgKey, 'package.json');
        if (!fs.existsSync(installedManifest)) {
          failures.push(
            `[npm] ${relPath}: local package entry "${pkgKey}" is missing on-disk package.json`
          );
          checkedPackages += 1;
          continue;
        }
        try {
          const installedReal = fs.realpathSync(installedManifest);
          if (!isInsideDir(lockDirReal, installedReal)) {
            failures.push(
              `[npm] ${relPath}: local package entry "${pkgKey}" package.json escapes lockfile root`
            );
            checkedPackages += 1;
            continue;
          }
          const installedPkg = JSON.parse(fs.readFileSync(installedReal, 'utf8'));
          licenseCandidates.push({
            source: 'on-disk package.json',
            expr: extractLicenseField(installedPkg),
          });
        } catch (err) {
          failures.push(
            `[npm] ${relPath}: failed to inspect on-disk package.json for "${pkgKey}": ${err.message}`
          );
          checkedPackages += 1;
          continue;
        }
      } else if (isSafeRelativeLockPath(lockDir, pkgKey)) {
        const installedManifest = path.join(lockDir, pkgKey, 'package.json');
        if (fs.existsSync(installedManifest)) {
          try {
            const installedReal = fs.realpathSync(installedManifest);
            if (isInsideDir(lockDirReal, installedReal)) {
              const installedPkg = JSON.parse(fs.readFileSync(installedReal, 'utf8'));
              const diskLicense = extractLicenseField(installedPkg);
              if (diskLicense || !lockLicense) {
                licenseCandidates.push({ source: 'on-disk package.json', expr: diskLicense });
              }
            }
          } catch {
            if (!lockLicense) {
              licenseCandidates.push({ source: 'on-disk package.json', expr: null });
            }
          }
        }
      }

      if (licenseCandidates.length === 0) {
        licenseCandidates.push({ source: 'lockfile', expr: null });
      }

      checkedPackages += 1;
      for (const candidate of licenseCandidates) {
        const verdict = evaluateSpdxExpression(candidate.expr, allowedSet);
        if (!verdict.ok) {
          failures.push(
            `[npm] ${relPath}: package ${exactKey} (${pkgKey}, ${candidate.source}) failed license policy: ${verdict.reason}`
          );
        }
      }
    }
  }

  return { lockfileCount: lockfiles.length, checkedPackages, privateWorkspacePackages };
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
    listRustWorkspaceRootsViaCargo(root);
    return;
  }

  if (!fs.existsSync(policyPath)) {
    console.error(`ERROR [license-check]: policy file does not exist: ${policyPath}`);
    process.exit(2);
  }

  const policy = JSON.parse(fs.readFileSync(policyPath, 'utf8'));
  const allowedSet = new Set(policy.allowedSpdx || []);
  const disallowShrinkwrap = policy.disallowShrinkwrap !== false;
  const privateWorkspacesPolicy = isPlainObject(policy.privateWorkspaces)
    ? policy.privateWorkspaces
    : { allowUnlicensed: true };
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
  const npmStats = checkNpmWorkspaces(
    root,
    allowedSet,
    packageOverrides,
    privateWorkspacesPolicy,
    disallowShrinkwrap,
    failures
  );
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
    `PASS [license-check]: npm_lockfiles=${npmStats.lockfileCount} npm_packages=${npmStats.checkedPackages} private_workspaces=${npmStats.privateWorkspacePackages} spdx_headers=${spdxStats.headersChecked} eval_files=${evalStats.evalFilesChecked}`
  );
}

main();
