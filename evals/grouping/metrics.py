"""Exact-set grouping and per-token parsing scores from section 17."""

from collections import defaultdict


def indexed(rows: list[dict], label: str) -> dict:
    result = {}
    for row in rows:
        key = row["id"]
        if type(key) not in (str, int):
            raise ValueError(f"{label}: invalid line ID")
        if key in result:
            raise ValueError(f"{label}: duplicate line ID {key!r}")
        result[key] = row
    return result


def pattern(tokens: list) -> tuple:
    if not isinstance(tokens, list) or any(t is not None and not isinstance(t, str) for t in tokens):
        raise ValueError("tokens must be an array of literal strings or null wildcards")
    return tuple(tokens)


def score(truth: list[dict], predictions: list[dict], variant: str) -> dict:
    gold = indexed(truth, "truth")
    predicted = indexed(predictions, "predictions")
    if not gold:
        raise ValueError("cannot score an empty corpus")
    if gold.keys() != predicted.keys():
        missing = len(gold.keys() - predicted.keys())
        extra = len(predicted.keys() - gold.keys())
        raise ValueError(f"prediction IDs differ from truth: {missing} missing, {extra} extra")

    gold_sets = defaultdict(set)
    predicted_sets = defaultdict(set)
    correct_parses = set()
    for line_id, actual in gold.items():
        guess = predicted[line_id]
        if type(actual["template"]) not in (str, int) or type(guess["group"]) not in (str, int):
            raise ValueError("template/group IDs must be strings or integers")
        gold_sets[actual["template"]].add(line_id)
        predicted_sets[guess["group"]].add(line_id)
        if pattern(actual["tokens"][variant]) == pattern(guess["tokens"]):
            correct_parses.add(line_id)

    # A true positive group requires exact equality of line sets, not majority
    # label agreement. Template IDs and miner cluster IDs need not correspond.
    ground_groups = {frozenset(members) for members in gold_sets.values()}
    exact_groups = [members for members in predicted_sets.values() if frozenset(members) in ground_groups]
    correct_group_lines = sum(len(members) for members in exact_groups)
    exact_templates = sum(members <= correct_parses for members in exact_groups)
    ng, np = len(gold_sets), len(predicted_sets)
    nc = len(exact_groups)
    # 2*Nc/(Ng+Np) is the harmonic mean of precision and recall, including
    # the case where there are no correct groups.
    return {
        "GA": correct_group_lines / len(gold),
        "PA": len(correct_parses) / len(gold),
        "FGA": 2 * nc / (ng + np),
        "FTA": 2 * exact_templates / (ng + np),
        "lines": len(gold),
        "ground_templates": ng,
        "predicted_templates": np,
        "exact_groups": nc,
        "exact_templates": exact_templates,
        "correct_group_lines": correct_group_lines,
        "correct_parse_lines": len(correct_parses),
    }
