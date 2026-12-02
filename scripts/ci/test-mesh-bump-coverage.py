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
                     "local-stack", "session", "differential", "qualify", "toolchain", "image", "ownership"):
            self.assertIn(name, callers)
        self.assertIn("qualify / trusted / toolchain", jobs)
        self.assertIn("session / sessions", jobs)
        self.assertIn("differential / differential", jobs)
        self.assertFalse(any("publish-image" in name for name in jobs))

    def test_r7_requires_both_conformance_children_and_aggregate(self):
        callers, jobs = coverage.inventory(self.root)
        self.assertIn("qualify", callers)
        self.assertTrue({"qualify / conformance-normal", "qualify / conformance-gc-stress",
                         "qualify / conformance"} <= set(jobs))
        self.replace(coverage.MESH_LAWS, "  conformance-normal:", "  alternate-normal:")
        with self.assertRaisesRegex(ValueError, "mesh-laws.yml jobs.*conformance-normal"):
            coverage.inventory(self.root)

    def test_r7_join_refuses_missing_child_or_weakened_result(self):
        path = self.workflows / coverage.MESH_LAWS
        original = path.read_text()
        path.write_text(original.replace("needs: [conformance-normal, conformance-gc-stress]",
                                         "needs: [conformance-normal]"))
        with self.assertRaisesRegex(ValueError, "aggregate must require both complete"):
            coverage.inventory(self.root)
        path.write_text(original.replace('test "$NORMAL_RESULT" = success && test "$GC_STRESS_RESULT" = success',
                                         'test "$NORMAL_RESULT" = success'))
        with self.assertRaisesRegex(ValueError, "aggregate must require both complete"):
            coverage.inventory(self.root)

    def test_r7_refuses_changed_mode_or_timeout(self):
        path = self.workflows / coverage.MESH_LAWS
        original = path.read_text()
        path.write_text(original.replace("bash scripts/ci/qualify-parser-conformance gc-stress",
                                         "bash scripts/ci/qualify-parser-conformance normal"))
        with self.assertRaisesRegex(ValueError, "gc-stress differs"):
            coverage.inventory(self.root)
        path.write_text(original.replace("timeout-minutes: 40", "timeout-minutes: 41", 1))
        with self.assertRaisesRegex(ValueError, "normal differs"):
            coverage.inventory(self.root)

    def test_r7_public_checkout_requires_exact_reviewed_selector(self):
        path = self.workflows / coverage.MESH_LAWS
        original = path.read_text()
        path.write_text(original.replace(coverage.PUBLIC_PIN_REF, "a" * 40, 1))
        with self.assertRaisesRegex(ValueError, "Unbound reviewed public pin"):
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

    def test_r7_receipt_requires_every_conformance_child_and_join(self):
        for name in ("qualify / conformance-normal", "qualify / conformance-gc-stress",
                     "qualify / conformance"):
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
