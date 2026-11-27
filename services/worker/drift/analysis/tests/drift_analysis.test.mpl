from DriftSites import IndexedCallSite, IndexedHole, SkeletonSegment, decode_callsites
from DriftPairing import MappedFile, PairReason, SitePair, FilePairs, pair_file
from DriftSimilarity import token_corpus
from DriftAnalysis import (
  Finding,
  FindingKind,
  FindingLevel,
  FieldReference,
  RegistryImpact,
  FieldReplacement,
  classify_file,
  empty_reference_facts,
  finding_kind_name,
  finding_level_name
)

fn require<T>(value :: T!String) -> T do
  case value do
    Ok(result) -> result
    Err(reason) ->
      panic(reason)
      require(value)
  end
end

fn id(value :: Int) -> U64 do
  require(U64.parse("#{value}"))
end

fn hole(n :: Int, expr :: String, hint :: Option<String>) -> IndexedHole do
  IndexedHole { n: n, expr: expr, type_hint: hint }
end

fn site(number :: Int,
  hash :: Int,
  line :: Int,
  symbol :: String,
  literal :: String,
  holes :: List<IndexedHole>) -> IndexedCallSite do
  let segments = if literal == "" do
    []
  else
    [SkeletonSegment.Literal(literal)]
  end
  IndexedCallSite {
    site_id: id(number),
    skeleton_hash: id(hash),
    line: line,
    end_line: line,
    column: 1,
    symbol: symbol,
    level: Some(9),
    skeleton: segments ++ List.map(holes, fn item -> SkeletonSegment.HoleRef(item.n) end),
    holes: holes
  }
end

fn compare(base :: List<IndexedCallSite>, head :: List<IndexedCallSite>) -> FilePairs do
  require(pair_file(MappedFile.Modified("checkout.ts"),
    %{"checkout.ts" => base},
    %{"checkout.ts" => head},
    None))
end

fn pairs(paired :: FilePairs) -> List<String> do
  List.map(paired.sites,
    fn item -> case item do
      SitePair.Paired(base, head, _) -> "#{U64.to_string(base.site_id)}:#{U64.to_string(head.site_id)}"
      SitePair.OnlyBase(base) -> "#{U64.to_string(base.site_id)}:-"
      SitePair.OnlyHead(head) -> "-:#{U64.to_string(head.site_id)}"
    end end)
end

fn labels(findings :: List<Finding>) -> List<String> do
  List.map(findings, fn f -> finding_kind_name(f.kind) <> ":" <> finding_level_name(f.level) end)
end

fn impact() -> RegistryImpact do
  RegistryImpact {
    template_id: id(99),
    event_type_id: "evt_order_paid",
    last_template: true,
    event_referenced: true,
    severity_alert: true,
    fields: %{1 => FieldReference { field_id: "fld_amount", referenced: true }}
  }
end

test("a checkout statement pairs by section 4 tokens and reports the confirmed field and severity impact") do
  # logger.info(`checkout order paid ref=${order.id} amount=${total}`)
  let base = require(decode_callsites("""
    [{"site_id":18446744073709551615,"skeleton_hash":"9223372036854775808","line":12,
      "end_line":13,"column":3,"symbol":"Checkout.complete","level":9,
      "skeleton":[{"lit":"checkout order paid ref="},{"hole":0},{"lit":" amount="},{"hole":1}],
      "holes":[{"n":1,"expr":"total","type_hint":"float"},{"n":0,"expr":"order.id"}]}]
    """))
  # logger.warn(`checkout order paid successfully ref=${order.id}`)
  let head = require(decode_callsites("""
    [{"site_id":"18446744073709551614","skeleton_hash":9223372036854775809,"line":17,
      "end_line":17,"column":3,"symbol":"Checkout.complete","level":13,
      "skeleton":[{"lit":"checkout order paid successfully ref="},{"hole":0}],
      "holes":[{"n":0,"expr":"order.id","type_hint":null}]}]
    """))
  let file = require(pair_file(MappedFile.Modified("checkout.ts"),
    %{"checkout.ts" => base},
    %{"checkout.ts" => head},
    Some(token_corpus(base))))
  assert_eq(pairs(file), ["18446744073709551615:18446744073709551614"])
  case List.head(file.sites) do
    SitePair.Paired(_, _, PairReason.TokenSimilarity(score)) -> assert(score > 0.5 && score < 1.0)
    _ -> panic("expected the weighted-token pair")
  end
  let empty = empty_reference_facts()
  assert_eq(labels(classify_file(file, empty)), ["field_removed:warning", "severity_changed:info"])
  let facts = %{empty | base_registry: %{(List.head(base)).site_id => impact()}}
  let findings = classify_file(file, facts)
  assert_eq(labels(findings), ["field_removed:breaking", "severity_changed:warning"])
  let removed = List.head(findings)
  assert_eq(removed.base_hole, Some(1))
  case removed.registry do
    Some(target) ->
      assert_eq(target.event_type_id, "evt_order_paid")
      assert_eq(target.field_id, Some("fld_amount"))
    None -> panic("expected known registry target")
  end
