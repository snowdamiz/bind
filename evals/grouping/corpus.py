"""Generate a labeled benchmark from section 4 CallSite JSON."""

import hashlib
import json
import random
import re
from collections import defaultdict
from dataclasses import dataclass
from datetime import datetime, timedelta, timezone
from pathlib import Path

from .tokens import Part, render
from .values import Value, choose_class, collision_eligible, is_boolean, json_text, value_for

VARIANTS = ("sdk", "otel", "text/bare", "text/pino", "text/prefix", "mined/bare", "mined/pino", "mined/prefix")
DEFAULT_SEED = 1729
DEFAULT_LINES = 4000
DEFAULT_CALLSITES = Path(__file__).with_name("callsites.json")


@dataclass(frozen=True)
class Site:
    source: dict
    strings: tuple[str, ...]
    numbers: tuple[int, ...]  # one per skeleton hole occurrence
    holes: dict[int, dict]
    classes: dict[int, str]
    next_literals: dict[int, tuple[str, ...]]
    object_only: bool
    template: str


@dataclass
class Corpus:
    metadata: dict
    callsites: list[dict]
    truth: list[dict]
    inputs: dict[str, list[dict]]


def read_jsonl(path: Path) -> list[dict]:
    # Unicode line/paragraph separators are valid inside JSON strings, not
    # NDJSON record boundaries. Iterate physical lines instead of splitlines().
    with path.open(encoding="utf-8") as file:
        return [json.loads(line) for line in file if line.strip()]


def load_callsites(path: Path) -> list[dict]:
    # The section 4 row array is the interchange format; future indexer exports
    # can wrap it in {"callsites": [...]}, or write one row per NDJSON line.
    text = path.read_text(encoding="utf-8")
    try:
        rows = json.loads(text)
    except json.JSONDecodeError:
        rows = read_jsonl(path)
    if isinstance(rows, dict):
        rows = rows.get("callsites", [rows])
    if not isinstance(rows, list):
        raise ValueError("expected a CallSite array, wrapper or NDJSON rows")
    return rows


def integer(value: object) -> bool:
    return type(value) is int


