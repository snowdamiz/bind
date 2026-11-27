from WrapperFacts import (
  FactRef, SinkTarget, CalleeBinding, CandidateLookup, ResolutionRoute, CallEvidence, ForwardingProof,
  SinkLayout, SeedSink, DiscoveredSink, DeclarationEvidence, CallResolution, WrapperCallSite,
  SinkRecognition, SinkSeverity, SinkPayload, WrapperMessage, MessagePart, MessageHole, MessageFrame, WrapperSegment
)

pub struct ResolutionView do
  commit :: String
  sinks :: Map<String, DiscoveredSink>
  calls :: Map<String, CallEvidence>
  forwarding_bodies :: Map<String, ForwardingProof>
end

struct BoundSink do
  layout :: SinkLayout
  recognition :: SinkRecognition
  frames :: List<MessageFrame>
  chain :: List<FactRef>
end deriving(Eq)

type Dispatch do
  Absent
  Blocked(ResolutionRoute)
  Candidates(ForwardingProof)
end

type Projection do
  MissingBinding
  PartialBinding(ResolutionRoute)
  UnknownSinks(ForwardingProof, List<CalleeBinding>)
  InvalidArguments(ForwardingProof)
  Disagreement(ForwardingProof)
  Agreed(ForwardingProof, BoundSink)
end

fn fact_key(id :: FactRef) -> String do
  "#{id.path}##{id.ordinal}"
end

fn target_key(target :: SinkTarget) -> String do
  case target do
    ExternalSink(id) -> "seed:#{id}"
    LocalDeclaration(id) -> "declaration:#{fact_key(id)}"
  end
end

fn compare_text(left :: String, right :: String) -> Int do
  if left < right do
    -1
  else if left > right do
    1
  else
    0
  end
end

fn binding_order(left :: CalleeBinding, right :: CalleeBinding) -> Int do
  let target = compare_text(target_key(left.target), target_key(right.target))
  if target != 0 do
    target
  else
    compare_text(Json.encode(left.arguments), Json.encode(right.arguments))
  end
end

fn dispatch(site :: CallEvidence) -> Dispatch do
  let evidence = site.resolution
  let tiers = [
    (SameFile, evidence.same_file),
    (Import, evidence.imports),
    (Workspace, evidence.workspace),
    (Tsconfig, evidence.tsconfig),
    (SwiftModule, evidence.swift_module),
    (External, evidence.external)
  ]
  for (route, lookup) in tiers do
    case lookup do
      NoMatch -> ()
      Incomplete | Exhaustive([]) -> return Blocked(route)
      Exhaustive(bindings) ->
        if route == SameFile && !List.all(bindings, fn binding ->
            case binding.target do
              LocalDeclaration(id) -> id.path == site.id.path
              _ -> false
            end end) do
          return Blocked(route)
        end
        let candidates = List.sort(bindings, binding_order)
        return Candidates(ForwardingProof { site: site.id, route: route, candidates: candidates })
    end
  end
  Absent
end

fn argument_at(binding :: CalleeBinding, parameter :: Int, count :: Int) -> Option<Int> do
  if parameter < 0 || parameter >= List.length(binding.arguments) do
    return None
  end
  case List.get(binding.arguments, parameter) do
    Some(index) when in_bounds(index, count) -> Some(index)
    _ -> None
  end
end

fn bind_sink(site :: CallEvidence, binding :: CalleeBinding, sink :: DiscoveredSink) -> Option<BoundSink> do
  let count = List.length(site.arguments)
  if List.any(binding.arguments, fn argument -> case argument do
        Some(index) -> !in_bounds(index, count)
        None -> false
      end end) do
    return None
  end
  let layout = sink.layout
  let message = argument_at(binding, layout.message, count)?
  let level = case layout.level do
    LevelParameter(parameter) ->
      case argument_at(binding, parameter, count) do
        Some(index) -> LevelParameter(index)
        None -> UnknownLevel
      end
    fixed -> fixed
  end
  let payload = case layout.payload do
    PayloadParameter(parameter) ->
      case argument_at(binding, parameter, count) do
        Some(index) -> PayloadParameter(index)
        None -> NoPayload
      end
    fixed -> fixed
  end
  Some(BoundSink {
    layout: SinkLayout {
      logger: layout.logger,
      message: message,
      style: layout.style,
      level: level,
      payload: payload
    },
    recognition: sink.recognition,
    frames: sink.frames,
    chain: sink.chain
  })
end

fn lookup_sink(sinks :: Map<String, DiscoveredSink>, target :: SinkTarget) -> Option<DiscoveredSink> do
  let key = target_key(target)
  if Map.has_key(sinks, key) do
    Some(Map.get(sinks, key))
  else
    None
  end
end

