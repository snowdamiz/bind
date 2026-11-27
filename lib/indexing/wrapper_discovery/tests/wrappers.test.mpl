from Bindings.Treesitter import scan_file
from JsSkeleton import decode_file
from FileFacts import JsFile
from SwiftFacts import decode_file_facts, SwiftFileFacts
from SwiftSkeleton import reconstruct_swift, MessageStyle
from NativeWrapperFacts import (
  ParsedWrapperFacts, ParsedInvocation, ParsedDeclaration, fact_ref, fact_location, read_wrapper_facts
)
from SkeletonBridge import swift_expression, ParameterUse, js_argument_messages, js_argument_payload, swift_message
from WrapperDiscovery import seal_wrappers, resolve_call, sink_snapshot, ResolutionView
from WrapperFacts import (
  FactRef, CalleeBinding, CandidateLookup, ResolutionEvidence, ResolutionRoute, CallEvidence,
  ArgumentEvidence, MessageRendering, RenderStyle, DeclarationEvidence, ForwardingEdge, SeedSink,
  SinkLayout, SinkTarget, SinkSeverity, SinkPayload, SinkRecognition, CallResolution,
  WrapperSegment, WrapperCallSite, MessagePart, SwiftDeclarationSignal, SwiftMessageType, SwiftLocationDefault
)

fn require<T>(result :: T!String) -> T do
  case result do
    Ok(value) -> value
    Err(message) ->
      panic(message)
      require(result)
  end
end

fn fixture(language :: String, name :: String) -> (String, Bytes, Bytes, ParsedWrapperFacts) do
  let path = "fixtures/#{name}.#{language}"
  let source = require(File.read_bytes(path, 0, 65536))
  let raw = require(scan_file(language, source))
  let facts = require(read_wrapper_facts(raw))
  assert(!facts.has_syntax_errors)
  (path, source, raw, facts)
end

fn declaration_name(item :: ParsedDeclaration) -> String do
  case item.name do
    Some(name) -> name.text
    None -> ""
  end
end

fn declarations_named(facts :: ParsedWrapperFacts, name :: String) -> List<Int> do
  for (index, declaration) in List.enumerate(facts.declarations) when declaration_name(declaration) == name do
    index
  end
end

fn call_id(path :: String, facts :: ParsedWrapperFacts, callee :: String, parent :: Option<Int>) -> FactRef do
  let matches = for (index, parsed) in List.enumerate(facts.calls) when parsed.callee.text == callee
    && parsed.enclosing_declaration == parent do
    fact_ref(path, index)
  end
  assert_eq(List.length(matches), 1)
  List.head(matches)
end

fn resolution(route :: ResolutionRoute, lookup :: CandidateLookup) -> ResolutionEvidence do
  ResolutionEvidence {
    same_file: if route == SameFile do lookup else NoMatch end,
    imports: if route == Import do lookup else NoMatch end,
    workspace: if route == Workspace do lookup else NoMatch end,
    tsconfig: if route == Tsconfig do lookup else NoMatch end,
    swift_module: if route == SwiftModule do lookup else NoMatch end,
    external: if route == External do lookup else NoMatch end
  }
end

fn callee(target :: SinkTarget, arguments :: List<Option<Int>>) -> CalleeBinding do
  CalleeBinding { target: target, arguments: arguments }
end

fn owner_ref(id :: FactRef, parsed :: ParsedInvocation) -> Option<FactRef> do
  Option.map(parsed.enclosing_declaration, fn index -> fact_ref(id.path, index) end)
end

fn own_parameter(facts :: ParsedWrapperFacts, parsed :: ParsedInvocation, name :: String) -> Option<Int> do
  let owner = parsed.enclosing_declaration?
  let parameters = List.get(facts.declarations, owner).parameters
  case for (index, parameter) in List.enumerate(parameters) when parameter.name.text == name do
    index
  end do
    [index] -> Some(index)
    _ -> None
  end
end

