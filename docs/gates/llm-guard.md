# T4.1.4 model request guard

`Guard.guard_request` takes the complete request as decoded `GuardValue`, including `provider.only`. Pass code with its repository-relative path as `CodeSnippet`, and use `Classified` for fields from a matched spec. Use `JsonText` to render guarded JSON inside a message's text content. The guard substitutes typed placeholders, removes linkable email and phone tags, and runs the shared detectors. Escaped source that exposes a match is replaced with the detector's placeholder. The source check examines literal escapes without evaluating code.

The caller supplies the project's current model-processing setting and the monotonic time budget in milliseconds. The guard checks the serialized JSON against 48,000 UTF-8 bytes for enrich and 96,000 for each investigate turn, using the three-bytes-per-token estimate. Pass previous input tokens in `Investigate` to enforce the 120,000-token run cap. Each decoded scalar is bounded at 96,000 bytes before scanning. [Context limits](../plan/10-structuring-agent.md) · [Stage 4](../plan/14-privacy-security-compliance.md#the-guard-before-a-model-call)

After the final secret scan, the model client can send the exact bytes from `Guard.request_body` to `Guard.model_host()`. The gate uses a separate transport that sends those bytes to a loopback observer. The detector timeout is checked before the guard releases the body. An individual synchronous scan can finish after its deadline, in which case the guard discards the result.

## Replay the gate

Use Python 3 and the [pinned Mesh compiler and runtime](../mesh-pin.md). Set `MESHC` if the compiler is outside the repository toolchain or `PATH`.

```sh
python3 lib/llm/guard/tests/verify.py
```

The gate passed on Apple Silicon with Mesh at `61f423a8a32eff8ab929df84c10411b17e5ff088`. The fixture uses synthetic data and connects only to `127.0.0.1`.

```text
PASS 211 seeded values masked in one observed Mesh request
PASS chat message JSON content retained sanitized code and typed sample values
PASS rule failure, deadline expiry, final scan, opt-out, route, and path denials sent zero requests
PASS exact UTF-8 enrich, investigate turn, and investigate run caps
PASS injected scalar detector error and panic sent zero requests
PASS consumer compilation rejects raw text, private construction, and redeclared seal
```

The error and panic cases inject faults at the scalar scan in a temporary copy of the guard. The corpus and other cases run against the unmodified implementation.
