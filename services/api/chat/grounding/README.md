# Grounded chat answers

The chat turn passes authorized, deletion-checked result rows and numeric evidence to `GroundedAnswer.answer_grounding`. Result IDs are local to the thread. Each result can expose row indices 0 through 49. Preserve the numeric lexeme when constructing an `AnswerCell.NumberCell` so an exact integer or decimal survives substitution.

Pass a complete model sentence to `assess_answer_sentence`. Retain the returned progress across sentences and repair calls. Send the text and store the cell bindings only on `SendSentence`. On `RepairSentence`, tell the model which token and rule failed. After two failed repairs, send the fixed fallback with the result cards. The caller supplies sentence boundaries and renders checked sentences as plain text.

References use `{{r3.revenue[0] | currency_usd}}`. Formula operands are references. The parser supports parentheses and the four arithmetic operators, with multiplication and division preceding addition and subtraction. Bare references preserve exact numeric text. Formatting supports `number`, `currency_usd`, `percent`, `duration_ms`, and `bytes` using the stored decimal text. Formulas use binary64 arithmetic and reject non-finite results, division by zero, and plain integer operands outside the safe integer range.

The checker accepts number tokens from developer messages, literals from queries executed during the turn, identifiers selected by the server, and numbered markers at the start of a line. Pass executed query literals and selected identifiers individually. The checker identifies Unicode numeric characters and English quantity words. The turn runner still needs to wire result storage, complete-sentence framing, and repair calls to this package.

## Verification

```sh
MESHC=.build/toolchain/bin/meshc
"$MESHC" test services/api/chat/grounding
```

Seven focused tests passed on pinned Mesh 0.1.8. A separate compiled consumer linked the package by path, rejected a bare numeral equal to a result cell, and accepted a repair referencing that cell. The API-wide test command still encounters existing import errors in the dashboard fixture. A clean archive of the parent commit reproduced the same errors.