fn sample_js_uses(file :: JsFile, facts :: ParsedWrapperFacts, id :: FactRef,
  parsed :: ParsedInvocation, argument :: Int) -> List<ParameterUse> do
  let preview = require(js_argument_messages(file, id.ordinal, argument, [], [], []))
  let reads = for message in preview do
    let inside = for part in message.parts do
      case part do
        ReadHole(hole) ->
          case own_parameter(facts, parsed, hole.expression.text) do
            Some(parameter) -> [ParameterUse { parameter: parameter, location: hole.expression.location }]
            None -> []
          end
        _ -> []
      end
    end
    List.flatten(inside)
  end
  List.flatten(reads)
end

fn js_site(file :: JsFile, facts :: ParsedWrapperFacts, id :: FactRef,
  evidence :: ResolutionEvidence, argument :: Int) -> CallEvidence do
  let parsed = List.get(facts.calls, id.ordinal)
  let uses = sample_js_uses(file, facts, id, parsed, argument)
  let rendered = require(js_argument_messages(file, id.ordinal, argument, [], [], uses))
  let arguments = for raw in parsed.arguments do
    ArgumentEvidence {
      parameter_read: if raw.value.kind == "identifier" do
        own_parameter(facts, parsed, raw.value.text)
      else
        None
      end,
      severity: if raw.value.kind == "number" && raw.value.text == "9" do Some(9) else None end,
      payload_fields: if raw.value.kind == "object" do
        Some(require(js_argument_payload(file, raw.value)))
      else
        None
      end
    }
  end
  CallEvidence {
    id: id, owner: owner_ref(id, parsed), location: fact_location(id.path, parsed.span), language: "ts",
    resolution: evidence, arguments: arguments,
    renderings: [MessageRendering { argument: argument, style: JsMessage, variants: rendered }]
  }
end

fn js_declaration(facts :: ParsedWrapperFacts, id :: FactRef,
  edges :: List<ForwardingEdge>) -> DeclarationEvidence do
  let parsed = List.get(facts.declarations, id.ordinal)
  assert_eq(parsed.kind, "function_declaration")
  DeclarationEvidence {
    id: id, parameter_count: List.length(parsed.parameters), plain_style: JsMessage,
    declared_signal: None, forwarding_edges: edges
  }
end

fn rows(view :: ResolutionView, id :: FactRef) -> List<WrapperCallSite> do
  case resolve_call(view, id) do
    Resolved(_, sites) -> sites
    other ->
      panic(Json.encode(other))
      []
  end
end

