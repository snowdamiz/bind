#!/usr/bin/env node
// Track ownership, shared-file and Mesh architecture pull request gate for Bind.
// Enforces docs/plan/18-roadmap.md and docs/plan/21-task-breakdown.md (T0.1.6).

import { execFileSync } from "node:child_process";
import { readFileSync } from "node:fs";
import path from "node:path";
import { pathToFileURL } from "node:url";

export const SHARED_LABEL = "shared";

export const PR_EVENTS = new Set(["pull_request", "pull_request_target"]);

// Ordered most-specific first so migrations/clickhouse/ matches before migrations/.
const SCHEMA_DIRS = Object.freeze([
	{ prefix: "migrations/clickhouse/", schemaKind: "clickhouse" },
	{ prefix: "db/migrations/clickhouse/", schemaKind: "clickhouse" },
	{ prefix: "db/clickhouse/migrations/", schemaKind: "clickhouse" },
	{ prefix: "ddl/clickhouse/", schemaKind: "clickhouse" },
	{ prefix: "clickhouse/ddl/", schemaKind: "clickhouse" },
	{ prefix: "clickhouse/migrations/", schemaKind: "clickhouse" },
	{ prefix: "schema/clickhouse/", schemaKind: "clickhouse" },
	{ prefix: "ddl/", schemaKind: "clickhouse" },
	{ prefix: "migrations/postgres/", schemaKind: "postgres" },
	{ prefix: "db/migrations/postgres/", schemaKind: "postgres" },
	{ prefix: "db/postgres/migrations/", schemaKind: "postgres" },
	{ prefix: "schema/postgres/", schemaKind: "postgres" },
	{ prefix: "db/migrations/", schemaKind: "postgres" },
	{ prefix: "migrations/", schemaKind: "postgres" },
]);

const EXEMPT_EXACT_FILES = new Set([
	"AGENTS.md",
	"README.md",
	"LICENSE",
	".gitignore",
	".gitattributes",
	".editorconfig",
	"Makefile",
	"docs/plan.md",
	"lib/.gitkeep",
	"services/.gitkeep",
	"services/README.md",
]);

// Package names are explicit, not a neutral lib/ fallback. Include packages
// present in the historical implementation refs as well as the current tree.
const COMMERCIAL_LIB_PACKAGES = new Set(["oauth", "session", "magiclink", "projects"]);
const STRUCTURING_LIB_PACKAGES = new Set([
	"registry", "parser", "parser_sql", "matcher", "miner", "llm", "redact",
	"ingest", "ingestquota", "gatewaybatch", "segment", "objectstore", "streamdiscovery",
	"loadmeta", "loadplan", "loadrun", "loadwrite", "loadfinish", "loadjanitor",
	"github_app", "indexing",
]);

const COMMERCIAL_WEB_SEGMENTS = new Set([
	"accounts",
	"account",
	"auth",
	"session",
	"sessions",
	"billing",
	"stripe",
	"settings",
	"admin",
	"orgs",
	"org",
	"organizations",
	"organization",
	"teams",
	"team",
	"usage",
	"retention",
	"audit",
	"tokens",
	"token",
	"api_tokens",
	"api_token",
	"pricing",
	"checkout",
	"oauth",
	"magiclink",
	"magic_link",
	"login",
	"sign-in",
	"sign-out",
	"projects",
	"project",
	"environments",
	"environment",
	"ingest_keys",
	"ingest_key",
]);

const COMMERCIAL_API_SEGMENTS = new Set([
	"accounts",
	"account",
	"auth",
	"session",
	"sessions",
	"billing",
	"stripe",
	"settings",
	"admin",
	"orgs",
	"org",
	"organizations",
	"organization",
	"teams",
	"team",
	"usage",
	"retention",
	"audit",
	"tokens",
	"token",
	"api_tokens",
	"api_token",
	"pricing",
	"checkout",
	"projects",
	"project",
	"environments",
	"environment",
	"ingest_keys",
	"ingest_key",
	"oauth",
	"magiclink",
	"magic_link",
	"deletion",
	"onboarding",
	// Actual API test and fixture stems for E1.5 and T10.7.
	"mock_github",
	"verify_auth",
	"verify_github_browser",
	"verify_project_deletion",
]);

