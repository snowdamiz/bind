from GroundedAnswer import (
  AnswerDecision,
  AnswerEvidence,
  AnswerGrounding,
  AnswerRejection,
  GroundedSentence,
  answer_grounding,
  assess_answer_sentence,
  check_answer_sentence,
  start_answer
)
from AnswerReferences import AnswerCell, ExecutedAnswerResult

fn fixture() -> AnswerGrounding do
  let sale = %{
    "revenue" => AnswerCell.NumberCell("1250.50"),
    "orders" => AnswerCell.NumberCell("5"),
    "wide" => AnswerCell.NumberCell("18446744073709551615"),
    "rounding" => AnswerCell.NumberCell("1.005"),
    "carry" => AnswerCell.NumberCell("-999.995"),
    "ratio" => AnswerCell.NumberCell("0.125"),
    "zero" => AnswerCell.NumberCell("0"),
    "customer" => AnswerCell.TextCell("acct_8841"),
    "missing" => AnswerCell.NullCell
  }
  let own = ExecutedAnswerResult { thread_id: "thread-own", result_id: "r3", rows: [sale] }
  let foreign = ExecutedAnswerResult { thread_id: "thread-other", result_id: "r4", rows: [sale] }
  let capped = ExecutedAnswerResult {
    thread_id: "thread-own",
    result_id: "r5",
    rows: for _ in 0..51 do
      sale
    end
  }
  answer_grounding("thread-own",
    [own, foreign, capped],
    AnswerEvidence {
      developer_messages: ["Show the top 10 for the last 30 days."],
      query_literals: ["1h", "250", "2026-11-26T00:00:00Z"],
      identifiers: ["p95", "acct_8841", "42"]
    })
end

fn accepted(result :: Result<GroundedSentence, AnswerRejection>) -> GroundedSentence do
  case result do
    Ok(checked) -> checked
    Err(problem) -> panic("#{problem.code}: #{problem.token}")
  end
end

fn rejected(result :: Result<GroundedSentence, AnswerRejection>) -> AnswerRejection do
  case result do
    Ok(checked) -> panic("unexpected grounded output: #{checked.text}")
    Err(problem) -> problem
  end
end

test("substitutes executed cells and keeps exact wide integers and ordered evidence") do
  let answer = accepted(check_answer_sentence(fixture(),
    "Revenue was {{r3.revenue[0] | currency_usd}} across {{r3.orders[0]}} orders. ID {{r3.wide[0]}}.",
    true))
  assert_eq(answer.text, "Revenue was $1,250.50 across 5 orders. ID 18446744073709551615.")
  assert_eq(List.map(answer.sources, fn ref -> (ref.result_id, ref.column, ref.row) end),
    [("r3", "revenue", 0), ("r3", "orders", 0), ("r3", "wide", 0)])
  assert_eq(accepted(check_answer_sentence(fixture(),
      "The share is {{r3.ratio[0] | percent}}. The account is {{r3.customer[0]}}.",
      true)).text,
    "The share is 12.5%. The account is acct_8841.")
  assert_eq(accepted(check_answer_sentence(fixture(), "The row is {{r5.orders[49]}}.", true)).text,
    "The row is 5.")
end

test("parses arithmetic precedence, parenthesis and associativity across references") do
  let answer = accepted(check_answer_sentence(fixture(),
    "The average is {{(r3.revenue[0] - r3.orders[0]) / r3.orders[0] | currency_usd}}.",
    true))
  assert_eq(answer.text, "The average is $249.10.")
  assert_eq(List.map(answer.sources, fn ref -> ref.column end), ["revenue", "orders", "orders"])
  assert_eq(accepted(check_answer_sentence(fixture(),
      "The result is {{r3.orders[0] + r3.orders[0] * r3.orders[0] - r3.orders[0]}}.",
      true)).text,
    "The result is 25.0.")
end

test("rounds decimal formats without losing integer precision or fractional ties") do
  let rendered = accepted(check_answer_sentence(fixture(),
    "The amounts are {{r3.wide[0] | currency_usd}}, {{r3.rounding[0] | currency_usd}}, and {{r3.carry[0] | currency_usd}}.",
    true))
  assert_eq(rendered.text, "The amounts are $18,446,744,073,709,551,615.00, $1.01, and -$1,000.00.")
  assert_eq(rejected(check_answer_sentence(fixture(),
      "The difference is {{r3.wide[0] - r3.orders[0]}}.",
      true)).code,
    "formula_integer_out_of_range")