fn comparable_frames(frames :: List<MessageFrame>) -> List<(List<MessagePart>, List<MessagePart>, Bool, Option<String>)> do
  for frame in frames do
    (frame.before, frame.suffix, frame.slot.may_mask, frame.slot.privacy)
  end
end

fn agrees(left :: BoundSink, right :: BoundSink) -> Bool do
  left.layout == right.layout && left.recognition == right.recognition
    && comparable_frames(left.frames) == comparable_frames(right.frames)
end

fn project(sinks :: Map<String, DiscoveredSink>, site :: CallEvidence) -> Projection do
  let proof = case dispatch(site) do
    Absent -> return MissingBinding
    Blocked(route) -> return PartialBinding(route)
    Candidates(proof) -> proof
  end
  let missing = List.filter(proof.candidates,
    fn binding -> Option.is_none(lookup_sink(sinks, binding.target)) end)
  if missing != [] do
    return UnknownSinks(proof, missing)
  end
  let bound = for binding in proof.candidates do
    bind_sink(site, binding, Map.get(sinks, target_key(binding.target)))
  end
  let layouts = List.flat_map(bound, fn value -> case value do
    Some(sink) -> [sink]
    None -> []
  end end)
  if List.length(layouts) != List.length(bound) do
    return InvalidArguments(proof)
  end
  case layouts do
    first :: rest ->
      if List.all(rest, fn sink -> agrees(first, sink) end) do
        Agreed(proof, first)
      else
        Disagreement(proof)
      end
    _ -> InvalidArguments(proof)
  end
end

fn rendering(site :: CallEvidence, layout :: SinkLayout) -> List<WrapperMessage> do
  case List.filter(site.renderings,
    fn candidate -> candidate.argument == layout.message && candidate.style == layout.style end) do
    [found] -> found.variants
    _ -> []
  end
end

fn severity_at(site :: CallEvidence, index :: Int) -> SinkSeverity do
  case List.get(site.arguments, index).severity do
    Some(value) when value >= 0 && value <= 24 -> FixedLevel(value)
    _ -> UnknownLevel
  end
end

fn payload_at(site :: CallEvidence, index :: Int) -> SinkPayload do
  case List.get(site.arguments, index).payload_fields do
    Some(fields) -> KnownPayload(fields)
    None -> UnknownPayload
  end
end

fn forwarded_level(site :: CallEvidence, level :: SinkSeverity, count :: Int) -> SinkSeverity do
  case level do
    LevelParameter(index) ->
      case List.get(site.arguments, index).parameter_read do
        Some(parameter) when parameter >= 0 && parameter < count -> LevelParameter(parameter)
        _ -> severity_at(site, index)
      end
    fixed -> fixed
  end
end

fn forwarded_payload(site :: CallEvidence, payload :: SinkPayload, count :: Int) -> SinkPayload do
  case payload do
    PayloadParameter(index) ->
      case List.get(site.arguments, index).parameter_read do
        Some(parameter) when parameter >= 0 && parameter < count -> PayloadParameter(parameter)
        _ -> payload_at(site, index)
      end
    fixed -> fixed
  end
end

fn frame_part(part :: MessagePart) -> MessagePart do
  case part do
    ParameterRead(_, hole) -> ReadHole(hole)
    _ -> part
  end
end

fn forwarding_frame(message :: WrapperMessage, parameter :: Int) -> Option<MessageFrame> do
  let reads = List.filter(List.enumerate(message.parts), fn ((_, part)) ->
    case part do
      ParameterRead(index, _) -> index == parameter
      _ -> false
    end end)
  case reads do
    [(index, ParameterRead(_, hole))] ->
      Some(MessageFrame {
        before: List.map(List.take(message.parts, index), frame_part),
        suffix: List.map(List.drop(message.parts, index + 1), frame_part),
        slot: hole
      })
    _ -> None
  end
end

fn forwarding_sink(declaration :: DeclarationEvidence, site :: CallEvidence,
  sinks :: Map<String, DiscoveredSink>, round :: Int, parameter :: Int) -> Option<DiscoveredSink> do
  let count = declaration.parameter_count
  if !in_bounds(parameter, count) || site.owner != Some(declaration.id)
    || declaration.id.path != site.id.path do
    return None
  end
  case project(sinks, site) do
    Agreed(proof, downstream) ->
      case rendering(site, downstream.layout) do
        [message] ->
          let frame = forwarding_frame(message, parameter)?
          Some(DiscoveredSink {
            target: LocalDeclaration(declaration.id),
            layout: SinkLayout {
              logger: downstream.layout.logger,
              message: parameter,
              style: declaration.plain_style,
              level: forwarded_level(site, downstream.layout.level, count),
              payload: forwarded_payload(site, downstream.layout.payload, count)
            },
            recognition: Wrapper,
            discovered_in: round,
            frames: [frame] ++ downstream.frames,
            chain: [declaration.id] ++ downstream.chain,
            forwarding: [proof]
          })
        _ -> None
      end
    _ -> None
  end
