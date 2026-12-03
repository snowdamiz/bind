"""Offline check of one coordinator decision. Input is an evidence snapshot, not a gate verdict.

See test_delivery_guard.py for complete snapshots. Supply facts, not predictions:
- "independent_scope": useful scope on main or its necessary dependency base.
- "review_exact", "ordinary_qualified", "base_current": actual current
  independent review and applicable pre-PR evidence for candidate and base.
- "exact_pr_checks", "merge_scope_qualified", "merge_authorized": actual
  required PR-event checks, applicable merge-scope qualification, and ordinary
  merge authority/permissions. False is not qualified; never infer these from
  a local test or a prior head. Task acceptance is separate.
- "governance"/"blocker" queue classes mean an explicitly requested governance
  change/an indispensable queue-unlocking blocker. "exception" records reason
  and supporting evidence; "d19" means the verified automated gitlink-only bump.
- "base_unit": actual stack parent, or null for a direct main-based unit.
  An edge identifies the necessary input and its evidence. Gate history holds
  prior attempts in chronological order, including logical gate, exact root,
  receipt, and any dependency/finding cited to justify a new stage. Record
  "dependency_evidence" from the edge, not just the downstream unit name.
- "running_gate", if present, identifies an actually live named gate by
  gate, handle, candidate, and base. A pending check is not a live handle.
The caller retains and updates the snapshot. This tool does not verify receipts.
"""

import argparse
import json
import re
from graphlib import CycleError, TopologicalSorter
from pathlib import Path


class InvalidDecision(ValueError):
    pass


def require(condition, message):
    if not condition:
        raise InvalidDecision(message)


def named(value):
    return isinstance(value, str) and bool(value.strip())


def fields(obj, names):
    require(isinstance(obj, dict), "expected an object")
    for name in names.split():
        require(named(obj.get(name)), f"missing {name}")


def flags(obj, names):
    require(isinstance(obj, dict), "expected an object")
    for name in names.split():
        require(type(obj.get(name)) is bool, f"missing or unknown flag: {name}")


def acyclic(nodes, edges):
    graph = {node: set() for node in nodes}
    for before, after in edges:
        require(before in graph and after in graph, "unknown dependency endpoint")
        require(before != after, "self dependency")
        graph[after].add(before)
    try:
        tuple(TopologicalSorter(graph).static_order())
    except CycleError as error:
        raise InvalidDecision("dependency cycle") from error


def phase_graph(roadmap):
    """Read the actual roadmap's Mermaid phase graph; fail on unparsed edges."""
    block = roadmap.split("## Dependency graph", 1)[1].split("```mermaid", 1)[1].split("```", 1)[0]
    edges = []
    for line in block.strip().splitlines():
        if line.strip() == "flowchart LR":
            continue
        match = re.fullmatch(r'\s*(P\d+)(?:\["[^"]+"\])?\s*-->\s*(P\d+)(?:\["[^"]+"\])?\s*', line)
        require(match is not None, f"unparsed phase edge: {line}")
        edges.append(match.groups())
    require(bool(edges), "empty phase graph")
    nodes = {node for edge in edges for node in edge}
    acyclic(nodes, edges)
    return nodes, edges