test("native TypeScript alias and re-export retain the outer call site and forwarded roles") do
  let (path, source, raw, facts) = fixture("ts", "wrappers")
  let (client_path, client_source, client_raw, client_facts) = fixture("ts", "client")
  let (barrel_path, barrel_source, barrel_raw, _) = fixture("ts", "barrel")
  let file = require(decode_file(path, source, raw))
  let client = require(decode_file(client_path, client_source, client_raw))
  let barrel = require(decode_file(barrel_path, barrel_source, barrel_raw))
  assert_eq(List.head(file.facts.imports).syntax.text, "import { emit } from \"telemetry\";")
  assert_eq(List.head(client.facts.imports).syntax.text, "import { outer as report } from \"@repo/wrappers\";")
  assert_eq(List.head(barrel.facts.exports).syntax.text, "export { outer } from \"./wrappers\";")
  let inner = fact_ref(path, List.head(declarations_named(facts, "inner")))
  let outer = fact_ref(path, List.head(declarations_named(facts, "outer")))
  let emit_site = call_id(path, facts, "emit", Some(inner.ordinal))
  let outer_body = call_id(path, facts, "inner", Some(outer.ordinal))
  let caller = call_id(client_path, client_facts, "report", None)
  let declarations = [
    js_declaration(facts, inner, [ForwardingEdge { site: emit_site, message_parameter: 0 }]),
    js_declaration(facts, outer, [ForwardingEdge { site: outer_body, message_parameter: 0 }])
  ]
  let seed = SeedSink {
    id: "telemetry.emit", parameter_count: 3, recognition: Bound,
    layout: SinkLayout {
      logger: "telemetry.emit", message: 1, style: JsMessage,
      level: LevelParameter(0), payload: PayloadParameter(2)
    }
  }
  let arguments = [Some(0), Some(1), Some(2)]
  let sites = [
    js_site(file, facts, emit_site, resolution(Import, Exhaustive([callee(ExternalSink(seed.id), arguments)])), 1),
    js_site(file, facts, outer_body, resolution(SameFile, Exhaustive([callee(LocalDeclaration(inner), arguments)])), 0),
    js_site(client, client_facts, caller, resolution(Tsconfig, Exhaustive([callee(LocalDeclaration(outer), arguments)])), 0)
  ]
  let view = require(seal_wrappers("typescript-fixture", [seed], declarations, sites))
  assert_eq(sink_snapshot(view),
    sink_snapshot(require(seal_wrappers("typescript-fixture", [seed], List.reverse(declarations), List.reverse(sites)))))
  let site = List.head(rows(view, caller))
  assert_eq(site.location, fact_location(client_path, List.head(client_facts.calls).span))
  assert_eq(site.location.line, 3)
  assert_eq(site.logger, "telemetry.emit")
  assert_eq(site.recognized_by, Wrapper)
  assert_eq(site.sink_chain, [outer, inner])
  assert_eq(site.skeleton, [Text("[inner] outer user "), HoleRef(0), Text("!")])
  assert_eq(List.head(site.holes).expression.text, "id")
  assert_eq(List.head(site.holes).expression.location.path, client_path)
  assert_eq(site.level, Some(9))
  case site.payload do
    KnownPayload([field]) -> assert_eq(field.key, "id")
    _ -> assert(false)
  end
  case (resolve_call(view, emit_site), resolve_call(view, outer_body)) do
    (ForwardingBody(imported), ForwardingBody(local)) ->
      assert_eq(imported.route, Import)
      assert_eq(local.route, SameFile)
    _ -> assert(false)
  end
  case resolve_call(view, caller) do
    Resolved(proof, _) -> assert_eq(proof.route, Tsconfig)
    _ -> assert(false)
  end
end

fn swift_site(path :: String, facts :: ParsedWrapperFacts, swift :: SwiftFileFacts,
  ordinal :: Int, lookup :: CandidateLookup) -> CallEvidence do
  let id = fact_ref(path, ordinal)
  let parsed = List.get(facts.calls, ordinal)
  let rendered = require(reconstruct_swift(swift, ordinal, 0, TextMessage, None))
  let matches = for hole in rendered.holes do
    case own_parameter(facts, parsed, hole.expr) do
      Some(parameter) ->
        let location = swift_expression(hole.expr, hole.span).location
        [ParameterUse { parameter: parameter, location: location }]
      None -> []
    end
  end
  let args = for arg in parsed.arguments do
    ArgumentEvidence {
      parameter_read: if arg.value.kind == "simple_identifier" do
        own_parameter(facts, parsed, arg.value.text)
      else
        None
      end,
      severity: None,
      payload_fields: None
    }
  end
  CallEvidence {
    id: id, owner: owner_ref(id, parsed), location: fact_location(path, parsed.span), language: "swift",
    resolution: resolution(SwiftModule, lookup), arguments: args,
    renderings: [MessageRendering {
      argument: 0, style: SwiftText, variants: [swift_message(rendered, List.flatten(matches))]
    }]
  }
end

fn swift_declaration(path :: String, facts :: ParsedWrapperFacts, ordinal :: Int,
  logger :: String, edges :: List<ForwardingEdge>) -> DeclarationEvidence do
  let parsed = List.get(facts.declarations, ordinal)
  let count = List.length(parsed.parameters)
  let signal = case parsed.parameters do
    [message, location] ->
      case location.default_value do
        Some(value) ->
          let marker = case value.text do
            "#fileID" -> FileID
            "#line" -> Line
            _ -> panic("unexpected location default")
          end
          let message_type = if String.ends_with(message.syntax.text, ": Any") do
            AnyMessage
          else
            assert(String.ends_with(message.syntax.text, ": String"))
            StringMessage
          end
          Some(SwiftDeclarationSignal {
            location_parameter: 1, location_default: marker, message_parameter: 0,
            message_type: message_type, layout: SinkLayout {
              logger: logger, message: 0, style: SwiftText, level: FixedLevel(9), payload: NoPayload
            }
          })
        None -> None
      end
    _ -> None
  end
  DeclarationEvidence {
    id: fact_ref(path, ordinal), parameter_count: count, plain_style: SwiftText,
    declared_signal: signal, forwarding_edges: edges
  }
