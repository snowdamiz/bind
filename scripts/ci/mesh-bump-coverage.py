#!/usr/bin/env python3
"""Fail-closed D19 coverage and same-run receipt validation.

Each installed workflow and its jobs must be classified explicitly. Most
lanes call the original gate using its exact checkout_ref; image verification
is the only inline adaptation, since its source workflow also publishes.
"""
import argparse
import hashlib
import json
from pathlib import Path
import re
import subprocess
import sys

AUTOMATION = "mesh-pin-bump.yml"
IMAGE = "mesh-build-image.yml"
LOADER = "loader-protocol.yml"
DEPLOY = "deploy-qualification.yml"
OBJECTSTORE = "objectstore-qualification.yml"
MATCHER = "matcher-throughput.yml"
MATCHER_IMPLEMENTATIONS = ("simple", "production")
MESH_LAWS = "mesh-laws.yml"
PARSER_DIFFERENTIAL = "parser-differential.yml"
QUERY_LOGS = "query-logs-v0.yml"
QUERY_SCHEMA = "query-schema.yml"
CONFORMANCE_NORMAL = "conformance-normal"
CONFORMANCE_STRESS = "conformance-gc-stress"
CONFORMANCE_WORKERS = ("conformance-gc-stress-a", "conformance-gc-stress-b", "conformance-gc-stress-c")
PUBLIC_PIN_REF = "${{ steps.public-pin.outputs.revision }}"
# Exact reviewed R7 public pin and landed #83 shard contract. Reconcile
# against the actual landed parser parent; do not silently substitute a pin.
R7_SOURCE_BLOBS = {
    "evals/parser-diff/public-pin.json": "a8a1a6c7db2d303443edb9647a3c66ec9df09e56",
    "evals/parser-diff/public_checkout.py": "c6c328b12409f64eaa242bcbd41e7ee3ec3fa57c",
    "scripts/ci/check-parser-conformance": "447f448ed70c5f3f0969b1af6e7cf46d86c59c43",
    "scripts/ci/parser-conformance-shards.py": "c2d0ba4f1292f5c921d69a59eb894c4d723860db",
    "scripts/ci/qualify-parser-conformance": "9e899c2a3f949e9188d11c73d569102f51ecaf6a",
    "scripts/ci/test-parser-conformance-jobs.py": "060e5f4430451cfc0eaebcc457d404c61d91c8a9",
}
PUBLIC_PIN_JOBS = {
    (MESH_LAWS, CONFORMANCE_NORMAL): ".build/oss-golden",
    **{(MESH_LAWS, worker): ".build/oss-golden" for worker in CONFORMANCE_WORKERS},
    (MESH_LAWS, "conformance"): ".build/oss-golden",
    (PARSER_DIFFERENTIAL, "differential"): ".build/oss-runtime",
}
LOADER_STARTS = (0, 250_000, 500_000, 750_000)
UPSTREAM_REF = "${{ needs.prepare.outputs.upstream }}"
# workflow -> (hourly caller job, installed job IDs). No wildcard exemptions.
LANES = {
    "backup-qualification.yml": ("backup", ("local-minio",)),
    "bootstrap.yml": ("bootstrap", ("bootstrap",)),
    "clickhouse-replay.yml": ("replay", ("toolchain", "replay")),
    "credential-qualification.yml": ("credentials", ("credentials",)),
    "database-migrations.yml": ("migrations", ("migrations",)),
    DEPLOY: ("deploy", ("synthetic-rollback",)),
    "index-schema.yml": ("index-schema", ("index-schema",)),
    "jobs-qualification.yml": ("durable-jobs", ("toolchain", "jobs-soak")),
    LOADER: ("loader", ("named-and-controls", "campaign", "aggregate")),
    "local-stack.yml": ("local-stack", ("toolchain", "local-stack")),
    MATCHER: ("matcher", ("toolchain", "throughput")),
    MESH_LAWS: ("qualify", ("candidate", "trusted", "laws", CONFORMANCE_NORMAL,
                            *CONFORMANCE_WORKERS, CONFORMANCE_STRESS, "conformance")),
    "mesh-toolchain.yml": ("toolchain", ("toolchain",)),
    PARSER_DIFFERENTIAL: ("differential", ("toolchain", "differential")),
    OBJECTSTORE: ("objectstore", ("toolchain", "local-minio")),
    "postgres-tls.yml": ("postgres-tls", ("toolchain", "pool")),
    QUERY_LOGS: ("query-logs-v0", ("compiler", "fixture")),
    QUERY_SCHEMA: ("query-schema", ("query-schema",)),
    "registry-migrations.yml": ("registry-migrations", ("registry-migrations",)),
    "registry-snapshot.yml": ("registry-snapshot", ("toolchain", "snapshot")),
    "session-qualification.yml": ("session", ("toolchain", "sessions")),
    "service-health.yml": ("health", ("smoke-services", "health-law")),
    "staging-config-qualification.yml": ("staging-config", ("config",)),
    "staging-tofu-qualification.yml": ("staging-tofu", ("validate",)),
    "storage-spike.yml": ("storage", ("bounded-storage",)),
    "tenant-identity.yml": ("tenant-identity", ("tenant-identity",)),
    "track-ownership.yml": ("ownership", ("track-ownership",)),
    "web-qualification.yml": ("web", ("web",)),
}
IMAGE_JOBS = {"toolchain", "verify-image", "publish-image"}
CONTROL = {"test", "prepare", "qualification", "integrate", "track-failure"}
REF = "${{ inputs.checkout_ref || github.sha }}"
BASE_REF = "${{ needs.prepare.outputs.base }}"
HEAD_REF = "${{ needs.prepare.outputs.head }}"
WHEN_NEEDED = "needs.prepare.outputs.needed == 'true'"
LOCAL_WORKFLOW = "./.github/workflows/"
HEX = re.compile(r"[0-9a-f]{40}")