const STRUCTURING_API_SEGMENTS = new Set([
	"github", "github_app", "drift",
	"verify_github_connect", "verify_github_repositories", "verify_github_webhook",
]);

// These paths do not all live in a feature-named directory. Account UI
// belongs to commercial; the router, project layout/frame, common controls,
// styles, and other noncommercial app shell files belong to query-and-web.
const COMMERCIAL_WEB_PATHS = [
	["web/src/pages/", new Set(["confirm", "github-confirm", "home", "new"])],
	["web/src/shell/", new Set(["project-switcher", "team-switcher", "sign-out-button"])],
	["web/src/lib/", new Set(["last-project", "return-to"])],
	["web/src/api/", new Set(["onboarding"])],
	["web/src/onboarding/", new Set(["new-form"])],
	["web/e2e/", new Set(["sign-in", "github-sign-in", "project-switcher"])],
];

const COMMERCIAL_WORKER_SEGMENTS = new Set([
	"billing",
	"stripe",
	"usage",
	"metering",
	"retention",
	"deletion",
]);

const QUERY_WEB_WORKER_SEGMENTS = new Set([
	"dashboard",
	"dashboards",
	"alert",
	"alerts",
	"notification",
	"notifications",
	"notify",
]);

const TIMESTAMPED_PATTERNS = [
	// Canonical: 20261126193942_accounts.up.sql / .down.sql, standalone .sql or .mpl.
	/^(\d{4})(\d{2})(\d{2})(\d{2})(\d{2})(\d{2})[_-]([a-zA-Z0-9][a-zA-Z0-9._-]*)\.(?:(?:up\.|down\.)?sql|mpl)$/,
	// Separated date/time: 20261126_143000_slug.sql, 2026-11-26_14-30-00_slug.sql, 20261126T143000Z_slug.sql
	/^(\d{4})[-_]?(\d{2})[-_]?(\d{2})[T_-](\d{2})[-_]?(\d{2})[-_]?(\d{2})Z?[_-]([a-zA-Z0-9][a-zA-Z0-9._-]*)\.(?:(?:up\.|down\.)?sql|mpl)$/,
];

export function normalizePath(filePath) {
	let p = String(filePath ?? "").replace(/\\/g, "/");
	while (p.startsWith("./")) {
		p = p.slice(2);
	}
	while (p.startsWith("/")) {
		p = p.slice(1);
	}
	while (p.length > 1 && p.endsWith("/")) {
		p = p.slice(0, -1);
	}
	return p;
}

export function isTimestampedMigrationFilename(filename) {
	const base = path.posix.basename(normalizePath(filename));
	for (const pattern of TIMESTAMPED_PATTERNS) {
		const match = pattern.exec(base);
		if (!match) continue;
		const year = Number(match[1]);
		const month = Number(match[2]);
		const day = Number(match[3]);
		const hour = Number(match[4]);
		const minute = Number(match[5]);
		const second = Number(match[6]);

		if (year < 2000 || year > 2099) return false;
		if (month < 1 || month > 12) return false;
		if (day < 1 || day > 31) return false;
		if (hour < 0 || hour > 23) return false;
		if (minute < 0 || minute > 59) return false;
		if (second < 0 || second > 59) return false;

		const check = new Date(Date.UTC(year, month - 1, day, hour, minute, second));
		if (
			check.getUTCFullYear() !== year ||
			check.getUTCMonth() + 1 !== month ||
			check.getUTCDate() !== day ||
			check.getUTCHours() !== hour ||
			check.getUTCMinutes() !== minute ||
			check.getUTCSeconds() !== second
		) {
			return false;
		}
		return true;
	}
	return false;
}

function segmentStem(segment) {
	return segment.split(".")[0].toLowerCase();
}