def check(snapshot):
    """Raise InvalidDecision for a disallowed next action, otherwise return None."""
    require(isinstance(snapshot, dict) and all(key in snapshot for key in
            ("queue", "units", "dependencies", "action")), "missing decision snapshot fields")
    queue, units, edges, action = (snapshot[key] for key in ("queue", "units", "dependencies", "action"))
    flags(queue, "ci_available draining_backlog")
    count, bumps = queue.get("open"), queue.get("d19_open")
    require(type(count) is int and count >= 0 and type(bumps) is int and 0 <= bumps <= min(1, count),
            "invalid queue inventory")
    require(isinstance(units, dict) and bool(units) and all(map(named, units)), "missing units")
    require(isinstance(edges, list), "missing dependencies")
    for unit in units.values():
        fields(unit, "acceptance stop merge_scope state kind")
        require(unit["state"] in ("planned", "active", "held", "merged"), "unknown unit state")
        require(unit["kind"] in ("ordinary", "governance", "blocker", "d19"), "unknown queue class")
        flags(unit, "independent_scope source_ready preserved review_exact ordinary_qualified "
                    "base_current pr_open exact_pr_checks merge_scope_qualified merge_authorized "
                    "acceptance_passed automated_gitlink_only")
        require(unit["kind"] != "d19" or unit["automated_gitlink_only"], "D19 must be a verified gitlink-only bump")
        require((unit["state"] != "merged" or not unit["pr_open"]) and
                (unit["state"] != "planned" or not unit["pr_open"]), "inconsistent unit state")
        require(all(key in unit for key in ("blocker", "exception", "base_unit")), "missing blocker, exception, or base declaration")
        if unit["source_ready"]:
            fields(unit, "candidate base")
        if unit["pr_open"]:
            fields(unit, "pr")
        if unit["blocker"] is not None:
            fields(unit["blocker"], "evidence owner release")
        require(unit["state"] != "held" or unit["blocker"] is not None, "held unit needs a concrete blocker")
        if unit["exception"] is not None:
            fields(unit["exception"], "reason evidence")
        require(isinstance(unit.get("gates"), list) and all(map(named, unit["gates"])), "missing named gates")
        require(isinstance(unit.get("attempts"), list), "missing gate history")
        for attempt in unit["attempts"]:
            fields(attempt, "gate root evidence outcome")
            require(attempt["outcome"] in ("pass", "fail", "infrastructure_failure"), "unknown gate outcome")
        if unit.get("running_gate") is not None:
            fields(unit["running_gate"], "gate handle candidate base")
    require(sum(unit["pr_open"] for unit in units.values()) <= count, "queue omits open PRs")
    require(sum(unit["pr_open"] and unit["kind"] == "d19" for unit in units.values()) <= bumps,
            "queue omits active D19 candidate")

    incoming = {name: [] for name in units}
    for edge in edges:
        fields(edge, "before after requires evidence")
        require(edge["requires"] in ("source_ready", "merged", "acceptance_passed"), "unknown dependency requirement")
    acyclic(units, [(edge["before"], edge["after"]) for edge in edges])
    for edge in edges:
        incoming[edge["after"]].append(edge)

    for name, unit in units.items():
        base = unit["base_unit"]
        require(base is None or any(edge["before"] == base for edge in incoming[name]),
                "stack base has no concrete necessary dependency")

    def inputs_ready(name, merging=False):
        for edge in incoming[name]:
            parent = units[edge["before"]]
            requirement = edge["requires"]
            if requirement == "merged" or merging:
                if parent["state"] != "merged":
                    return False
            if requirement != "merged" and not parent[requirement]:
                return False
        return True

    def capacity(unit):
        kind = unit["kind"]
        if kind == "d19":
            return bumps == 0 and (count < 10 or (queue["draining_backlog"] and unit["exception"] is not None))
        # One of the ten slots is reserved, including when the bump is absent.
        if count < 9 + bumps:
            return True
        return kind in ("governance", "blocker") and unit["exception"] is not None

    def reviewed(unit):
        return unit["review_exact"] or unit["kind"] == "d19"

    def publishable(name):
        unit = units[name]
        return (unit["state"] == "active" and unit["independent_scope"] and unit["source_ready"]
                and not unit["pr_open"] and unit["blocker"] is None and reviewed(unit)
                and (unit["ordinary_qualified"] or unit["kind"] == "d19")
                and unit["base_current"] and inputs_ready(name))

    def can_publish(name):
        return publishable(name) and queue["ci_available"] and capacity(units[name])

    def can_merge(name):
        unit = units[name]
        return (unit["state"] == "active" and unit["pr_open"] and unit["blocker"] is None
                and unit["source_ready"] and reviewed(unit) and unit["ordinary_qualified"]
                and unit["base_current"] and unit["exact_pr_checks"] and unit["merge_scope_qualified"]
                and unit["merge_authorized"] and inputs_ready(name, merging=True))

    def ancestors(name):
        result = set()
        pending = [name]
        while pending:
            for edge in incoming[pending.pop()]:
                if edge["before"] not in result:
                    result.add(edge["before"])
                    pending.append(edge["before"])
        return result

    def can_start(name):
        unit = units[name]
        attached = incoming[name] or any(edge["before"] == name for edge in edges)
        return (unit["state"] == "planned" and unit["blocker"] is None and capacity(unit)
                and (unit["independent_scope"] or attached)
                and inputs_ready(name) and not any(publishable(parent) for parent in ancestors(name)))

    def qualification_pending(name):
        unit = units[name]
        if not (unit["state"] == "active" and unit["blocker"] is None
                and unit["source_ready"] and unit["base_current"] and inputs_ready(name)):
            return False
        pending = (not reviewed(unit) or not unit["ordinary_qualified"]
                   or (unit["pr_open"] and (not unit["exact_pr_checks"] or not unit["merge_scope_qualified"])))
        live = unit.get("running_gate")
        running = (live is not None and live["candidate"] == unit["candidate"] and live["base"] == unit["base"]
                   and (live["gate"] in unit["gates"] or any(attempt["gate"] == live["gate"]
                                                           for attempt in unit["attempts"])))
        return pending and not running

    fields(action, "kind")
    kind = action["kind"]
    ready = [name for name in units if can_merge(name) or can_publish(name)]
    if kind == "wait":
        require(not ready and not any(can_start(name) for name in units),
                "unrelated eligible work exists; do not wait globally")
        require(not any(qualification_pending(name) for name in units),
                "pending qualification has no current live execution; do not wait globally")
        require(any(unit["state"] == "held" for unit in units.values()), "wait needs a named hold")
        return

    fields(action, "unit")
    name = action["unit"]
    require(name in units, "unknown action unit")
    unit = units[name]
    if kind == "start":
        require(can_start(name), "start lacks capacity, a real dependency, or a publishable predecessor must land first")
        require(not ready, "publish or merge ready scope before starting more work")
    elif kind == "publish":
        require(can_publish(name), "publication lacks exact source evidence, current base, inputs, CI, or queue capacity")
    elif kind == "merge":
        require(can_merge(name), "merge lacks actual exact PR checks, qualification, review, authority, or dependency order")
    elif kind == "hold":
        require(unit["state"] == "held", "record blocker evidence, owner, and observable release condition")
    elif kind == "preserve":
        require(unit["source_ready"] and not unit["preserved"] and not unit["pr_open"] and not can_publish(name),
                "preserve only finished unpublished source once when publication is blocked")
        fields(action, "topic")
    elif kind in ("gate", "fix"):
        require(unit["state"] in ("active", "held"), "work must target an active or held unit")
        fields(action, "gate root evidence")
        history = unit["attempts"]
        require(not any(all(attempt[key] == action[key] for key in ("gate", "root", "evidence"))
                        for attempt in history), "identical attempt without new root or evidence")
        same_gate = [attempt for attempt in history if attempt["gate"] == action["gate"]]
        if same_gate and same_gate[-1]["outcome"] == "infrastructure_failure":
            require(action.get("retry") == "infrastructure", "infrastructure failure requires a targeted retry")
        if action.get("retry") == "infrastructure":
            fields(action, "recovery")
            require(same_gate and same_gate[-1]["outcome"] == "infrastructure_failure"
                    and all(attempt["evidence"] != action["evidence"] for attempt in same_gate),
                    "targeted retry needs prior infrastructure failure and new recovery evidence")
            require(action["recovery"] == action["evidence"], "identify recovery evidence as the new evidence")
        else:
            require(action.get("retry") in (None, "normal"), "unknown retry kind")
        if action["gate"] not in unit["gates"]:
            # A different name cannot turn the same attempt or used
            # dependency/finding into another necessary stage.
            if not same_gate:
                require(not any(attempt["root"] == action["root"] and attempt["evidence"] == action["evidence"]
                                for attempt in history), "new stage repeats an old root and evidence")
            dependency = action.get("dependency")
            dependency_evidence = action.get("dependency_evidence")
            finding = action.get("finding")
            other_stages = [attempt for attempt in history if attempt["gate"] != action["gate"]]
            new_dependency = (named(dependency_evidence)
                              and any(edge["before"] == name and edge["after"] == dependency
                                      and edge["evidence"] == dependency_evidence for edge in edges)
                              and not any(attempt.get("dependency") == dependency
                                          and attempt.get("dependency_evidence", dependency_evidence) == dependency_evidence
                                          for attempt in other_stages))
            new_finding = (named(finding) and any(attempt["outcome"] == "fail" and attempt["evidence"] == finding
                                                  for attempt in history)
                           and all(attempt["evidence"] != action["evidence"] for attempt in history)
                           and not any(attempt.get("finding") == finding for attempt in other_stages))
            require(new_dependency or new_finding,
                    "new stage needs a declared gate, distinct necessary dependency evidence, or new evidence from a finding")
        require(not can_publish(name) and not can_merge(name), "deliver ready scope instead of another gate or fix")
    else:
        raise InvalidDecision(f"unknown action: {kind}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("snapshot", nargs="?", type=Path, help="JSON decision snapshot")
    parser.add_argument("--phase-graph", action="store_true", help="check the roadmap's actual Mermaid graph")
    args = parser.parse_args()
    try:
        if args.phase_graph:
            nodes, edges = phase_graph((Path(__file__).resolve().parents[1] / "18-roadmap.md").read_text())
            print(f"Phase graph: {len(nodes)} nodes, {len(edges)} edges, acyclic")
        if args.snapshot:
            check(json.loads(args.snapshot.read_text()))
            print("Decision consistent with supplied snapshot (not external qualification or authorization)")
        if not args.phase_graph and not args.snapshot:
            parser.error("provide a snapshot or --phase-graph")
    except (InvalidDecision, KeyError, TypeError, IndexError, OSError, json.JSONDecodeError) as error:
        parser.exit(1, f"Rejected: {error}\n")


if __name__ == "__main__":
    main()