end

fn discover(declaration :: DeclarationEvidence, calls :: Map<String, CallEvidence>,
  sinks :: Map<String, DiscoveredSink>, round :: Int) -> Option<DiscoveredSink> do
  let edges = List.sort(declaration.forwarding_edges, fn left, right do
    let order = compare_text(fact_key(left.site), fact_key(right.site))
    if order == 0 do left.message_parameter - right.message_parameter else order end
  end)
  let matches = for edge in edges do
    let key = fact_key(edge.site)
    if Map.has_key(calls, key) do
      forwarding_sink(declaration, Map.get(calls, key), sinks, round, edge.message_parameter)
    else
      None
    end
  end
  case matches do
    Some(first) :: rest ->
      let all_proofs = List.reduce(rest, Some(first.forwarding), fn accumulated, candidate do
        let proofs = accumulated?
        let sink = candidate?
        if first.layout == sink.layout && comparable_frames(first.frames) == comparable_frames(sink.frames) do
          Some(proofs ++ sink.forwarding)
        else
          None
        end
      end)?
      Some(DiscoveredSink {
        target: first.target,
        layout: first.layout,
        recognition: first.recognition,
        discovered_in: first.discovered_in,
        frames: first.frames,
        chain: first.chain,
        forwarding: all_proofs
      })
    _ -> None
  end
end

fn discover_rounds(declarations :: List<DeclarationEvidence>, calls :: Map<String, CallEvidence>,
  sinks :: Map<String, DiscoveredSink>, round :: Int) -> Map<String, DiscoveredSink> do
  if round > 5 do
    return sinks
  end
  let next = List.reduce(declarations, sinks, fn known, declaration do
    let key = target_key(LocalDeclaration(declaration.id))
    if Map.has_key(sinks, key) do
      known
    else
      case discover(declaration, calls, sinks, round) do
        Some(sink) -> Map.put(known, key, sink)
        None -> known
      end
    end
  end)
  if Map.size(next) == Map.size(sinks) do
    sinks
  else
    discover_rounds(declarations, calls, next, round + 1)
  end
end

fn root_sink(target :: SinkTarget, layout :: SinkLayout, recognition :: SinkRecognition) -> DiscoveredSink do
  DiscoveredSink {
    target: target,
    layout: layout,
    recognition: recognition,
    discovered_in: 0,
    frames: [],
    chain: [],
    forwarding: []
  }
end

fn in_bounds(parameter :: Int, count :: Int) -> Bool do
  parameter >= 0 && parameter < count
end

fn valid_layout(layout :: SinkLayout, count :: Int) -> Bool do
  let level = case layout.level do
    FixedLevel(value) -> value >= 0 && value <= 24
    LevelParameter(index) -> in_bounds(index, count)
    UnknownLevel -> true
  end
  let payload = case layout.payload do
    PayloadParameter(index) -> in_bounds(index, count)
    _ -> true
  end
  layout.logger != "" && in_bounds(layout.message, count) && level && payload
end

pub fn seal_wrappers(commit :: String, seeds :: List<SeedSink>,
  declarations :: List<DeclarationEvidence>, calls :: List<CallEvidence>) -> ResolutionView!String do
  let known = List.reduce(seeds, Ok(Map.new()), fn result, seed do
    let sinks = result?
    let target = ExternalSink(seed.id)
    let key = target_key(target)
    if seed.id == "" || !valid_layout(seed.layout, seed.parameter_count) || Map.has_key(sinks, key)
      || !List.contains([Bound, Named, Configured], seed.recognition) do
      return Err("invalid or duplicate seed sink: #{seed.id}")
    end
    Ok(Map.put(sinks, key, root_sink(target, seed.layout, seed.recognition)))
  end)?
  let indexed = List.reduce(calls, Ok(Map.new()), fn result, site do
    let index = result?
    let key = fact_key(site.id)
    if site.id.ordinal < 0 || site.id.path == "" || site.location.path != site.id.path
      || Map.has_key(index, key) do
      return Err("invalid or duplicate site: #{key}")
    end
    Ok(Map.put(index, key, site))
  end)?
  let (initial, _) = List.reduce(declarations, Ok((known, Set.new())), fn result, declaration do
    let (sinks, seen) = result?
    let target = LocalDeclaration(declaration.id)
    let key = target_key(target)
    if declaration.id.ordinal < 0 || declaration.id.path == ""
      || declaration.parameter_count < 0 || Set.contains(seen, key) do
      return Err("invalid or duplicate declaration: #{key}")
    end
    let seen = Set.add(seen, key)
    case declaration.declared_signal do
      None -> Ok((sinks, seen))
      Some(signal) ->
        let count = declaration.parameter_count
        if declaration.plain_style != SwiftText || signal.layout.message != signal.message_parameter
          || signal.location_parameter == signal.message_parameter
          || !in_bounds(signal.location_parameter, count) || !valid_layout(signal.layout, count) do
          return Err("invalid Swift default-parameter evidence: #{key}")
        end
        Ok((Map.put(sinks, key, root_sink(target, signal.layout, Declared)), seen))
    end
  end)?
  let sinks = discover_rounds(declarations, indexed, initial, 1)
  let forwarding_bodies = List.reduce(Map.values(sinks), Map.new(), fn bodies, sink do
    List.reduce(sink.forwarding, bodies,
      fn known, proof -> Map.put(known, fact_key(proof.site), proof) end)
  end)
  Ok(ResolutionView {
    commit: commit,
    sinks: sinks,
    calls: indexed,
    forwarding_bodies: forwarding_bodies
  })
