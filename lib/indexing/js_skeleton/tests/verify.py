import json
from pathlib import Path
import subprocess
import sys

FIXTURES = Path(__file__).parent / "fixtures"


def fixture(driver, name, style="message", links=()):
    files = [f"{FIXTURES / source}|{specifier}|{FIXTURES / target}" for source, specifier, target in links]
    run = subprocess.run(
        [driver, str(FIXTURES / name), style, *files],
        check=True,
        capture_output=True,
        text=True,
    )
    return json.loads(run.stdout)


def expected(segments, holes=(), payload=(), completeness="full", line=None, kind=None):
    return (
        list(segments),
        list(holes),
        list(payload),
        completeness,
        line,
        kind or ("object" if payload else "text"),
    )


def hole(expr, origin, type_hint=None, class_hint=None):
    return expr, origin, type_hint, class_hint


def opaque(expr, *, class_hint=None, line=None):
    return expected([0], [hole(expr, "opaque", class_hint=class_hint)], completeness="opaque", line=line)


def assert_ref(ref):
    data = Path(ref["path"]).read_bytes()
    span = ref["span"]
    start, end = span["start_byte"], span["end_byte"]
    assert 0 <= start <= end <= len(data), ref
    assert data[start:end].decode("utf-8") == ref["text"], ref
    for position, line_key, col_key in ((start, "line", "column"), (end, "end_line", "end_column")):
        before = data[:position]
        assert before.count(b"\n") + 1 == span[line_key], ref
        assert position - before.rfind(b"\n") == span[col_key], ref


def check_results(name, rows, wanted):
    assert len(rows) == len(wanted), (name, len(rows), len(wanted))
    for row, want in zip(rows, wanted, strict=True):
        site = row["callsite"]
        segments = row["skeleton"]
        holes = row["holes"]
        actual = (
            [s["fields"][0] for s in segments],
            [(h["expr"], h["origin"], h["type_hint"], h["class_hint"]) for h in holes],
            [(p["key"], p["expr"]) for p in row["payload_keys"]],
            row["completeness"],
            site["span"]["line"] if want[4] is not None else None,
            row["kind"],
        )
        assert actual == want, (name, site["text"], actual, want)
        assert [s["fields"][0] for s in segments if s["tag"] == "HoleIndex"] == list(range(len(holes)))
        assert [h["n"] for h in holes] == list(range(len(holes)))
        assert [p["segment"] for p in row["literal_sources"]] == [
            index for index, seg in enumerate(segments) if seg["tag"] == "Lit"
        ]
        assert_ref(site)
        assert row["variant_of"] == (site if row["branches"] else None)
        for part in row["literal_sources"]:
            for source in part["sources"]:
                assert_ref(source)
        for branch in row["branches"]:
            assert_ref(branch["condition"])
            assert_ref(branch["branch"])
            for source in branch["substituted"]:
                assert_ref(source)
        for field in row["payload_keys"]:
            assert_ref(field["source"])
            assert field["source"]["text"] == field["expr"]
        for item in holes:
            assert_ref(item["source"])
            for source in item["substituted"]:
                assert_ref(source)
            if not item["substituted"]:
                assert item["source"]["text"] == item["expr"], item
    print(f"{name}: verified {len(rows)} skeletons")


