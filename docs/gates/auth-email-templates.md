# T1.5.5 — first email templates

**Status (2026-12-01):** reference snapshots, contract regressions and static
recovery checks passed. Native Mesh tests and law verification remain an
open hosted gate. No email delivery or auth-flow check is claimed here.

## Recovered artifact

- All nine files from `43039ee40dda5ca333b873b8609d5ea89fa28940` (the
  original T1.5.5 change) are restored as identical Git blob contents:
  the README, manifest, Node verifier, both plain-text emails, both JSON
  fixtures, and both golden snapshots. No copy, slot names or snapshots
  were regenerated.
- `templates/email_template.mpl` recovers the `EmailTemplate` module
  and `templates/tests/email_template.test.mpl` recovers and extends the
  native regression suite from `6459afa605a0cd822415079fd8a4e872e797e668`
  (`lib/magiclink/email_template.mpl` and its tests). The standalone
  `templates/mesh.toml` package (`bind-templates`) has no package
  dependencies. Callers supply source text and an exact
  `Map<String, String>`; no auth, provider, database or network code is
  imported.
- The historical single-pass substitution and ASCII name grammar are
  retained. Missing or extra keys, empty or CR/LF/NUL-containing slot
  values, and malformed delimiters fail closed. Values are never rescanned.
  `email_content` now also rejects trim-empty subjects and bodies,
  without trimming the successfully returned content.
- The native snapshot tests read the actual files and decode the
  **whole** JSON fixture to a map, not just the declared keys. They
  compare both rendered text and the reassembled subject/body with each
  original golden. Each test also rejects an extra entry and each
  missing key on that real fixture; a separate decoder test checks that
  an unknown input key survives JSON decoding.

## Checks run locally

From the repository root, using Node v26.14.0:

```sh
node templates/verify.mjs
node --test templates/tests/reference.test.mjs
```

Both commands exited 0:

```text
PASS email/magic_link (4 slots) -> snapshots/email/magic_link.txt
PASS email/member_invitation (7 slots) -> snapshots/email/member_invitation.txt
PASS contract self-tests (7 groups)
Verified 2 templates against snapshots.
tests 8
pass 8
fail 0
```

The eight additional Node tests check adjacent/repeated/end slots, literal
braces and UTF-8 values, ASCII head/tail boundaries, empty/CR/LF/NUL values,
missing and extra keys, malformed delimiters, malformed and trim-empty
subject/body, preserved subject/body bytes, and both real fixture
snapshots with extra and missing keys. The original verifier also checks
the file inventory, exact declared slot sets, line endings and safe
synthetic fixture values.

A Python static comparison read all nine blob contents directly from
`git ls-tree -r 43039ee templates` / `git cat-file blob` and compared
them byte-for-byte with the checkout: **9/9 identical**. In particular,
the snapshot blob IDs are unchanged:

| Golden | Git blob |
| --- | --- |
| `templates/snapshots/email/magic_link.txt` | `31327c26efe4a9d0297d2e7dcc54e0baf26916ec` |
| `templates/snapshots/email/member_invitation.txt` | `1fe0aa906a15aa5a94c891db9a0fd2910909fdee` |

Python `tomllib` also parsed `templates/mesh.toml` and asserted the
package name, absence of dependencies and exact
`[verify] law_roots = ["laws"]` configuration. The active and pending
law files are in distinct roots. The 17 scoped paths passed static UTF-8,
LF, final-newline and trailing-whitespace checks.

## Hosted qualification still required

The implementation host has no `meshc` on PATH
(`command -v meshc` exited 1). `git submodule status vendor/mesh`
reported `-61f423a8a32eff8ab929df84c10411b17e5ff088 vendor/mesh`
(uninitialized). No toolchain was installed or built here. The Node
results are not native execution evidence.

On the current recorded and qualified D19 Mesh toolchain, from the
repository root, run:

```sh
meshc test templates/tests/email_template.test.mpl
(cd templates && meshc verify . --json)
```

The native run must pass both real snapshot comparisons and their key
mutations, the decoder regression, and the delimiter/value/name/email
regressions. Verify the two actual scalar predicates in
`templates/laws/slot_characters.law`, and retain the ordinary CI
trusted-baseline preservation and nightly proof/replay checks. The
String/Bytes/Map/Result obligations in
[`templates/laws-pending/`](../../templates/laws-pending/README.md)
are tracked under [M17 #41](https://github.com/snowdamiz/bind/issues/41);
they remain outside the normal verification root pending qualification.
No Mesh law verdict has been obtained here.

## Deferred to T1.5.2

The recovered magic-link fixture and golden use the synthetic
`https://app.bind.example/login/magic?token=...` URL. The historical
`6459afa:lib/magiclink/magic_link.mpl` constructs
`#{config.app_origin}/login/confirm?token=...` instead. Choosing and
exercising the actual sign-in route, provider delivery, browser binding,
one-use behavior and expiry belongs to **T1.5.2**, not this template
recovery. T1.5.5 treats the URL as an opaque caller-supplied slot value
and preserves the existing fixture/copy; invitation delivery is likewise
outside this check.
