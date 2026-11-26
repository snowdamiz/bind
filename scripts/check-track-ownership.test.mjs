import assert from "node:assert/strict";
import { execFileSync, spawnSync } from "node:child_process";
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import os from "node:os";
import path from "node:path";
import { describe, it } from "node:test";
import { fileURLToPath } from "node:url";

import {
	classifyPath,
	evaluatePullRequest,
	hasSharedLabel,
	isTimestampedMigrationFilename,
	parseNameStatusZ,
} from "./check-track-ownership.mjs";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const REPO_ROOT = path.resolve(__dirname, "..");
const SCRIPT_PATH = path.join(__dirname, "check-track-ownership.mjs");
const WORKFLOW_PATH = path.join(REPO_ROOT, ".github/workflows/track-ownership.yml");

describe("isTimestampedMigrationFilename", () => {
	it("accepts canonical and separated UTC timestamped migration names", () => {
		const valid = [
			"20261126143000_create_events.sql",
			"20261126143000_create_users.mpl",
			"20261126143000_create_users.up.sql",
			"20261126-143000-add-index.sql",
			"20261126_143000_add_index.sql",
			"2026-11-26_14-30-00_create_logs.sql",
			"20261126T143000Z_create_logs.sql",
			"migrations/postgres/20261126000000_init.sql",
		];
		for (const name of valid) {
			assert.equal(isTimestampedMigrationFilename(name), true, `expected valid: ${name}`);
		}
	});

	it("rejects sequential, non-timestamped, invalid-date, and wrong-extension names", () => {
		const invalid = [
			"001_init.sql",
			"1_create_logs.sql",
			"schema.sql",
			"20261126_date_only.sql",
			"20260230120000_invalid_feb30.sql",
			"20261301120000_invalid_month.sql",
			"20261126250000_invalid_hour.sql",
			"19991231235959_too_old.sql",
			"20261126143000_.sql",
			"20261126143000_notes.md",
			"README.md",
		];
		for (const name of invalid) {
			assert.equal(isTimestampedMigrationFilename(name), false, `expected invalid: ${name}`);
		}
	});
});

