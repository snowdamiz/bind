from GroundedAnswer import (
  AnswerDecision, AnswerGrounding, AnswerProgress, GroundedSentence,
  assess_answer_sentence, start_answer
)

pub struct BufferedAnswer do
  checked :: List<GroundedSentence>
  progress :: AnswerProgress
end

pub struct SentenceRepair do
  prompt :: String
  separator :: String
  remainder :: List<String>
end

pub type BufferedDecision do
  AnswerReady(BufferedAnswer)
  AnswerNeedsRepair(BufferedAnswer, SentenceRepair)
  AnswerExhausted(BufferedAnswer)
end

pub fn empty_answer() -> BufferedAnswer do
  BufferedAnswer { checked: [], progress: start_answer() }
end

## Split buffered prose at line breaks and whitespace after terminal punctuation.
## Match references as units and retain separators for checker line-marker state.
fn split_prose(prose :: String, line_start :: Bool, parts :: List<String>) -> List<String> do
  if String.trim(prose) == "" do return List.reverse(parts) end
  let marker = if line_start do
    case Regex.captures(~r/\A([ \t]{0,8}[0-9]{1,3}[.)][ \t]+)/, prose) do
      Some([_, marker]) -> marker
      _ -> ""
    end
  else
    ""
  end
  let body = String.slice(prose, String.length(marker), String.length(prose))
  let next = case Regex.captures(~r/\A((?:\{\{[^}\r\n]*\}\}|[^\r\n])*?(?:[.!?]+[ \t]+|\r?\n|\z))/, body) do
    Some([_, part]) -> marker <> part
    _ -> prose
  end
  if next == "" do return List.reverse([prose] ++ parts) end
  let pending = String.slice(prose, String.length(next), String.length(prose))
  let new_line = String.ends_with(next, "\n")
  let kept = if String.trim(next) != "" do
    [next] ++ parts
  else
    case parts do
      prior :: earlier -> [prior <> next] ++ earlier
      [] -> []
    end
  end
  split_prose(pending, new_line, kept)
end

fn check_parts(scope :: AnswerGrounding, answer :: BufferedAnswer,
  pending :: List<String>) -> BufferedDecision do
  case pending do
    [] -> AnswerReady(answer)
    sentence :: remainder ->
      case assess_answer_sentence(scope, answer.progress, sentence) do
        SendSentence(checked, progress) ->
          check_parts(scope, BufferedAnswer { checked: [checked] ++ answer.checked, progress: progress }, remainder)
        RepairSentence(problem, progress) ->
          let separator = case Regex.captures(~r/([ \t\r\n]+)\z/, sentence) do
            Some([_, trailing]) -> trailing
            _ -> ""
          end
          let rejected = String.slice(String.trim(sentence), 0, 512)
          let prompt = "Replace only the rejected sentence. Return a single plain-text sentence and no tools. "
            <> "The checker reported #{problem.code} for token `#{problem.token}`. "
            <> "Use result references for values. Rejected sentence: #{rejected}"
          AnswerNeedsRepair(%{answer | progress: progress},
            SentenceRepair { prompt: prompt, separator: separator, remainder: remainder })
        FinishWithResults(_) -> AnswerExhausted(answer)
      end
  end
end

pub fn check_prose(scope :: AnswerGrounding, prose :: String) -> BufferedDecision do
  let parts = if Bytes.length(Bytes.from_utf8(prose)) > 16_384 do [prose] else split_prose(prose, true, []) end
  check_parts(scope, empty_answer(), parts)
end

pub fn repair_prose(scope :: AnswerGrounding, answer :: BufferedAnswer,
  repair :: SentenceRepair, prose :: String) -> BufferedDecision do
  let parts = if Bytes.length(Bytes.from_utf8(prose)) > 16_384 do [prose]
    else split_prose(String.trim(prose), answer.progress.line_start, []) end
  let replacement = case parts do
    [sentence] -> sentence <> repair.separator
    _ -> ""
  end
  check_parts(scope, answer, [replacement] ++ repair.remainder)
end