end

test("reordered identical skeletons pair by retained holes before their source order") do
  let left_a = site(1, 20, 5, "run", "charged order", [hole(0, "a", None)])
  let left_b = site(2, 20, 9, "run", "charged order", [hole(0, "b", None)])
  let right_b = site(3, 20, 4, "run", "charged order", [hole(0, "b", None)])
  let right_a = site(4, 20, 10, "run", "charged order", [hole(0, "a", None)])
  let file = compare([left_b, left_a], [right_a, right_b])
  assert_eq(pairs(file), ["1:4", "2:3"])
  assert_eq(labels(classify_file(file, empty_reference_facts())), [])
  let exact_other_symbol = site(5, 20, 20, "moved", "charged order", [hole(0, "a", None)])
  let near = site(6, 21, 1, "run", "charged order again", [hole(0, "a", None)])
  assert_eq(pairs(compare([left_a], [near, exact_other_symbol])), ["1:5", "-:6"])
end

test("rename uses previous_filename and compares duplicate sites once each") do
  let old = site(1, 20, 8, "run", "same message", [])
  let duplicate = site(2, 20, 8, "run", "same message", [])
  let moved = site(3, 20, 7, "run", "same message", [])
  let distractor = site(4, 20, 1, "run", "same message", [])
  let base = %{"old.ts" => [duplicate, old], "new.ts" => [distractor]}
  let head = %{"new.ts" => [moved], "old.ts" => [distractor]}
  let file = require(pair_file(MappedFile.Renamed("old.ts", "new.ts"), base, head, None))
  assert_eq(file.base_path, Some("old.ts"))
  assert_eq(file.head_path, Some("new.ts"))
  assert_eq(pairs(file), ["1:3", "2:-"])
  assert_eq(pairs(require(pair_file(MappedFile.Added("new.ts"), base, head, None))), ["-:3"])
  assert_eq(pairs(require(pair_file(MappedFile.Removed("old.ts"), base, head, None))),
    ["1:-", "2:-"])
end

test("similar candidates tie by source order and consume each site once") do
  let base_early = site(1, 10, 4, "run", "checkout paid x", [])
  let base_late = site(2, 11, 12, "run", "checkout paid y", [])
  let head_early = site(3, 12, 5, "run", "checkout paid a", [])
  let head_late = site(4, 13, 9, "run", "checkout paid b", [])
  let head_other = site(5, 14, 1, "elsewhere", "checkout paid x", [])
  let forward = compare([base_early, base_late], [head_early, head_late, head_other])
  let reverse = compare([base_late, base_early], [head_other, head_late, head_early])
  assert_eq(pairs(forward), ["1:3", "2:4", "-:5"])
  assert_eq(pairs(reverse), pairs(forward))
  assert_eq(labels(classify_file(forward, empty_reference_facts())),
    ["reworded:info", "reworded:info", "callsite_added:info"])
end

test("similarity excludes the exact half boundary and respects token order") do
  let base = site(1, 10, 4, "run", "order paid", [])
  let half = site(2, 11, 5, "run", "order pending", [])
  let reversed = site(3, 12, 6, "run", "paid order", [])
  let better = site(4, 13, 7, "run", "order paid now", [])
  assert_eq(pairs(compare([base], [half, reversed])), ["1:-", "-:2", "-:3"])
  assert_eq(pairs(compare([base], [half, reversed, better])), ["1:4", "-:2", "-:3"])
end

test("only a resolved replacement of a referenced field is breaking") do
  let base = site(1,
    20,
    8,
    "run",
    "order paid",
    [hole(0, "order.id", None), hole(1, "total", Some("float"))])
  let head = site(2,
    20,
    8,
    "run",
    "order paid",
    [hole(0, "order.id", None), hole(1, "minorUnits", Some("int")), hole(2, "buyer.email", None)])
  let file = compare([base], [head])
  let empty = empty_reference_facts()
  let known = %{empty |
    base_registry: %{id(1) => impact()},
    head_pii: %{id(2) => %{0 => "id", 2 => "email"}}
  }
  assert_eq(labels(classify_file(file, known)),
    ["field_changed:info", "field_added:info", "pii_added:warning"])
  let replacement = FieldReplacement {
    base_site_id: id(1),
    head_site_id: id(2),
    base_hole: 1,
    head_hole: 1
  }
  let findings = classify_file(file, %{known | field_replacements: [replacement]})
  assert_eq(labels(findings), ["field_changed:breaking", "field_added:info", "pii_added:warning"])
  assert_eq((List.last(findings)).head_hole, Some(2))
  assert_eq((List.last(findings)).pii_class, Some("email"))
  let other_head = %{replacement | head_site_id: id(7)}
  assert_eq((List.head(classify_file(file, %{known | field_replacements: [other_head]}))).level,
    FindingLevel.Info)