end

fn swift_methods(facts :: ParsedWrapperFacts, owner :: String, name :: String) -> List<Int> do
  let parent = List.head(declarations_named(facts, owner))
  let methods = List.filter(List.enumerate(facts.declarations), fn ((_, declaration)) ->
    declaration_name(declaration) == name && declaration.enclosing_declaration == Some(parent) end)
  for (ordinal, _) in methods do
    ordinal
  end
end

fn swift_bindings(path :: String, facts :: ParsedWrapperFacts, ordinal :: Int,
  declarations :: List<Int>) -> List<CalleeBinding> do
  let args = List.get(facts.calls, ordinal).arguments
  let count = List.length(args)
  for index in declarations do
    let params = List.get(facts.declarations, index).parameters
    let mapping = for (position, parameter) in List.enumerate(params) do
      if position >= count do
        assert(Option.is_some(parameter.default_value))
        None
      else
        let label = Option.unwrap_or(Option.map(parameter.label, fn item -> item.text end), parameter.name.text)
        let actual = Option.unwrap_or(Option.map(List.get(args, position).label, fn item -> item.text end), "_")
        assert_eq(actual, label)
        Some(position)
      end
    end
    callee(LocalDeclaration(fact_ref(path, index)), mapping)
  end
end

test("native Swift wrappers compose around the outer call and retain overload proof") do
  let (path, _, raw, facts) = fixture("swift", "wrappers")
  let swift = require(decode_file_facts(path, raw))
  let core = swift_methods(facts, "CoreLog", "write")
  let inner = List.head(swift_methods(facts, "AppLog", "inner"))
  let outer = List.head(swift_methods(facts, "AppLog", "outer"))
  let mixed = swift_methods(facts, "Mixed", "write")
  let all = swift_methods(facts, "AllSinks", "write")
  assert_eq(List.length(mixed), 2)
  assert_eq(List.length(all), 2)
  let core_site = call_id(path, facts, "CoreLog.write", Some(inner))
  let inner_site = call_id(path, facts, "AppLog.inner", Some(outer))
  let caller = call_id(path, facts, "AppLog.outer", None)
  let mixed_site = call_id(path, facts, "Mixed.write", None)
  let all_site = call_id(path, facts, "AllSinks.write", None)
  let declarations = [
    swift_declaration(path, facts, List.head(core), "CoreLog.write", []),
    swift_declaration(path, facts, inner, "", [ForwardingEdge { site: core_site, message_parameter: 0 }]),
    swift_declaration(path, facts, outer, "", [ForwardingEdge { site: inner_site, message_parameter: 0 }])
  ] ++ List.map(mixed, fn ordinal -> swift_declaration(path, facts, ordinal, "Mixed.write", []) end)
    ++ List.map(all, fn ordinal -> swift_declaration(path, facts, ordinal, "AllSinks.write", []) end)
  let all_sites = [
    (core_site, core), (inner_site, [inner]), (caller, [outer]), (mixed_site, mixed), (all_site, all)
  ]
  let sites = for (id, available) in all_sites do
    let bindings = swift_bindings(path, facts, id.ordinal, available)
    swift_site(path, facts, swift, id.ordinal, Exhaustive(List.reverse(bindings)))
  end
  let view = require(seal_wrappers("swift-fixture", [], declarations, sites))
  let site = List.head(rows(view, caller))
  assert_eq(site.location, fact_location(path, List.get(facts.calls, caller.ordinal).span))
  assert_eq(site.location.line, 24)
  assert_eq(site.sink_chain, [fact_ref(path, outer), fact_ref(path, inner)])
  assert_eq(site.logger, "CoreLog.write")
  assert_eq(site.skeleton, [Text("["), HoleRef(0), Text("] outer user "), HoleRef(1), Text("!")])
  assert_eq(List.map(site.holes, fn hole -> hole.expression.text end), ["category", "id"])
  case resolve_call(view, mixed_site) do
    UnprovenCandidates(proof, [_]) -> assert_eq(List.length(proof.candidates), 2)
    _ -> assert(false)
  end
  case resolve_call(view, all_site) do
    Resolved(proof, [recognized]) ->
      assert_eq(proof.route, SwiftModule)
      assert_eq(List.length(proof.candidates), 2)
      assert_eq(recognized.recognized_by, Declared)
    _ -> assert(false)
  end
