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
			"db/migrations/postgres/20261126193942_accounts.up.sql",
			"db/migrations/postgres/20261126193942_accounts.down.sql",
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
			"20260230120000_invalid_feb30.down.sql",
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
		assert.equal(classifyPath("lib/registry/resolution/resolution.mpl").track, "structuring");
		assert.equal(classifyPath("lib/registry/slots/laws/slots.law").track, "structuring");
		assert.equal(classifyPath("lib/parser/parser_runtime/scan.mpl").track, "structuring");
		assert.equal(classifyPath("lib/parser_sql/parser_sql/text_sql.mpl").track, "structuring");
		assert.equal(classifyPath("lib/matcher/matcher.mpl").track, "structuring");
		assert.equal(classifyPath("lib/miner/drain.mpl").track, "structuring");
		assert.equal(classifyPath("lib/llm/client.mpl").track, "structuring");
		assert.equal(classifyPath("lib/redact/lexer.mpl").track, "structuring");
		assert.equal(classifyPath("services/worker/indexing/repo.mpl").track, "structuring");

		assert.equal(classifyPath("lib/query/compiler.mpl").track, "query-and-web");
		assert.equal(classifyPath("web/src/pages/Dashboard.tsx").track, "query-and-web");
		assert.equal(classifyPath("services/api/chat/ws.mpl").track, "query-and-web");
		assert.equal(classifyPath("services/worker/jobs/alerts.mpl").track, "query-and-web");
		assert.equal(classifyPath("services/worker/dashboards/agent.mpl").track, "query-and-web");

		assert.equal(classifyPath("web/src/pages/billing/Invoices.tsx").track, "commercial");
		assert.equal(classifyPath("web/src/pages/admin.tsx").track, "commercial");
		assert.equal(classifyPath("web/src/api/auth.ts").track, "commercial");
		assert.equal(classifyPath("web/src/pages/tokens/index.tsx").track, "commercial");
		assert.equal(classifyPath("services/api/accounts/oauth.mpl").track, "commercial");
		assert.equal(classifyPath("services/api/routes/billing/webhook.mpl").track, "commercial");
		assert.equal(classifyPath("services/api/routes/projects.mpl").track, "commercial");
		assert.equal(classifyPath("services/worker/jobs/usage.mpl").track, "commercial");

		assert.equal(classifyPath("vendor/mesh").track, "mesh");
		assert.equal(classifyPath(".gitmodules").track, "mesh");
		assert.equal(classifyPath("docs/mesh-pin.md").track, "mesh");

		assert.equal(classifyPath("infra/tofu/main.tf").track, "infrastructure");
		assert.equal(classifyPath("runbooks/clickhouse.md").track, "infrastructure");
		assert.equal(classifyPath("docs/runbooks/clickhouse.md").track, "infrastructure");
		assert.equal(classifyPath("monitoring/alerts.yml").track, "infrastructure");
		assert.equal(classifyPath("lib/health/health.mpl").track, "infrastructure");
		assert.equal(classifyPath("lib/otlp_retry/laws/eligibility.law").track, "infrastructure");
		assert.equal(classifyPath("scripts/migrate").track, "infrastructure");
		assert.equal(classifyPath("scripts/dev-services").track, "infrastructure");

		assert.equal(classifyPath("evals/grouping/score.mjs").track, "evaluation");
		assert.equal(classifyPath("benchmarks/corpus.json").track, "evaluation");
		assert.equal(classifyPath(".github/workflows/track-ownership.yml").track, "evaluation");
		assert.equal(classifyPath("scripts/check-track-ownership.mjs").track, "evaluation");
		assert.equal(classifyPath("scripts/ci/mesh-laws.py").track, "evaluation");
		assert.equal(classifyPath("scripts/ci/test-mesh-pin-bump.py").track, "evaluation");
		assert.equal(classifyPath("scripts/build-mesh").track, "evaluation");
		assert.equal(classifyPath("scripts/build-services").track, "evaluation");
		assert.equal(classifyPath("services/smoke-health").track, "evaluation");
		assert.equal(classifyPath(".gitleaks.toml").track, "evaluation");
		assert.equal(classifyPath("deny.toml").track, "evaluation");
		assert.equal(classifyPath("db/tests/migrations/tenant_identity/up.sql").track, "evaluation");
		assert.equal(classifyPath("tests/migrations/verify.py").track, "evaluation");

		assert.equal(classifyPath("bind-oss/sdk-node/src/index.ts").track, "sdks");
		assert.equal(classifyPath("templates/magic_link.txt").track, "templates");
	});

	it("classifies the actual historical P1 and later Mesh packages, not just their service wrappers", () => {
		const pathsByTrack = {
			commercial: [
				"lib/oauth/mesh.toml",
				"lib/session/mesh.toml",
				"lib/magiclink/mesh.toml",
				"lib/projects/mesh.toml",
			],
			structuring: [
				"lib/ingest/mesh.toml",
				"lib/ingestquota/ingest_quota.mpl",
				"lib/gatewaybatch/mesh.toml",
				"lib/segment/mesh.toml",
				"lib/objectstore/object_store.mpl",
				"lib/streamdiscovery/stream_discovery.mpl",
				"lib/loadmeta/load_meta.mpl",
				"lib/loadplan/load_plan.mpl",
				"lib/loadrun/load_run.mpl",
				"lib/loadwrite/mesh.toml",
				"lib/loadfinish/load_finish.mpl",
				"lib/loadjanitor/load_janitor.mpl",
				"lib/github_app/github_app.mpl",
				"lib/indexing/mesh.toml",
			],
			infrastructure: ["services/health/health.mpl"],
			evaluation: [".gitleaksignore"],
		};
		for (const [track, paths] of Object.entries(pathsByTrack)) {
			for (const p of paths) {
				assert.equal(classifyPath(p).kind, "track", p);
				assert.equal(classifyPath(p).track, track, p);
			}
		}
	});

	it("assigns flat API filename stems, actual API fixtures, and worker job stems", () => {
		for (const p of [
			"services/api/auth_github.mpl",
			"services/api/auth_email.mpl",
			"services/api/auth_session.mpl",
			"services/api/src/routes/ingest_keys_rotate.mpl",
			"services/api/handlers/project_deletion.mpl",
			"services/api/routes/projects_create.mpl",
			"services/api/settings/autonomy.mpl",
			"services/api/tests/oauth/main.mpl",
			"services/api/tests/mock_github.py",
			"services/api/tests/verify_auth.py",
			"services/api/src/tests/verify_auth.py",
			"services/api/src/tests/fixtures/verify_auth.py",
			"services/api/tests/verify_github_browser.mjs",
			"services/api/tests/verify_project_deletion.py",
			"services/worker/jobs/retention_sweep.mpl",
		]) {
			assert.equal(classifyPath(p).track, "commercial", p);
		}
		for (const p of [
			"services/api/github/connect_route.mpl",
			"services/api/github/repositories_route.mpl",
			"services/api/github/webhook_route.mpl",
			"services/api/tests/verify_github_connect.py",
			"services/api/tests/verify_github_repositories.py",
			"services/api/tests/verify_github_webhook.py",
			"services/api/drift/route.mpl",
			"services/worker/github_redelivery_service.mpl",
		]) {
			assert.equal(classifyPath(p).track, "structuring", p);
		}
		for (const p of [
			"services/api/logs_access.mpl",
			"services/api/install_status.mpl",
			"services/api/registry_route.mpl",
			"services/api/server.mpl",
			"services/api/tests/verify_logs.py",
			"services/api/dashboard_query/route.mpl",
			"services/worker/jobs/dashboard_run.mpl",
			"services/worker/src/tests/dashboard_run.test.mpl",
			"services/worker/notification_drain.mpl",
		]) {
			assert.equal(classifyPath(p).track, "query-and-web", p);
		}
	});

	it("classifies the account and common web shell paths on opposite tracks", () => {
		for (const p of [
			"web/src/api/auth.ts",
			"web/src/api/session.test.ts",
			"web/src/session/session.tsx",
			"web/src/pages/login.tsx",
			"web/src/pages/login.module.css",
			"web/src/pages/confirm.tsx",
			"web/src/pages/github-confirm.tsx",
			"web/src/pages/home.tsx",
			"web/src/pages/new.tsx",
			"web/src/shell/project-switcher.tsx",
			"web/src/shell/team-switcher.tsx",
			"web/src/shell/project-switcher.module.css",
			"web/src/shell/sign-out-button.tsx",
			"web/src/lib/last-project.ts",
			"web/src/lib/return-to.test.ts",
			"web/src/api/onboarding.ts",
			"web/src/onboarding/new-form.test.ts",
			"web/src/pages/teams/index.tsx",
			"web/e2e/sign-in.spec.ts",
			"web/e2e/github-sign-in.spec.ts",
			"web/e2e/project-switcher.spec.ts",
		]) {
			assert.equal(classifyPath(p).track, "commercial", p);
		}
		for (const p of [
			"web/src/router.tsx",
			"web/src/api/client.ts",
			"web/src/shell/project-layout.tsx",
			"web/src/shell/project-context.ts",
			"web/src/lib/paths.ts",
			"web/src/pages/failure.tsx",
			"web/src/onboarding/install-page.tsx",
			"web/src/styles/tokens.css",
			"web/src/ui/button.tsx",
			"web/src/dashboard/primitives/retention.tsx",
			"web/e2e/primitive-retention.spec.ts",
		]) {
			assert.equal(classifyPath(p).track, "query-and-web", p);
		}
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
		for (const p of ["lib/.gitkeep", "services/.gitkeep", "services/README.md"]) {
			assert.equal(classifyPath(p).kind, "exempt", p);
		}
	});
});