describe("classifyPath and ownership exceptions", () => {
	it("maps core tracks and subpath carve-outs accurately", () => {
		assert.equal(classifyPath("services/loader/matcher.mpl").track, "structuring");
		assert.equal(classifyPath("services/gateway/ingest.mpl").track, "structuring");
		assert.equal(classifyPath("lib/registry/snapshot.mpl").track, "structuring");
		assert.equal(classifyPath("lib/llm/client.mpl").track, "structuring");
		assert.equal(classifyPath("lib/redact/lexer.mpl").track, "structuring");
		assert.equal(classifyPath("native/mesh-treesitter/src/lib.rs").track, "structuring");
		assert.equal(classifyPath("services/worker/indexing/repo.mpl").track, "structuring");

		assert.equal(classifyPath("lib/query/compiler.mpl").track, "query-and-web");
		assert.equal(classifyPath("web/src/pages/Dashboard.tsx").track, "query-and-web");
		assert.equal(classifyPath("services/api/chat/ws.mpl").track, "query-and-web");
		assert.equal(classifyPath("services/worker/jobs/alerts.mpl").track, "query-and-web");
		assert.equal(classifyPath("services/worker/dashboards/agent.mpl").track, "query-and-web");

		assert.equal(classifyPath("web/src/pages/billing/Invoices.tsx").track, "commercial");
		assert.equal(classifyPath("web/src/pages/admin.tsx").track, "commercial");
		assert.equal(classifyPath("services/api/accounts/oauth.mpl").track, "commercial");
		assert.equal(classifyPath("services/api/routes/billing/webhook.mpl").track, "commercial");
		assert.equal(classifyPath("services/worker/jobs/usage.mpl").track, "commercial");

		assert.equal(classifyPath("vendor/mesh").track, "mesh");
		assert.equal(classifyPath("docs/mesh-pin.md").track, "mesh");

		assert.equal(classifyPath("infra/tofu/main.tf").track, "infrastructure");
		assert.equal(classifyPath("runbooks/clickhouse.md").track, "infrastructure");
		assert.equal(classifyPath("docs/runbooks/clickhouse.md").track, "infrastructure");
		assert.equal(classifyPath("monitoring/alerts.yml").track, "infrastructure");

		assert.equal(classifyPath("evals/grouping/score.mjs").track, "evaluation");
		assert.equal(classifyPath("benchmarks/corpus.json").track, "evaluation");
		assert.equal(classifyPath(".github/workflows/track-ownership.yml").track, "evaluation");
		assert.equal(classifyPath("scripts/check-track-ownership.mjs").track, "evaluation");

		assert.equal(classifyPath("bind-oss/sdk-node/src/index.ts").track, "sdks");
		assert.equal(classifyPath("templates/magic_link.txt").track, "templates");
	});

	it("identifies shared-lock paths, schema directories, and neutral ownership exceptions", () => {
		assert.equal(classifyPath("lib/record/raw_record.mpl").kind, "shared-lock");
		assert.deepEqual(
			{
				kind: classifyPath("migrations/20261126143000_init.mpl").kind,
				schemaKind: classifyPath("migrations/20261126143000_init.mpl").schemaKind,
			},
			{ kind: "schema-dir", schemaKind: "postgres" },
		);
		assert.deepEqual(
			{
				kind: classifyPath("migrations/postgres/20261126143000_init.sql").kind,
				schemaKind: classifyPath("migrations/postgres/20261126143000_init.sql").schemaKind,
			},
			{ kind: "schema-dir", schemaKind: "postgres" },
		);
		assert.deepEqual(
			{
				kind: classifyPath("migrations/clickhouse/20261126143000_logs.sql").kind,
				schemaKind: classifyPath("migrations/clickhouse/20261126143000_logs.sql").schemaKind,
			},
			{ kind: "schema-dir", schemaKind: "clickhouse" },
		);
		assert.deepEqual(
			{
				kind: classifyPath("ddl/clickhouse/20261126143000_events.sql").kind,
				schemaKind: classifyPath("ddl/clickhouse/20261126143000_events.sql").schemaKind,
			},
			{ kind: "schema-dir", schemaKind: "clickhouse" },
		);
		assert.deepEqual(
			{
				kind: classifyPath("ddl/20261126143000_events.sql").kind,
				schemaKind: classifyPath("ddl/20261126143000_events.sql").schemaKind,
			},
			{ kind: "schema-dir", schemaKind: "clickhouse" },
		);

		assert.equal(classifyPath("AGENTS.md").kind, "exempt");
		assert.equal(classifyPath("README.md").kind, "exempt");
		assert.equal(classifyPath("Makefile").kind, "exempt");
		assert.equal(classifyPath("docs/gates/loader.md").kind, "exempt");
		assert.equal(classifyPath("docs/plan/18-roadmap.md").kind, "exempt");
		assert.equal(classifyPath("docs/architecture.md").kind, "exempt");
	});
});