function matchesSubpathKeyword(relativePath, containerPrefixes, keywordSet, matchPrefixedStems = false) {
	const wrappers = new Set(["src", "routes", "handlers", "tests", "test", "fixtures", "jobs", "features", "components"]);
	for (const prefix of containerPrefixes) {
		if (!relativePath.startsWith(prefix)) continue;
		const rest = relativePath.slice(prefix.length);
		if (!rest) continue;
		const segments = rest.split("/");
		// Leading implementation and test wrappers do not change ownership.
		// Stop at the first non-wrapper, rather than searching arbitrary deep
		// filenames under an unrelated feature.
		for (let i = 0; i < segments.length; i++) {
			const stem = segmentStem(segments[i]);
			if (keywordSet.has(stem) || (matchPrefixedStems && [...keywordSet].some(
				(keyword) => stem.startsWith(keyword + "_") || stem.startsWith(keyword + "-"),
			))) return true;
			if (i === segments.length - 1 || !wrappers.has(segments[i])) break;
		}
	}
	return false;
}

function matchesPackage(p, packages) {
	return p.startsWith("lib/") && packages.has(p.split("/")[1]);
}

function isProtectedReviewPath(p) {
	return p === "AGENTS.md" ||
		p.startsWith(".github/workflows/") ||
		p.startsWith(".github/actions/") ||
		p.startsWith("scripts/check-track-ownership") ||
		p.startsWith("scripts/ci/");
}