end

test("rejects invented or copied cell numerals and natural-language quantities") do
  for sample in [
    "There are 99 orders.",
    "There are 5 orders.",
    "The amount is ١٢ orders.",
    "The release had ４２ rejections.",
    "The count doubled.",
    "It took twice as long.",
    "It fell by half.",
    "This was one-third of traffic.",
    "We processed 10,000.",
    "We used 10\u{202f}000 rows.",
    "It was +10 orders.",
    "The gap was 1e-9 seconds.",
    "The share is .5%.",
    "42. We checked."
  ] do
    assert_eq(rejected(check_answer_sentence(fixture(), sample, false)).code, "unsupported_number")
  end
  let failure = rejected(check_answer_sentence(fixture(), "Actual orders were 5.", true))
  assert_eq(failure.token, "5")
end

test("allows only exact developer, query, identifier and list evidence") do
  let value = "1. Top 10 over 30 days.\n2) Compare p95 for acct_8841, at 1h intervals with a limit of 250."
  let answer = accepted(check_answer_sentence(fixture(), value, true))
  assert_eq(answer.text, value)
  assert_eq(answer.sources, [])
  for sample in [
    "Requested 100.",
    "The field p95_extra changed.",
    "Look at acct_88410.",
    "The value is 42.",
    "It had 2500.",
    "It shows up at 2h.",
    "1000. Unsupported marker."
  ] do
    assert_eq(rejected(check_answer_sentence(fixture(), sample, true)).code, "unsupported_number")
  end
end

test("fails closed on missing results, foreign threads, formula errors and number concatenation") do
  for expression in ["r4.orders[0]", "r3.orders[1]", "r5.orders[50]", "r3.made_up[0]"] do
    assert_eq(rejected(check_answer_sentence(fixture(), "Value {{#{expression}}}.", true)).code,
      "reference_unavailable")
  end
  for expression in [
    "r3.orders[0] / r3.zero[0]",
    "r3.customer[0] + r3.orders[0]",
    "r3.orders[0] + 2",
    "r3.orders[0] | made_up",
    "r3.orders[0] |",
    "r3.orders[0] + (r3.orders[0]"
  ] do
    let failure = rejected(check_answer_sentence(fixture(), "Value {{#{expression}}}.", true))
    assert(failure.code != "")
  end
  for sample in [
    "Value {{r3.orders[0]}}0.",
    "Value {{r3.orders[0]}}{{r3.orders[0]}}.",
    "Value -{{r3.orders[0]}}.",
    "Value {{r3.orders[0]}}%.",
    "Value {{r3.orders[0]}}.99."
  ] do
    assert_eq(rejected(check_answer_sentence(fixture(), sample, true)).code, "joined_reference")
  end
  assert_eq(rejected(check_answer_sentence(fixture(), "Value {{r3.orders[0]}.", true)).code,
    "invalid_reference")
end

test("bad prose returns repair before anything can be sent, then result-only fallback") do
  let ground = fixture()
  let first = case assess_answer_sentence(ground, start_answer(), "We found 99 orders.") do
    AnswerDecision.RepairSentence(problem, state) ->
      assert_eq(problem.token, "99")
      state
    _ -> panic("the first attempt must request a repair")
  end
  case assess_answer_sentence(ground, first, "We found {{r3.orders[0]}} orders.") do
    AnswerDecision.SendSentence(checked, state) ->
      assert_eq(checked.text, "We found 5 orders.")
      assert_eq(state.repairs, 1)
      assert_eq(state.line_start, false)
    _ -> panic("the reference repair must pass")
  end
  let second = case assess_answer_sentence(ground, first, "We found 5 orders.") do
    AnswerDecision.RepairSentence(problem, state) ->
      assert_eq(problem.token, "5")
      state
    _ -> panic("the first failed repair must request another")
  end
  case assess_answer_sentence(ground, second, "The volume doubled.") do
    AnswerDecision.FinishWithResults(line) -> assert_eq(line, "The results are below.")
    _ -> panic("the second failed repair must return the result-only fallback")
  end
end
