"""Replay the production Mesh Drain. No truth, CallSites, or generator input.

The executable receives only an opaque record ID, observed message text and
scope. It returns assignments, current typed patterns and original UTF-8 byte
spans from the *same* observation. This adapter does formatter handling and
scorer projection, not clustering.
"""

import argparse
import json
import os
import re
import subprocess
from dataclasses import dataclass
from pathlib import Path

from .tokens import TOKEN

PREFIX = re.compile(
    r"\A(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?Z)"
    r" (TRACE|DEBUG|INFO|WARN|ERROR|FATAL) "
)
KINDS = frozenset(("literal", "number", "uuid", "hex", "identifier", "ip",
                   "time", "quoted", "json", "wildcard", "span"))
METADATA = frozenset(("level", "time", "pid", "hostname"))
DECODER = json.JSONDecoder()


def byte_offsets(text: str) -> list[int]:
    offsets = [0]
    for char in text:
        offsets.append(offsets[-1] + len(char.encode("utf-8")))
    return offsets


@dataclass(frozen=True)
class Member:
    key: str
    value: object
    start: int  # char offsets in the raw object, excluding whitespace around value
    stop: int


def object_members(raw: str) -> list[Member] | None:
    """Parse top-level members in wire order, including duplicate keys."""
    def skip(at: int) -> int:
        while at < len(raw) and raw[at] in " \t\r\n":
            at += 1
        return at

    at = skip(0)
    if raw[at:at + 1] != "{":
        return None
    at = skip(at + 1)
    members = []
    if raw[at:at + 1] == "}":
        return members if skip(at + 1) == len(raw) else None
    try:
        while at < len(raw):
            if raw[at:at + 1] != '"':
                return None
            key, at = DECODER.raw_decode(raw, at)
            at = skip(at)
            if raw[at:at + 1] != ":":
                return None
            start = skip(at + 1)
            value, stop = DECODER.raw_decode(raw, start)
            members.append(Member(key, value, start, stop))
            at = skip(stop)
            if raw[at:at + 1] == "}":
                return members if skip(at + 1) == len(raw) else None
            if raw[at:at + 1] != ",":
                return None
            at = skip(at + 1)
    except (ValueError, RecursionError):
        return None
    return None


def escaped_origins(raw: str, member: Member, offsets: list[int]) -> list[tuple[int, int]]:
    """For each decoded message byte, retain its original JSON spelling range.

    Escape sequences, including UTF-16 surrogate pairs, are processed as one
    Unicode scalar. Escaped whitespace is not a delimiter in the raw scorer
    token stream. Mapping by value search or by re-encoding is not equivalent.
    """
    origins = []
    chars = []
    at = member.start + 1
    while at < member.stop - 1:
        start = at
        if raw[at] == "\\":
            if raw[at + 1] == "u":
                at += 6
                if 0xD800 <= int(raw[start + 2:at], 16) <= 0xDBFF and raw[at:at + 2] == "\\u":
                    at += 6
            else:
                at += 2
            char = json.loads('"' + raw[start:at] + '"')
        else:
            char = raw[at]
            at += 1
        chars.append(char)
        origins.extend([(offsets[start], offsets[at])] * len(char.encode("utf-8")))
    if "".join(chars) != member.value:
        raise ValueError("message JSON decoding/provenance mismatch")
    return origins


@dataclass(frozen=True)
class Envelope:
    raw: str
    body: str
    scope: str
    dynamic: tuple[tuple[int, int], ...] = ()
    offset: int = 0  # plain body byte offset in raw
    origins: list[tuple[int, int]] | None = None

    def raw_span(self, start: int, stop: int) -> tuple[int, int]:
        if self.origins is None:
            return self.offset + start, self.offset + stop
        return self.origins[start][0], self.origins[stop - 1][1]


def object_scope(keys: list[str]) -> str:
    # Object-only records have no text template. Non-value evidence is their
    # sorted top-level keys; never include field values in the scope.
    return "object:" + json.dumps(sorted(set(keys)), ensure_ascii=False, separators=(",", ":"))


def plain_envelope(raw: str, body: str, offset: int = 0, dynamic=()) -> Envelope:
    members = object_members(body)
    if members is None:
        return Envelope(raw, body, "message", tuple(dynamic), offset)
    offsets = byte_offsets(body)
    values = tuple((offset + offsets[m.start], offset + offsets[m.stop]) for m in members)
    return Envelope(raw, "", object_scope([m.key for m in members]), (*dynamic, *values))


