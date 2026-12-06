#!/usr/bin/env python3
"""Offline mutations of the real workflow inventory and mocked Actions receipts."""
import copy
import importlib.util
from pathlib import Path
import shutil
import tempfile
import unittest

spec = importlib.util.spec_from_file_location("coverage", Path(__file__).with_name("mesh-bump-coverage.py"))
coverage = importlib.util.module_from_spec(spec)
spec.loader.exec_module(coverage)
ROOT = Path(__file__).resolve().parents[2]
CONFORMANCE_JOBS = (
    "qualify / conformance-normal", "qualify / conformance-gc-stress-a",
    "qualify / conformance-gc-stress-b", "qualify / conformance-gc-stress-c",
    "qualify / conformance-gc-stress", "qualify / conformance",
)
QUERY_JOBS = ("query-logs-v0 / compiler / toolchain", "query-logs-v0 / fixture",
              "query-schema / query-schema")


class InventoryTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix="bind-d19-coverage-")
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.workflows = self.root / ".github/workflows"
        shutil.copytree(ROOT / ".github/workflows", self.workflows)
        for relative in coverage.R7_SOURCE_BLOBS:
            target = self.root / relative
            target.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(ROOT / relative, target)

    def replace(self, file, old, new):
        path = self.workflows / file
        content = path.read_text()
        self.assertIn(old, content)
        path.write_text(content.replace(old, new, 1))

    def test_current_inventory_includes_every_path_filtered_and_session_lane(self):
        callers, jobs = coverage.inventory(self.root)
        for name in ("backup", "credentials", "migrations", "index-schema", "registry-migrations",
                     "tenant-identity", "staging-tofu", "storage", "web", "postgres-tls", "registry-snapshot",
                     "local-stack", "session", "differential", "qualify", "toolchain", "image", "ownership",
                     "query-logs-v0", "query-schema"):
            self.assertIn(name, callers)
        self.assertIn("qualify / trusted / toolchain", jobs)
        self.assertIn("session / sessions", jobs)
        self.assertIn("differential / differential", jobs)
        self.assertFalse(any("publish-image" in name for name in jobs))

    def test_conformance_requires_every_real_worker_and_both_joins(self):
        callers, jobs = coverage.inventory(self.root)
        self.assertIn("qualify", callers)
        self.assertEqual({job for job in jobs if job.startswith("qualify / conformance")},
                         set(CONFORMANCE_JOBS))
        path = self.workflows / coverage.MESH_LAWS
        original = path.read_text()
        for name in CONFORMANCE_JOBS:
            with self.subTest(name=name):
                job = name.split(" / ")[1]
                path.write_text(original.replace(f"  {job}:", f"  alternate-{job}:"))
                with self.assertRaisesRegex(ValueError, f"mesh-laws.yml jobs.*{job}"):
                    coverage.inventory(self.root)

    def test_conformance_joins_require_complete_dependencies_and_literal_success(self):
        path = self.workflows / coverage.MESH_LAWS
        original = path.read_text()
        for job_id in ("conformance-gc-stress", "conformance"):
            before, tail = original.split(f"  {job_id}:\n", 1)
            for old, new in (
                (", conformance-gc-stress-c]", "]"),
                (' && test "$GC_STRESS_C_RESULT" = success', ""),
            ):
                with self.subTest(job=job_id, field=old):
                    self.assertIn(old, tail)
                    path.write_text(before + f"  {job_id}:\n" + tail.replace(old, new, 1))
                    with self.assertRaisesRegex(ValueError, f"Conformance aggregate {job_id} must require"):
                        coverage.inventory(self.root)

    def test_r7_refuses_changed_mode_or_timeout(self):
        path = self.workflows / coverage.MESH_LAWS
        original = path.read_text()
        for mode in ("gc-stress-a", "gc-stress-b", "gc-stress-c"):
            with self.subTest(mode=mode):
                path.write_text(original.replace(f"bash scripts/ci/qualify-parser-conformance {mode}",
                                                 "bash scripts/ci/qualify-parser-conformance normal"))
                with self.assertRaisesRegex(ValueError, f"{mode} differs"):
                    coverage.inventory(self.root)
        path.write_text(original.replace("timeout-minutes: 40", "timeout-minutes: 41", 1))
        with self.assertRaisesRegex(ValueError, "normal differs"):
            coverage.inventory(self.root)

    def test_r7_public_checkout_requires_exact_reviewed_selector(self):
        path = self.workflows / coverage.MESH_LAWS
        original = path.read_text()
        for name in (*CONFORMANCE_JOBS[:4], CONFORMANCE_JOBS[-1]):
            with self.subTest(name=name):
                job = name.split(" / ")[1]
                before, tail = original.split(f"  {job}:\n", 1)
                self.assertIn(coverage.PUBLIC_PIN_REF, tail)
                path.write_text(before + f"  {job}:\n" + tail.replace(coverage.PUBLIC_PIN_REF, "a" * 40, 1))
                with self.assertRaisesRegex(ValueError, f"Unbound reviewed public pin: mesh-laws.yml/{job}"):
                    coverage.inventory(self.root)
        path.write_text(original)
        self.replace(coverage.PARSER_DIFFERENTIAL, "public_checkout.py --ci-ref",
                     "public_checkout.py --other-ref")
        with self.assertRaisesRegex(ValueError, "Unbound reviewed public pin"):
            coverage.inventory(self.root)

    def test_r7_public_pin_and_wrapper_require_exact_reviewed_source(self):
        pin = self.root / "evals/parser-diff/public-pin.json"
        original = pin.read_text()
        pin.write_text(original.replace('"publication_ready": true', '"publication_ready": false'))
        with self.assertRaisesRegex(ValueError, "R7 public pin/conformance source identity drift"):
            coverage.inventory(self.root)
        pin.write_text(original)
        wrapper = self.root / "scripts/ci/qualify-parser-conformance"
        wrapper.write_text(wrapper.read_text().replace("MESH_GC_STRESS=1", "MESH_GC_STRESS=0"))
        with self.assertRaisesRegex(ValueError, "R7 public pin/conformance source identity drift"):
            coverage.inventory(self.root)
        wrapper.write_text(wrapper.read_text().replace("MESH_GC_STRESS=0", "MESH_GC_STRESS=1"))
        for relative in ("scripts/ci/check-parser-conformance", "scripts/ci/parser-conformance-shards.py",
                         "scripts/ci/test-parser-conformance-jobs.py"):
            with self.subTest(relative=relative):
                path = self.root / relative
                original = path.read_bytes()
                path.write_bytes(original + b"\n")
                with self.assertRaisesRegex(ValueError, "R7 public pin/conformance source identity drift"):
                    coverage.inventory(self.root)
                path.write_bytes(original)

    def test_query_lanes_require_both_workflows_and_all_literal_job_identities(self):
        callers, jobs = coverage.inventory(self.root)
        self.assertTrue({"query-logs-v0", "query-schema"} <= set(callers))
        self.assertEqual({job for job in jobs if job.startswith("query-")}, set(QUERY_JOBS))
        workflows = coverage.load_workflows(self.root)
        for filename in (coverage.QUERY_LOGS, coverage.QUERY_SCHEMA):
            document = workflows[filename]
            triggers = document.get("on", document.get("true"))
            self.assertEqual(set(triggers), {"pull_request", "push", "workflow_call"})
            self.assertEqual(triggers["pull_request"]["paths"], triggers["push"]["paths"])
            self.assertEqual(triggers["push"]["branches"], ["main"])
            self.assertEqual("vendor/mesh" in triggers["pull_request"]["paths"], filename == coverage.QUERY_LOGS)
        index_steps = workflows["index-schema.yml"]["jobs"]["index-schema"]["steps"]
        self.assertTrue(any("db/tests/migrations/dashboard_revisions/verify.py" in step.get("run", "")
                            for step in index_steps))

    def test_query_lanes_are_both_required_by_receipt_and_failure_reporting(self):
        path = self.workflows / coverage.AUTOMATION
        original = path.read_text()
        for caller in ("query-logs-v0", "query-schema"):
            for job in ("qualification", "track-failure"):
                with self.subTest(caller=caller, job=job):
                    prefix, suffix = original.split(f"  {job}:\n", 1)
                    path.write_text(prefix + f"  {job}:\n" + suffix.replace(f", {caller},", ",", 1))
                    with self.assertRaisesRegex(ValueError, "result dependencies|Failure reporting dependencies"):
                        coverage.inventory(self.root)

    def test_query_lanes_keep_ordinary_tests_and_exact_checkout(self):
        for filename, old, new, error in (
            (coverage.QUERY_SCHEMA, "22.23.5", "22.23.4", "exact Node pin"),
            (coverage.QUERY_SCHEMA, "npm test", "npm --version", "exact Node pin"),
            (coverage.QUERY_LOGS, "-logs-v0'", "-other'", "exact candidate compiler"),
            (coverage.QUERY_LOGS, "python3 -B lib/query/fixtures/clickhouse/run.py",
             "python3 -B other.py", "ordinary fixture"),
            (coverage.QUERY_LOGS, coverage.REF, "${{ github.sha }}", "Unbound nested compiler"),
            (coverage.QUERY_SCHEMA, coverage.REF, "${{ github.sha }}", "Unbound candidate checkout"),
        ):
            with self.subTest(filename=filename, old=old):
                path = self.workflows / filename
                original = path.read_text()
                self.replace(filename, old, new)
                with self.assertRaisesRegex(ValueError, error):
                    coverage.inventory(self.root)
                path.write_text(original)

    def test_staged_matcher_requires_exact_nested_toolchain_and_both_matrix_jobs(self):
        callers, jobs = coverage.inventory(self.root)
        self.assertIn("matcher", callers)
        self.assertEqual({name for name in jobs if name.startswith("matcher / ")}, {
            "matcher / toolchain / toolchain", "matcher / throughput (simple)",
            "matcher / throughput (production)"})
        self.replace(coverage.MATCHER, coverage.REF, "${{ github.sha }}")
        with self.assertRaisesRegex(ValueError, "Unbound nested compiler checkout"):
            coverage.inventory(self.root)

    def test_matcher_rejects_changed_or_incomplete_matrix(self):
        path = self.workflows / coverage.MATCHER
        original = path.read_text()
        for changed in ("[simple]", "[production]", "[simple, simple]", "[simple, production, other]",
                        "[production, simple]", "[false, production]"):
            with self.subTest(changed=changed):
                path.write_text(original.replace("[simple, production]", changed))
                with self.assertRaisesRegex(ValueError, "exactly the simple and production matrix jobs"):
                    coverage.inventory(self.root)
        path.write_text(original.replace("fail-fast: false", "fail-fast: true"))
        with self.assertRaisesRegex(ValueError, "exactly the simple and production matrix jobs"):
            coverage.inventory(self.root)

    def test_matcher_rejects_native_rounds_build_or_artifact_drift(self):
        path = self.workflows / coverage.MATCHER
        original = path.read_text()
        for old, new in (("--rounds 5", "--rounds 1"), ("--opt-level 2", "--opt-level 0"),
                         ('--implementation "$IMPLEMENTATION" --smoke', '--implementation "$IMPLEMENTATION"'),
                         ('sha256sum -c SHA256SUMS', 'true'),
                         ('test "$(cat mesh-pin.txt)" = "$pin"', 'true'),
                         ('matcher-${{ matrix.implementation }}-receipt', 'matcher-receipt')):
            with self.subTest(old=old):
                path.write_text(original.replace(old, new))
                with self.assertRaisesRegex(ValueError, "exact native five-round and artifact contract"):
                    coverage.inventory(self.root)
        path.write_text(original.replace("artifact_suffix: '-matcher-perf'", "artifact_suffix: '-other'"))
        with self.assertRaisesRegex(ValueError, "exact read-only candidate toolchain"):
            coverage.inventory(self.root)

    def test_matcher_requires_both_runner_context_steps_in_order(self):
        document = coverage.load_workflows(self.root)[coverage.MATCHER]
        job = document["jobs"]["throughput"]
        steps = job["steps"]
        names = [step.get("name") for step in steps]
        timed = names.index("Build optimized implementation and run one-million-line five rounds")
        self.assertEqual(names[timed - 1:timed + 2], [
            "Capture runner context before matcher execution",
            "Build optimized implementation and run one-million-line five rounds",
            "Capture runner context after matcher execution",
        ])
        self.assertEqual(steps[timed + 1].get("if"), "always()")
        coverage.validate_matcher(document)
        for index in (timed - 1, timed + 1):
            with self.subTest(missing=names[index]):
                job["steps"] = steps[:index] + steps[index + 1:]
                with self.assertRaisesRegex(ValueError, "exact native five-round and artifact contract"):
                    coverage.validate_matcher(document)
        job["steps"] = steps[:timed] + [copy.deepcopy(steps[timed - 1])] + steps[timed:]
        with self.assertRaisesRegex(ValueError, "exact native five-round and artifact contract"):
            coverage.validate_matcher(document)

    def test_matcher_refuses_environment_or_secret_inputs(self):
        path = self.workflows / coverage.MATCHER
        original = path.read_text()
        path.write_text(original.replace("    timeout-minutes: 45", "    timeout-minutes: 45\n    environment: other"))
        with self.assertRaisesRegex(ValueError, "bounded native throughput job"):
            coverage.inventory(self.root)
        path.write_text(original.replace("    inputs:", "    secrets:\n      optional-key:\n        required: false\n    inputs:"))
        with self.assertRaisesRegex(ValueError, "must not receive reusable secrets"):
            coverage.inventory(self.root)

    def test_objectstore_requires_exact_nested_toolchain_and_local_job(self):
        callers, jobs = coverage.inventory(self.root)
        self.assertIn("objectstore", callers)
        self.assertEqual({name for name in jobs if name.startswith("objectstore / ")}, {
            "objectstore / toolchain / toolchain", "objectstore / local-minio"})
        self.replace(coverage.OBJECTSTORE, coverage.REF, "${{ github.sha }}")
        with self.assertRaisesRegex(ValueError, "Unbound nested compiler checkout"):
            coverage.inventory(self.root)

    def test_objectstore_rejects_smoke_scope_or_compiler_identity_drift(self):
        path = self.workflows / coverage.OBJECTSTORE
        original = path.read_text()
        for old, new in (("--hosted-smoke", "--other-scope"),
                         ('grep -F "(git $pin)"', 'grep -F "other"')):
            with self.subTest(old=old):
                path.write_text(original.replace(old, new))
                with self.assertRaisesRegex(ValueError, "bounded local receipt contract"):
                    coverage.inventory(self.root)
        path.write_text(original.replace("artifact_suffix: '-objectstore'", "artifact_suffix: '-other'"))
        with self.assertRaisesRegex(ValueError, "exact read-only candidate toolchain"):
            coverage.inventory(self.root)

    def test_objectstore_refuses_live_environment_or_secret_input(self):
        path = self.workflows / coverage.OBJECTSTORE
        original = path.read_text()
        path.write_text(original.replace("    timeout-minutes: 25", "    timeout-minutes: 25\n    environment: live"))
        with self.assertRaisesRegex(ValueError, "bounded local MinIO"):
            coverage.inventory(self.root)
        path.write_text(original.replace("    inputs:", "    secrets:\n      optional-key:\n        required: false\n    inputs:"))
        with self.assertRaisesRegex(ValueError, "must not receive reusable secrets"):
            coverage.inventory(self.root)

    def test_landed_synthetic_deploy_uses_exact_candidate_and_is_required(self):
        callers, jobs = coverage.inventory(self.root)
        self.assertIn("deploy", callers)
        self.assertIn("deploy / synthetic-rollback", jobs)
        self.replace(coverage.DEPLOY, coverage.REF, "${{ github.sha }}")
        with self.assertRaisesRegex(ValueError, "Unbound candidate checkout"):
            coverage.inventory(self.root)

    def test_deploy_refuses_non_synthetic_steps_or_environment(self):
        path = self.workflows / coverage.DEPLOY
        original = path.read_text()
        path.write_text(original.replace("python3 -B -m unittest discover -s infra/deploy/tests -v", "true"))
        with self.assertRaisesRegex(ValueError, "synthetic regression and receipt contract"):
            coverage.inventory(self.root)
        path.write_text(original.replace("    timeout-minutes: 12", "    timeout-minutes: 12\n    environment: staging"))
        with self.assertRaisesRegex(ValueError, "bounded read-only synthetic job"):
            coverage.inventory(self.root)
        path.write_text(original.replace("    inputs:", "    secrets:\n      optional-key:\n        required: false\n    inputs:"))
        with self.assertRaisesRegex(ValueError, "must not receive reusable secrets"):
            coverage.inventory(self.root)

    def test_landed_staging_config_uses_exact_candidate_and_is_required(self):
        callers, jobs = coverage.inventory(self.root)
        self.assertIn("staging-config", callers)
        self.assertIn("staging-config / config", jobs)
        self.replace("staging-config-qualification.yml", coverage.REF, "${{ github.sha }}")
        with self.assertRaisesRegex(ValueError, "Unbound candidate checkout"):
            coverage.inventory(self.root)

    def test_loader_exact_matrix_job_inventory(self):
        callers, jobs = coverage.inventory(self.root)
        self.assertIn("loader", callers)
        self.assertEqual({name for name in jobs if name.startswith("loader / ")}, {
            "loader / named-and-controls", "loader / campaign (0)",
            "loader / campaign (250000)", "loader / campaign (500000)",
            "loader / campaign (750000)", "loader / aggregate",
        })

    def test_loader_refuses_matrix_drift_or_coerced_seed(self):
        path = self.workflows / coverage.LOADER
        original = path.read_text()
        for changed in ("[0, 250000, 500000]", "[0, 250000, 250000, 750000]",
                        "[0, 250000, 500000, 750001]", "[false, 250000, 500000, 750000]",
                        "[0, 250000, 500000, 750000, 1000000]"):
            with self.subTest(changed=changed):
                path.write_text(original.replace("[0, 250000, 500000, 750000]", changed))
                with self.assertRaisesRegex(ValueError, "four exact non-overlapping"):
                    coverage.inventory(self.root)
        path.write_text(original.replace("fail-fast: false", "fail-fast: true"))
        with self.assertRaisesRegex(ValueError, "four exact non-overlapping"):
            coverage.inventory(self.root)

    def test_other_matrix_remains_unclassified(self):
        self.replace("web-qualification.yml", "    runs-on: ubuntu-24.04",
                     "    strategy:\n      matrix:\n        browser: [chromium]\n    runs-on: ubuntu-24.04")
        with self.assertRaisesRegex(ValueError, "Unclassified matrix"):
            coverage.inventory(self.root)

    def test_loader_refuses_wrong_revision_input_or_checkout(self):
        self.replace(coverage.AUTOMATION, f"mesh_revision: {coverage.UPSTREAM_REF}",
                     "mesh_revision: ${{ github.sha }}")
        with self.assertRaisesRegex(ValueError, "wrong exact-head/base inputs"):
            coverage.inventory(self.root)

    def test_loader_refuses_identity_check_drift(self):
        self.replace(coverage.LOADER, 'test "$(git rev-parse HEAD:vendor/mesh)" = "$MESH_REVISION"',
                     'test "$(git rev-parse HEAD)" = "$MESH_REVISION"')
        with self.assertRaisesRegex(ValueError, "no longer verifies exact candidate and Mesh pin"):
            coverage.inventory(self.root)

    def test_loader_refuses_shard_count_or_aggregate_dependency_drift(self):
        path = self.workflows / coverage.LOADER
        original = path.read_text()
        path.write_text(original.replace("--schedules 250000", "--schedules 1000"))
        with self.assertRaisesRegex(ValueError, "shard size or seed binding drifted"):
            coverage.inventory(self.root)
        path.write_text(original.replace("needs: [named-and-controls, campaign]", "needs: [campaign]"))
        with self.assertRaisesRegex(ValueError, "aggregate must require"):
            coverage.inventory(self.root)

    def test_loader_refuses_missing_control_or_aggregate_command(self):
        path = self.workflows / coverage.LOADER
        original = path.read_text()
        path.write_text(original.replace("python3 -B evals/loader-protocol/verify.py --controls", "true"))
        with self.assertRaisesRegex(ValueError, "named/control and generated regression checks drifted"):
            coverage.inventory(self.root)
        path.write_text(original.replace("python3 -B evals/loader-protocol/aggregate_receipts.py", "true"))
        with self.assertRaisesRegex(ValueError, "aggregate receipt verification drifted"):
            coverage.inventory(self.root)

    def test_new_unclassified_workflow_refuses_qualification(self):
        # Even path-filtered jobs not triggered for a gitlink-only PR are
        # qualification candidates, never silently ignored.
        (self.workflows / "new-release.yml").write_text("name: new\non: pull_request\njobs: {}\n")
        with self.assertRaisesRegex(ValueError, "unclassified=.*new-release.yml"):
            coverage.inventory(self.root)

    def test_new_job_in_classified_workflow_refuses_qualification(self):
        path = self.workflows / "web-qualification.yml"
        with path.open("a") as file:
            file.write("\n  extra-gate:\n    runs-on: ubuntu-24.04\n    steps: []\n")
        with self.assertRaisesRegex(ValueError, "web-qualification.yml jobs.*extra-gate"):
            coverage.inventory(self.root)

    def test_wrong_candidate_ref_rejected(self):
        self.replace("credential-qualification.yml", coverage.REF, "${{ github.sha }}")
        with self.assertRaisesRegex(ValueError, "Unbound candidate checkout"):
            coverage.inventory(self.root)

    def test_wrong_trusted_baseline_rejected(self):
        self.replace("mesh-laws.yml", "${{ inputs.baseline_ref || github.event.pull_request.base.sha }}",
                     coverage.REF)
        with self.assertRaisesRegex(ValueError, "Unbound nested compiler checkout"):
            coverage.inventory(self.root)

    def test_removed_integration_dependency_or_gate_refused(self):
        self.replace(coverage.AUTOMATION, "needs: [prepare, qualification]", "needs: [prepare]")
        with self.assertRaisesRegex(ValueError, "Integration dependencies"):
            coverage.inventory(self.root)

    def test_image_copy_must_stay_equal_to_pr_verification(self):
        self.replace(coverage.IMAGE, "python3 -B infra/build/test_image.py",
                     "python3 -B infra/build/test_image.py --changed")
        with self.assertRaisesRegex(ValueError, "image verification drifted"):
            coverage.inventory(self.root)

    def test_write_permission_refused(self):
        self.replace("session-qualification.yml", "contents: read", "contents: write")
        with self.assertRaisesRegex(ValueError, "Non-read-only qualification"):
            coverage.inventory(self.root)


