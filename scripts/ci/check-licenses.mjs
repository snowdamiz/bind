#!/usr/bin/env node
// Bind CI license policy checker (T0.1.7, section 17, risk B9).
// Zero runtime dependencies; runs on Node 20+.
//
// Enforces:
//   1. Every JS/TS package.json with dependencies (including peerDependencies) has a
//      committed, up-to-date package-lock.json validated via script-disabled, offline
//      no-side-effect `npm ci --dry-run`.
//   2. Every resolved external dependency in every package-lock.json satisfies the SPDX
//      allowlist (or explicit own-property packageOverrides), with a distinct policy for
//      verified private internal npm workspace packages and validated `link: true` entries.
//   3. Every Bind-owned file with an SPDX-License-Identifier header uses an allowed license.
//   4. No prohibited non-commercial or non-permissive dataset/corpus/source is stored in evals/
//      (while permitting score-only evidence from in-place-measured copyleft repos per section 17).
//
// Also supports `--list-rust-roots` by delegating to the shared authoritative Cargo
// workspace resolver (`scripts/ci/cargo-workspaces.sh`).

import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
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
const NPM_DEP_SECTIONS = [
  'dependencies',
  'devDependencies',
  'optionalDependencies',
  'peerDependencies',
];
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

function manifestNeedsLockfile(manifest) {
  return (
    hasObjectEntries(manifest.dependencies) ||
    hasObjectEntries(manifest.devDependencies) ||
    hasObjectEntries(manifest.optionalDependencies) ||
    hasObjectEntries(manifest.peerDependencies)
  );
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

function isInsideDir(parentDir, targetPath) {
  const rel = path.relative(parentDir, targetPath);
  return rel !== '' && !rel.startsWith('..') && !path.isAbsolute(rel);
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

function workspaceGlobToRegExp(rawPattern) {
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

function isDeclaredWorkspaceMember(pkgKey, workspacePatterns) {
  if (!workspacePatterns || workspacePatterns.length === 0) {
    return false;
  }
  const normDir = normalizeRelPosix(pkgKey);
  if (!normDir) {
    return false;
  }
  let matched = false;
  for (const rawPattern of workspacePatterns) {
    const trimmed = rawPattern.trim();
    if (!trimmed) {
      continue;
    }
    const negated = trimmed.startsWith('!');
    const pattern = negated ? trimmed.slice(1) : trimmed;
    if (!pattern) {
      continue;
    }
    if (workspaceGlobToRegExp(pattern).test(normDir)) {
      matched = !negated;
    }
  }
  return matched;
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

function validateRemovedLockDeps(manifest, relPath, pkgRelDir, lockRecord, failures) {
  const lockPackages = lockRecord.lock.packages;
  const lockPkg = Object.hasOwn(lockPackages, pkgRelDir) ? lockPackages[pkgRelDir] : null;
  if (!isPlainObject(lockPkg)) {
    return;
  }

  // `npm ci --dry-run` validates that idealTree is satisfied by the lockfile, but allows
  // stale entries removed from package.json to linger in packages[pkgRelDir]. Reject those
  // without breaking valid duplicate dependencies/optionalDependencies (where npm omits the
  // optional entry from lockPkg.dependencies and keeps it in lockPkg.optionalDependencies).
  for (const section of NPM_DEP_SECTIONS) {
    const manifestDeps = isPlainObject(manifest[section]) ? manifest[section] : {};
    const lockDeps = isPlainObject(lockPkg[section]) ? lockPkg[section] : {};
    for (const depName of Object.keys(lockDeps)) {
      if (!Object.hasOwn(manifestDeps, depName)) {
        failures.push(
          `[npm] ${lockRecord.relPath} still records ${section}.${depName} not declared in ${relPath} (stale lockfile)`
        );
      }
    }
  }
}

function resolvePrivateWorkspaceManifest(lockDir, lockDirReal, pkgKey, pkgInfo, workspacePatterns) {
  if (pkgKey.startsWith('node_modules/') || pkgKey.includes('/node_modules/')) {
    return null;
  }
  if (!isSafeRelativeLockPath(lockDir, pkgKey)) {
    return null;
  }
  if (typeof pkgInfo.resolved === 'string' || typeof pkgInfo.integrity === 'string') {
    return null;
  }
  if (!isDeclaredWorkspaceMember(pkgKey, workspacePatterns)) {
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

function checkNpmWorkspaces(rootDir, allowedSet, packageOverrides, privateWorkspacesPolicy, failures) {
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

    const needsLockfile = manifestNeedsLockfile(manifest);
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
        const pkgRelDir = normalizeRelPosix(path.relative(lockRecord.lockDir, pkgDir));
        if (pkgRelDir !== '' && needsLockfile && !Object.hasOwn(lockRecord.lock.packages, pkgRelDir)) {
          failures.push(
            `[npm] ${relPath} is not covered by ${lockRecord.relPath} (missing packages["${pkgRelDir}"] entry)`
          );
          continue;
        }
        validateRemovedLockDeps(manifest, relPath, pkgRelDir, lockRecord, failures);
      }
    }
  }

  // Validate lockfiles with sibling package.json using npm's own lockfile validator
  // via script-disabled, offline, no-side-effect `npm ci --dry-run`.
  const locksToValidateWithNpm = [];
  for (const lockRecord of lockByPath.values()) {
    if (lockRecord.valid && manifestByDir.has(lockRecord.lockDir)) {
      locksToValidateWithNpm.push(lockRecord);
    }
  }

  if (locksToValidateWithNpm.length > 0) {
    const npmResolution = resolveNpmBin();
    if (!npmResolution.ok) {
      failures.push(`[npm] unable to validate package-lock.json: ${npmResolution.error}`);
    } else {
      for (const lockRecord of locksToValidateWithNpm) {
        validateLockfileWithNpm(lockRecord, npmResolution.bin, failures);
      }
    }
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
    const rootManifestRecord = manifestByDir.get(lockDir);
    const workspacePatterns = extractWorkspacePatterns(rootManifestRecord?.manifest);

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
        }
        continue;
      }

      // Distinct policy for verified private internal workspace packages vs external third-party packages.
      const privateWsManifest = resolvePrivateWorkspaceManifest(
        lockDir,
        lockDirReal,
        pkgKey,
        pkgInfo,
        workspacePatterns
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

      if (Object.hasOwn(packageOverrides, exactKey) || Object.hasOwn(packageOverrides, inferredName)) {
        checkedPackages += 1;
        continue;
      }

      let licenseExpr = extractLicenseField(pkgInfo);
      if (!licenseExpr && isSafeRelativeLockPath(lockDir, pkgKey)) {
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