describe("crossing-track pull request gate", () => {
	it("passes single-track PRs without the shared label", () => {
		const res = evaluatePullRequest({
			changes: [
				{ status: "M", path: "services/loader/matcher.mpl" },
				{ status: "A", path: "lib/registry/templates.mpl" },
				{ status: "A", path: "docs/gates/loader.md" },
			],
			labels: [],
		});
		assert.equal(res.ok, true);
		assert.deepEqual(res.tracks, ["structuring"]);
		assert.equal(res.exemptFiles.length, 1);
	});

	it("passes T0.1.6's own file layout (AGENTS.md + workflow + script) without shared", () => {
		const res = evaluatePullRequest({
			changes: [
				{ status: "A", path: "AGENTS.md" },
				{ status: "A", path: ".github/workflows/track-ownership.yml" },
				{ status: "A", path: "scripts/check-track-ownership.mjs" },
				{ status: "A", path: "scripts/check-track-ownership.test.mjs" },
			],
			labels: [],
		});
		assert.equal(res.ok, true);
		assert.deepEqual(res.tracks, ["evaluation"]);
	});

	it("fails PRs crossing two tracks without the shared label", () => {
		const pairs = [
			["services/loader/matcher.mpl", "lib/query/compiler.mpl"],
			["infra/tofu/main.tf", "evals/grouping/score.mjs"],
			["web/src/pages/Dashboard.tsx", "web/src/pages/billing/Invoices.tsx"],
			["services/api/chat/ws.mpl", "services/api/accounts/oauth.mpl"],
			["services/worker/indexing/repo.mpl", "services/worker/alerts/evaluator.mpl"],
			["vendor/mesh", "services/loader/matcher.mpl"],
			["docs/mesh-pin.md", "docs/runbooks/clickhouse.md"],
			["templates/magic_link.txt", "services/api/auth/magic_link.mpl"],
		];
		for (const [a, b] of pairs) {
			const res = evaluatePullRequest({
				changes: [
					{ status: "M", path: a },
					{ status: "M", path: b },
				],
				labels: [],
			});
			assert.equal(res.ok, false, `expected failure for cross-track pair: ${a} + ${b}`);
			assert.equal(res.tracks.length, 2);
		}
	});

	it("fails when renaming a file from one track into another without shared", () => {
		const res = evaluatePullRequest({
			changes: [{ status: "R", oldPath: "services/loader/util.mpl", path: "lib/query/util.mpl" }],
			labels: [],
		});
		assert.equal(res.ok, false);
		assert.deepEqual(res.tracks, ["query-and-web", "structuring"]);
	});

	it("allows Mesh pin PR updating vendor/mesh and docs/mesh-pin.md together", () => {
		const res = evaluatePullRequest({
			changes: [
				{ status: "M", path: "vendor/mesh" },
				{ status: "M", path: "docs/mesh-pin.md" },
			],
			labels: [],
		});
		assert.equal(res.ok, true);
		assert.deepEqual(res.tracks, ["mesh"]);
	});
});

describe("label applicability", () => {
	it("accepts exact shared label (case-insensitive, string or object) and rejects other labels", () => {
		assert.equal(hasSharedLabel(["shared"]), true);
		assert.equal(hasSharedLabel(["Shared"]), true);
		assert.equal(hasSharedLabel([{ name: " shared " }]), true);
		assert.equal(hasSharedLabel(["bug", "shared-infra", "not-shared", "cross-track"]), false);
		assert.equal(hasSharedLabel([{ name: "documentation" }]), false);
	});

	it("permits cross-track PR with shared label and rejects with unrelated labels", () => {
		const changes = [
			{ status: "M", path: "services/loader/matcher.mpl" },
			{ status: "M", path: "web/src/pages/Logs.tsx" },
		];
		const withUnrelated = evaluatePullRequest({
			changes,
			labels: [{ name: "shared-infra" }, { name: "bug" }],
		});
		assert.equal(withUnrelated.ok, false);

		const withShared = evaluatePullRequest({
			changes,
			labels: [{ name: "bug" }, { name: "shared" }],
		});
		assert.equal(withShared.ok, true);
		assert.equal(withShared.hasSharedLabel, true);
	});

	it("marks non-PR events as not applicable", () => {
		const res = evaluatePullRequest({
			changes: [
				{ status: "M", path: "services/loader/matcher.mpl" },
				{ status: "M", path: "web/src/pages/Logs.tsx" },
			],
			labels: [],
			eventName: "push",
		});
		assert.equal(res.applicable, false);
		assert.equal(res.ok, true);
	});
});

