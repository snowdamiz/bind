"""Offline truth table for the duration selector in the actual workflow."""

import ast
from itertools import product
from pathlib import Path
import re
import unittest


WORKFLOW = Path(__file__).resolve().parents[2] / ".github/workflows/parser-differential.yml"
REPOSITORY = "snowdamiz/bind"
OWN_REF = f"{REPOSITORY}/.github/workflows/parser-differential.yml@refs/pull/47/merge"
LABEL = "parser-full-qualification"


def duration(event, checkout_ref, workflow_ref, labels, result, tier, budget):
    # Evaluate the actual selector, not a duplicate of the whole policy. Restrict
    # the offline evaluator to these GitHub predicates and boolean operations.
    expression = re.search(r"^\s+FUZZ_SECONDS: \$\{\{ (.+) \}\}$", WORKFLOW.read_text(), re.M)[1]
    predicates = {
        "inputs.checkout_ref == ''": checkout_ref in (None, ""),
        "github.event_name == 'schedule'": event == "schedule",
        "github.event_name == 'pull_request'": event == "pull_request",
        "startsWith(github.workflow_ref, format('{0}/.github/workflows/parser-differential.yml@', github.repository))":
            workflow_ref.casefold().startswith(f"{REPOSITORY}/.github/workflows/parser-differential.yml@".casefold()),
        "needs.scope.result == 'success'": result == "success",
        "needs.scope.outputs.tier == 'full'": tier == "full",
        "needs.scope.outputs.fuzz_seconds == '180'": budget == "180",
        "!contains(github.event.pull_request.labels.*.name, 'law-change')":
            not any(label.casefold() == "law-change" for label in labels or ()),
        # GitHub matches complete array elements, case-insensitively.
        "contains(github.event.pull_request.labels.*.name, 'parser-full-qualification')":
            any(label.casefold() == LABEL for label in labels or ()),
    }
    for predicate, value in predicates.items():
        expression = expression.replace(predicate, str(value))
    tree = ast.parse(expression.replace("&&", " and ").replace("||", " or ").strip(), mode="eval")
    if any(not isinstance(node, (ast.Expression, ast.BoolOp, ast.And, ast.Or, ast.Constant))
           for node in ast.walk(tree)):
        raise AssertionError("Unexpected predicate or operation in duration selector")
    return eval(compile(tree, "<FUZZ_SECONDS>", "eval"), {"__builtins__": {}})


class FuzzDurationTests(unittest.TestCase):
    def test_event_input_label_and_caller_matrix(self):
        events = ("pull_request", "schedule", "workflow_dispatch", "workflow_call", "push", "pull_request_target")
        refs = (None, "", "21cb173a4fe8ad8c7eab18a6b5459e8a8bbec9c6")
        callers = (OWN_REF, f"{REPOSITORY}/.github/workflows/mesh-pin.yml@refs/heads/main",
                   f"{REPOSITORY}/.github/workflows/parser-differential.yml-copy@refs/heads/main",
                   "other/repo/.github/workflows/parser-differential.yml@refs/heads/main", "")
        label_sets = (
            (None, False), ([], False), (["shared", "law-change"], False), (["LAW-CHANGE"], False),
            ([f"{LABEL}-extra", f"extra-{LABEL}"], False), ([f" {LABEL}"], False),
            ([LABEL], True), (["shared", LABEL], True), ([LABEL.upper()], True),
        )
        scopes = (("success", "full", "180"), ("success", "full", "600"),
                  ("success", "light", "180"), ("success", "mesh", "180"),
                  ("failure", "full", "180"), ("cancelled", "full", "180"),
                  ("skipped", "full", "180"), ("success", "", ""), ("", "", ""))
        for event, ref, caller, (labels, opted_in), (result, tier, budget) in product(
                events, refs, callers, label_sets, scopes):
            with self.subTest(event=event, ref=ref, caller=caller, labels=labels,
                              result=result, tier=tier, budget=budget):
                own = caller == OWN_REF
                direct = event == "pull_request" and not ref and own
                forced = any(label.casefold() == "law-change" for label in labels or ())
                expected = "600"
                if not ref and (event == "schedule" or (direct and opted_in)):
                    expected = "3600"
                elif direct and not forced and (result, tier, budget) == ("success", "full", "180"):
                    expected = "180"
                actual = duration(event, ref, caller, labels, result, tier, budget)
                self.assertEqual(actual, expected)



if __name__ == "__main__":
    unittest.main()