# Use the hosted runner's standard Ruby/Psych YAML parser, not a network
# dependency in the orchestration path. Reject aliases and duplicate keys.
YAML_READER = r"""
require "yaml"
require "json"
def check(node)
  if node.is_a?(Psych::Nodes::Alias)
    raise "YAML alias outside the coverage parser's contract"
  end
  if node.is_a?(Psych::Nodes::Mapping)
    keys = node.children.each_slice(2).map do |key, _|
      raise "non-scalar YAML key" unless key.is_a?(Psych::Nodes::Scalar)
      key.value
    end
    raise "duplicate YAML key" unless keys.uniq == keys
  end
  (node.children || []).each { |child| check(child) }
end
puts JSON.generate(ARGV.to_h do |path|
  text = File.read(path)
  tree = Psych.parse_stream(text)
  raise "expected exactly one YAML document" unless tree.children.size == 1
  check(tree)
  [File.basename(path), YAML.safe_load(text, aliases: false)]
end)
"""


def require(condition, message):
    if not condition:
        raise ValueError(message)


def exact_set(actual, expected, context):
    actual, expected = set(actual), set(expected)
    require(actual == expected, f"{context}: missing={sorted(expected - actual)}, unclassified={sorted(actual - expected)}")


def load_workflows(root):
    folder = Path(root) / ".github/workflows"
    paths = sorted(p for p in folder.iterdir() if p.suffix in {".yml", ".yaml"})
    require(all(p.is_file() and not p.is_symlink() for p in paths), "Non-regular workflow file")
    exact_set((p.name for p in paths), {*LANES, IMAGE, AUTOMATION}, "Workflow inventory")
    result = subprocess.run(["ruby", "-e", YAML_READER, *map(str, paths)],
                            capture_output=True, text=True)
    require(result.returncode == 0, f"Cannot parse workflow inventory: {result.stderr.strip()}")
    return json.loads(result.stdout)


def job_name(job_id, job, *, classified_matrix=False):
    name = job.get("name", job_id)
    require(isinstance(name, str) and name and "$" not in name and " / " not in name,
            f"Nonliteral job name: {job_id}")
    require(("strategy" not in job or classified_matrix) and not job.get("continue-on-error", False),
            f"Unclassified matrix or nonblocking job: {job_id}")
    return name


def loader_campaign_starts(job):
    # This is the only classified loader matrix. GitHub renders each leaf
    # as "campaign (start)" (verified from the landed #13 run). Do not infer
    # arbitrary matrix combinations or accept coerced numeric/boolean seeds.
    strategy = job.get("strategy", {})
    require(isinstance(strategy, dict), "Loader campaign strategy must be a mapping")
    matrix = strategy.get("matrix", {})
    require(isinstance(matrix, dict), "Loader campaign matrix must be a mapping")
    starts = matrix.get("start")
    require(set(strategy) == {"fail-fast", "matrix"} and strategy["fail-fast"] is False and
            set(matrix) == {"start"} and isinstance(starts, list) and
            all(type(start) is int for start in starts) and tuple(starts) == LOADER_STARTS and
            "uses" not in job and job.get("name", "campaign") == "campaign",
            "Loader campaign must retain the four exact non-overlapping matrix shards")
    return LOADER_STARTS


def matcher_implementations(job):
    # The staged #22 workflow has exactly two native implementations.
    # Do not generalize arbitrary matrices or permit fail-fast omission.
    strategy = job.get("strategy", {})
    require(isinstance(strategy, dict), "Matcher strategy must be a mapping")
    matrix = strategy.get("matrix", {})
    require(isinstance(matrix, dict), "Matcher matrix must be a mapping")
    implementations = matrix.get("implementation")
    require(set(strategy) == {"fail-fast", "matrix"} and strategy["fail-fast"] is False and
            set(matrix) == {"implementation"} and isinstance(implementations, list) and
            all(type(value) is str for value in implementations) and
            tuple(implementations) == MATCHER_IMPLEMENTATIONS and
            "uses" not in job and job.get("name", "throughput") == "throughput",
            "Matcher throughput must retain exactly the simple and production matrix jobs")
    return MATCHER_IMPLEMENTATIONS


def expand(workflows, filename, prefix=(), visited=()):
    require(filename not in visited, f"Recursive workflow: {filename}")
    for job_id, job in workflows[filename]["jobs"].items():
        loader_matrix = filename == LOADER and job_id == "campaign"
        matcher_matrix = filename == MATCHER and job_id == "throughput"
        parts = (*prefix, job_name(job_id, job, classified_matrix=loader_matrix or matcher_matrix))
        if loader_matrix:
            for start in loader_campaign_starts(job):
                yield " / ".join((*parts[:-1], f"{parts[-1]} ({start})"))
        elif matcher_matrix:
            for implementation in matcher_implementations(job):
                yield " / ".join((*parts[:-1], f"{parts[-1]} ({implementation})"))
        elif "uses" in job:
            target = job["uses"]
            require(target.startswith(LOCAL_WORKFLOW), f"Nonlocal job call: {target}")
            callee = target.removeprefix(LOCAL_WORKFLOW)
            require(callee in LANES, f"Unclassified nested workflow: {callee}")
            yield from expand(workflows, callee, parts, (*visited, filename))
        else:
            yield " / ".join(parts)


def input_schema(document):
    # Psych resolves the unquoted YAML 1.1 'on' key as boolean true.
    triggers = document.get("on", document.get("true", {}))
    require(isinstance(triggers, dict), "Invalid workflow triggers")
    call = triggers.get("workflow_call")
    require(isinstance(call, dict), "Missing reusable workflow contract")
    return call.get("inputs", {})


def read_only(permissions, context):
    require(permissions is None or (isinstance(permissions, dict) and
            all(level in {"read", "none"} for level in permissions.values())),
            f"Non-read-only qualification permission: {context}")


def public_pin_selector():
    return {"name": "Require the reviewed landed public differential pin", "id": "public-pin",
            "run": 'set -euo pipefail\n'
                   'revision=$(python3 -B evals/parser-diff/public_checkout.py --ci-ref)\n'
                   'echo "revision=$revision" >> "$GITHUB_OUTPUT"\n'}