def parse_sites(rows: list[dict]) -> list[Site]:
    if not rows:
        raise ValueError("CallSite input is empty")
    sites = []
    ids = set()
    commits = {}
    for row in rows:
        if not isinstance(row, dict):
            raise ValueError("each CallSite must be an object")
        try:
            raw_id = row["site_id"]
            if not (integer(raw_id) or isinstance(raw_id, str) and re.fullmatch(r"[0-9]+", raw_id)):
                raise ValueError("site_id must be a UInt64 or decimal string")
            site_id = int(raw_id)
            if not 0 <= site_id < 2**64:
                raise ValueError("site_id outside UInt64")
            repo = row["repo_id"]
            if not (isinstance(repo, str) and repo or integer(repo)):
                raise ValueError("repo_id must be a nonempty string or integer")
            commit = row["commit_sha"]
            if not isinstance(commit, str) or not re.fullmatch(r"[a-fA-F0-9]{40}", commit):
                raise ValueError("commit_sha must be 40 hex characters")
            commit = commit.lower()
            if commits.setdefault(repo, commit) != commit:
                raise ValueError("more than one pinned commit for a repo")
            if (repo, site_id) in ids:
                raise ValueError("duplicate site_id within repo")
            ids.add((repo, site_id))
            if not isinstance(row["path"], str) or not row["path"]:
                raise ValueError("path must be a nonempty string")
            if not integer(row["line"]) or row["line"] < 1:
                raise ValueError("line must be a positive integer")
            if not isinstance(row["skeleton"], list) or not isinstance(row["holes"], list):
                raise ValueError("skeleton and holes must be lists")
            if row.get("level") is not None and (not integer(row["level"]) or not 0 <= row["level"] <= 24):
                raise ValueError("level must be 0..24 or null")

            strings = [""]
            numbers = []
            for part in row["skeleton"]:
                if isinstance(part, dict) and set(part) == {"lit"} and isinstance(part["lit"], str):
                    strings[-1] += part["lit"]
                elif isinstance(part, dict) and set(part) == {"hole"} and integer(part["hole"]):
                    numbers.append(part["hole"])
                    strings.append("")
                else:
                    raise ValueError("each skeleton segment must be {lit: string} or {hole: integer}")
            holes = {}
            for hole in row["holes"]:
                n = hole["n"]
                if not integer(n) or n < 0 or n in holes:
                    raise ValueError("hole numbers must be non-negative and unique")
                holes[n] = hole
            if set(numbers) != set(holes):
                raise ValueError("skeleton references and hole definitions differ")

            occurrence_literals = []
            following = None
            for n, after in reversed(list(zip(numbers, strings[1:]))):
                if after:
                    following = after
                if following is not None:
                    occurrence_literals.append((n, following))
            by_hole = defaultdict(list)
            for n, literal in reversed(occurrence_literals):
                if literal not in by_hole[n]:
                    by_hole[n].append(literal)
            next_literals = {n: tuple(literals) for n, literals in by_hole.items()}
            classes = {
                n: choose_class(hole, next_literals.get(n, (None,))[0], opaque=row.get("completeness") == "opaque")
                for n, hole in sorted(holes.items())
            }
            payload = row.get("payload_keys", [])
            if not isinstance(payload, list):
                raise ValueError("payload_keys must be a list")
            keys = set()
            for field in payload:
                key = field["key"]
                if not isinstance(key, str) or not key or key in keys:
                    raise ValueError("payload keys must be nonempty and unique")
                keys.add(key)
                choose_class(field, None)

            # Identical message skeletons share a template. For object-only
            # sites the sorted source keys are the shape, not an empty message.
            object_only = strings == [""] and (row.get("kind") == "object" or bool(keys))
            if object_only and not keys:
                raise ValueError("object-only CallSite requires known payload_keys")
            shape = {"object_keys": sorted(keys)} if object_only else strings
            template = hashlib.sha256(json_text(shape).encode("utf-8")).hexdigest()
            source = {**row, "site_id": str(site_id), "commit_sha": commit}
            sites.append(Site(source, tuple(strings), tuple(numbers), holes, classes, next_literals, object_only, template))
        except (KeyError, TypeError, AttributeError, ValueError) as err:
            raise ValueError(f"CallSite {row.get('site_id', '?')}: {err}") from err
    return sorted(sites, key=lambda s: (json_text(s.source["repo_id"]), int(s.source["site_id"])))


def zipf_counts(templates: list[str], line_count: int, rng: random.Random,
                *, minimums: dict[str, int] | None = None) -> dict[str, int]:
    """Reserve each template's required emitters, then apportion the rest by Zipf (s=1)."""
    if not integer(line_count) or line_count < len(templates):
        raise ValueError("line count must cover every template")
    minimums = minimums if minimums is not None else {t: 1 for t in templates}
    if line_count < sum(minimums.values()):
        raise ValueError("line count must cover every emitting CallSite")
    ranked = sorted(templates)
    rng.shuffle(ranked)
    weights = [1 / r for r in range(1, len(ranked) + 1)]
    remaining = line_count - sum(minimums.values())
    normalizer = sum(weights)
    shares = [remaining * w / normalizer for w in weights]
    counts = [minimums[t] + int(s) for t, s in zip(ranked, shares)]
    leftover = line_count - sum(counts)
    for i in sorted(range(len(shares)), key=lambda i: -(shares[i] % 1))[:leftover]:
        counts[i] += 1
    return dict(zip(ranked, counts))


def message_parts(site: Site, values: dict[int, Value]) -> list[Part]:
    parts: list[Part] = [(site.strings[0], False)]
    for n, literal in zip(site.numbers, site.strings[1:]):
        parts.extend([(values[n].text, True), (literal, False)])
    return parts