function classifyOwnership(p) {

	// 1. Shared lock: RawRecord definition
	if (p === "lib/record" || p.startsWith("lib/record/")) {
		return {
			kind: "shared-lock",
			track: null,
			reason: "RawRecord definition in lib/record/ requires the shared label",
		};
	}

	// 2. Schema directories (Postgres migrations and ClickHouse DDL)
	for (const dir of SCHEMA_DIRS) {
		if (p === dir.prefix.slice(0, -1) || p.startsWith(dir.prefix)) {
			return {
				kind: "schema-dir",
				track: null,
				schemaKind: dir.schemaKind,
				reason: `${dir.schemaKind} schema directory`,
			};
		}
	}

	// 3. Explicit repo-wide ownership exceptions (neutral)
	if (EXEMPT_EXACT_FILES.has(p) || (p.startsWith("LICENSE") && !p.includes("/"))) {
		return { kind: "exempt", track: null, reason: "repo-wide governance or root config" };
	}
	if (p.startsWith("docs/plan/") || p.startsWith("docs/gates/") || p.startsWith(".audit/")) {
		return { kind: "exempt", track: null, reason: "plan, audit, or gate report path" };
	}

	// 4. Mesh track (checked before general docs/ exemption for docs/mesh-pin.md)
	if (p === "vendor/mesh" || p.startsWith("vendor/mesh/") || p === ".gitmodules" || p === "docs/mesh-pin.md") {
		return { kind: "track", track: "mesh", reason: "Mesh submodule or pin documentation" };
	}

	// 5. Infrastructure track (checked before general docs/ exemption for docs/runbooks/)
	if (
		p.startsWith("infra/") ||
		p.startsWith("runbooks/") ||
		p.startsWith("docs/runbooks/") ||
		p.startsWith("monitoring/") ||
		p.startsWith("lib/health/") ||
		p.startsWith("lib/otlp_retry/") ||
		p.startsWith("services/health/") ||
		["scripts/migrate", "scripts/migrate.md", "scripts/dev-services", "scripts/smoke-storage"].includes(p)
	) {
		return { kind: "track", track: "infrastructure", reason: "infrastructure, runbooks, or monitoring" };
	}

	// 6. General docs/ outside track-owned doc paths
	if (p.startsWith("docs/")) {
		return { kind: "exempt", track: null, reason: "general documentation" };
	}

	// 7. Evaluation track (evals, benchmarks, CI gates)
	if (
		p.startsWith("evals/") ||
		p.startsWith("benchmarks/") ||
		p.startsWith("tests/") ||
		p.startsWith("db/tests/") ||
		p.startsWith(".github/workflows/") ||
		p.startsWith(".github/actions/") ||
		p.startsWith("scripts/ci/") ||
		p.startsWith("scripts/check-track-ownership") ||
		["scripts/build-mesh", "scripts/build-services", "services/smoke-health", ".gitleaks.toml", ".gitleaksignore", "deny.toml"].includes(p)
	) {
		return { kind: "track", track: "evaluation", reason: "evals, benchmarks, or CI gates" };
	}

	// 8. SDKs track (separate bind-oss repo, guarded if mirrored)
	if (p === "bind-oss" || p.startsWith("bind-oss/")) {
		return { kind: "track", track: "sdks", reason: "bind-oss SDKs, CLI, spec, and runtimes" };
	}

	// 9. Message templates (Sol, separate track from Mesh senders)
	if (p.startsWith("templates/")) {
		return { kind: "track", track: "templates", reason: "email and Slack message templates" };
	}

	// 10. Commercial subpaths inside web/, services/api/, and services/worker/
	if (
		matchesPackage(p, COMMERCIAL_LIB_PACKAGES) ||
		COMMERCIAL_WEB_PATHS.some(([prefix, stems]) => matchesSubpathKeyword(p, [prefix], stems)) ||
		matchesSubpathKeyword(
			p,
			[
				"web/",
				"web/src/",
				"web/src/api/",
				"web/src/pages/",
				"web/src/routes/",
				"web/src/views/",
				"web/src/features/",
				"web/src/components/",
				"web/tests/",
				"web/e2e/",
			],
			COMMERCIAL_WEB_SEGMENTS,
			true,
		) ||
		matchesSubpathKeyword(
			p,
			[
				"services/api/",
				"services/api/src/",
				"services/api/routes/",
				"services/api/src/routes/",
				"services/api/handlers/",
				"services/api/src/handlers/",
				"services/api/tests/",
			],
			COMMERCIAL_API_SEGMENTS,
			true,
		) ||
		matchesSubpathKeyword(
			p,
			[
				"services/worker/",
				"services/worker/src/",
				"services/worker/jobs/",
				"services/worker/src/jobs/",
				"services/worker/tests/",
			],
			COMMERCIAL_WORKER_SEGMENTS,
			true,
		)
	) {
		return { kind: "track", track: "commercial", reason: "commercial accounts, billing, settings, or admin" };
	}

	// 11. Structuring API carve-out: GitHub App (P3) and drift (P9),
	// not GitHub OAuth sign-in (auth_github, commercial).
	if (matchesSubpathKeyword(
		p,
		["services/api/", "services/api/src/", "services/api/routes/", "services/api/src/routes/",
			"services/api/handlers/", "services/api/src/handlers/", "services/api/tests/"],
		STRUCTURING_API_SEGMENTS,
		true,
	)) {
		return { kind: "track", track: "structuring", reason: "GitHub App and drift API" };
	}

	// 12. Query and web track
	if (
		p.startsWith("lib/query/") ||
		p.startsWith("web/") ||
		p.startsWith("services/api/") ||
		matchesSubpathKeyword(
			p,
			[
				"services/worker/",
				"services/worker/src/",
				"services/worker/jobs/",
				"services/worker/src/jobs/",
				"services/worker/tests/",
			],
			QUERY_WEB_WORKER_SEGMENTS,
			true,
		)
	) {
		return { kind: "track", track: "query-and-web", reason: "query, web, api, or dashboard/alert jobs" };
	}

	// 13. Structuring track (includes P1 ingest backend and all server parser runtimes)
	if (
		p.startsWith("services/loader/") ||
		p.startsWith("services/gateway/") ||
		matchesPackage(p, STRUCTURING_LIB_PACKAGES) ||
		p.startsWith("services/worker/")
	) {
		return { kind: "track", track: "structuring", reason: "structuring, ingest, parser, or indexing worker" };
	}

	return { kind: "unowned", track: null, reason: "unclassified repo path" };
}

// D21: architecture restrictions are independent of the shared-label policy.
// This is a path gate, not a content scanner. Review must also catch proxies
// embedded in generically named deployment/configuration files.
function forbiddenImplementationReason(p, ownership) {
	if (p === "native" || p.startsWith("native/")) {
		return "D21 forbids Bind's native/ directory; add the capability upstream in mesh-lang";
	}
	// Upstream Mesh may use native libraries. Docs, runbooks, audit research
	// and historical gate reports may discuss rejected implementations.
	if (
		ownership.track === "mesh" ||
		ownership.kind === "exempt" ||
		p.startsWith("runbooks/") ||
		p.startsWith("docs/") ||
		/\.(?:md|mdx|rst|adoc)$/i.test(p)
	) {
		return null;
	}
	const proxyImplementationArea =
		/^(?:infra|services|lib|evals\/gates|scripts|monitoring|\.github)\//.test(p) ||
		!p.includes("/") ||
		p.startsWith("envoy/");
	if (proxyImplementationArea && p.split("/").some((segment) => /(?:^|[._-])envoy(?:$|[._-])/i.test(segment))) {
		return "D21 forbids Envoy in Bind; TLS and HTTP server capabilities belong in Mesh";
	}
	return null;
}