def validate_r7_sources(root):
    for relative, wanted in R7_SOURCE_BLOBS.items():
        path = Path(root) / relative
        require(path.is_file() and not path.is_symlink(), f"Reviewed R7 source not installed: {relative}")
        data = path.read_bytes()
        actual = hashlib.sha1(f"blob {len(data)}\0".encode("ascii") + data).hexdigest()
        require(actual == wanted, f"Reviewed R7 public pin/conformance source identity drift: {relative}")


def public_checkout_step(path):
    return {"uses": "actions/checkout@d23441a48e516b6c34aea4fa41551a30e30af803",
            "with": {"repository": "snowdamiz/bind-oss", "ref": PUBLIC_PIN_REF,
                     "path": path, "persist-credentials": False}}


def validate_checkout(filename, job_id, job):
    candidate_checkout = False
    public_checkouts = 0
    read_only(job.get("permissions"), f"{filename}/{job_id}")
    steps = job.get("steps", [])
    for index, step in enumerate(steps):
        if not step.get("uses", "").startswith("actions/checkout@"):
            continue
        options = step.get("with", {})
        if options.get("repository"):
            pinned_path = PUBLIC_PIN_JOBS.get((filename, job_id))
            if pinned_path:
                require(candidate_checkout and index > 0 and steps[index - 1] == public_pin_selector() and
                        step == public_checkout_step(pinned_path),
                        f"Unbound reviewed public pin: {filename}/{job_id}")
                public_checkouts += 1
            else:
                require(options["repository"] == "snowdamiz/bind-oss" and
                        isinstance(options.get("ref"), str) and HEX.fullmatch(options["ref"]),
                        f"Unclassified external checkout: {filename}/{job_id}")
        else:
            require(options.get("ref") == REF and "if" not in step and not step.get("continue-on-error"),
                    f"Unbound candidate checkout: {filename}/{job_id}")
            candidate_checkout = True
    if (filename, job_id) in PUBLIC_PIN_JOBS:
        require(public_checkouts == 1 and sum(step.get("id") == "public-pin" for step in steps) == 1,
                f"Missing or duplicate reviewed public pin checkout: {filename}/{job_id}")
    if "uses" in job:
        expected = "${{ inputs.baseline_ref || github.event.pull_request.base.sha }}" if (
            filename == "mesh-laws.yml" and job_id == "trusted") else REF
        require(job.get("with", {}).get("checkout_ref") == expected,
                f"Unbound nested compiler checkout: {filename}/{job_id}")
        require("secrets" not in job, f"Unexpected inherited secrets: {filename}/{job_id}")
    elif (filename, job_id) != (MESH_LAWS, CONFORMANCE_STRESS):
        require(candidate_checkout, f"No exact repository checkout: {filename}/{job_id}")
    # The full GC join has only a literal-success guard, exhaustively checked
    # in validate_split_conformance; every real worker needs its own checkout.


def named_step(job, name):
    matching = [step for step in job.get("steps", []) if step.get("name") == name]
    require(len(matching) == 1, f"Missing or duplicate loader step: {name}")
    return matching[0]


def required_step(job, name):
    step = named_step(job, name)
    require("if" not in step and not step.get("continue-on-error"),
            f"Loader qualification step is conditional or nonblocking: {name}")
    return step


def validate_loader(document, schema):
    jobs = document["jobs"]
    loader_campaign_starts(jobs["campaign"])
    require(schema.get("mesh_revision") == {"type": "string", "required": True} and
            schema.get("checkout_ref") == {"type": "string", "required": True},
            "Loader must require both exact candidate and Mesh revision inputs")
    identity_run = (
        'set -euo pipefail\n'
        '[[ "$BIND_HEAD" =~ ^[0-9a-f]{40}$ && "$MESH_REVISION" =~ ^[0-9a-f]{40}$ ]]\n'
        'test "$(git rev-parse HEAD)" = "$BIND_HEAD"\n'
        'test "$(git rev-parse HEAD:vendor/mesh)" = "$MESH_REVISION"\n'
    )
    for job_id, job in jobs.items():
        step = named_step(job, "Verify exact reusable candidate revision")
        require(step.get("if") == "inputs.checkout_ref != ''" and
                step.get("env") == {"BIND_HEAD": "${{ inputs.checkout_ref }}",
                                    "MESH_REVISION": "${{ inputs.mesh_revision }}"} and
                step.get("run") == identity_run and not step.get("continue-on-error"),
                f"Loader {job_id} no longer verifies exact candidate and Mesh pin")
    named = required_step(jobs["named-and-controls"], "Check explicit schedules, mutants and generated Mesh regressions")
    require(all(command in named.get("run", "").splitlines() for command in
                ("  python3 -B evals/loader-protocol/verify.py --named",
                 "  python3 -B evals/loader-protocol/verify.py --controls",
                 "  python3 -B evals/loader-protocol/mesh_vectors.py --check")),
            "Loader named/control and generated regression checks drifted")
    campaign = required_step(jobs["campaign"], "Run deterministic non-overlapping quarter-million seed shard")
    require(campaign.get("env") == {"START": "${{ matrix.start }}"} and
            '  python3 -B evals/loader-protocol/verify.py --schedules 250000 --start "$START" --jobs 2'
            in campaign.get("run", "").splitlines(),
            "Loader campaign shard size or seed binding drifted")
    aggregate = jobs["aggregate"]
    require(aggregate.get("needs") == ["named-and-controls", "campaign"] and
            aggregate.get("if") == "${{ always() }}",
            "Loader aggregate must require named/control and every campaign shard")
    required = required_step(aggregate, "Require every real schedule and mutant job")
    require(required.get("env") == {"NAMED_RESULT": "${{ needs.named-and-controls.result }}",
                                    "CAMPAIGN_RESULT": "${{ needs.campaign.result }}"} and
            required.get("run") == 'test "$NAMED_RESULT" = success && test "$CAMPAIGN_RESULT" = success',
            "Loader aggregate no longer requires all real jobs")
    consolidate = required_step(aggregate, "Consolidate exact revision, coverage and seed evidence")
    require(all(command in consolidate.get("run", "").splitlines() for command in
                ("python3 -B -m unittest discover -s evals/loader-protocol -p test_aggregate_receipts.py -v",
                 'python3 -B evals/loader-protocol/aggregate_receipts.py "$RUNNER_TEMP/loader-receipts" "$RUNNER_TEMP/loader-qualification.json"')),
            "Loader aggregate receipt verification drifted")