end

test("native forwarding reaches round five, rejects cycles and blocks incomplete higher tiers") do
  let (path, source, raw, facts) = fixture("ts", "depth")
  let file = require(decode_file(path, source, raw))
  let seed = SeedSink {
    id: "emit", parameter_count: 1, recognition: Configured,
    layout: SinkLayout { logger: "emit", message: 0, style: JsMessage, level: UnknownLevel, payload: NoPayload }
  }
  let names_and_targets = [
    ("one", "emit"), ("two", "one"), ("three", "two"), ("four", "three"), ("five", "four"),
    ("six", "five"), ("cycleA", "cycleB"), ("cycleB", "cycleA"), ("twice", "emit"), ("sameLine", "emit")
  ]
  let declarations_and_sites = for (name, callee_name) in names_and_targets do
    let id = fact_ref(path, List.head(declarations_named(facts, name)))
    let body = call_id(path, facts, callee_name, Some(id.ordinal))
    let bindings = if callee_name == "emit" do
      resolution(External, Exhaustive([callee(ExternalSink(seed.id), [Some(0)])]))
    else
      let target = fact_ref(path, List.head(declarations_named(facts, callee_name)))
      resolution(SameFile, Exhaustive([callee(LocalDeclaration(target), [Some(0)])]))
    end
    (js_declaration(facts, id, [ForwardingEdge { site: body, message_parameter: 0 }]),
      js_site(file, facts, body, bindings, 0))
  end
  let controls = for name in ["five", "six", "cycleA", "twice", "sameLine"] do
    let id = call_id(path, facts, name, None)
    let target = fact_ref(path, List.head(declarations_named(facts, name)))
    let local = Exhaustive([callee(LocalDeclaration(target), [Some(0)])])
    let bindings = if name == "sameLine" do
      ResolutionEvidence {
        same_file: Incomplete, imports: NoMatch,
        workspace: Exhaustive([callee(ExternalSink(seed.id), [Some(0)])]),
        tsconfig: NoMatch, swift_module: NoMatch, external: NoMatch
      }
    else
      resolution(SameFile, local)
    end
    js_site(file, facts, id, bindings, 0)
  end
  let declarations = List.map(declarations_and_sites, fn ((declaration, _)) -> declaration end)
  let sites = List.map(declarations_and_sites, fn ((_, site)) -> site end) ++ controls
  let view = require(seal_wrappers("depth-fixture", [seed], List.reverse(declarations), List.reverse(sites)))
  assert_eq(sink_snapshot(view), sink_snapshot(require(seal_wrappers("depth-fixture", [seed], declarations, sites))))
  let fifth = List.head(rows(view, List.head(controls).id))
  assert_eq(List.length(fifth.sink_chain), 5)
  assert_eq(fifth.skeleton, [Text("within cap")])
  let unknown = List.take(List.drop(controls, 1), 3)
  for control in unknown do
    case resolve_call(view, control.id) do
      UnprovenCandidates(_, [_]) -> assert(true)
      _ -> assert(false)
    end
  end
  assert_eq(resolve_call(view, List.last(controls).id), IncompleteBinding(SameFile))
end