export function classifyPath(rawPath) {
	const p = normalizePath(rawPath);
	const ownership = classifyOwnership(p);
	const reason = forbiddenImplementationReason(p, ownership);
	return reason ? { kind: "forbidden", track: ownership.track, reason } : ownership;
}

export function normalizeLabels(labels) {
	if (!Array.isArray(labels)) return [];
	const out = [];
	for (const entry of labels) {
		const raw = typeof entry === "string" ? entry : entry && typeof entry.name === "string" ? entry.name : null;
		if (raw !== null && raw !== "") out.push(raw);
	}
	return out;
}

export function hasSharedLabel(labels) {
	return normalizeLabels(labels).includes(SHARED_LABEL);
}

export function parseNameStatusZ(output) {
	const text = Buffer.isBuffer(output) ? output.toString("utf8") : String(output ?? "");
	if (!text) return [];
	const tokens = text.split("\0");
	if (tokens.length > 0 && tokens[tokens.length - 1] === "") {
		tokens.pop();
	}

	const changes = [];
	let i = 0;
	while (i < tokens.length) {
		const rawStatus = tokens[i++];
		if (!rawStatus) continue;
		const status = rawStatus[0].toUpperCase();
		if (status === "R" || status === "C") {
			const oldPath = tokens[i++];
			const newPath = tokens[i++];
			if (oldPath !== undefined && newPath !== undefined) {
				changes.push({ status, rawStatus, oldPath: normalizePath(oldPath), path: normalizePath(newPath) });
			}
		} else {
			const filePath = tokens[i++];
			if (filePath !== undefined) {
				changes.push({ status, rawStatus, path: normalizePath(filePath) });
			}
		}
	}
	return changes;
}