def validate_split_conformance(document):
    jobs = document["jobs"]
    require(jobs["candidate"] == {"uses": LOCAL_WORKFLOW + "mesh-toolchain.yml",
                                  "with": {"checkout_ref": REF, "artifact_suffix": "-laws-candidate"}},
            "Conformance must retain the candidate-bound compiler artifact")
    require(jobs["trusted"] == {
        "if": "github.event_name == 'pull_request' || inputs.baseline_ref != ''",
        "uses": LOCAL_WORKFLOW + "mesh-toolchain.yml",
        "with": {"checkout_ref": "${{ inputs.baseline_ref || github.event.pull_request.base.sha }}",
                 "artifact_suffix": "-laws-base"}},
        "Conformance must preserve the exact trusted baseline compiler")
    shared_steps = [
        {"name": "Require candidate compiler job",
         "env": {"CANDIDATE_RESULT": "${{ needs.candidate.result }}"},
         "run": 'test "$CANDIDATE_RESULT" = success'},
        {"uses": "actions/checkout@d23441a48e516b6c34aea4fa41551a30e30af803",
         "with": {"ref": REF, "persist-credentials": False}},
        public_pin_selector(),
        public_checkout_step(".build/oss-golden"),
        {"uses": "actions/download-artifact@9000827ccba6bdab643e8b6fd33ac0654aef8333",
         "with": {"pattern": "mesh-toolchain-*-linux-x86_64-laws-candidate.tar.gz",
                  "path": "${{ runner.temp }}/mesh-artifact", "merge-multiple": True}},
    ]
    for job_id, mode, name in (
        (CONFORMANCE_NORMAL, "normal", "Qualify normal Mesh and ClickHouse parser against the same public vectors"),
        (CONFORMANCE_WORKERS[0], "gc-stress-a", "Qualify whole-suite Mesh GC stress shard A"),
        (CONFORMANCE_WORKERS[1], "gc-stress-b", "Qualify whole-suite Mesh GC stress shard B"),
        (CONFORMANCE_WORKERS[2], "gc-stress-c", "Qualify whole-suite Mesh GC stress shard C"),
    ):
        job = jobs[job_id]
        expected = {"needs": ["candidate"], "if": "${{ always() }}",
                    "runs-on": "ubuntu-24.04", "timeout-minutes": 40,
                    "steps": shared_steps + [{"name": name, "run": f"bash scripts/ci/qualify-parser-conformance {mode}"}]}
        if mode == "normal":
            expected["services"] = {"clickhouse": {
                "image": "clickhouse/clickhouse-server:26.3.72.6@sha256:19e2bfe7b6509662a1e92d53d6e5bd818525dab1211cb9717f1fd822134d96b7",
                "env": {"CLICKHOUSE_SKIP_USER_SETUP": "1"}, "ports": ["8123:8123"],
                "options": "--health-cmd \"clickhouse-client --query 'SELECT 1'\" "
                           "--health-interval 10s --health-timeout 5s --health-retries 12",
            }}
        require(job == expected, f"Split conformance {mode} differs from the reviewed bounded lane")
    gc_fields = dict(zip(("GC_STRESS_A_RESULT", "GC_STRESS_B_RESULT", "GC_STRESS_C_RESULT"),
                         CONFORMANCE_WORKERS))
    all_fields = {"NORMAL_RESULT": CONFORMANCE_NORMAL, "GC_STRESS_RESULT": CONFORMANCE_STRESS,
                  **gc_fields}
    for job_id, fields, name in (
        (CONFORMANCE_STRESS, gc_fields, "Require all three GC stress workers"),
        ("conformance", all_fields, "Require normal, full GC stress and every GC stress worker"),
    ):
        steps = [{"name": name,
                  "env": {key: "${{ needs." + dep + ".result }}" for key, dep in fields.items()},
                  "run": " && ".join(f'test "${key}" = success' for key in fields)}]
        if job_id == "conformance":
            steps += shared_steps[1:4] + [{"name": "Check the split conformance contract",
                                           "run": "python3 -B scripts/ci/test-parser-conformance-jobs.py"}]
        require(jobs[job_id] == {
            "needs": list(fields.values()), "if": "${{ always() }}",
            "runs-on": "ubuntu-24.04", "timeout-minutes": 40, "steps": steps,
        }, f"Conformance aggregate {job_id} must require every literal-success leaf and its installed checks")


