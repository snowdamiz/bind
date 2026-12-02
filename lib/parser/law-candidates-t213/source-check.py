"""Metadata and finite reference-formula checks only; never invokes Mesh or the parser."""
import argparse
import hashlib
import json
from pathlib import Path
import re
import subprocess

ROOT = Path(__file__).resolve().parents[3]
DRAFT = Path(__file__).resolve().parent
DRAFT_REL = DRAFT.relative_to(ROOT)


def git(repo, *args):
    return subprocess.check_output(["git", "-C", str(repo), *args], text=True).strip()


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def check_pin_source(mesh, pin):
    def source(path):
        return git(mesh, "show", f"{pin}:{path}")

    parser = source("compiler/mesh-parser/src/parser/expressions.rs")
    loop = parser.split("fn parse_for_in_expr(", 1)[1].split("// ── Actor Expression Parsing", 1)[0]
    assert re.search(r"if p\.at\(SyntaxKind::WHEN_KW\) \{\s+p\.advance\(\); // WHEN_KW\s+expr_before_do\(p\);", loop)
    before_do = parser.split("fn expr_before_do(", 1)[1].split("\n}", 1)[0]
    assert "expr(p);" in before_do and "eat_newlines" not in before_do

    infer = source("compiler/mesh-typeck/src/infer.rs")
    bytes_module = infer.split("// ── Bytes module", 1)[1].split('modules.insert("Bytes"', 1)[0]
    assert "let checked_bytes_result = || Ty::result(Ty::bytes(), Ty::bytes_error());" in bytes_module
    assert re.search(r'"from_list"\.to_string\(\),\s*Scheme::mono\(Ty::fun\(vec!\[Ty::list\(Ty::int\(\)\)\], checked_bytes_result\(\)\)\)', bytes_module)
    assert re.search(r'"to_utf8"\.to_string\(\),\s*Scheme::mono\(Ty::fun\(\s*vec!\[bytes_t\.clone\(\)\],\s*Ty::result\(Ty::string\(\), Ty::string\(\)\)', bytes_module)
    native = source("compiler/mesh-rt/src/bytes.rs")
    construct = native.split('fn mesh_bytes_from_list(', 1)[1].split('fn mesh_bytes_to_list(', 1)[0]
    assert "values.is_null()" in construct and "> u8::MAX as u64" in construct
    utf8 = native.split("fn mesh_bytes_to_utf8(", 1)[1].split("\n}", 1)[0]
    assert 'err_result("invalid utf-8")' in utf8
    string = source("compiler/mesh-rt/src/string.rs")
    assert "text.chars().skip(start).take(end - start).collect()" in string


def check_corrections(predecessor):
    for name in ("word-scalar-end.law", "ip-end.law"):
        old = git(ROOT, "show", f"{predecessor}:{DRAFT_REL / name}")
        new = (DRAFT / name).read_text().strip()
        assert len(re.findall(r"when\s*\n\s*!List\.contains", old)) == 2
        assert new == re.sub(r"when\n\s+(!List\.contains)", r"when \1", old)
    for law in DRAFT.glob("*.law"):
        assert not re.search(r"\bwhen[ \t]*\n", law.read_text()), law.name

    rest = (DRAFT / "rest-text-capture.law").read_text()
    assert "let selected = for i in at..stop do\n    List.get(src.bytes, i)" in rest
    assert "case Bytes.from_list(selected) do" in rest
    assert "Bytes.from_list(selected)?" not in rest
    assert "case Bytes.to_utf8(raw) do\n        Ok(text) -> Ok((stop, CapturedText(text)))\n        Err(reason) -> Err(reason)" in rest
    assert 'Err(_) -> Err("law domain: invalid byte list")' in rest
    # Static byte-domain witnesses: exact valid text and exact decoder error distinction.
    raw = "{é}".encode("utf-8")
    assert bytes(list(raw[1:3])).decode("utf-8") == "é"
    assert bytes(list(raw[4:4])).decode("utf-8") == ""
    try:
        bytes(list(raw[2:4])).decode("utf-8")
    except UnicodeDecodeError:
        pass
    else:
        raise AssertionError("partial UTF-8 slice must not decode")


