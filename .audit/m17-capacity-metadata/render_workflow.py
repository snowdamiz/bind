"""Local source generator. Runtime has no checkout or external source."""
import hashlib
from pathlib import Path

HERE=Path(__file__).resolve().parent
ROOT=HERE.parents[1]
BRANCH="diagnostic/m17-eq-capacity-metadata-19adfd7d"
BASE="bind-m17-eq-capacity-metadata"
SCOPE_KEYS=("EXPECTED_HEAD","GITHUB_REPOSITORY","GITHUB_REPOSITORY_ID","GITHUB_EVENT_NAME",
    "GITHUB_REF_TYPE","GITHUB_REF_NAME","GITHUB_REF","GITHUB_WORKFLOW","GITHUB_WORKFLOW_REF",
    "GITHUB_RUN_ATTEMPT","GITHUB_SERVER_URL","GITHUB_API_URL","RUNNER_ENVIRONMENT",
    "RUNNER_OS","RUNNER_ARCH","ImageOS","ImageVersion","GITHUB_SHA","GITHUB_WORKFLOW_SHA",
    "GITHUB_RUN_ID","RUNNER_NAME","RUNNER_TEMP","GITHUB_EVENT_PATH")
SAMPLE_KEYS=("EXPECTED_HEAD","RUNNER_TEMP")


def inline(filename,keys,tag):
    raw=(HERE/filename).read_bytes()
    source=raw.decode()
    lines=["          set -euo pipefail","          umask 077",
           "          # Exact embedded "+filename+" SHA-256: "+hashlib.sha256(raw).hexdigest(),
           "          /usr/bin/env -i LC_ALL=C.UTF-8 \\"]
    lines.extend('            '+key+'="$'+key+'" \\' for key in keys)
    lines.append("            /usr/bin/python3 -I -B - <<'"+tag+"'")
    lines.extend("          "+line if line else "" for line in source.splitlines())
    lines.append("          "+tag)
    return "\n".join(lines)+"\n"


def render():
    return f'''# LOCAL METADATA-ONLY MANUAL DIAGNOSTIC. NEVER MERGE.
# Separate source-review candidate: no checkout, ordinary producer, build,
# compiler, mount, workload allocation or credential access.
# External independent exact-head review and one-shot authorization REQUIRED.
name: Mesh toolchain

on:
  workflow_dispatch:
    inputs:
      expected_head:
        description: Exact independently reviewed one-shot metadata-only commit
        required: true
        type: string

permissions: {{}}

concurrency:
  group: bind-m17-eq-capacity-metadata-19adfd7d
  cancel-in-progress: false

jobs:
  capacity-metadata:
    if: >-
      github.repository == 'snowdamiz/bind' &&
      github.event_name == 'workflow_dispatch' &&
      github.ref == 'refs/heads/{BRANCH}' &&
      github.run_attempt == '1' &&
      github.sha == inputs.expected_head
    runs-on: ubuntu-24.04
    timeout-minutes: 3
    defaults:
      run:
        shell: bash
    env:
      EXPECTED_HEAD: ${{{{ inputs.expected_head }}}}
    steps:
      - name: Exact nonprivileged manual scope and independent bounded HOLD marker
        id: scope
        timeout-minutes: 1
        run: |
'''+inline("scope.py",SCOPE_KEYS,"PY_SCOPE")+'''      - name: Single read-only capacity observation (complete PASS or HOLD)
        id: sample
        timeout-minutes: 1
        run: |
'''+inline("sample.py",SAMPLE_KEYS,"PY_SAMPLE")+f'''      - name: Upload only complete manifest-bound metadata sample
        if: ${{{{ always() && steps.scope.outcome == 'success' && steps.sample.outcome == 'success' }}}}
        uses: actions/upload-artifact@cf430e030ddbb5b0abf93d22962f4752f3646cd9 # v7.0.2
        with:
          name: m17-eq-capacity-metadata-${{{{ github.run_id }}}}-${{{{ github.run_attempt }}}}
          path: ${{{{ runner.temp }}}}/{BASE}/sealed
          retention-days: 7
          if-no-files-found: error

      - name: Upload only separate bounded HOLD marker on incomplete sample
        if: ${{{{ always() && steps.scope.outcome == 'success' && steps.sample.outcome != 'success' }}}}
        uses: actions/upload-artifact@cf430e030ddbb5b0abf93d22962f4752f3646cd9 # v7.0.2
        with:
          name: m17-eq-capacity-incomplete-${{{{ github.run_id }}}}-${{{{ github.run_attempt }}}}
          path: ${{{{ runner.temp }}}}/{BASE}/failure/status.json
          retention-days: 7
          if-no-files-found: error
'''


if __name__=="__main__":
    (ROOT/".github/workflows/mesh-toolchain.yml").write_text(render())
