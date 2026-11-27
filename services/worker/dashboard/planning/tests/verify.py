#!/usr/bin/env python3
"""Build and run the planner contract fixture with the Bind Mesh pin."""

import json
import os
from pathlib import Path
import shutil
import subprocess
from tempfile import TemporaryDirectory

HERE = Path(__file__).resolve().parent


def schema_from(lines, prefix):
    return json.loads(next(line.removeprefix(prefix) for line in lines if line.startswith(prefix)))


def check_schemas(lines):
    schema = schema_from(lines, "SCHEMA ")
    definitions = schema["$defs"]
    assert schema["additionalProperties"] is False
    assert schema["required"] == ["run", "base_revision", "ops"]
    assert schema["properties"]["run"]["enum"] == ["run_fixture"]
    assert schema["properties"]["base_revision"]["enum"] == ["157"]
    assert definitions["existing_page"]["enum"] == ["pg_a", "pg_b"]
    assert definitions["existing_section"]["enum"] == ["sec_a", "sec_b"]
    assert definitions["item"]["enum"] == ["itm_anchor", "itm_chart", "itm_move", "itm_note", "itm_retire"]
    assert definitions["new_page"]["enum"] == [f"p{i}" for i in range(1, 9)]
    assert set(definitions["new_section"]["enum"]) == {f"s{i}" for i in range(1, 33)}
    assert definitions["field"]["enum"] == ["fld_money", "fld_prior", "fld_region"]
    ids = definitions["candidate"]["enum"]
    assert ids == [f"c{i:02}" for i in range(1, len(ids) + 1)]
    assert definitions["bindings"]["additionalProperties"] is False
    scalar_ids = definitions["bindings"]["patternProperties"]["^[a-z][a-z0-9_]{0,63}$"]["enum"]
    assert len(scalar_ids) == 1 and set(scalar_ids) <= set(ids)

    alternatives = schema["properties"]["ops"]["items"]["anyOf"]
    option_variants = next(branch["anyOf"] for branch in alternatives if "anyOf" in branch)
    operation_variants = [branch for branch in alternatives if "anyOf" not in branch] + option_variants
    assert {branch["properties"]["op"]["enum"][0] for branch in operation_variants} == {
        "add_page", "add_section", "add_item", "set_text", "set_option", "replace_item",
        "move_item", "retire_item", "add_note", "set_filter_bar",
    }
    assert all(branch["additionalProperties"] is False for branch in operation_variants)
    assert {
        (branch["properties"]["option"]["enum"][0], value)
        for branch in option_variants for value in branch["properties"]["value"]["enum"]
    } == {
        ("breakdown", "fld_region"), ("time.range", "7d"), ("time.range", "30d"),
        ("time.range", "90d"), ("compare", True), ("compare", False), ("chart.style", "area"),
    }

    cap = schema_from(lines, "CAP_SCHEMA ")
    assert cap["$defs"]["candidate"]["enum"] == [f"c{i:02}" for i in range(1, 41)]
    empty = schema_from(lines, "EMPTY_SCHEMA ")
    assert empty["properties"]["base_revision"]["enum"] == [None]
    for kind in ("candidate", "existing_page", "existing_section", "item", "field"):
        assert empty["$defs"][kind] == {"not": {}}
    print("PASS response schema closure, authorized enums and option values, including empty and 40-candidate runs")


def main():
    with TemporaryDirectory(prefix="bind-dashboard-planning-") as directory:
        scratch = Path(directory)
        source = scratch / "mesh"
        shutil.copytree(HERE / "mesh", source)
        planning = json.dumps(str(HERE.parent))
        (source / "mesh.toml").write_text(
            '[package]\nname = "bind-dashboard-planning-fixture"\nversion = "0.1.0"\n'
            f'[dependencies]\nbind-dashboard-planning = {{ path = {planning} }}\n'
        )
        binary = scratch / "fixture"
        subprocess.run(
            [os.environ.get("MESHC", "meshc"), "build", source, "-o", binary],
            cwd=scratch, check=True, timeout=180,
        )
        completed = subprocess.run([binary], cwd=scratch, check=True, timeout=30, text=True, stdout=subprocess.PIPE)
        lines = completed.stdout.splitlines()
        for line in lines:
            if line.startswith("PASS "):
                print(line)
        check_schemas(lines)


if __name__ == "__main__":
    main()
