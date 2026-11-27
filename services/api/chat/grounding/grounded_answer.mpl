from AnswerReferences import AnswerBinding, ExecutedAnswerResult, bind_answer_expression

## Populate from signed-in developer messages, executed query parameters, and
## server-selected identifiers. Result-cell values are not literal evidence.
pub struct AnswerEvidence do
  developer_messages :: List<String>
  query_literals :: List<String>
  identifiers :: List<String>
end

pub struct AnswerGrounding do
  thread_id :: String
  results :: List<ExecutedAnswerResult>
  developer_tokens :: Set<String>
  query_tokens :: Set<String>
  identifiers :: Set<String>
end

pub struct AnswerRejection do
  code :: String
  token :: String
end

pub struct GroundedSentence do
  text :: String
  sources :: List<AnswerBinding>
end

pub struct AnswerProgress do
  repairs :: Int
  line_start :: Bool
end

pub type AnswerDecision do
  SendSentence(GroundedSentence, AnswerProgress)
  RepairSentence(AnswerRejection, AnswerProgress)
  FinishWithResults(String)
end

struct Substitution do
  trailing :: String
  prose :: List<String>
  output :: List<String>
  sources :: List<AnswerBinding>
end

fn token_parts(parts :: List<String>, tokens :: List<String>) -> List<String> do
  case parts do
    _ :: token :: rest -> token_parts(rest, [token] ++ tokens)
    _ -> List.reverse(tokens)
  end
end

fn tokens(text :: String) -> List<String> do
  let clean = String.replace(text, "\u{001f}", " ")
  let separated = Regex.replace(~r/[+\-−]?(?:\p{N}+(?:[.,:\/\-٬٫\u{00a0}\u{202f}]\p{N}+)*(?:[eE][+\-]?\p{N}+)?[\p{L}\p{M}_]*|[.]\p{N}+|[\p{L}\p{M}_][\p{L}\p{M}\p{N}_]*(?:[.\/\-][\p{L}\p{M}\p{N}_]+)*)[%٪％]?/,
    clean,
    "\u{001f}$0\u{001f}")
  token_parts(String.split(separated, "\u{001f}"), [])
end

fn quantity_word(token :: String) -> Bool do
  Regex.is_match(~r/\A(?:zero|one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve|thirteen|fourteen|fifteen|sixteen|seventeen|eighteen|nineteen|twenty|thirty|forty|fifty|sixty|seventy|eighty|ninety|hundreds?|thousands?|millions?|billions?|trillions?|once|twice|thrice|singles?|doubles?|doubled|doubling|triples?|tripled|tripling|quadruples?|quadrupled|quadrupling|half|halves|halved|halving|quarters?|quartered|quartering|dozens?|first|second|third|fourth|fifth|sixth|seventh|eighth|ninth|tenth|eleventh|twelfth)\z/i,
    token)
end

fn has_number(token :: String) -> Bool do
  Regex.is_match(~r/\p{N}/, token) || List.any(String.split(token, "-"), quantity_word)
end

fn identifier(token :: String) -> Bool do
  Regex.is_match(~r/\A[\p{L}_][\p{L}\p{N}_]*(?:[.\/\-][\p{L}\p{N}_]+)*\z/, token)
    && Regex.is_match(~r/\p{N}/, token)
end

pub fn answer_grounding(thread_id :: String,
  results :: List<ExecutedAnswerResult>,
  evidence :: AnswerEvidence) -> AnswerGrounding do
  AnswerGrounding {
    thread_id: thread_id,
    results: results,
    developer_tokens: Set.from_list(List.flat_map(evidence.developer_messages, tokens)),
    query_tokens: Set.from_list(List.flat_map(evidence.query_literals, tokens)),
    identifiers: Set.from_list(List.filter(evidence.identifiers, identifier))
  }
end

pub fn start_answer() -> AnswerProgress do
  AnswerProgress { repairs: 0, line_start: true }
end

fn rejection(code :: String, token :: String) -> AnswerRejection do
  AnswerRejection { code: code, token: String.slice(token, 0, 128) }
end