def validate_query(document, filename):
    # Only the checkout input is adapted from the two installed query gates.
    triggers = document.get("on", document.get("true", {}))
    require(triggers.get("workflow_call") ==
            {"inputs": {"checkout_ref": {"type": "string", "default": ""}}},
            f"{filename}: query qualification must not receive other inputs or secrets")
    checkout = {"uses": "actions/checkout@d23441a48e516b6c34aea4fa41551a30e30af803",
                "with": {"ref": REF, "persist-credentials": False}}
    jobs = document["jobs"]
    if filename == QUERY_SCHEMA:
        require(jobs["query-schema"] == {
            "runs-on": "ubuntu-24.04", "timeout-minutes": 5,
            "defaults": {"run": {"working-directory": "lib/query/schema"}},
            "steps": [checkout,
                      {"uses": "actions/setup-node@949feb2413d6458794dcd2491c4babbbce0c15c1",
                       "with": {"node-version": "22.23.5", "package-manager-cache": False}},
                      {"run": "npm ci --ignore-scripts --no-audit --no-fund"},
                      {"run": "npm test"}],
        }, "Query schema must retain its exact Node pin and ordinary test")
    else:
        require(jobs["compiler"] == {"uses": LOCAL_WORKFLOW + "mesh-toolchain.yml",
                                     "with": {"checkout_ref": REF, "artifact_suffix": "-logs-v0"}},
                "Logs v0 must use the exact candidate compiler")
        require(jobs["fixture"] == {
            "needs": "compiler", "runs-on": "ubuntu-24.04", "timeout-minutes": 15,
            "steps": [checkout,
                      {"uses": "actions/download-artifact@9000827ccba6bdab643e8b6fd33ac0654aef8333",
                       "with": {"pattern": "mesh-toolchain-*-linux-x86_64-logs-v0.tar.gz",
                                "path": "${{ runner.temp }}/mesh-artifact", "merge-multiple": True}},
                      {"name": "Verify pinned compiler and run the ordinary fixture", "shell": "bash",
                       "run": 'set -euo pipefail\n'
                              'pin=$(git rev-parse HEAD:vendor/mesh)\n'
                              'toolchain="$RUNNER_TEMP/mesh-logs-v0"\n'
                              'mkdir -p "$toolchain"\n'
                              'tar -xzf "$RUNNER_TEMP/mesh-artifact/mesh-toolchain-$pin-linux-x86_64-logs-v0.tar.gz" '
                              '-C "$toolchain"\n'
                              '(cd "$toolchain"; sha256sum -c SHA256SUMS; test "$(cat mesh-pin.txt)" = "$pin")\n'
                              'export MESH_RT_LIB_PATH="$toolchain/lib/libmesh_rt.a"\n'
                              'export MESH_TEST_RT_LIB_PATH="$toolchain/lib/libmesh_test_rt.a"\n'
                              'docker pull clickhouse/clickhouse-server@sha256:19e2bfe7b6509662a1e92d53d6e5bd818525dab1211cb9717f1fd822134d96b7\n'
                              'python3 -B lib/query/fixtures/clickhouse/run.py --meshc "$toolchain/bin/meshc"\n'}],
        }, "Logs v0 must retain its exact compiler artifact and ordinary fixture")


def validate_synthetic_deploy(document):
    # The deployment-controller gate is deliberately just an offline,
    # disposable unittest lane. Do not inherit any deployment environment,
    # credentials, live-host action, release job, or unclassified step.
    job = document["jobs"]["synthetic-rollback"]
    triggers = document.get("on", document.get("true", {}))
    require(triggers.get("workflow_call") ==
            {"inputs": {"checkout_ref": {"type": "string", "default": ""}}},
            "Synthetic deploy must not receive reusable secrets or other inputs")
    require(set(document) in ({"name", "on", "permissions", "jobs"},
                              {"name", "true", "permissions", "jobs"}) and
            document.get("permissions") == {"contents": "read"} and
            set(job) == {"runs-on", "timeout-minutes", "steps"} and
            job["runs-on"] == "ubuntu-24.04" and job["timeout-minutes"] == 12,
            "Deploy qualification must remain the bounded read-only synthetic job")
    expected_steps = [
        {"uses": "actions/checkout@d23441a48e516b6c34aea4fa41551a30e30af803",
         "with": {"ref": REF, "persist-credentials": False}},
        {"name": "Local disposable deployment-controller regressions (no real hosts)",
         "run": 'set -euo pipefail\n'
                'mkdir "$RUNNER_TEMP/deploy-receipt"\n'
                'python3 -B -m unittest discover -s infra/deploy/tests -v 2>&1 |\n'
                '  tee "$RUNNER_TEMP/deploy-receipt/synthetic.log"\n'},
        {"uses": "actions/upload-artifact@cf430e030ddbb5b0abf93d22962f4752f3646cd9",
         "if": "always()", "with": {"name": "synthetic-deploy-receipt",
                                    "path": "${{ runner.temp }}/deploy-receipt/",
                                    "if-no-files-found": "error"}},
    ]
    require(job.get("steps") == expected_steps,
            "Deploy qualification drifted from the landed synthetic regression and receipt contract")


