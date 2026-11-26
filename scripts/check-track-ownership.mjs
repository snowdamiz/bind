#!/usr/bin/env node
// Track ownership and shared-file pull request gate for Bind.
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
]);

const COMMERCIAL_WEB_SEGMENTS = new Set([
	"accounts",
	"account",
	"auth",
	"billing",
	"settings",
	"admin",
	"orgs",
	"organizations",
	"teams",
	"team",
	"usage",
	"retention",
	"pricing",
	"checkout",
]);

const COMMERCIAL_API_SEGMENTS = new Set([
	"accounts",
	"account",
	"auth",
	"sessions",
	"billing",
	"stripe",
	"settings",
	"admin",
	"orgs",
	"organizations",
	"teams",
	"team",
	"usage",
	"retention",
	"audit",
	"tokens",
	"api_tokens",
]);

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
	// Canonical: 20261126143000_create_events.sql or .mpl
	/^(\d{4})(\d{2})(\d{2})(\d{2})(\d{2})(\d{2})[_-]([a-zA-Z0-9][a-zA-Z0-9._-]*)\.(sql|mpl)$/,
	// Separated date/time: 20261126_143000_slug.sql, 2026-11-26_14-30-00_slug.sql, 20261126T143000Z_slug.sql
	/^(\d{4})[-_]?(\d{2})[-_]?(\d{2})[T_-](\d{2})[-_]?(\d{2})[-_]?(\d{2})Z?[_-]([a-zA-Z0-9][a-zA-Z0-9._-]*)\.(sql|mpl)$/,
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

function matchesSubpathKeyword(relativePath, containerPrefixes, keywordSet) {
	for (const prefix of containerPrefixes) {
		if (!relativePath.startsWith(prefix)) continue;
		const rest = relativePath.slice(prefix.length);
		if (!rest) continue;
		const firstSegment = rest.split("/")[0];
		if (keywordSet.has(segmentStem(firstSegment))) {
			return true;
		}
	}
	return false;
}

export function classifyPath(rawPath) {
	const p = normalizePath(rawPath);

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
	if (EXEMPT_EXACT_FILES.has(p) || p.startsWith("LICENSE.")) {
		return { kind: "exempt", track: null, reason: "repo-wide governance or root config" };
	}
	if (p.startsWith("docs/plan/") || p.startsWith("docs/gates/") || p.startsWith(".audit/")) {
		return { kind: "exempt", track: null, reason: "plan, audit, or gate report path" };
	}

	// 4. Mesh track (checked before general docs/ exemption for docs/mesh-pin.md)
	if (p === "vendor/mesh" || p.startsWith("vendor/mesh/") || p === "docs/mesh-pin.md") {
		return { kind: "track", track: "mesh", reason: "Mesh submodule or pin documentation" };
	}

	// 5. Infrastructure track (checked before general docs/ exemption for docs/runbooks/)
	if (
		p.startsWith("infra/") ||
		p.startsWith("runbooks/") ||
		p.startsWith("docs/runbooks/") ||
		p.startsWith("monitoring/")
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
		p.startsWith(".github/workflows/") ||
		p.startsWith(".github/actions/") ||
		p.startsWith("scripts/ci/") ||
		p.startsWith("scripts/check-track-ownership")
	) {
		return { kind: "track", track: "evaluation", reason: "evals, benchmarks, or CI gates" };
	}

	// 8. SDKs track (separate bind-oss repo, guarded if mirrored)
	if (p === "bind-oss" || p.startsWith("bind-oss/")) {
		return { kind: "track", track: "sdks", reason: "bind-oss SDKs, CLI, spec, and runtimes" };
	}

	// 9. Message templates (Gemini boundary, separate from Mesh senders)
	if (p.startsWith("templates/")) {
		return { kind: "track", track: "templates", reason: "email and Slack message templates" };
	}

	// 10. Commercial subpaths inside web/, services/api/, and services/worker/
	if (
		matchesSubpathKeyword(
			p,
			[
				"web/",
				"web/src/",
				"web/src/pages/",
				"web/src/routes/",
				"web/src/views/",
				"web/src/features/",
				"web/src/components/",
				"web/tests/",
			],
			COMMERCIAL_WEB_SEGMENTS,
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
		)
	) {
		return { kind: "track", track: "commercial", reason: "commercial accounts, billing, settings, or admin" };
	}

	// 11. Query and web track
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
		)
	) {
		return { kind: "track", track: "query-and-web", reason: "query, web, api, or dashboard/alert jobs" };
	}

	// 12. Structuring track (includes P1 ingest backend and native crates)
	if (
		p.startsWith("services/loader/") ||
		p.startsWith("services/gateway/") ||
		p.startsWith("lib/registry/") ||
		p.startsWith("lib/llm/") ||
		p.startsWith("lib/redact/") ||
		p.startsWith("native/") ||
		p.startsWith("services/worker/")
	) {
		return { kind: "track", track: "structuring", reason: "structuring, ingest, native, or indexing worker" };
	}

	return { kind: "unowned", track: null, reason: "unclassified repo path" };
}

export function normalizeLabels(labels) {
	if (!Array.isArray(labels)) return [];
	const out = [];
	for (const entry of labels) {
		const raw = typeof entry === "string" ? entry : entry && typeof entry.name === "string" ? entry.name : null;
		if (raw !== null) {
			const trimmed = raw.trim();
			if (trimmed) out.push(trimmed);
		}
	}
	return out;
}

export function hasSharedLabel(labels) {
	return normalizeLabels(labels).some((label) => label.toLowerCase() === SHARED_LABEL);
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
			reasons: [],
			notes: [`Track ownership PR gate is not applicable to event "${eventName}".`],
		};
	}

	const trackFileSets = new Map();
	const sharedLockFiles = [];
	const timestampedMigrations = [];
	const exemptFiles = [];
	const unownedFiles = [];

	const addTrackFile = (track, filePath) => {
		if (!trackFileSets.has(track)) {
			trackFileSets.set(track, new Set());
		}
		trackFileSets.get(track).add(filePath);
	};

	const inspectEntry = (filePath, effectiveStatus) => {
		const info = classifyPath(filePath);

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
					reason: `New file in ${info.schemaKind} schema directory is not timestamped (expected YYYYMMDDHHMMSS_<slug>.sql|.mpl); requires the "${SHARED_LABEL}" label`,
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
				inspectEntry(normalizePath(change.oldPath), "R");
			}
			inspectEntry(targetPath, "R");
		} else if (status === "C") {
			// Copy leaves oldPath untouched and creates targetPath as a new file.
			inspectEntry(targetPath, "A");
		} else {
			inspectEntry(targetPath, status);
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
				.map((s) => s.trim())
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
		lines.push(`  Unowned files (neutral): ${result.unownedFiles.join(", ")}`);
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