def main():
    driver = str(Path(sys.argv[1]).resolve())

    def check(name, wanted, style="message", links=()):
        rows = fixture(driver, name, style, links)
        check_results(name, rows, wanted)
        return rows

    template = check("template.ts", [
        expected(["café ", 0, " paid 🚀"], [hole("注文.id", "interpolation")], line=1),
        expected(["first\n  ", 0, "\nlast"], [hole("order.id", "interpolation")], line=2),
        expected(["escaped ${marker} then ", 0], [hole('call("}")', "opaque")], completeness="partial", line=5),
    ])
    assert template[0]["callsite"]["span"]["column"] == 18
    assert template[1]["callsite"]["span"]["end_line"] == 4
    assert template[0]["literal_sources"][1]["sources"][0]["text"] == r" paid \u{1f680}"

    check("concat.js", [
        expected(["order ", 0, " paid"], [hole("id", "concat")]),
        expected(["line ", 0, " ", 1], [hole("a * b", "concat"), hole("name", "concat")]),
        expected([0, " total"], [hole("a + b", "concat")]),
        expected(["literal +", 0, "!"], [hole("1e+2", "concat")]),
    ])
    check("console.js", [
        expected(["order ", 0, " paid"], [hole("id", "format_arg")]),
        expected([0, " paid ", 1], [hole("{ orderId }", "opaque", class_hint="until"),
                                  hole("cents", "format_arg")], completeness="partial"),
        opaque("dynamicFormat"),
    ], style="console")
    check("format.ts", [
        expected(["took ", 0, " ms"], [hole("ms", "format_arg", "number")]),
        expected([0, " ", 1, " ", 2, " ", 3, " ", 4, " ", 5, " ", 6, " % ", 7], [
            hole("name", "format_arg"), hole("cents", "format_arg", "number"),
            hole("count", "format_arg", "number"), hole("elapsed", "format_arg", "number"),
            hole("payload", "format_arg", class_hint="json"), hole("visible", "format_arg", class_hint="until"),
            hole("hidden", "format_arg", class_hint="until"), hole('"extra"', "format_arg"),
        ]),
        expected(["%:", 0, ":%d"], [hole("name", "format_arg")]),
        expected(["%% %s"]),
        expected(["unknown %q tail"]),
        expected([0], [hole("value", "format_arg", class_hint="rest")]),
    ], style="console")

    check("pino.js", [
        expected(["order paid"], payload=[("orderId", "orderId"), ("cents", "cents"), ("café", "order.total")]),
        expected(["took ", 0, " ms"], [hole("ms", "format_arg", "number")], [("orderId", "orderId")]),
        expected(["order paid"], completeness="partial", kind="object"),
    ], style="pino")
    check("winston.ts", [
        expected(["order paid"], payload=[("orderId", "orderId"), ("amount", "payment.cents")]),
        expected(["took %d ms"], payload=[("duration", "ms")]),
    ], style="winston")

    check("view.tsx", [
        expected(["rendered"], payload=[("path", "route.path"), ("component", "view")]),
    ], style="winston")

    barrel_links = [
        ("barrel.ts", "./next", "next.ts"),
        ("next.ts", "./messages", "messages.ts"),
    ]
    constant = check("constant.ts", [
        expected(["order paid"]), expected(["café paid"]), expected(["imported start"]),
        expected(["imported start"]), expected(["asserted"]), expected(["imported member"]),
    ], links=[
        ("constant.ts", "./barrel", "barrel.ts"),
        ("constant.ts", "./messages", "messages.ts"),
        *barrel_links,
    ])
    assert Path(constant[2]["literal_sources"][0]["sources"][0]["path"]).name == "messages.ts"
    check("star.ts", [expected(["imported start"])], links=[
        ("star.ts", "./star-barrel", "star-barrel.ts"),
        ("star-barrel.ts", "./messages", "messages.ts"),
    ])
    check("over-limit.ts", [opaque("STARTED")], links=[
        ("over-limit.ts", "./constant-barrel", "constant-barrel.ts"),
        ("constant-barrel.ts", "./barrel", "barrel.ts"),
        *barrel_links,
    ])

    helper = check("helper.ts", [
        expected(["order ", 0, " paid"], [hole("pendingOrder.id", "inlined")]),
        expected(["order ", 0, " paid"], [hole("(findOrder()).id", "inlined")]),
        expected(["order ", 0, " paid"], [hole("record.id", "inlined")]),
        opaque("wrapped(record)"),
        opaque("multi(record.id)"),
        expected(["order ", 0, " ready"], [hole("record.id", "inlined")]),
        expected(["saved"]), expected(["failed"]),
    ])
    assert helper[0]["holes"][0]["source"]["text"] == "order.id"
    assert helper[0]["holes"][0]["substituted"][0]["text"] == "pendingOrder"
    assert helper[2]["holes"][0]["source"]["text"] == "record.id"
    assert helper[-1]["branches"][0]["condition"]["text"] == "ok"
    assert helper[-1]["branches"][0]["condition_expr"] == "isReady"
    assert helper[-1]["branches"][0]["substituted"][0]["text"] == "isReady"

    branches = check("conditional.jsx", [
        expected(["saved"], line=1), expected(["failed"], line=1),
        expected(["ab"], line=2), expected(["a"], line=2), expected(["c"], line=2), expected(["none"], line=2),
        opaque('a ? b ? d ? "abd" : "ab" : "a" : c ? "c" : "none"', line=3),
        expected(["status: saved"], line=4), expected(["status: failed"], line=4),
    ])
    assert [len(row["branches"]) for row in branches] == [1, 1, 2, 2, 2, 2, 0, 1, 1]
    assert [row["branches"][0]["consequent"] for row in branches[:2]] == [True, False]

    check("opaque.js", [
        opaque("msg"), opaque("JSON.stringify(x)"), opaque('items.join(", ")'), opaque("err.message"),
        opaque("messages[locale]"), opaque("util.inspect(details)", class_hint="rest"),
        expected(["received ", 0], [hole("JSON.stringify(x)", "opaque")], completeness="partial"),
        expected(["inspect ", 0, " ok"], [hole("util.inspect(details)", "opaque", class_hint="until")], completeness="partial"),
        expected(["got ", 0], [hole("message", "opaque")], completeness="partial"),
    ])
    check("boundaries.ts", [
        opaque("MSG"), expected(["inside"]), opaque("INNER"), opaque("MSG"), opaque("MUTABLE.MESSAGE"),
        expected(["sum ", 0], [hole("a + b", "concat")]),
        expected(["x", 0], [hole("error", "opaque")], completeness="partial"),
        expected([""]), opaque("LOOP.KEY"), opaque("notOneReturn()"),
        expected(["count ", 0], [hole("COUNT", "interpolation")]),
    ])


if __name__ == "__main__":
    main()