def validate_local_objectstore(document):
    # This lane may run only the installed bounded loopback MinIO fixture,
    # consuming the candidate-pinned compiler. No live mode or secret inputs.
    triggers = document.get("on", document.get("true", {}))
    require(triggers.get("workflow_call") ==
            {"inputs": {"checkout_ref": {"type": "string", "default": ""}}},
            "Objectstore must not receive reusable secrets or other inputs")
    jobs = document["jobs"]
    require(set(document) in ({"name", "on", "permissions", "jobs"},
                              {"name", "true", "permissions", "jobs"}) and
            document.get("permissions") == {"contents": "read"} and
            jobs["toolchain"] == {"uses": LOCAL_WORKFLOW + "mesh-toolchain.yml",
                                  "with": {"checkout_ref": REF, "artifact_suffix": "-objectstore"}},
            "Objectstore must use only the exact read-only candidate toolchain")
    job = jobs["local-minio"]
    require(set(job) == {"needs", "if", "runs-on", "timeout-minutes", "steps"} and
            job["needs"] == "toolchain" and job["if"] == "${{ always() }}" and
            job["runs-on"] == "ubuntu-24.04" and job["timeout-minutes"] == 25,
            "Objectstore qualification must remain bounded local MinIO")
    expected_steps = [
        {"name": "Require source compiler",
         "env": {"TOOLCHAIN_RESULT": "${{ needs.toolchain.result }}"},
         "run": 'test "$TOOLCHAIN_RESULT" = success'},
        {"uses": "actions/checkout@d23441a48e516b6c34aea4fa41551a30e30af803",
         "with": {"ref": REF, "persist-credentials": False}},
        {"uses": "actions/download-artifact@9000827ccba6bdab643e8b6fd33ac0654aef8333",
         "with": {"pattern": "mesh-toolchain-*-linux-x86_64-objectstore.tar.gz",
                  "path": "${{ runner.temp }}/objectstore-toolchain", "merge-multiple": True}},
        {"name": "Exercise the bounded local fixture using the exact compiler",
         "run": 'set -euo pipefail\n'
                'pin=$(git rev-parse HEAD:vendor/mesh)\n'
                'toolchain="$RUNNER_TEMP/mesh-objectstore"\n'
                'evidence="$RUNNER_TEMP/objectstore-receipt"\n'
                'mkdir "$toolchain" "$evidence"\n'
                'tar -xzf "$RUNNER_TEMP/objectstore-toolchain/mesh-toolchain-$pin-linux-x86_64-objectstore.tar.gz" '
                '-C "$toolchain"\n'
                '(cd "$toolchain"; sha256sum -c SHA256SUMS; test "$(cat mesh-pin.txt)" = "$pin")\n'
                '"$toolchain/bin/meshc" --version | grep -F "(git $pin)"\n'
                'export MESH_RT_LIB_PATH="$toolchain/lib/libmesh_rt.a"\n'
                'export MESH_TEST_RT_LIB_PATH="$toolchain/lib/libmesh_test_rt.a"\n'
                'python3 -B -m unittest discover -s evals/gates/objectstore/tests -v\n'
                '"$toolchain/bin/meshc" test lib/objectstore\n'
                '"$toolchain/bin/meshc" test evals/gates/objectstore\n'
                'docker --host unix:///var/run/docker.sock pull '
                'cgr.dev/chainguard/minio@sha256:35c1d3c16b7c042cf841993813a59533ac5b05638bb0dde72ebef5af8c8104b0\n'
                'python3 -B evals/gates/objectstore/run.py --hosted-smoke --meshc "$toolchain/bin/meshc" \\\n'
                '  --report "$evidence/result.md" 2>&1 | tee "$evidence/run.log"\n'},
        {"uses": "actions/upload-artifact@cf430e030ddbb5b0abf93d22962f4752f3646cd9",
         "if": "always()", "with": {"name": "local-objectstore-receipt",
                                    "path": "${{ runner.temp }}/objectstore-receipt/",
                                    "if-no-files-found": "error"}},
    ]
    require(job.get("steps") == expected_steps,
            "Objectstore qualification drifted from its bounded local receipt contract")


def validate_matcher(document):
    # Exact staged #22 workflow contract. Only checkout_ref is adapted.
    # A changed native campaign, artifact, matrix, or scope is unclassified.
    triggers = document.get("on", document.get("true", {}))
    require(triggers.get("workflow_call") ==
            {"inputs": {"checkout_ref": {"type": "string", "default": ""}}},
            "Matcher must not receive reusable secrets or other inputs")
    jobs = document["jobs"]
    require(set(document) in ({"name", "on", "permissions", "jobs"},
                              {"name", "true", "permissions", "jobs"}) and
            document.get("permissions") == {"contents": "read"} and
            jobs["toolchain"] == {"uses": LOCAL_WORKFLOW + "mesh-toolchain.yml",
                                  "with": {"checkout_ref": REF, "artifact_suffix": "-matcher-perf"}},
            "Matcher must use only the exact read-only candidate toolchain")
    job = jobs["throughput"]
    matcher_implementations(job)
    require(set(job) == {"strategy", "needs", "if", "runs-on", "timeout-minutes", "steps"} and
            job["needs"] == "toolchain" and job["if"] == "${{ always() }}" and
            job["runs-on"] == "ubuntu-24.04" and job["timeout-minutes"] == 45,
            "Matcher qualification must retain the bounded native throughput job")
    expected_steps = [
        {"name": "Require the source compiler job",
         "env": {"TOOLCHAIN_RESULT": "${{ needs.toolchain.result }}"},
         "run": 'test "$TOOLCHAIN_RESULT" = success'},
        {"uses": "actions/checkout@d23441a48e516b6c34aea4fa41551a30e30af803",
         "with": {"ref": REF, "persist-credentials": False}},
        {"uses": "actions/download-artifact@9000827ccba6bdab643e8b6fd33ac0654aef8333",
         "with": {"pattern": "mesh-toolchain-*-linux-x86_64-matcher-perf.tar.gz",
                  "path": "${{ runner.temp }}/gate-toolchain", "merge-multiple": True}},
        {"name": "Extract the exact source-built artifact",
         "run": 'set -euo pipefail\n'
                'pin=$(git rev-parse HEAD:vendor/mesh)\n'
                'toolchain="$RUNNER_TEMP/mesh-gate"\n'
                'mkdir "$toolchain"\n'
                'tar -xzf "$RUNNER_TEMP/gate-toolchain/mesh-toolchain-$pin-linux-x86_64-matcher-perf.tar.gz" '
                '-C "$toolchain"\n'
                '(cd "$toolchain"; sha256sum -c SHA256SUMS; test "$(cat mesh-pin.txt)" = "$pin")\n'
                'echo "MESH_TOOLCHAIN_DIR=$toolchain" >> "$GITHUB_ENV"\n'
                'echo "MESH_REVISION=$pin" >> "$GITHUB_ENV"\n'
                'echo "MESH_RT_LIB_PATH=$toolchain/lib/libmesh_rt.a" >> "$GITHUB_ENV"\n'
                'echo "MESH_TEST_RT_LIB_PATH=$toolchain/lib/libmesh_test_rt.a" >> "$GITHUB_ENV"\n'},
        {"name": "Focused runner regressions",
         "run": "python3 -B -m unittest discover -s evals/gates/loader -p 'test_*.py' -v"},
        {"name": "Capture runner context before matcher execution",
         "run": 'set -euo pipefail\n'
                'mkdir -p "$RUNNER_TEMP/matcher-receipts"\n'
                'python3 -B evals/gates/loader/runner_context.py > "$RUNNER_TEMP/matcher-receipts/runner-before.json"\n'},
        {"name": "Build optimized implementation and run one-million-line five rounds",
         "env": {"IMPLEMENTATION": "${{ matrix.implementation }}"},
         "run": 'set -euo pipefail\n'
                'mkdir -p "$RUNNER_TEMP/matcher-receipts"\n'
                '{\n'
                '  git rev-parse HEAD\n'
                '  git rev-parse HEAD:vendor/mesh\n'
                '  "$MESH_TOOLCHAIN_DIR/bin/meshc" build --opt-level 2 --output "$RUNNER_TEMP/matcher-binary" '
                '"evals/gates/loader/$IMPLEMENTATION"\n'
                '  python3 -B evals/gates/loader/run.py "$RUNNER_TEMP/matcher-binary" '
                '--implementation "$IMPLEMENTATION" --smoke\n'
                '  python3 -B evals/gates/loader/run.py "$RUNNER_TEMP/matcher-binary" '
                '--implementation "$IMPLEMENTATION" --rounds 5\n'
                '} 2>&1 | tee "$RUNNER_TEMP/matcher-receipts/$IMPLEMENTATION.txt"\n'},
        {"name": "Capture runner context after matcher execution",
         "if": "always()",
         "run": 'set -euo pipefail\n'
                'mkdir -p "$RUNNER_TEMP/matcher-receipts"\n'
                'if test -f evals/gates/loader/runner_context.py; then\n'
                '  python3 -B evals/gates/loader/runner_context.py > "$RUNNER_TEMP/matcher-receipts/runner-after.json"\n'
                'else\n'
                '  printf \'%s\\n\' \'{"status":"checkout-unavailable"}\' > "$RUNNER_TEMP/matcher-receipts/runner-after.json"\n'
                'fi\n'},
        {"uses": "actions/upload-artifact@cf430e030ddbb5b0abf93d22962f4752f3646cd9",
         "if": "always()", "with": {"name": "matcher-${{ matrix.implementation }}-receipt",
                                    "path": "${{ runner.temp }}/matcher-receipts/",
                                    "if-no-files-found": "error"}},
    ]
    require(job.get("steps") == expected_steps,
            "Matcher qualification drifted from the exact native five-round and artifact contract")