fn raw_number(scope :: AnswerGrounding, prose :: String, line_start :: Bool) -> Option<String> do
  let marked = if line_start do
    prose
  else
    "!" <> prose
  end
  let body = Regex.replace(~r/(?m)^([ \t]{0,8})[0-9]{1,3}[.)][ \t]+/, marked, "$1")
  let unknown = List.filter(tokens(body),
    fn token do has_number(token)
      && !Set.contains(scope.developer_tokens, token)
      && !Set.contains(scope.query_tokens, token)
      && !Set.contains(scope.identifiers, token) end)
  case unknown do
    token :: _ -> Some(token)
    [] -> None
  end
end

fn separated(previous :: String, next :: String) -> Bool do
  !Regex.is_match(~r/[\p{L}\p{M}\p{N}_+\-−$.,\/]\z/, previous)
    && !Regex.is_match(~r/\A(?:[\p{L}\p{M}\p{N}_%٪％\/]|[.,:\-+−]\p{N})/, next)
end

fn substitute(scope :: AnswerGrounding,
  remaining :: List<String>,
  state :: Substitution) -> Substitution!AnswerRejection do
  case remaining do
    [] -> Ok(state)
    part :: rest ->
      let (expression, trailing) = case String.split(part, "}}") do
        [expression, trailing] -> (expression, trailing)
        _ -> return Err(rejection("invalid_reference", part))
      end
      if !separated(state.trailing, trailing) || (trailing == "" && List.length(rest) > 0) do
        return Err(rejection("joined_reference", expression))
      end
      let value = case bind_answer_expression(scope.results, scope.thread_id, expression) do
        Ok(value) -> value
        Err(code) -> return Err(rejection(code, expression))
      end
      substitute(scope,
        rest,
        Substitution {
          trailing: trailing,
          prose: [trailing, "\u{fffc}"] ++ state.prose,
          output: [trailing, value.text] ++ state.output,
          sources: List.reverse(value.sources) ++ state.sources
        })
  end
end

pub fn check_answer_sentence(scope :: AnswerGrounding,
  sentence :: String,
  line_start :: Bool) -> GroundedSentence!AnswerRejection do
  if Bytes.length(Bytes.from_utf8(sentence)) > 16384
    || String.trim(sentence) == ""
    || Regex.is_match(~r/[\x00-\x08\x0b\x0c\x0e-\x1f\x7f\p{Cf}]/, sentence) do
    return Err(rejection("invalid_sentence", ""))
  end
  let pieces = String.split(sentence, "{{")
  let opening = List.head(pieces)
  if String.contains(opening, "}}") || List.length(pieces) > 33 do
    return Err(rejection("invalid_reference", ""))
  end
  let state = substitute(scope,
    List.tail(pieces),
    Substitution { trailing: opening, prose: [opening], output: [opening], sources: [] })?
  let prose = String.join(List.reverse(state.prose), "")
  case raw_number(scope, prose, line_start) do
    Some(token) -> return Err(rejection("unsupported_number", token))
    None -> ()
  end
  let text = String.join(List.reverse(state.output), "")
  if Bytes.length(Bytes.from_utf8(text)) > 16384 do
    return Err(rejection("rendered_sentence_too_large", ""))
  end
  Ok(GroundedSentence { text: text, sources: List.reverse(state.sources) })
end

## The model transport supplies a complete sentence. Retain the returned
## progress through repair calls and publish only a SendSentence result.
pub fn assess_answer_sentence(scope :: AnswerGrounding,
  progress :: AnswerProgress,
  sentence :: String) -> AnswerDecision do
  case check_answer_sentence(scope, sentence, progress.line_start) do
    Ok(checked) ->
      let line_start = Regex.is_match(~r/\n[ \t\r]*\z/, checked.text)
      SendSentence(checked, AnswerProgress { repairs: progress.repairs, line_start: line_start })
    Err(problem) ->
      if progress.repairs < 2 do
        RepairSentence(problem,
          AnswerProgress { repairs: progress.repairs + 1, line_start: progress.line_start })
      else
        FinishWithResults("The results are below.")
      end
  end
end