describe("timestamped migration and shared-lock rules", () => {
	it("requires shared label when editing RawRecord in lib/record/", () => {
		const withoutLabel = evaluatePullRequest({
			changes: [{ status: "M", path: "lib/record/raw_record.mpl" }],
			labels: [],
		});
		assert.equal(withoutLabel.ok, false);
		assert.equal(withoutLabel.sharedLockFiles.length, 1);

		const withLabel = evaluatePullRequest({
			changes: [{ status: "M", path: "lib/record/raw_record.mpl" }],
			labels: ["shared"],
		});
		assert.equal(withLabel.ok, true);
	});

	it("exempts newly added timestamped Postgres migrations and ClickHouse DDL without shared", () => {
		const res = evaluatePullRequest({
			changes: [
				{ status: "M", path: "lib/registry/templates.mpl" },
				{ status: "A", path: "migrations/20261126143000_create_templates.mpl" },
				{ status: "A", path: "migrations/postgres/20261126143001_create_indexes.sql" },
				{ status: "A", path: "migrations/clickhouse/20261126143002_create_events.sql" },
			],
			labels: [],
		});
		assert.equal(res.ok, true);
		assert.deepEqual(res.tracks, ["structuring"]);
		assert.equal(res.timestampedMigrations.length, 3);
		assert.equal(res.sharedLockFiles.length, 0);
	});

	it("still fails if a PR with a new timestamped migration also crosses two tracks", () => {
		const res = evaluatePullRequest({
			changes: [
				{ status: "M", path: "lib/registry/templates.mpl" },
				{ status: "M", path: "web/src/pages/Templates.tsx" },
				{ status: "A", path: "migrations/postgres/20261126143000_create_templates.sql" },
			],
			labels: [],
		});
		assert.equal(res.ok, false);
		assert.deepEqual(res.tracks, ["query-and-web", "structuring"]);
		assert.equal(res.timestampedMigrations.length, 1);
	});

	it("requires shared label when modifying, deleting, or renaming an existing migration", () => {
		for (const change of [
			{ status: "M", path: "migrations/postgres/20261126143000_init.sql" },
			{ status: "D", path: "migrations/clickhouse/20261126143000_logs.sql" },
			{
				status: "R",
				oldPath: "migrations/postgres/20261126143000_old.sql",
				path: "migrations/postgres/20261126143000_new.sql",
			},
		]) {
			const withoutLabel = evaluatePullRequest({ changes: [change], labels: [] });
			assert.equal(withoutLabel.ok, false, `expected failure for ${change.status} ${change.path}`);

			const withLabel = evaluatePullRequest({ changes: [change], labels: ["shared"] });
			assert.equal(withLabel.ok, true, `expected pass with shared for ${change.status} ${change.path}`);
		}
	});

	it("requires shared label when adding a non-timestamped file in a schema directory", () => {
		for (const filePath of [
			"migrations/postgres/001_init.sql",
			"migrations/clickhouse/logs.sql",
			"migrations/postgres/20260230120000_bad_date.sql",
			"migrations/apply.sh",
		]) {
			const withoutLabel = evaluatePullRequest({
				changes: [{ status: "A", path: filePath }],
				labels: [],
			});
			assert.equal(withoutLabel.ok, false, `expected failure for non-timestamped ${filePath}`);

			const withLabel = evaluatePullRequest({
				changes: [{ status: "A", path: filePath }],
				labels: ["shared"],
			});
			assert.equal(withLabel.ok, true);
		}
	});
});

describe("parseNameStatusZ", () => {
	it("parses NUL-delimited git diff output including renames and paths with spaces", () => {
		const raw =
			"A\0migrations/postgres/20261126143000_add table.sql\0" +
			"M\0services/loader/matcher.mpl\0" +
			"R100\0services/loader/old.mpl\0lib/query/new.mpl\0" +
			"D\0infra/old.tf\0";
		assert.deepEqual(parseNameStatusZ(raw), [
			{ status: "A", rawStatus: "A", path: "migrations/postgres/20261126143000_add table.sql" },
			{ status: "M", rawStatus: "M", path: "services/loader/matcher.mpl" },
			{
				status: "R",
				rawStatus: "R100",
				oldPath: "services/loader/old.mpl",
				path: "lib/query/new.mpl",
			},
			{ status: "D", rawStatus: "D", path: "infra/old.tf" },
		]);
	});
});