def inventory(root):
    workflows = load_workflows(root)
    read_only(workflows[AUTOMATION].get("permissions"), AUTOMATION)
    hourly = workflows[AUTOMATION]["jobs"]
    gate_ids = {lane for lane, _ in LANES.values()} | {"image"}
    exact_set(hourly, gate_ids | CONTROL, "Hourly caller jobs")
    require(hourly["prepare"].get("needs") == "test" and
            hourly["prepare"].get("if") == ("github.ref == 'refs/heads/main' && "
            "(github.event_name == 'schedule' || github.event_name == 'workflow_dispatch')"),
            "Prepare no longer requires initial coverage qualification on main")
    expected = {"test", "prepare", "image"}
    for filename, (lane, jobs) in LANES.items():
        document = workflows[filename]
        read_only(document.get("permissions"), filename)
        exact_set(document["jobs"], jobs, f"{filename} jobs")
        schema = input_schema(document)
        require(schema.get("checkout_ref", {}).get("type") == "string",
                f"{filename}: exact checkout input missing")
        for job_id, job in document["jobs"].items():
            validate_checkout(filename, job_id, job)
        if filename == LOADER:
            validate_loader(document, schema)
        if filename == DEPLOY:
            validate_synthetic_deploy(document)
        if filename == OBJECTSTORE:
            validate_local_objectstore(document)
        if filename == MATCHER:
            validate_matcher(document)
        if filename in {QUERY_LOGS, QUERY_SCHEMA}:
            validate_query(document, filename)
        if filename == MESH_LAWS:
            validate_split_conformance(document)
            validate_r7_sources(root)
            require(document["jobs"]["laws"]["env"].get("BASE_SHA") ==
                    "${{ inputs.baseline_ref || github.event.pull_request.base.sha }}",
                    "Law preservation inventory no longer uses the trusted input")
        if filename == "track-ownership.yml":
            ownership_steps = document["jobs"]["track-ownership"]["steps"]
            exact_step = [step for step in ownership_steps
                          if step.get("name") == "Check the exact gitlink-only candidate against its trusted base"]
            require(len(exact_step) == 1 and exact_step[0].get("if") == "inputs.checkout_ref != ''" and
                    exact_step[0].get("env") == {"BASE": "${{ inputs.baseline_ref }}",
                                                  "HEAD_SHA": "${{ inputs.checkout_ref }}"},
                    "Track ownership no longer compares exact candidate and trusted base")
        caller = hourly[lane]
        read_only(caller.get("permissions"), lane)
        require("secrets" not in caller, f"Unexpected inherited secrets: {lane}")
        require(caller.get("uses") == LOCAL_WORKFLOW + filename and
                caller.get("needs") == "prepare" and caller.get("if") == WHEN_NEEDED,
                f"{lane}: wrong reusable route")
        if filename in {MESH_LAWS, QUERY_LOGS, QUERY_SCHEMA}:
            require(job_name(lane, caller) == lane, f"{lane}: changed literal caller identity")
        inputs = {"checkout_ref": HEAD_REF}
        if filename in {"mesh-laws.yml", "track-ownership.yml"}:
            require(schema.get("baseline_ref", {}).get("type") == "string",
                    f"{filename}: trusted baseline input missing")
            inputs["baseline_ref"] = BASE_REF
        if filename == LOADER:
            inputs["mesh_revision"] = UPSTREAM_REF
        if filename == "mesh-toolchain.yml":
            inputs["artifact_suffix"] = "-build-image"
        require(caller.get("with") == inputs, f"{lane}: wrong exact-head/base inputs")
        names = list(expand(workflows, filename, (job_name(lane, caller),)))
        require(len(names) == len(set(names)) and not expected.intersection(names),
                f"Duplicate expanded job identity: {lane}")
        expected.update(names)

    image_workflow = workflows[IMAGE]["jobs"]
    exact_set(image_workflow, IMAGE_JOBS, f"{IMAGE} jobs")
    producer = image_workflow["toolchain"]
    require(producer.get("uses") == LOCAL_WORKFLOW + "mesh-toolchain.yml" and
            producer.get("with") == {"checkout_ref": "${{ github.sha }}", "artifact_suffix": "-build-image"},
            "Image producer no longer matches hourly toolchain")
    # The original nonpublishing image job, with only its checkout and DAG
    # adapted. Changes to its checks must be reflected here or coverage fails.
    image = dict(image_workflow["verify-image"])
    image["needs"] = ["prepare", "toolchain"]
    image["if"] = WHEN_NEEDED
    image["steps"][0]["with"]["ref"] = HEAD_REF
    read_only(hourly["image"].get("permissions"), "image")
    require(hourly["image"] == image, "Hourly image verification drifted from the installed PR gate")
    # Explicit exclusion: publish-image is main-only release, not qualification.
    # No package-write permission is inherited by hourly lanes.
    require(image_workflow["publish-image"].get("if") ==
            "github.ref == 'refs/heads/main' && (github.event_name == 'push' || github.event_name == 'workflow_dispatch')",
            "Image publication condition changed; reclassify before continuing")

    qualification_deps = gate_ids | {"prepare"}
    exact_set(hourly["qualification"]["needs"], qualification_deps, "Qualification result dependencies")
    require(hourly["qualification"].get("if") == "${{ always() && " + WHEN_NEEDED + " }}",
            "The receipt must inspect every attempted candidate")
    exact_set(hourly["integrate"]["needs"], {"prepare", "qualification"}, "Integration dependencies")
    exact_set(hourly["track-failure"]["needs"], qualification_deps | {"qualification"}, "Failure reporting dependencies")
    require(hourly["integrate"].get("if") == WHEN_NEEDED + " && needs.qualification.result == 'success'",
            "Integration no longer requires the complete receipt")
    return sorted(qualification_deps), sorted(expected)