class ReceiptTests(unittest.TestCase):
    def setUp(self):
        callers, names = coverage.inventory(ROOT)
        self.base, self.head, self.upstream = "a" * 40, "b" * 40, "c" * 40
        self.needs = {name: {"result": "success"} for name in callers}
        self.needs["prepare"]["outputs"] = {
            "needed": "true", "base": self.base, "head": self.head,
            "upstream": self.upstream, "pr": "17",
        }
        self.run = {"id": 123, "run_attempt": 2, "path": ".github/workflows/" + coverage.AUTOMATION,
                    "head_sha": self.base, "head_branch": "main", "event": "schedule",
                    "repository": {"full_name": "test/bind"}}
        self.jobs = {"total_count": len(names), "jobs": [
            {"id": i, "name": name, "run_id": 123, "run_attempt": 2, "head_sha": self.base,
             "status": "completed", "conclusion": "success"} for i, name in enumerate(names, 1)]}

    def verify(self, **overrides):
        args = dict(base=self.base, head=self.head, upstream=self.upstream, pr="17",
                    repository="test/bind", run_id=123, attempt=2, needs=self.needs,
                    run=self.run, jobs=self.jobs)
        return coverage.verify_receipt(ROOT, **(args | overrides))

    def test_exact_receipt(self):
        receipt = self.verify()
        self.assertEqual(receipt["head"], self.head)
        self.assertEqual(receipt["base"], self.base)
        self.assertEqual(len(receipt["jobs"]), self.jobs["total_count"])

    def test_caller_skipped_or_missing_rejected(self):
        for conclusion in ("skipped", "failure", "cancelled", "neutral"):
            needs = copy.deepcopy(self.needs)
            needs["storage"]["result"] = conclusion
            with self.assertRaisesRegex(ValueError, "caller failed"):
                self.verify(needs=needs)
        del self.needs["backup"]
        with self.assertRaisesRegex(ValueError, "Caller results"):
            self.verify()

    def test_both_query_callers_must_complete(self):
        for caller in ("query-logs-v0", "query-schema"):
            with self.subTest(caller=caller):
                needs = copy.deepcopy(self.needs)
                del needs[caller]
                with self.assertRaisesRegex(ValueError, "Caller results"):
                    self.verify(needs=needs)
                for outcome in ("skipped", "failure", "cancelled"):
                    needs[caller] = {"result": outcome}
                    with self.assertRaisesRegex(ValueError, "caller failed"):
                        self.verify(needs=needs)

    def test_nested_job_missing_or_skipped_rejected(self):
        jobs = copy.deepcopy(self.jobs)
        missing = jobs["jobs"].pop()
        jobs["total_count"] -= 1
        with self.assertRaisesRegex(ValueError, "Actions job inventory mismatch"):
            self.verify(jobs=jobs)
        jobs["jobs"].append(dict(missing, conclusion="skipped"))
        jobs["total_count"] += 1
        with self.assertRaisesRegex(ValueError, "did not complete successfully"):
            self.verify(jobs=jobs)

    def test_receipt_requires_every_conformance_child_join_and_query_job(self):
        for name in (*CONFORMANCE_JOBS, *QUERY_JOBS):
            with self.subTest(name=name):
                jobs = copy.deepcopy(self.jobs)
                jobs["jobs"] = [entry for entry in jobs["jobs"] if entry["name"] != name]
                jobs["total_count"] -= 1
                with self.assertRaisesRegex(ValueError, "Actions job inventory mismatch"):
                    self.verify(jobs=jobs)
                for outcome in ("skipped", "failure", "cancelled"):
                    jobs = copy.deepcopy(self.jobs)
                    next(entry for entry in jobs["jobs"] if entry["name"] == name)["conclusion"] = outcome
                    with self.assertRaisesRegex(ValueError, "did not complete successfully"):
                        self.verify(jobs=jobs)
        jobs = copy.deepcopy(self.jobs)
        next(entry for entry in jobs["jobs"] if entry["name"] == "qualify / conformance-gc-stress")["run_attempt"] = 1
        with self.assertRaisesRegex(ValueError, "foreign Actions job"):
            self.verify(jobs=jobs)

    def test_matcher_requires_each_native_job_even_with_green_caller(self):
        for name in ("matcher / toolchain / toolchain", "matcher / throughput (simple)",
                     "matcher / throughput (production)"):
            with self.subTest(name=name):
                jobs = copy.deepcopy(self.jobs)
                jobs["jobs"] = [entry for entry in jobs["jobs"] if entry["name"] != name]
                jobs["total_count"] -= 1
                with self.assertRaisesRegex(ValueError, "Actions job inventory mismatch"):
                    self.verify(jobs=jobs)
                jobs = copy.deepcopy(self.jobs)
                next(entry for entry in jobs["jobs"] if entry["name"] == name)["conclusion"] = "skipped"
                with self.assertRaisesRegex(ValueError, "did not complete successfully"):
                    self.verify(jobs=jobs)
        jobs = copy.deepcopy(self.jobs)
        next(entry for entry in jobs["jobs"] if entry["name"] == "matcher / throughput (production)")["run_attempt"] = 1
        with self.assertRaisesRegex(ValueError, "foreign Actions job"):
            self.verify(jobs=jobs)

    def test_objectstore_requires_both_actual_jobs_even_with_green_caller(self):
        for name in ("objectstore / toolchain / toolchain", "objectstore / local-minio"):
            with self.subTest(name=name):
                jobs = copy.deepcopy(self.jobs)
                jobs["jobs"] = [entry for entry in jobs["jobs"] if entry["name"] != name]
                jobs["total_count"] -= 1
                with self.assertRaisesRegex(ValueError, "Actions job inventory mismatch"):
                    self.verify(jobs=jobs)
                jobs = copy.deepcopy(self.jobs)
                next(entry for entry in jobs["jobs"] if entry["name"] == name)["conclusion"] = "skipped"
                with self.assertRaisesRegex(ValueError, "did not complete successfully"):
                    self.verify(jobs=jobs)

    def test_deploy_requires_actual_success_even_with_green_caller(self):
        jobs = copy.deepcopy(self.jobs)
        jobs["jobs"] = [entry for entry in jobs["jobs"] if entry["name"] != "deploy / synthetic-rollback"]
        jobs["total_count"] -= 1
        with self.assertRaisesRegex(ValueError, "Actions job inventory mismatch"):
            self.verify(jobs=jobs)
        jobs = copy.deepcopy(self.jobs)
        next(entry for entry in jobs["jobs"] if entry["name"] == "deploy / synthetic-rollback")["conclusion"] = "skipped"
        with self.assertRaisesRegex(ValueError, "did not complete successfully"):
            self.verify(jobs=jobs)

    def test_loader_requires_every_matrix_leaf_and_aggregate_even_with_green_caller(self):
        for name in ("loader / named-and-controls", "loader / campaign (0)",
                     "loader / campaign (250000)", "loader / campaign (500000)",
                     "loader / campaign (750000)", "loader / aggregate"):
            with self.subTest(name=name):
                jobs = copy.deepcopy(self.jobs)
                jobs["jobs"] = [entry for entry in jobs["jobs"] if entry["name"] != name]
                jobs["total_count"] -= 1
                with self.assertRaisesRegex(ValueError, "Actions job inventory mismatch"):
                    self.verify(jobs=jobs)
                jobs = copy.deepcopy(self.jobs)
                next(entry for entry in jobs["jobs"] if entry["name"] == name)["conclusion"] = "skipped"
                with self.assertRaisesRegex(ValueError, "did not complete successfully"):
                    self.verify(jobs=jobs)
        jobs = copy.deepcopy(self.jobs)
        next(entry for entry in jobs["jobs"] if entry["name"] == "loader / campaign (750000)")["run_attempt"] = 1
        with self.assertRaisesRegex(ValueError, "foreign Actions job"):
            self.verify(jobs=jobs)

    def test_stale_run_or_foreign_workflow_rejected(self):
        for key, bad in (("id", 124), ("run_attempt", 1), ("head_sha", self.head),
                         ("path", ".github/workflows/web-qualification.yml"), ("event", "pull_request"),
                         ("head_branch", "other"), ("repository", {"full_name": "other/bind"})):
            with self.subTest(key=key), self.assertRaisesRegex(ValueError, "run identity"):
                self.verify(run=dict(self.run, **{key: bad}))

    def test_wrong_candidate_or_foreign_nested_job_rejected(self):
        with self.assertRaisesRegex(ValueError, "Prepare outputs"):
            self.verify(head="d" * 40)
        for key, bad in (("run_id", 124), ("run_attempt", 1), ("head_sha", self.head)):
            jobs = copy.deepcopy(self.jobs)
            jobs["jobs"][0][key] = bad
            with self.subTest(key=key), self.assertRaisesRegex(ValueError, "foreign Actions job"):
                self.verify(jobs=jobs)

    def test_duplicate_and_truncated_job_inventory_rejected(self):
        jobs = copy.deepcopy(self.jobs)
        jobs["jobs"].append(jobs["jobs"][0])
        jobs["total_count"] += 1
        with self.assertRaisesRegex(ValueError, "Duplicate Actions job name"):
            self.verify(jobs=jobs)
        jobs["jobs"].pop()
        with self.assertRaisesRegex(ValueError, "Incomplete Actions job inventory"):
            self.verify(jobs=jobs)


if __name__ == "__main__":
    unittest.main()