def reference_projection_check(predecessor):
    source = (DRAFT / "json-end.law").read_text()
    prior = git(ROOT, "show", f"{predecessor}:{DRAFT_REL / 'json-end.law'}")
    assert "Bytes.to_utf8(part)" in prior
    assert "Bytes.to_utf8" not in source and "Bytes.slice" not in source
    assert "for i in at..src.size do" in source
    assert 'String.join(projection, "")' in source
    assert "String.slice(projected, 0, stop - at)" in source
    assert "if depth > 129 do\n    return -1" in source
    # Read the actual Mesh projection literals and regex rather than hardcoding
    # a standalone replacement oracle unrelated to the candidate.
    projection = source.split("case List.get(src.bytes, i) do\n", 1)[1].split("\n    end", 1)[0]
    mapping = {}
    for index, literal in re.findall(r'^\s+(\d+|_) -> ("(?:[^"\\]|\\.)*")$', projection, re.M):
        mapping[index if index == "_" else int(index)] = json.loads(literal)
    assert set(mapping) == {34, 92, 91, 93, 123, 125, "_"}
    assert mapping == {34: '"', 92: "\\", 91: "[", 93: "]", 123: "{", 125: "}", "_": "x"}
    assert all(len(c) == 1 and c.isascii() for c in mapping.values())
    pattern = re.search(r'Regex\.replace\(~r/(.*)/s, prefix, ""\)', source).group(1)
    prior_pattern = re.search(r'Regex\.replace\(~r/(.*)/s, prefix, ""\)', prior).group(1)
    assert pattern == prior_pattern
    quoted = re.compile(pattern, re.DOTALL)

    def admissible(prefix, depth):
        naked = quoted.sub("", prefix)
        if '"' in naked:
            return False
        balance = depth
        for c in naked:
            if not 1 <= balance <= 129:
                return False
            balance += (c in "[{") - (c in "]}")
        return balance == 0

    def endpoint(raw, at, depth, prior_decode=False):
        if depth > 129:
            return -1
        projected = "".join(mapping.get(b, mapping["_"]) for b in raw[at:])
        for stop in range(at + 1, len(raw) + 1):
            if raw[stop - 1] not in (93, 125):
                continue
            if prior_decode:
                try:
                    prefix = raw[at:stop].decode("utf-8")
                except UnicodeDecodeError:
                    continue
            else:
                prefix = projected[:stop - at]
            if admissible(prefix, depth):
                return stop
        return -1

    reviewed = "{é}".encode("utf-8")
    assert endpoint(reviewed, 2, 1, prior_decode=True) == -1
    assert endpoint(reviewed, 2, 1) == 4
    # Fixed independent expectations of the structural contract (not JSON
    # validity); no production code execution, generation, or fuzzing.
    quoted_text = '{"x":"\\\" ]é","y":[]}'.encode("utf-8")
    cap = b"[" * 129 + b"]" * 129
    overflow = b"[" * 130 + b"]" * 130
    cases = [
        (reviewed, 1, 1, 4), (reviewed, 2, 1, 4),
        (reviewed, 4, 1, -1), (b"{]", 1, 1, 2),
        (b"{}]", 1, 1, 2), (b'{"unclosed}', 1, 1, -1),
        (quoted_text, 1, 1, len(quoted_text)),
        (b"}" * 129, 0, 129, 129), (b"}" * 130, 0, 130, -1),
        (cap, 1, 1, len(cap)), (overflow, 1, 1, -1),
    ]
    for raw, at, depth, expected in cases:
        assert endpoint(raw, at, depth) == expected, (raw, at, depth, expected)
    return len(cases)