def verify_receipt(root, *, base, head, upstream, pr, repository, run_id, attempt,
                   needs, run, jobs):
    required_deps, expected = inventory(root)
    require(all(HEX.fullmatch(sha) for sha in (base, head, upstream)) and head != base,
            "Malformed candidate identity")
    require(pr.isdecimal() and int(pr) > 0 and run_id > 0 and attempt > 0, "Malformed run identity")
    exact_set(needs, required_deps, "Caller results")
    require(all(entry.get("result") == "success" for entry in needs.values()),
            "At least one caller failed, was skipped or cancelled")
    outputs = needs["prepare"].get("outputs", {})
    require(all(outputs.get(k) == v for k, v in {
        "needed": "true", "base": base, "head": head, "upstream": upstream, "pr": pr,
    }.items()), "Prepare outputs do not identify this candidate")
    # Reusable calls are part of the triggering (base) run, not independent
    # PR events. Their checkout inputs above bind the tested candidate HEAD.
    require(run.get("id") == run_id and run.get("run_attempt") == attempt and
            run.get("path") == ".github/workflows/" + AUTOMATION and run.get("head_sha") == base and
            run.get("head_branch") == "main" and run.get("event") in {"schedule", "workflow_dispatch"} and
            run.get("repository", {}).get("full_name") == repository,
            "Actions run identity does not match this exact main workflow attempt")
    entries = jobs.get("jobs")
    require(isinstance(entries, list) and jobs.get("total_count") == len(entries) and len(entries) <= 100,
            "Incomplete Actions job inventory")
    names = [entry.get("name") for entry in entries]
    require(len(names) == len(set(names)), "Duplicate Actions job name")
    allowed = set(expected) | {"qualification", "integrate", "track-failure"}
    require(set(expected).issubset(names) and set(names).issubset(allowed),
            f"Actions job inventory mismatch: missing={sorted(set(expected) - set(names))}, extra={sorted(set(names) - allowed)}")
    verified = {}
    ids = set()
    for entry in entries:
        name = entry["name"]
        require(isinstance(entry.get("id"), int) and entry["id"] > 0 and entry["id"] not in ids and
                entry.get("run_id") == run_id and entry.get("run_attempt") == attempt and entry.get("head_sha") == base,
                f"{name}: stale, duplicate or foreign Actions job identity")
        ids.add(entry["id"])
        if name in expected:
            require(entry.get("status") == "completed" and entry.get("conclusion") == "success",
                    f"{name}: required job did not complete successfully")
            verified[name] = entry["id"]
    return {"repository": repository, "run_id": run_id, "run_attempt": attempt, "base": base,
            "head": head, "upstream": upstream, "pr": pr, "jobs": verified}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", default=".")
    sub = parser.add_subparsers(dest="command", required=True)
    sub.add_parser("inventory")
    verify = sub.add_parser("verify")
    for name in ("base", "head", "upstream", "pr", "repository", "needs", "run", "jobs"):
        verify.add_argument("--" + name, required=True)
    verify.add_argument("--run-id", type=int, required=True)
    verify.add_argument("--attempt", type=int, required=True)
    args = parser.parse_args()
    try:
        if args.command == "inventory":
            deps, jobs = inventory(args.root)
            receipt = {"required_callers": deps, "required_actions_jobs": jobs,
                       "excluded_release": f"{IMAGE}:publish-image"}
        else:
            receipt = verify_receipt(args.root, base=args.base, head=args.head, upstream=args.upstream,
                                     pr=args.pr, repository=args.repository, run_id=args.run_id,
                                     attempt=args.attempt, needs=json.loads(args.needs),
                                     run=json.loads(Path(args.run).read_text()),
                                     jobs=json.loads(Path(args.jobs).read_text()))
        print(json.dumps(receipt, indent=2, sort_keys=True))
    except (ValueError, KeyError, TypeError, AttributeError, OSError, subprocess.CalledProcessError) as exc:
        print(f"D19 qualification: {exc}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
