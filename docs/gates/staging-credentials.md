# Staging credential delivery (T0.4.4)

## 2026-12-02 integration of PR #24

The focused local checks passed. The real systemd qualification for the
updated PR and the staging host acceptance are still open.

- Previous PR head: `6b669f5f9d5d2170ace347854d5bcbcc10af113c`.
- Exact integrated `main`: `aab712f180573ddeb6b3069c210e7307252b2c0d`.
- Recorded Mesh gitlink: `f8050490b4c5729505fa6028deaa2dd2607fb789` (inherited from `main`, not built here).
- Machine: macOS arm64, Python 3.13.16, Node 26.14.0. The tests used disposable local files and synthetic values only.

### Direct Mesh TLS contract

The host profiles match the landed [staging OpenTofu topology](../../infra/tofu/README.md).
`gateway` and `loader` run on the gateway host. `api`, `worker`, and the
restricted sandbox worker run on the API host. The two public Mesh units
each receive their own origin certificate and private key via unit-specific
encrypted credentials and `%d` file paths. No other unit receives the TLS
pair. A new test checks the host selection and generated drop-in mappings
against D21, independently of the generated drop-in parity check.

The current `main` gateway and API binaries serve health checks only. The
credential path contract does not prove that either binary serves TLS or
loads secrets into Mesh's `Secret` type.

### Current local evidence

Commands run from the repository root:

| Command | Result |
| --- | --- |
| `python3 -B infra/secrets/scripts/render-dropins.py --check` | PASS, 5 generated drop-ins |
| `python3 -B infra/secrets/scripts/audit-secrets.py` | PASS, credential policy and SOPS structure |
| `python3 -B -m unittest discover -s infra/secrets/tests -v` | PASS, 19 tests (including the D21 contract test) |
| `bash -n infra/secrets/scripts/roundtrip-test.sh` | PASS |
| `node scripts/check-track-ownership.mjs --base origin/main --head HEAD --labels shared` | PASS with the existing `shared` label |
| `git diff --check origin/main...HEAD` | PASS |

The focused tests check the synthetic payload partition, shared-token agreement,
atomic installation and rollback, encrypted-store permissions, and generated
unit configuration. They exercise the service probe with synthetic files and
mocked identities. They do not run a real service manager or prove kernel
enforcement of the isolation policy on this machine.

The credential delivery code, manifest, generated drop-ins, hosted workflow,
and real systemd fixture and probe are unchanged from the previous PR head.
The only credential test change is the additional D21 assertion.

### Historical and pending qualification

The previous PR reported 14 local Docker checks with ephemeral SOPS and age
keys and isolated systemd credentials. That is historical evidence; the
integration did not rerun or independently verify that Docker result. The
local machine was under concurrent load (load average above 50) and lacked
SOPS and age on PATH. No container, root command, or system configuration
change was attempted in this pass.

The previous [credentials job](https://github.com/snowdamiz/bind/actions/runs/46739353629/job/142971897220)
and [bootstrap job](https://github.com/snowdamiz/bind/actions/runs/46739353604/job/142971896641)
both concluded `failure` with no recorded steps. The credential job log was
unavailable. These results do not establish a source failure or prove that
billing caused the failures.

The existing hosted Ubuntu 24.04 workflow must still run the real isolated
systemd gate on the updated head. It checks the generated drop-ins, two
synthetic encrypted generations, name binding, byte identity, seven live
unit instances with five dedicated identities, cross-unit credential
separation, and rollback. The store installation and generation inspection
enforce owner and mode checks. All applicable current CI checks and fresh
independent Sol review remain required.

Founder-controlled acceptance is separate. It requires approved recipients,
role-scoped real credentials, encrypted host volume and scoped delivery
authorization, effective service units, direct Mesh TLS and actual consumer
and role verification. No real credential or staging host was accessed.
T0.4.4's named check (no process reads a secret from a plaintext environment
file) remains open for the real staging services. PR #25 and PR #61 remain
dependent; this pass changes neither.