end

pub fn sink_snapshot(view :: ResolutionView) -> List<DiscoveredSink> do
  for key in List.sort(Map.keys(view.sinks), compare_text) do
    Map.get(view.sinks, key)
  end
end

fn apply_frame(parts :: List<MessagePart>, frame :: MessageFrame, message :: WrapperMessage) -> List<MessagePart> do
  let inserted = if frame.slot.may_mask do
    [ReadHole(MessageHole {
      expression: message.expression,
      origin: "opaque",
      type_hint: Some("string"),
      class_hint: Some("rest"),
      privacy: frame.slot.privacy,
      may_mask: true
    })]
  else
    parts
  end
  frame.before ++ inserted ++ frame.suffix
end

fn segments(parts :: List<MessagePart>) -> (List<WrapperSegment>, List<MessageHole>) do
  let (skeleton, holes, _) = List.reduce(parts, ([], [], 0), fn result, part do
    let (skeleton, holes, count) = result
    case frame_part(part) do
      Literal("") -> result
      Literal(text) ->
        case skeleton do
          Text(previous) :: rest -> ([Text(previous <> text)] ++ rest, holes, count)
          _ -> ([Text(text)] ++ skeleton, holes, count)
        end
      ReadHole(hole) -> ([HoleRef(count)] ++ skeleton, [hole] ++ holes, count + 1)
      ParameterRead(_, _) -> result
    end
  end)
  let skeleton = if skeleton == [] do [Text("")] else List.reverse(skeleton) end
  (skeleton, List.reverse(holes))
end

pub fn resolve_call(view :: ResolutionView, id :: FactRef) -> CallResolution do
  let key = fact_key(id)
  if Map.has_key(view.forwarding_bodies, key) do
    return ForwardingBody(Map.get(view.forwarding_bodies, key))
  end
  if !Map.has_key(view.calls, key) do
    return NoBinding
  end
  let site = Map.get(view.calls, key)
  case project(view.sinks, site) do
    MissingBinding -> NoBinding
    PartialBinding(route) -> IncompleteBinding(route)
    UnknownSinks(proof, missing) -> UnprovenCandidates(proof, missing)
    InvalidArguments(proof) -> MissingArguments(proof)
    Disagreement(proof) -> ConflictingSinks(proof)
    Agreed(proof, sink) ->
      let messages = rendering(site, sink.layout)
      if messages == [] do
        return MissingRendering(proof)
      end
      let level = case sink.layout.level do
        LevelParameter(index) -> severity_at(site, index)
        fixed -> fixed
      end
      let level = case level do
        FixedLevel(value) -> Some(value)
        _ -> None
      end
      let payload = case sink.layout.payload do
        PayloadParameter(index) -> payload_at(site, index)
        fixed -> fixed
      end
      let sites = for (index, message) in List.enumerate(messages) do
        let parts = List.reduce(sink.frames, message.parts,
          fn parts, frame -> apply_frame(parts, frame, message) end)
        let (skeleton, holes) = segments(parts)
        let opaque = List.any(holes, fn hole -> hole.origin == "opaque" end)
        let completeness = if opaque && skeleton == [HoleRef(0)] do
          "opaque"
        else if opaque || payload == UnknownPayload do
          "partial"
        else
          "full"
        end
        WrapperCallSite {
          location: site.location,
          owner: site.owner,
          language: site.language,
          logger: sink.layout.logger,
          recognized_by: sink.recognition,
          sink_chain: sink.chain,
          level: level,
          payload: payload,
          skeleton: skeleton,
          holes: holes,
          variant: if List.length(messages) > 1 do Some(index) else None end,
          completeness: completeness
        }
      end
      Resolved(proof, sites)
  end
end
