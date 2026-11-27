#!/usr/bin/env python3
"""Replay the closed Mesh IR decoder without storage or a browser."""

from copy import deepcopy
import json
import os
from pathlib import Path
import subprocess
from tempfile import TemporaryDirectory

HERE = Path(__file__).resolve().parent
EXAMPLE = HERE.parents[2] / "schema/fixtures/valid/query-section7-series.json"
SCALAR = EXAMPLE.with_name("query-01-scalar.json")


def main():
    with TemporaryDirectory(prefix="bind-series-ir-") as temp:
        binary = Path(temp) / "series-ir"
        document = Path(temp) / "query.json"
        subprocess.run([os.environ.get("MESHC", "meshc"), "build", HERE / "mesh", "-o", binary],
                       check=True, timeout=120)

        def decode(raw, expected=None):
            document.write_text(raw)
            result = subprocess.run([binary, document], capture_output=True, text=True, timeout=10)
            if expected is None:
                assert result.returncode == 1 and result.stdout, (raw, result)
            else:
                assert result.returncode == 0 and result.stdout.strip() == expected, (raw, result)

        query = json.loads(EXAMPLE.read_text())
        decode(EXAMPLE.read_text(), "revenue,orders,aov")
        count = [{"name": "total", "agg": "count"}]
        decode(SCALAR.read_text(), "revenue,orders,aov")
        scalar = {"kind": "scalar", "source": {"scope": "project"}, "measures": count}
        decode(json.dumps(scalar), "total")
        for bad in (
            scalar | {"time": {"range": "7d", "interval": "auto"}},
            scalar | {"group_by": []},
            scalar | {"limit": 1},
            scalar | {"time": None},
        ):
            decode(json.dumps(bad))
        project = query | {"source": {"scope": "project"}, "measures": count, "group_by": ["event", "template"]}
        decode(json.dumps(project), "total")
        multi = query | {"source": {"events": [query["source"]["event"], "evt_Second"]}, "measures": count}
        decode(json.dumps(multi), "total")
        decode(json.dumps(multi | {"time": {"from_ns": "1796000000000000000", "until_ns": "1796000000000000001"}}),
               "total")
        for bad in (
            query | {"project_id": None},
            query | {"source": query["source"] | {"scope": "project"}},
            query | {"source": {"event": "evt_x"}},
            query | {"time": query["time"] | {"from_ns": "0", "until_ns": "1"}},
            query | {"time": query["time"] | {"compare": "year_over_year"}},
            query | {"time": {"from_ns": 0, "until_ns": "1"}},
            query | {"group_by": ["env", "env"]},
            project | {"group_by": ["fld_Unknown"]},
            query | {"filters": [{"field": "env", "op": "in", "value": []}]},
            query | {"filters": [{"field": "env", "op": "eq", "value": "prod", "tenant": None}]},
            query | {"filters": [{"field": "severity", "op": "gt", "value": 17.5}]},
            query | {"filters": [{"field": "severity", "op": "exists", "value": False}]},
            query | {"measures": count + count},
            query | {"measures": count + [{"name": "bad", "formula": "sqrt(total)"}]},
            query | {"measures": count + [{"name": "bad", "formula": "total +"}]},
            query | {"measures": [{"name": "sum", "agg": "sum", "field": "severity"}]},
            query | {"limit": 10},
        ):
            decode(json.dumps(bad))
        duplicate = EXAMPLE.read_text().replace('"compare":', '"range": "1s", "compare":')
        decode(duplicate)
        nested = deepcopy(query)
        nested["measures"][-1]["agg"] = "count"
        decode(json.dumps(nested))
        decode('{"kind":')
    print("PASS closed scalar and series IR, exact time variants, project and event sources, formulas and malformed rejection")


if __name__ == "__main__":
    main()