describe("Mesh architecture rules (D21)", () => {
	it("rejects stale native and Envoy implementation paths even with shared", () => {
		for (const p of [
			"native/.gitkeep",
			"native/mesh-treesitter/src/lib.rs",
			"native/mesh-codec/bindings/codec.mpl",
			"infra/local/envoy/envoy.yaml",
			"infra/config/roles/envoy/tasks/main.yml",
			"infra/config/roles/envoy/templates/envoy.yaml.j2",
			"evals/gates/websocket/envoy.yaml",
			"scripts/run-envoy.sh",
			"envoy.yaml",
		]) {
			assert.equal(classifyPath(p).kind, "forbidden", p);
			for (const labels of [[], ["shared"]]) {
				for (const status of ["A", "M", "T"]) {
					const res = evaluatePullRequest({ changes: [{ status, path: p }], labels });
					assert.equal(res.ok, false, `${status} ${p} labels=${labels}`);
					assert.equal(res.forbiddenFiles.length, 1);
					assert.match(res.reasons[0], /D21/);
				}
			}
		}
	});

	it("allows upstream Mesh native code, documentation, and unrelated deployment paths", () => {
		for (const p of [
			"vendor/mesh/runtime/native/src/lib.rs",
			"vendor/mesh/docs/envoy.md",
			"docs/plan/18-roadmap.md",
			"docs/gates/envoy-websocket.md",
			"docs/native.md",
			".audit/research/envoy.md",
			"docs/runbooks/envoy-retirement.md",
			"infra/local/envoy/README.md",
			"evals/gates/websocket/envoy-retirement.md",
			"infra/local/compose.yml",
			"services/gateway/tls.mpl",
		]) {
			const res = evaluatePullRequest({ changes: [{ status: "A", path: p }] });
			assert.equal(res.ok, true, p);
			assert.deepEqual(res.forbiddenFiles, [], p);
		}
	});

	it("allows deleting or renaming away stale paths, not copying or renaming into them", () => {
		const oldPath = "infra/local/envoy/envoy.yaml";
		assert.equal(evaluatePullRequest({ changes: [{ status: "D", path: oldPath }] }).ok, true);
		assert.equal(evaluatePullRequest({ changes: [{ status: "D", path: "native/mesh-codec/src/lib.rs" }] }).ok, true);
		const path = "infra/local/retired-proxy.md";
		assert.equal(evaluatePullRequest({ changes: [{ status: "R", oldPath, path }] }).ok, true);
		for (const status of ["R", "C"]) {
			const res = evaluatePullRequest({ changes: [{ status, oldPath: path, path: oldPath }], labels: ["shared"] });
			assert.equal(res.ok, false);
			assert.equal(res.forbiddenFiles.length, 1);
		}
		// Existing ownership checks still apply when removing a stale path.
		const cleanup = evaluatePullRequest({
			changes: [{ status: "D", path: oldPath }, { status: "M", path: "services/gateway/main.mpl" }],
		});
		assert.equal(cleanup.ok, false);
		assert.deepEqual(cleanup.tracks, ["infrastructure", "structuring"]);
		assert.deepEqual(cleanup.forbiddenFiles, []);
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

		const accountChanges = evaluatePullRequest({
			changes: [
				{ status: "A", path: "lib/oauth/mesh.toml" },
				{ status: "A", path: "lib/session/mesh.toml" },
				{ status: "M", path: "services/api/auth_github.mpl" },
				{ status: "M", path: "services/api/tests/verify_github_browser.mjs" },
			],
		});
		assert.equal(accountChanges.ok, true);
		assert.deepEqual(accountChanges.tracks, ["commercial"]);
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
		assert.ok(res.notes.some((note) => /independent Sol review and founder approval/.test(note)));
	});

	it("requires ownership to be assigned to new paths; shared is not an exemption", () => {
		const unknown = "lib/new_mesh_package/mesh.toml";
		for (const labels of [[], ["shared"]]) {
			const res = evaluatePullRequest({
				changes: [
					{ status: "A", path: unknown },
					{ status: "M", path: "services/api/auth_github.mpl" },
				],
				labels,
			});
			assert.equal(res.ok, false);
			assert.deepEqual(res.unownedFiles, [unknown]);
			assert.match(res.reasons[0], /assign an owner/);
		}
	});

	it("requires shared for the real T1.8.1 visual shell layout, with no model/task exemption", () => {
		const changes = [
			"web/src/pages/login.tsx",
			"web/src/shell/project-switcher.tsx",
			"web/src/session/session.tsx",
			"web/src/router.tsx",
			"web/src/shell/project-layout.tsx",
			"web/src/styles/tokens.css",
			"web/e2e/sign-in.spec.ts",
		].map((path) => ({ status: "A", path }));
		for (const labels of [[], ["Shared"], [" shared "], ["shared"]]) {
			const res = evaluatePullRequest({ changes, labels });
			assert.deepEqual(res.tracks, ["commercial", "query-and-web"]);
			assert.equal(res.ok, labels.includes("shared"), JSON.stringify(labels));
		}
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
			["lib/parser/parser.mpl", "lib/query/compiler.mpl"],
			["lib/parser_sql/parser_sql.mpl", "scripts/ci/check-parser-conformance"],
			["lib/matcher/matcher.mpl", "lib/otlp_retry/otlp_retry.mpl"],
			["lib/otlp_retry/laws/eligibility.law", ".github/workflows/mesh-laws.yml"],
			["lib/oauth/mesh.toml", "lib/ingest/mesh.toml"],
			["lib/projects/mesh.toml", "lib/gatewaybatch/mesh.toml"],
			["lib/loadwrite/mesh.toml", "lib/session/mesh.toml"],
			["lib/indexing/mesh.toml", "lib/magiclink/mesh.toml"],
			["services/api/auth_github.mpl", "services/api/logs_route.mpl"],
			["services/api/auth_email.mpl", "services/api/github/connect_route.mpl"],
			["services/api/tests/verify_project_deletion.py", "services/api/tests/verify_logs.py"],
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
	it("accepts only the exact shared label (string or object), rejecting case and whitespace variants", () => {
		assert.equal(hasSharedLabel(["shared"]), true);
		assert.equal(hasSharedLabel([{ name: "shared" }]), true);
		for (const label of ["Shared", "SHARED", " shared ", "shared ", " shared", "shared\t", "\nshared"]) {
			assert.equal(hasSharedLabel([label]), false, JSON.stringify(label));
			assert.equal(hasSharedLabel([{ name: label }]), false, JSON.stringify(label));
			const result = evaluatePullRequest({
				changes: [{ status: "M", path: "lib/record/raw_record.mpl" }],
				labels: [{ name: label }],
			});
			assert.equal(result.ok, false);
			assert.deepEqual(result.labels, [label]);
		}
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
	it("treats a migration destination from outside the schema as a new timestamped file", () => {
		const result = evaluatePullRequest({ changes: [{ status: "R", oldPath: "evals/gates/storage/events.sql",
			path: "db/migrations/clickhouse/20261201143000_create_events.sql" }], labels: [] });
		assert.equal(result.ok, true);
		assert.deepEqual(result.tracks, ["evaluation"]);
	});

	it("allows root license variants as documented neutral files", () => {
		for (const name of ["LICENSE-MIT", "LICENSE-APACHE", "LICENSE.txt"]) {
			assert.equal(classifyPath(name).kind, "exempt");
		}
	});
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

	it("exempts a new reversible SQL migration pair but locks edits to either existing file", () => {
		const pair = [
			"db/migrations/postgres/20261126193942_accounts.up.sql",
			"db/migrations/postgres/20261126193942_accounts.down.sql",
		];
		const added = evaluatePullRequest({
			changes: pair.map((path) => ({ status: "A", path })),
		});
		assert.equal(added.ok, true);
		assert.equal(added.timestampedMigrations.length, 2);
		for (const path of pair) {
			for (const status of ["M", "D"]) {
				const changes = [{ status, path }];
				assert.equal(evaluatePullRequest({ changes }).ok, false);
				assert.equal(evaluatePullRequest({ changes, labels: ["shared"] }).ok, true);
			}
		}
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
		write("db/migrations/postgres/20261125000000_base.up.sql", "CREATE TABLE base (id int);\n");
		write("db/migrations/postgres/20261125000000_base.down.sql", "DROP TABLE base;\n");
		git("add", ".");
		git("commit", "-m", "base");
		const baseSha = git("rev-parse", "HEAD");

		return { dir, git, write, baseSha };
	}

	it("fails on opened, passes on labeled(shared), fails again on unlabeled(shared)", () => {
		const { dir, git, write, baseSha } = initTempRepo();
		try {
			git("checkout", "-b", "pr/cross-track");
			write("lib/gatewaybatch/mesh.toml", "# gateway batch fixture\n");
			write("services/api/auth_github.mpl", "# auth route fixture\n");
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
			assert.deepEqual(JSON.parse(opened.stdout).tracks, ["commercial", "structuring"]);

			for (const label of ["Shared", " shared ", "shared ", " shared"]) {
				const variant = runWithEvent({
					action: "labeled",
					pull_request: { base: { sha: baseSha }, head: { sha: headSha }, labels: [{ name: label }] },
				});
				assert.equal(variant.status, 1, variant.stdout + variant.stderr);
				assert.equal(JSON.parse(variant.stdout).hasSharedLabel, false);
				const cliVariant = spawnSync(
					process.execPath,
					[SCRIPT_PATH, "--base", baseSha, "--head", headSha, "--labels", `bug,${label}`, "--cwd", dir, "--json"],
					{ encoding: "utf8" },
				);
				assert.equal(cliVariant.status, 1, cliVariant.stdout + cliVariant.stderr);
				assert.equal(JSON.parse(cliVariant.stdout).hasSharedLabel, false);
			}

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
			write("db/migrations/postgres/20261126143000_add_templates.up.sql", "CREATE TABLE templates (id int);\n");
			write("db/migrations/postgres/20261126143000_add_templates.down.sql", "DROP TABLE templates;\n");
			git("add", ".");
			git("commit", "-m", "add timestamped migration");

			const passRun = spawnSync(
				process.execPath,
				[SCRIPT_PATH, "--base", baseSha, "--head", "HEAD", "--cwd", dir, "--json"],
				{ encoding: "utf8" },
			);
			assert.equal(passRun.status, 0, passRun.stdout + passRun.stderr);
			assert.equal(JSON.parse(passRun.stdout).timestampedMigrations.length, 2);

			// Modify an existing migration -> must fail without shared
			write("db/migrations/postgres/20261125000000_base.up.sql", "CREATE TABLE base (id bigint);\n");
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

	it("fails the CLI on a prohibited architecture path regardless of shared and permits its removal", () => {
		const { dir, git, write, baseSha } = initTempRepo();
		try {
			git("checkout", "-b", "pr/stale-proxy");
			const proxyPath = "infra/local/envoy/envoy.yaml";
			write(proxyPath, "legacy configuration\n");
			git("add", ".");
			git("commit", "-m", "add stale proxy configuration");
			const staleSha = git("rev-parse", "HEAD");
			const run = (base, labels) => spawnSync(
				process.execPath,
				[SCRIPT_PATH, "--base", base, "--head", "HEAD", "--labels", labels, "--cwd", dir, "--json"],
				{ encoding: "utf8" },
			);
			for (const labels of ["", "shared"]) {
				const result = run(baseSha, labels);
				assert.equal(result.status, 1, result.stdout + result.stderr);
				assert.equal(JSON.parse(result.stdout).forbiddenFiles[0].path, proxyPath);
			}

			git("rm", proxyPath);
			git("commit", "-m", "retire stale proxy configuration");
			const result = run(staleSha, "");
			assert.equal(result.status, 0, result.stdout + result.stderr);
			assert.deepEqual(JSON.parse(result.stdout).forbiddenFiles, []);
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
		assert.match(yaml, /independent Sol review and founder approval/);
	});
});
