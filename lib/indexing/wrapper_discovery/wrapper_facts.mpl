pub struct FactRef do
  path :: String
  ordinal :: Int
end deriving(Eq, Debug, Json)

pub struct IndexLocation do
  path :: String
  start_byte :: Int
  end_byte :: Int
  line :: Int
  column :: Int
  end_line :: Int
  end_column :: Int
end deriving(Eq, Debug, Json)

pub struct IndexExpression do
  text :: String
  location :: IndexLocation
end deriving(Eq, Debug, Json)

pub struct MessageHole do
  expression :: IndexExpression
  origin :: String
  type_hint :: Option<String>
  class_hint :: Option<String>
  privacy :: Option<String>
  may_mask :: Bool
end deriving(Eq, Debug, Json)

pub struct PayloadField do
  key :: String
  expression :: IndexExpression
  type_hint :: Option<String>
end deriving(Eq, Debug, Json)

pub type MessagePart do
  Literal(String)
  ReadHole(MessageHole)
  ParameterRead(Int, MessageHole)
end deriving(Eq, Debug, Json)

pub struct WrapperMessage do
  expression :: IndexExpression
  parts :: List<MessagePart>
end deriving(Eq, Debug, Json)

pub type RenderStyle do
  JsMessage
  JsConsole
  JsPino
  JsWinston
  JsWinstonSplat
  SwiftText
  SwiftOsLogger
  SwiftLog
  SwiftPrintf
  SwiftOsLogPrintf
end deriving(Eq, Debug, Json)

pub struct MessageRendering do
  argument :: Int
  style :: RenderStyle
  variants :: List<WrapperMessage>
end deriving(Eq, Debug, Json)

pub struct ArgumentEvidence do
  parameter_read :: Option<Int>
  severity :: Option<Int>
  payload_fields :: Option<List<PayloadField>>
end deriving(Eq, Debug, Json)

pub type SinkTarget do
  ExternalSink(String)
  LocalDeclaration(FactRef)
end deriving(Eq, Debug, Json)

pub struct CalleeBinding do
  target :: SinkTarget
  arguments :: List<Option<Int>>
end deriving(Eq, Debug, Json)

pub type CandidateLookup do
  NoMatch
  Incomplete
  Exhaustive(List<CalleeBinding>)
end deriving(Eq, Debug, Json)

pub struct ResolutionEvidence do
  same_file :: CandidateLookup
  imports :: CandidateLookup
  workspace :: CandidateLookup
  tsconfig :: CandidateLookup
  swift_module :: CandidateLookup
  external :: CandidateLookup
end deriving(Eq, Debug, Json)

pub type ResolutionRoute do
  SameFile
  Import
  Workspace
  Tsconfig
  SwiftModule
  External
end deriving(Eq, Debug, Json)

pub struct CallEvidence do
  id :: FactRef
  owner :: Option<FactRef>
  location :: IndexLocation
  language :: String
  resolution :: ResolutionEvidence
  arguments :: List<ArgumentEvidence>
  renderings :: List<MessageRendering>
end deriving(Eq, Debug, Json)

pub type SinkSeverity do
  UnknownLevel
  FixedLevel(Int)
  LevelParameter(Int)
end deriving(Eq, Debug, Json)

pub type SinkPayload do
  NoPayload
  UnknownPayload
  KnownPayload(List<PayloadField>)
  PayloadParameter(Int)
end deriving(Eq, Debug, Json)

pub type SinkRecognition do
  Bound
  Named
  Configured
  Declared
  Wrapper
end deriving(Eq, Debug, Json)

pub struct SinkLayout do
  logger :: String
  message :: Int
  style :: RenderStyle
  level :: SinkSeverity
  payload :: SinkPayload
end deriving(Eq, Debug, Json)

pub struct SeedSink do
  id :: String
  parameter_count :: Int
  layout :: SinkLayout
  recognition :: SinkRecognition
end deriving(Eq, Debug, Json)

pub type SwiftLocationDefault do
  File
  FileID
  FilePath
  Line
end deriving(Eq, Debug, Json)

pub type SwiftMessageType do
  StringMessage
  StringAutoclosure
  AnyMessage
end deriving(Eq, Debug, Json)

pub struct SwiftDeclarationSignal do
  location_parameter :: Int
  location_default :: SwiftLocationDefault
  message_parameter :: Int
  message_type :: SwiftMessageType
  layout :: SinkLayout
end deriving(Eq, Debug, Json)

pub struct ForwardingEdge do
  site :: FactRef
  message_parameter :: Int
end deriving(Eq, Debug, Json)

pub struct DeclarationEvidence do
  id :: FactRef
  parameter_count :: Int
  plain_style :: RenderStyle
  declared_signal :: Option<SwiftDeclarationSignal>
  forwarding_edges :: List<ForwardingEdge>
end deriving(Eq, Debug, Json)

pub struct ForwardingProof do
  site :: FactRef
  route :: ResolutionRoute
  candidates :: List<CalleeBinding>
end deriving(Eq, Debug, Json)

pub struct MessageFrame do
  before :: List<MessagePart>
  suffix :: List<MessagePart>
  slot :: MessageHole
end deriving(Eq, Debug, Json)

pub struct DiscoveredSink do
  target :: SinkTarget
  layout :: SinkLayout
  recognition :: SinkRecognition
  discovered_in :: Int
  frames :: List<MessageFrame>
  chain :: List<FactRef>
  forwarding :: List<ForwardingProof>
end deriving(Eq, Debug, Json)

pub type WrapperSegment do
  Text(String)
  HoleRef(Int)
end deriving(Eq, Debug, Json)

pub struct WrapperCallSite do
  location :: IndexLocation
  owner :: Option<FactRef>
  language :: String
  logger :: String
  recognized_by :: SinkRecognition
  sink_chain :: List<FactRef>
  level :: Option<Int>
  payload :: SinkPayload
  skeleton :: List<WrapperSegment>
  holes :: List<MessageHole>
  variant :: Option<Int>
  completeness :: String
end deriving(Eq, Debug, Json)

pub type CallResolution do
  NoBinding
  IncompleteBinding(ResolutionRoute)
  UnprovenCandidates(ForwardingProof, List<CalleeBinding>)
  MissingArguments(ForwardingProof)
  ConflictingSinks(ForwardingProof)
  ForwardingBody(ForwardingProof)
  MissingRendering(ForwardingProof)
  Resolved(ForwardingProof, List<WrapperCallSite>)
end deriving(Eq, Debug, Json)