def unwrap(raw: str, profile: str) -> Envelope:
    if profile == "bare":
        return plain_envelope(raw, raw)
    if profile == "prefix":
        match = PREFIX.match(raw)
        if match is None:
            return plain_envelope(raw, raw)
        offsets = byte_offsets(raw)
        spans = tuple((offsets[match.start(i)], offsets[match.end(i)]) for i in (1, 2))
        return plain_envelope(raw, raw[match.end():], offsets[match.end()], spans)
    if profile != "pino":
        raise ValueError(f"unknown profile {profile!r}")
    members = object_members(raw)
    if members is None:
        # Unrecognized formatter: retain the actual message instead of
        # synthesizing a template or silently dropping the record.
        return Envelope(raw, raw, "message")
    offsets = byte_offsets(raw)
    # The logger's appended msg wins over a payload key named msg. A
    # non-string msg is a payload member, not the message envelope.
    messages = [i for i, m in enumerate(members) if m.key == "msg"]
    message = messages[-1] if messages and isinstance(members[messages[-1]].value, str) else None
    metadata = set()
    keys = []
    dynamic = []
    for i, member in enumerate(members):
        if i == message:
            continue
        if member.key in METADATA and member.key not in metadata:
            metadata.add(member.key)
            if member.key == "hostname":
                continue  # fixed logger hostname in the scorer's observed envelope
        else:
            keys.append(member.key)
        dynamic.append((offsets[member.start], offsets[member.stop]))
    if message is None:
        return Envelope(raw, "", object_scope(keys), tuple(dynamic))
    msg = members[message]
    # Message grouping does not depend on optional payload keys, level or pid.
    return Envelope(raw, msg.value, "message", tuple(dynamic), origins=escaped_origins(raw, msg, offsets))


def wire_id(value: object) -> str:
    if type(value) not in (int, str):
        raise ValueError("record ID must be an integer or string")
    # JSON representation preserves the distinction between 1 and "1", and
    # avoids rounding even for integer IDs outside Mesh's numeric range.
    return json.dumps(value, ensure_ascii=True, separators=(",", ":"))


def prepare(records: list[dict], profile: str) -> tuple[list[dict], dict[str, Envelope]]:
    items = []
    envelopes = {}
    for record in records:
        id_ = wire_id(record["id"])
        if id_ in envelopes:
            raise ValueError(f"duplicate record ID {id_}")
        raw = record["body"]
        if not isinstance(raw, str):
            raise ValueError("record body must be a string")
        envelope = unwrap(raw, profile)
        envelopes[id_] = envelope
        items.append({"id": id_, "body": envelope.body, "scope": envelope.scope})
    return items, envelopes


def validate_pattern(pattern: object) -> list[dict]:
    if not isinstance(pattern, list):
        raise ValueError("native pattern must be a list")
    for item in pattern:
        if (not isinstance(item, dict) or not isinstance(item.get("kind"), str) or item["kind"] not in KINDS
                or not isinstance(item.get("text"), str) or type(item.get("space_before")) is not bool):
            raise ValueError("invalid native token")
    if sum(item["kind"] == "span" for item in pattern) > 1:
        raise ValueError("Drain supports at most one span")
    return pattern


def observed_spans(envelope: Envelope, assignment: dict) -> list[tuple[int, int]]:
    body = envelope.body.encode("utf-8")
    spans = []
    end = 0
    if not isinstance(assignment.get("spans"), list):
        raise ValueError("invalid native byte spans")
    for item in assignment["spans"]:
        start, stop = item["start"], item["stop"]
        if type(start) is not int or type(stop) is not int or not end <= start < stop <= len(body):
            raise ValueError("invalid native byte span")
        # Reject invalid UTF-8 boundaries and skipped non-whitespace content.
        body[start:stop].decode("utf-8")
        gap = body[end:start].decode("utf-8")
        if TOKEN.search(gap) or "," in gap or "=" in gap:
            raise ValueError("native byte spans omitted non-whitespace bytes")
        spans.append((start, stop))
        end = stop
    gap = body[end:].decode("utf-8")
    if TOKEN.search(gap) or "," in gap or "=" in gap:
        raise ValueError("native byte spans omitted trailing non-whitespace bytes")
    return spans