export function evaluatePullRequest({ changes = [], labels = [], eventName = "pull_request" }) {
	const normalizedLabels = normalizeLabels(labels);
	const sharedPresent = hasSharedLabel(normalizedLabels);

	if (eventName && !PR_EVENTS.has(eventName)) {
		return {
			applicable: false,
			ok: true,
			eventName,
			hasSharedLabel: sharedPresent,
			labels: normalizedLabels,
			tracks: [],
			trackFiles: {},
			sharedLockFiles: [],
			timestampedMigrations: [],
			exemptFiles: [],
			unownedFiles: [],
			forbiddenFiles: [],
			reasons: [],
			notes: [`Track ownership PR gate is not applicable to event "${eventName}".`],
		};
	}

	const trackFileSets = new Map();
	const sharedLockFiles = [];
	const timestampedMigrations = [];
	const exemptFiles = [];
	const unownedFiles = [];
	const forbiddenFiles = [];
	const protectedReviewFiles = new Set();

	const addTrackFile = (track, filePath) => {
		if (!trackFileSets.has(track)) {
			trackFileSets.set(track, new Set());
		}
		trackFileSets.get(track).add(filePath);
	};

	const inspectEntry = (filePath, effectiveStatus, removing = false) => {
		if (isProtectedReviewPath(filePath)) protectedReviewFiles.add(filePath);
		const info = classifyPath(filePath);

		if (info.kind === "forbidden") {
			// Removing or renaming away a stale path is allowed, not recreating
			// or modifying it. Its ordinary track still counts if it has one.
			if (info.track) addTrackFile(info.track, filePath);
			if (!removing) {
				forbiddenFiles.push({ path: filePath, status: effectiveStatus, reason: info.reason });
			}
			return;
		}

		if (info.kind === "shared-lock") {
			sharedLockFiles.push({
				path: filePath,
				status: effectiveStatus,
				reason: info.reason,
			});
			return;
		}

		if (info.kind === "schema-dir") {
			if (effectiveStatus === "A" && isTimestampedMigrationFilename(filePath)) {
				timestampedMigrations.push({
					path: filePath,
					status: effectiveStatus,
					schemaKind: info.schemaKind,
				});
			} else if (effectiveStatus !== "A") {
				sharedLockFiles.push({
					path: filePath,
					status: effectiveStatus,
					reason: `Existing ${info.schemaKind} schema/migration file was modified, renamed, or deleted (${effectiveStatus}); requires the "${SHARED_LABEL}" label`,
				});
			} else {
				sharedLockFiles.push({
					path: filePath,
					status: effectiveStatus,
					reason: `New file in ${info.schemaKind} schema directory is not timestamped (expected YYYYMMDDHHMMSS_<slug> with .up.sql, .down.sql, .sql or .mpl); requires the "${SHARED_LABEL}" label`,
				});
			}
			return;
		}

		if (info.kind === "track") {
			addTrackFile(info.track, filePath);
			return;
		}

		if (info.kind === "exempt") {
			exemptFiles.push({ path: filePath, reason: info.reason });
			return;
		}

		unownedFiles.push(filePath);
	};

	for (const change of changes) {
		const status = String(change.status ?? "M")[0].toUpperCase();
		const targetPath = normalizePath(change.path);
		if (!targetPath) continue;

		if (status === "R") {
			if (change.oldPath) {
				inspectEntry(normalizePath(change.oldPath), "R", true);
			}
			// A rename removes the source and adds a new destination. Existing
			// schema files remain locked by the source; a new timestamped SQL
			// destination from outside the schema does not alter an old file.
			inspectEntry(targetPath, "A");
		} else if (status === "C") {
			// Copy leaves oldPath untouched and creates targetPath as a new file.
			inspectEntry(targetPath, "A");
		} else {
			inspectEntry(targetPath, status, status === "D");
		}
	}

	const tracks = Array.from(trackFileSets.keys()).sort();
	const trackFiles = {};
	for (const track of tracks) {
		trackFiles[track] = Array.from(trackFileSets.get(track)).sort();
	}

	const crossesTracks = tracks.length > 1;
	const hasSharedLock = sharedLockFiles.length > 0;
	const needsShared = crossesTracks || hasSharedLock;

	const reasons = [];
	const notes = [];

	for (const item of forbiddenFiles) {
		reasons.push(`${item.path} [${item.status}]: ${item.reason}. The "${SHARED_LABEL}" label cannot override D21.`);
	}
	for (const filePath of new Set(unownedFiles)) {
		reasons.push(`${filePath}: unclassified repo path; assign an owner in AGENTS.md and the checker before merging. "${SHARED_LABEL}" does not assign ownership.`);
	}
	if (protectedReviewFiles.size > 0) {
		notes.push(`Protected governance/CI paths changed (${[...protectedReviewFiles].sort().join(", ")}): independent Sol review and founder approval are required; a passing candidate-controlled check is not approval.`);
	}

	if (timestampedMigrations.length > 0) {
		notes.push(
			`Exempted ${timestampedMigrations.length} new timestamped migration/DDL file(s): ${timestampedMigrations.map((m) => m.path).join(", ")}`,
		);
	}
	if (exemptFiles.length > 0) {
		notes.push(
			`Exempted ${exemptFiles.length} ownership-exception file(s): ${exemptFiles.map((e) => e.path).join(", ")}`,
		);
	}

	if (needsShared && !sharedPresent) {
		if (crossesTracks) {
			const detail = tracks.map((t) => `${t} (${trackFiles[t].join(", ")})`).join("; ");
			reasons.push(
				`Pull request edits ${tracks.length} tracks without the "${SHARED_LABEL}" label: ${detail}.`,
			);
		}
		for (const item of sharedLockFiles) {
			reasons.push(`${item.path} [${item.status}]: ${item.reason}.`);
		}
		notes.push(
			`Split the PR along track boundaries, use a new timestamped migration file for additive schema changes, or add the "${SHARED_LABEL}" label to rerun this check.`,
		);
	} else if (needsShared && sharedPresent) {
		if (crossesTracks) {
			notes.push(`Cross-track change (${tracks.join(", ")}) permitted by the "${SHARED_LABEL}" label.`);
		}
		if (hasSharedLock) {
			notes.push(
				`Shared-lock path change (${sharedLockFiles.map((f) => f.path).join(", ")}) permitted by the "${SHARED_LABEL}" label.`,
			);
		}
	} else if (sharedPresent) {
		notes.push(
			`Label "${SHARED_LABEL}" is present, though no cross-track or shared-lock edits were detected.`,
		);
	}

	return {
		applicable: true,
		ok: reasons.length === 0,
		eventName,
		hasSharedLabel: sharedPresent,
		labels: normalizedLabels,
		tracks,
		trackFiles,
		sharedLockFiles,
		timestampedMigrations,
		exemptFiles,
		unownedFiles,
		forbiddenFiles,
		reasons,
		notes,
	};
}