describe("end-to-end CLI against a real git repository and PR event payloads", () => {
	function initTempRepo() {
		const dir = mkdtempSync(path.join(os.tmpdir(), "bind-track-ownership-"));
		const git = (...args) =>
			execFileSync("git", args, {
				cwd: dir,
				encoding: "utf8",
				stdio: ["ignore", "pipe", "pipe"],
				env: {
					...process.env,
					GIT_AUTHOR_NAME: "Test",
					GIT_AUTHOR_EMAIL: "test@example.com",
					GIT_COMMITTER_NAME: "Test",
					GIT_COMMITTER_EMAIL: "test@example.com",
				},
			}).trim();

		git("init", "-b", "main");
		const write = (rel, content) => {
			const full = path.join(dir, rel);
			mkdirSync(path.dirname(full), { recursive: true });
			writeFileSync(full, content);
		};

		write("README.md", "# Bind\n");
		write("services/loader/matcher.mpl", "fn match() {}\n");
		write("web/src/App.tsx", "export const App = () => null;\n");
		write("migrations/postgres/20261125000000_base.sql", "CREATE TABLE base (id int);\n");
		git("add", ".");
		git("commit", "-m", "base");
		const baseSha = git("rev-parse", "HEAD");

		return { dir, git, write, baseSha };
	}

	it("fails on opened, passes on labeled(shared), fails again on unlabeled(shared)", () => {
		const { dir, git, write, baseSha } = initTempRepo();
		try {
			git("checkout", "-b", "pr/cross-track");
			write("services/loader/matcher.mpl", "fn match() { 1 }\n");
			write("web/src/App.tsx", "export const App = () => 'hi';\n");
			git("add", ".");
			git("commit", "-m", "cross track change");
			const headSha = git("rev-parse", "HEAD");

			// Simulate GitHub's synthetic PR merge commit (HEAD^1 = base, HEAD^2 = pr head)
			git("checkout", "--detach", baseSha);
			git("merge", "--no-ff", "--no-edit", headSha);

			const runWithEvent = (payload, eventName = "pull_request") => {
				const eventFile = path.join(dir, "event.json");
				writeFileSync(eventFile, JSON.stringify(payload));
				return spawnSync(
					process.execPath,
					[SCRIPT_PATH, "--event-path", eventFile, "--event-name", eventName, "--cwd", dir, "--json"],
					{ encoding: "utf8" },
				);
			};

			// 1. opened without shared -> FAIL (exit 1)
			const opened = runWithEvent({
				action: "opened",
				pull_request: { base: { sha: baseSha }, head: { sha: headSha }, labels: [] },
			});
			assert.equal(opened.status, 1, opened.stdout + opened.stderr);
			assert.equal(JSON.parse(opened.stdout).ok, false);

			// 2. labeled with shared -> PASS (exit 0)
			const labeled = runWithEvent({
				action: "labeled",
				label: { name: "shared" },
				pull_request: {
					base: { sha: baseSha },
					head: { sha: headSha },
					labels: [{ name: "shared" }],
				},
			});
			assert.equal(labeled.status, 0, labeled.stdout + labeled.stderr);
			assert.equal(JSON.parse(labeled.stdout).ok, true);

			// 3. unlabeled shared (event.label is shared, pull_request.labels no longer has shared) -> FAIL (exit 1)
			const unlabeled = runWithEvent({
				action: "unlabeled",
				label: { name: "shared" },
				pull_request: {
					base: { sha: baseSha },
					head: { sha: headSha },
					labels: [{ name: "bug" }],
				},
			});
			assert.equal(unlabeled.status, 1, unlabeled.stdout + unlabeled.stderr);
			assert.equal(JSON.parse(unlabeled.stdout).ok, false);

			// 4. non-PR workflow_dispatch event -> SKIP/PASS (exit 0, applicable: false)
			const dispatch = runWithEvent({}, "workflow_dispatch");
			assert.equal(dispatch.status, 0, dispatch.stdout + dispatch.stderr);
			assert.equal(JSON.parse(dispatch.stdout).applicable, false);
		} finally {
			rmSync(dir, { recursive: true, force: true });
		}
	});

	it("handles timestamped migration addition, existing migration modification, and cross-track git mv", () => {
		const { dir, git, write, baseSha } = initTempRepo();
		try {
			git("checkout", "-b", "pr/new-migration");
			write("services/loader/matcher.mpl", "fn match() { 2 }\n");
			write("migrations/postgres/20261126143000_add_templates.sql", "CREATE TABLE templates (id int);\n");
			git("add", ".");
			git("commit", "-m", "add timestamped migration");

			const passRun = spawnSync(
				process.execPath,
				[SCRIPT_PATH, "--base", baseSha, "--head", "HEAD", "--cwd", dir, "--json"],
				{ encoding: "utf8" },
			);
			assert.equal(passRun.status, 0, passRun.stdout + passRun.stderr);
			assert.equal(JSON.parse(passRun.stdout).timestampedMigrations.length, 1);

			// Modify an existing migration -> must fail without shared
			write("migrations/postgres/20261125000000_base.sql", "CREATE TABLE base (id bigint);\n");
			git("add", ".");
			git("commit", "-m", "edit existing migration");

			const failRun = spawnSync(
				process.execPath,
				[SCRIPT_PATH, "--base", baseSha, "--head", "HEAD", "--cwd", dir, "--json"],
				{ encoding: "utf8" },
			);
			assert.equal(failRun.status, 1, failRun.stdout + failRun.stderr);
			assert.equal(JSON.parse(failRun.stdout).sharedLockFiles.length, 1);

			// With --labels shared -> passes
			const sharedRun = spawnSync(
				process.execPath,
				[SCRIPT_PATH, "--base", baseSha, "--head", "HEAD", "--labels", "shared", "--cwd", dir, "--json"],
				{ encoding: "utf8" },
			);
			assert.equal(sharedRun.status, 0, sharedRun.stdout + sharedRun.stderr);

			// Test cross-track git mv on a fresh branch from base
			git("checkout", "-b", "pr/rename-across-tracks", baseSha);
			mkdirSync(path.join(dir, "lib/query"), { recursive: true });
			git("mv", "services/loader/matcher.mpl", "lib/query/matcher.mpl");
			git("commit", "-m", "rename across tracks");

			const renameFail = spawnSync(
				process.execPath,
				[SCRIPT_PATH, "--base", baseSha, "--head", "HEAD", "--cwd", dir, "--json"],
				{ encoding: "utf8" },
			);
			assert.equal(renameFail.status, 1, renameFail.stdout + renameFail.stderr);
			assert.deepEqual(JSON.parse(renameFail.stdout).tracks, ["query-and-web", "structuring"]);
		} finally {
			rmSync(dir, { recursive: true, force: true });
		}
	});
});

describe("GitHub Actions workflow contract", () => {
	it("triggers on pull_request label changes without a paths filter", () => {
		const yaml = readFileSync(WORKFLOW_PATH, "utf8");
		assert.match(yaml, /pull_request:/);
		assert.match(yaml, /-\s+labeled\b/);
		assert.match(yaml, /-\s+unlabeled\b/);
		assert.match(yaml, /-\s+opened\b/);
		assert.match(yaml, /-\s+synchronize\b/);
		assert.match(yaml, /-\s+reopened\b/);
		assert.doesNotMatch(yaml, /^\s+paths:/m);
		assert.match(yaml, /scripts\/check-track-ownership\.mjs/);
		assert.match(yaml, /scripts\/check-track-ownership\.test\.mjs/);
	});
});