end

test("expressions survive reordering and insertion, and a type-only change keeps the hole identity") do
  let base = site(1,
    20,
    8,
    "run",
    "order paid",
    [hole(0, "id", None), hole(1, "total", Some("float")), hole(2, "id", None)])
  let head = site(2,
    20,
    8,
    "run",
    "order paid",
    [
      hole(0, "email", None),
      hole(1, "id", None),
      hole(2, "id", None),
      hole(3, "total", Some("int"))
    ])
  let findings = classify_file(compare([base], [head]), empty_reference_facts())
  assert_eq(labels(findings), ["field_changed:info", "field_added:info"])
  assert_eq((List.head(findings)).base_hole, Some(1))
  assert_eq((List.head(findings)).head_hole, Some(3))
  assert_eq((List.last(findings)).head_hole, Some(0))
end

test("a dynamic message needs a retained expression and an unmatched call needs evidence for impact") do
  let base = site(1, 20, 8, "run", "payment failed because", [hole(1, "message", None)])
  let dynamic = site(2, 21, 9, "run", "", [hole(0, "message", None)])
  let unrelated = site(3, 22, 10, "run", "", [hole(0, "buyer.email", None)])
  let empty = empty_reference_facts()
  let paired = compare([base], [unrelated, dynamic])
  assert_eq(pairs(paired), ["1:2", "-:3"])
  assert_eq(labels(classify_file(paired, empty)), ["became_dynamic:warning", "callsite_added:info"])
  let unmatched = compare([base], [unrelated])
  let facts = %{empty | base_registry: %{id(1) => impact()}, head_pii: %{id(3) => %{0 => "email"}}}
  assert_eq(labels(classify_file(unmatched, facts)),
    ["callsite_removed:breaking", "callsite_added:info", "pii_added:warning"])
  let other_template = %{impact() | last_template: false}
  let unreferenced = %{impact() | event_referenced: false}
  assert_eq((List.head(classify_file(unmatched,
      %{facts | base_registry: %{id(1) => other_template}}))).level,
    FindingLevel.Info)
  assert_eq((List.head(classify_file(unmatched,
      %{facts | base_registry: %{id(1) => unreferenced}}))).level,
    FindingLevel.Info)
end

test("index decoding rejects malformed input rather than classifying a fabricated empty side") do
  assert(Result.is_err(decode_callsites("null")))
  assert(Result.is_err(decode_callsites("[{\"site_id\":1}]")))
  assert_eq(List.length(require(decode_callsites("[]"))), 0)
end

test("base service document frequency favors the rarer shared literal") do
  let base = site(1, 10, 4, "run", "common anchor rare", [])
  let common = site(2, 11, 5, "run", "common anchor extra", [])
  let rare = site(3, 12, 6, "run", "anchor rare extra", [])
  let surrounding = for number in 4..7 do
    site(number, number, number, "other", "common anchor common", [])
  end
  assert_eq(pairs(compare([base], [common, rare])), ["1:2", "-:3"])
  let weighted = require(pair_file(MappedFile.Modified("checkout.ts"),
    %{"checkout.ts" => [base]},
    %{"checkout.ts" => [rare, common]},
    Some(token_corpus([base] ++ surrounding))))
  assert_eq(pairs(weighted), ["1:3", "-:2"])
end

test("missing snapshots and tokenizer overflow stop a file comparison") do
  let base = site(1, 10, 4, "run", "checkout paid", [])
  let long_text = String.join(for _ in 0..129 do
      "token"
    end,
    " ")
  let long = site(2, 20, 5, "run", long_text, [])
  let same = %{long | skeleton_hash: id(10)}
  let change = MappedFile.Modified("checkout.ts")
  let before = %{"checkout.ts" => [base]}
  assert(Result.is_err(pair_file(change, before, Map.new(), None)))
  assert_eq(pairs(require(pair_file(change, before, %{"checkout.ts" => []}, None))), ["1:-"])
  assert(Result.is_err(pair_file(change, before, %{"checkout.ts" => [long]}, None)))
  assert_eq(pairs(require(pair_file(change, before, %{"checkout.ts" => [same]}, None))), ["1:2"])
end