function runGit(args, cwd) {
	return execFileSync("git", args, {
		cwd,
		encoding: "utf8",
		stdio: ["ignore", "pipe", "pipe"],
	});
}

function gitRefExists(ref, cwd) {
	try {
		execFileSync("git", ["rev-parse", "--verify", "--quiet", ref], {
			cwd,
			stdio: "ignore",
		});
		return true;
	} catch {
		return false;
	}
}

export function getGitDiffChanges({ base, head, twoDot = false, cwd = process.cwd() }) {
	const rangeArgs = twoDot ? [base, head] : [`${base}...${head}`];
	const output = runGit(["diff", "--name-status", "-M", "-z", ...rangeArgs], cwd);
	return parseNameStatusZ(output);
}

function parseArgs(argv) {
	const opts = {
		eventPath: null,
		eventName: process.env.GITHUB_EVENT_NAME || "pull_request",
		eventNameExplicit: false,
		base: null,
		head: null,
		twoDot: false,
		labels: null,
		filesJson: null,
		cwd: process.cwd(),
		json: false,
	};

	for (let i = 0; i < argv.length; i++) {
		const arg = argv[i];
		if (arg === "--event-path") {
			opts.eventPath = argv[++i];
		} else if (arg === "--event-name") {
			opts.eventName = argv[++i];
			opts.eventNameExplicit = true;
		} else if (arg === "--base") {
			opts.base = argv[++i];
		} else if (arg === "--head") {
			opts.head = argv[++i];
		} else if (arg === "--two-dot") {
			opts.twoDot = true;
		} else if (arg === "--labels") {
			const val = argv[++i] ?? "";
			opts.labels = val
				.split(",")
				.filter(Boolean);
		} else if (arg === "--files-json") {
			opts.filesJson = argv[++i];
		} else if (arg === "--cwd") {
			opts.cwd = argv[++i];
		} else if (arg === "--json") {
			opts.json = true;
		} else if (arg === "--help" || arg === "-h") {
			console.log(
				[
					"Usage: node scripts/check-track-ownership.mjs [options]",
					"  --base <ref>          Base git ref (default: from PR merge commit or event)",
					"  --head <ref>          Head git ref (default: HEAD or event head SHA)",
					"  --two-dot             Use two-dot git diff (<base> <head>)",
					"  --labels <csv>        Comma-separated PR labels",
					"  --event-path <path>   GitHub Actions event payload JSON path",
					"  --event-name <name>   GitHub Actions event name (default: GITHUB_EVENT_NAME or pull_request)",
					"  --files-json <path>   JSON file containing [{ status, path, oldPath? }]",
					"  --cwd <dir>           Git repository working directory",
					"  --json                Print JSON evaluation result",
				].join("\n"),
			);
			process.exit(0);
		} else {
			throw new Error(`Unknown argument: ${arg}`);
		}
	}
	return opts;
}