def check_metadata(m, public):
    base = m["bind_base"]
    predecessor = m["source_review"]["predecessor_head"]
    previous = json.loads(git(ROOT, "show", f"{predecessor}:{DRAFT_REL / 'manifest.json'}"))
    assert git(ROOT, "rev-parse", f"{predecessor}^{{tree}}") == m["source_review"]["predecessor_tree"]
    assert git(ROOT, "rev-parse", f"{base}^{{tree}}") == m["bind_base_tree"]
    assert m["unchanged_git_objects"] == previous["unchanged_git_objects"]
    assert m["existing_pending_source_hashes"] == previous["existing_pending_source_hashes"]
    for path in git(ROOT, "diff", "--name-only", base, "--").splitlines():
        assert Path(path).is_relative_to(DRAFT_REL), path
    for path in git(ROOT, "ls-files", "--others", "--exclude-standard").splitlines():
        assert Path(path).is_relative_to(DRAFT_REL), path
    for path, oid in m["unchanged_git_objects"].items():
        assert git(ROOT, "rev-parse", f"HEAD:{path}") == oid
        assert not git(ROOT, "diff", base, "--", path), path
    for path, identities in m["existing_pending_source_hashes"].items():
        assert sha(ROOT / path) == identities["sha256"]
        assert git(ROOT, "hash-object", path) == identities["git_blob"]
    assert not list((ROOT / "lib/parser/laws").rglob("*.law"))
    assert 'law_roots = ["laws"]' in (ROOT / "lib/parser/mesh.toml").read_text()

    original_classes = {c["class"]: c for c in previous["classes"]}
    assert set(original_classes) == {c["class"] for c in m["classes"]} and len(original_classes) == 9
    files, changed = set(), set()
    public_pin = m["public_pin"]
    assert git(public, "rev-parse", f"{public_pin}:spec/vectors") == m["public_vectors_tree"]
    suites = git(public, "ls-tree", "--name-only", f"{public_pin}:spec/vectors/suites").splitlines()
    vectors = {}
    for suite in suites:
        data = json.loads(git(public, "show", f"{public_pin}:spec/vectors/suites/{suite}"))
        for v in data["vectors"]:
            key = (suite, v["id"])
            assert key not in vectors
            vectors[key] = v["expected"]["matched"]
    assert len(suites) == 10 and len(vectors) == m["golden_count_source_metadata"] == 933

    def check_links(c):
        for t in c["focused_regressions"]:
            assert f'test("{t["name"]}")' in (ROOT / t["path"]).read_text()
        for v in c["goldens"]:
            assert vectors[(v["suite"], v["id"])] == v["matched"]

    for c in m["classes"]:
        old = original_classes[c["class"]]
        assert c["focused_regressions"] == old["focused_regressions"]
        assert c["goldens"] == old["goldens"]
        if c["class"] not in {"json", "rest"}:
            assert c["expected_formula"] == old["expected_formula"]
        check_links(c)
        for t, prev in zip(c["targets"], old["targets"], strict=True):
            assert {k: v for k, v in t.items() if k != "sha256"} == {k: v for k, v in prev.items() if k != "sha256"}
            law = DRAFT / t["file"]
            assert t["file"] not in files and sha(law) == t["sha256"]
            files.add(t["file"])
            if t["sha256"] != prev["sha256"]:
                changed.add(t["file"])
            target, arity = t["target"].rsplit("/", 1)
            module, name = target.rsplit(".", 1)
            actual = (ROOT / t["production_source"]).read_text()
            match = re.search(rf"^(pub )?fn {name}\(([^)]*)\) -> ([^\n]+) do$", actual, re.M)
            expected = re.search(rf"^law {name}\(([^)]*)\) -> ([^\n]+) do$", law.read_text(), re.M)
            assert match and expected and match.group(3) == expected.group(2)
            assert len(match.group(2).split(",")) == int(arity) == len(expected.group(1).split(","))
            assert re.sub(r"\s+", "", match.group(2)) == re.sub(r"\s+", "", expected.group(1))
            visibility = "public" if match.group(1) else "private"
            assert t["visibility"] == visibility
            assert f"from {module} import {'private ' if visibility == 'private' else ''}{name}\n" in law.read_text()
    assert files == {p.name for p in DRAFT.glob("*.law")} and len(files) == 10
    assert changed == set(m["source_review"]["changed_laws"])
    override = m["token_override_contract"]
    check_links(override)
    scanner = (ROOT / "lib/parser/parser_runtime/scan.mpl").read_text()
    kind_body = scanner.split("fn known_kind(", 1)[1].split("fn lower_hex(", 1)[0]
    assert re.findall(r'^\s+"([^"]+)" -> true$', kind_body, re.M) == override["known_kinds"]
    return len(vectors)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--mesh-checkout", type=Path, required=True)
    parser.add_argument("--public-checkout", type=Path, required=True)
    args = parser.parse_args()
    m = json.loads((DRAFT / "manifest.json").read_text())
    pin = m["mesh_gitlink"]
    assert sha(Path(__file__)) == m["source_review"]["static_check_sha256"]
    assert git(args.mesh_checkout, "rev-parse", f"{pin}^{{commit}}") == pin
    check_pin_source(args.mesh_checkout, pin)
    predecessor = m["source_review"]["predecessor_head"]
    check_corrections(predecessor)
    cases = reference_projection_check(predecessor)
    vectors = check_metadata(m, args.public_checkout)
    print("PASS pinned guard parser and Bytes API signatures (source inspection)")
    print("PASS four corrected guards, identical predicates, separate Bytes.from_list/to_utf8 Results")
    print(f"PASS reviewed recursive continuation witness: prior=-1, corrected formula=4; {cases} fixed structural reference cases")
    print(f"PASS 9 classes/10 target names, visibility, signatures, hashes; {vectors} public-vector metadata and preserved regression links")
    print("PASS exact earlier pending sources, unchanged roots/production/tests/pin; 4 law corrections, 6 draft laws unchanged")
    print("No Mesh source compiled, bound, verified or executed; static reference/metadata only.")


if __name__ == "__main__":
    main()