def project(envelope: Envelope, assignment: dict, pattern: list[dict]) -> list[str | None]:
    dynamic = list(envelope.dynamic)
    body = envelope.body.encode("utf-8")
    tracked = assignment.get("tracked")
    if type(tracked) is not bool:
        raise ValueError("invalid tracked flag")
    if not tracked:
        if assignment.get("spans") != [] or [t["kind"] for t in pattern] != ["wildcard"]:
            raise ValueError("invalid oversized singleton")
        size = len(body)
        if size:
            dynamic.append(envelope.raw_span(0, size))
    else:
        spans = observed_spans(envelope, assignment)
        n = len(spans)
        variable = next((i for i, t in enumerate(pattern) if t["kind"] == "span"), None)
        if ((variable is None and len(pattern) != n)
                or (variable is not None and len(pattern) > n)):
            raise ValueError("final native pattern cannot align to an assigned member")
        for i, item in enumerate(pattern):
            if variable is not None and i == variable:
                start, stop = spans[i][0], spans[n - (len(pattern) - i)][1]
            else:
                at = i if variable is None or i < variable else n - (len(pattern) - i)
                start, stop = spans[at]
            if item["kind"] != "literal":
                dynamic.append(envelope.raw_span(start, stop))
            elif body[start:stop].decode("utf-8") != item["text"]:
                # Do not award a correct parse by substituting the member's
                # literal for a conflicting final cluster literal.
                raise ValueError("final native literal conflicts with assigned member")
    offsets = byte_offsets(envelope.raw)
    return [None if any(start < offsets[m.end()] and offsets[m.start()] < stop
                        for start, stop in dynamic) else m.group()
            for m in TOKEN.finditer(envelope.raw)]


def finish(envelopes: dict[str, Envelope], assignments: list[dict]) -> list[dict]:
    # An online cluster ID is never reused, including after eviction. Keep its
    # last emitted revision, not just the final live table or first assignment.
    rows = {}
    final = {}
    counts = {}
    singletons = set()
    for row in assignments:
        id_, group = row["id"], row["group"]
        if not isinstance(id_, str) or id_ not in envelopes or id_ in rows:
            raise ValueError("duplicate/unknown native record ID")
        if type(group) is not int or group <= 0:
            raise ValueError("invalid native cluster ID")
        tracked = row.get("tracked")
        if type(tracked) is not bool:
            raise ValueError("invalid tracked flag")
        # A rejected observation owns a fresh, unretained cluster ID. It
        # cannot inherit an earlier tracked ID or receive a later revision.
        if group in singletons or (not tracked and group in counts):
            raise ValueError("untracked singleton cluster ID reused")
        if not tracked:
            singletons.add(group)
        count = counts.get(group, 0) + 1
        if type(row.get("count")) is not int or row["count"] != count:
            raise ValueError("native cluster revision missing or out of order")
        counts[group] = count
        final[group] = validate_pattern(row["pattern"])
        rows[id_] = row
    if rows.keys() != envelopes.keys():
        raise ValueError("missing native record IDs")
    return [{"id": json.loads(id_), "group": rows[id_]["group"],
             "tokens": project(envelope, rows[id_], final[rows[id_]["group"]])}
            for id_, envelope in envelopes.items()]


def predict(binary: Path, records: list[dict], profile: str, *, mask: bool = True,
            timeout: float = 300) -> list[dict]:
    items, envelopes = prepare(records, profile)
    payload = "".join(json.dumps(row, ensure_ascii=False) + "\n" for row in items)
    result = subprocess.run([str(binary.resolve())], input=payload, encoding="utf-8",
                            env={**os.environ, "BIND_MASKING": "on" if mask else "off"},
                            capture_output=True, timeout=timeout)
    if result.returncode:
        raise RuntimeError(f"native Drain exited {result.returncode}: {result.stderr.strip() or '(no stderr)'}")
    # Physical NDJSON lines only: U+2028 and U+2029 may be in JSON strings.
    return finish(envelopes, [json.loads(line) for line in result.stdout.split("\n") if line.strip()])


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", type=Path, required=True)
    parser.add_argument("--input", type=Path, required=True)
    parser.add_argument("--profile", choices=("bare", "prefix", "pino"), required=True)
    parser.add_argument("--no-mask", action="store_true")
    parser.add_argument("--timeout", type=float, default=300)
    args = parser.parse_args()
    with args.input.open(encoding="utf-8") as file:
        rows = [json.loads(line) for line in file if line.strip()]
    for prediction in predict(args.binary, rows, args.profile, mask=not args.no_mask, timeout=args.timeout):
        print(json.dumps(prediction, ensure_ascii=False))


if __name__ == "__main__":
    main()