def object_template(payload: dict[str, Value]) -> tuple[list[str], list[str]]:
    # The SDK condition uses a synthetic JSON-string interpolation of the
    # source object's fields, since object-only loggers have no message tpl.
    # JSON fragments are the captured arguments, not normalized field values.
    strings = ["{"]
    args = []
    for key, value in payload.items():
        strings[-1] += ("," if args else "") + json_text(key) + ":"
        args.append(json_text(value.capture))
        strings.append("")
    strings[-1] += "}"
    return strings, args


def formatted_parts(parts: list[Part], site: Site, payload: dict[str, Value], i: int) -> dict[str, list[Part]]:
    # Deterministic logger metadata is excluded from the source template.
    stamp = datetime(2025, 1, 1, tzinfo=timezone.utc) + timedelta(seconds=i)
    timestamp = stamp.isoformat().replace("+00:00", "Z")
    severity = site.source.get("level")
    severity = 9 if severity is None else severity
    level = ["TRACE", "DEBUG", "INFO", "WARN", "ERROR", "FATAL"][max(0, min(5, (severity - 1) // 4))]
    pino_level = ["TRACE", "DEBUG", "INFO", "WARN", "ERROR", "FATAL"].index(level) * 10 + 10
    epoch_ms = 1_735_689_600_000 + i * 1000
    pino: list[Part] = [
        ('{"level":', False), (str(pino_level), True),
        (',"time":', False), (str(epoch_ms), True),
        (',"pid":', False), (str(1000 + i % 17), True),
        (',"hostname":"demo-host"', False),
    ]
    for key, value in payload.items():
        pino.extend([("," + json_text(key) + ":", False), (json_text(value.capture), True)])
    if not site.object_only:
        pino.append((',"msg":"', False))
        pino.extend((json_text(text)[1:-1], dynamic) for text, dynamic in parts)
        pino.append(('"', False))
    pino.append(("}", False))
    return {
        "bare": parts,
        "prefix": [(timestamp, True), (" ", False), (level, True), (" ", False), *parts],
        "pino": pino,
    }


def generate(rows: list[dict], *, seed: int = DEFAULT_SEED, line_count: int = DEFAULT_LINES) -> Corpus:
    rng = random.Random(seed)
    sites = parse_sites(rows)
    groups = defaultdict(list)
    for site in sites:
        groups[site.template].append(site)
    counts = zipf_counts(list(groups), line_count, rng, minimums={t: len(members) for t, members in groups.items()})
    schedule = []
    for template, count in counts.items():
        members = groups[template]
        schedule.extend(members[i % len(members)] for i in range(count))
    # Neither numeric join IDs nor formatter timestamps should reveal that the
    # schedule was constructed in template-sized blocks.
    order = list(range(line_count))
    random.Random(seed).shuffle(order)
    arrival_index = {logical: arrival for arrival, logical in enumerate(order)}
    line_ids = list(range(line_count))
    random.Random(seed ^ 0xB17D).shuffle(line_ids)
    # Select 2% of all distinct hole values, without replacement, from those
    # where a collision is representable without violating the lexical class.
    eligible = {}
    for i, site in enumerate(schedule):
        for n, cls in site.classes.items():
            candidates = [literal for literal in site.next_literals.get(n, ()) if collision_eligible(cls, literal)]
            if candidates and not is_boolean(site.holes[n]):
                eligible[i, n] = candidates[0]
    value_count = sum(len(s.holes) for s in schedule)
    collision_target = (value_count * 2 + 50) // 100
    selected = set(rng.sample(list(eligible), min(collision_target, len(eligible))))
    inputs: dict[str, list[dict]] = {variant: [] for variant in VARIANTS}
    truth = []
    observed_collisions = 0
    for i, site in enumerate(schedule):
        row = site.source
        line_id = line_ids[i]
        values = {
            n: value_for(rng, site.classes[n], site.holes[n], eligible[i, n] if (i, n) in selected else None)
            for n in sorted(site.holes)
        }
        observed_collisions += sum(
            any(literal.strip() and literal in value.text for literal in site.next_literals.get(n, ()))
            for n, value in values.items()
        )
        payload = {
            field["key"]: value_for(rng, choose_class(field, None), field)
            for field in sorted(row.get("payload_keys", []), key=lambda f: f["key"])
        }
        if site.object_only:
            tpl_strings, tpl_args = object_template(payload)
            parts = [(tpl_strings[0], False)]
            for arg, literal in zip(tpl_args, tpl_strings[1:]):
                parts.extend([(arg, True), (literal, False)])
        else:
            tpl_strings = list(site.strings)
            tpl_args = [values[n].capture for n in site.numbers]
            parts = message_parts(site, values)
        profiles = {
            profile: render(parts)
            for profile, parts in formatted_parts(parts, site, payload, arrival_index[i]).items()
        }
        body = profiles["bare"][0]
        location = {"file": row["path"], "line": row["line"]}
        if row.get("column") is not None:
            location["column"] = row["column"]
        if row.get("symbol") is not None:
            location["function"] = row["symbol"]
        inputs["sdk"].append({
            "id": line_id, "body": body, "tpl": {"strings": tpl_strings, "args": tpl_args},
            "callsite": location,
        })
        inputs["otel"].append({
            "id": line_id, "body": body, "attrs": {"code.file.path": row["path"], "code.line.number": str(row["line"])},
        })
        for condition in ("text", "mined"):
            for profile, (formatted, _) in profiles.items():
                inputs[f"{condition}/{profile}"].append({"id": line_id, "body": formatted})
        truth.append({
            "id": line_id, "template": site.template,
            "callsite": {"repo_id": row["repo_id"], "commit_sha": row["commit_sha"], "site_id": row["site_id"], **location},
            "fields": {
                str(n): {"class": site.classes[n], "value": value.value, "text": value.text, "capture": value.capture}
                for n, value in values.items()
            },
            "payload_fields": {key: value.value for key, value in payload.items()},
            "payload_captures": {key: value.capture for key, value in payload.items()},
            "injected_collisions": [n for n in values if (i, n) in selected],
            "injected_literals": {str(n): eligible[i, n] for n in values if (i, n) in selected},
            "tokens": {variant: profiles[variant.partition("/")[2] or "bare"][1] for variant in VARIANTS},
        })

    # Arrival order is independent from generated field values. Everything is
    # aligned by ID, so evaluators can independently reshuffle one condition.
    metadata = {
        "schema_version": 1, "seed": seed, "lines_per_variant": line_count,
        "variants": list(VARIANTS), "templates": len(groups), "callsites": len(sites),
        "emitted_callsites": len({(s.source["repo_id"], s.source["site_id"]) for s in schedule}),
        "template_volumes": counts,
        "collision_target": collision_target, "eligible_hole_values": len(eligible),
        "injected_collisions": len(selected), "observed_collisions": observed_collisions, "hole_values": value_count,
    }
    return Corpus(
        metadata, [site.source for site in sites],
        [truth[i] for i in order],
        {variant: [records[i] for i in order] for variant, records in inputs.items()},
    )


def write_jsonl(path: Path, rows: list[dict]) -> None:
    with path.open("w", encoding="utf-8", newline="\n") as file:
        for row in rows:
            file.write(json_text(row) + "\n")


def write_corpus(corpus: Corpus, out: Path) -> None:
    out.mkdir(parents=True, exist_ok=True)
    (out / "manifest.json").write_text(json_text(corpus.metadata) + "\n", encoding="utf-8")
    # Supply the separate index only to an indexed condition's runner.
    (out / "callsites.json").write_text(json_text(corpus.callsites) + "\n", encoding="utf-8")
    write_jsonl(out / "truth.jsonl", corpus.truth)
    for variant, records in corpus.inputs.items():
        write_jsonl(out / (variant.replace("/", "-") + ".jsonl"), records)