function formatHumanReport(result) {
	const lines = [];
	if (!result.applicable) {
		lines.push(`SKIP: ${result.notes[0]}`);
		return lines.join("\n");
	}
	lines.push(`Track ownership check: ${result.ok ? "PASS" : "FAIL"}`);
	lines.push(`  Event: ${result.eventName}`);
	lines.push(`  Labels: ${result.labels.length ? result.labels.join(", ") : "(none)"}`);
	lines.push(`  Tracks touched (${result.tracks.length}): ${result.tracks.length ? result.tracks.join(", ") : "(none)"}`);
	for (const track of result.tracks) {
		lines.push(`    - ${track}: ${result.trackFiles[track].join(", ")}`);
	}
	if (result.timestampedMigrations.length > 0) {
		lines.push(
			`  Timestamped migrations (exempt): ${result.timestampedMigrations.map((m) => m.path).join(", ")}`,
		);
	}
	if (result.sharedLockFiles.length > 0) {
		lines.push(`  Shared-lock files: ${result.sharedLockFiles.map((f) => `${f.path} [${f.status}]`).join(", ")}`);
	}
	if (result.exemptFiles.length > 0) {
		lines.push(`  Ownership exceptions: ${result.exemptFiles.map((e) => e.path).join(", ")}`);
	}
	if (result.unownedFiles.length > 0) {
		lines.push(`  Unowned files (must be assigned): ${result.unownedFiles.join(", ")}`);
	}
	if (result.forbiddenFiles.length > 0) {
		lines.push(`  Forbidden implementation paths: ${result.forbiddenFiles.map((f) => `${f.path} [${f.status}]`).join(", ")}`);
	}
	for (const note of result.notes) {
		lines.push(`  Note: ${note}`);
	}
	for (const reason of result.reasons) {
		lines.push(`  ERROR: ${reason}`);
	}
	return lines.join("\n");
}

export function runCli(argv = process.argv.slice(2)) {
	const opts = parseArgs(argv);

	let eventPayload = null;
	if (opts.eventPath) {
		eventPayload = JSON.parse(readFileSync(opts.eventPath, "utf8"));
	}

	const labels =
		opts.labels !== null
			? opts.labels
			: eventPayload?.pull_request?.labels
				? eventPayload.pull_request.labels
				: [];

	const effectiveEventName =
		opts.eventNameExplicit || (!opts.base && !opts.filesJson) ? opts.eventName : "pull_request";

	// If invoked for a non-PR GitHub event without explicit diff/file overrides, skip cleanly.
	if (!PR_EVENTS.has(effectiveEventName) && !opts.filesJson && !opts.base) {
		const skipped = evaluatePullRequest({ changes: [], labels, eventName: effectiveEventName });
		console.log(opts.json ? JSON.stringify(skipped, null, 2) : formatHumanReport(skipped));
		return 0;
	}

	let changes;
	if (opts.filesJson) {
		changes = JSON.parse(readFileSync(opts.filesJson, "utf8"));
	} else if (opts.base) {
		changes = getGitDiffChanges({
			base: opts.base,
			head: opts.head || "HEAD",
			twoDot: opts.twoDot,
			cwd: opts.cwd,
		});
	} else if (eventPayload?.pull_request) {
		// On GitHub pull_request runs, actions/checkout checks out the PR merge commit
		// whose parents are HEAD^1 (base) and HEAD^2 (PR head).
		if (gitRefExists("HEAD^2", opts.cwd)) {
			changes = getGitDiffChanges({
				base: "HEAD^1",
				head: "HEAD",
				twoDot: true,
				cwd: opts.cwd,
			});
		} else if (eventPayload.pull_request.base?.sha && eventPayload.pull_request.head?.sha) {
			changes = getGitDiffChanges({
				base: eventPayload.pull_request.base.sha,
				head: eventPayload.pull_request.head.sha,
				twoDot: false,
				cwd: opts.cwd,
			});
		} else {
			throw new Error("Could not determine diff base/head from git HEAD or pull_request event payload.");
		}
	} else {
		throw new Error("Specify --base <ref>, --files-json <path>, or --event-path <path>.");
	}

	const result = evaluatePullRequest({
		changes,
		labels,
		eventName: effectiveEventName,
	});

	console.log(opts.json ? JSON.stringify(result, null, 2) : formatHumanReport(result));
	return result.ok ? 0 : 1;
}

if (process.argv[1] && import.meta.url === pathToFileURL(path.resolve(process.argv[1])).href) {
	try {
		process.exitCode = runCli(process.argv.slice(2));
	} catch (err) {
		console.error(`Track ownership check error: ${err instanceof Error ? err.message : String(err)}`);
		process.exitCode = 2;
	}
}
