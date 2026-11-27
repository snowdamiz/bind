# T5.1.2 funnel breakdown gate

Passed on Apple Silicon with Mesh at `61f423a8a32eff8ab929df84c10411b17e5ff088`
and ClickHouse `26.3.72.6`. The fixture applied the committed migrations
and executed the generated SQL with `bind_dash_role`, read-only access,
the project setting, and the project quota key.

```sh
MESHC=.build/toolchain/bin/meshc python3 -B lib/query/kinds/funnel/fixtures/verify.py
```

| Case | Verified step counts |
| --- | --- |
| Starts in different groups | `basic` [1, 0, 0] and `pro` [2, 2, 2]. A restart opened its own window and a finish at the window boundary counted. |
| Tied starts | `tie-left` and `tie-right` each returned [2, 1, 1]. A later step at the start timestamp could not advance either path. |
| Nullable registry dimension | NULL [1, 1, 1] and empty string [1, 1, 0]. The v2 parser slot contributed to the same `pro` group as the v1 overflow slot. |
| Actor and account identity | `account-split` returned [2, 1, 0] by actor and [1, 1, 1] by account. |
| Visibility and deletion | `replacement` [1, 1, 1]. Pending, superseded, and record-deleted starts created zero groups. Project deletion returned zero rows. |
| Tenant scope | Project 1's `tenant` [1, 1, 0], project 2's `other-tenant` [1, 1, 1], and zero rows with a mismatched project setting. |

Both ungrouped SQL and binding goldens matched, and the ungrouped queries
passed their ClickHouse checks. The grouped SQL and binding golden and
Mesh validation checks passed. The fixture removed its temporary
executable, container, volume, and network. [Caller contract](../../lib/query/kinds/funnel/README.md)
