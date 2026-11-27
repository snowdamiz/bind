# T4.1.2 LLM client gate

`LlmClient.complete` takes a trusted tier route, a structured input, a caller-supplied key, and a decoder for the requested schema. The production sender fixes the US URL and uses a 110-second HTTP deadline. It disables redirects and provider fallback. Preparation checks the model, endpoint allowlist, and serialized body size before the final guard. The public call returns `GuardUnavailable` until T4.1.4 installs that guard. [Structuring client settings](../plan/10-structuring-agent.md#request-settings) · [US routing policy](../plan/14-privacy-security-compliance.md#the-llm-route)

## Replay the gate

Put the pinned Mesh toolchain on `PATH` or point `MESHC` to its compiler. Run this command from the Bind checkout. [Mesh development pin](../mesh-pin.md)

```sh
python3 lib/llm/client/tests/verify_loopback.py
```

Three native Mesh tests passed on Apple Silicon at Mesh pin `61f423a8a32eff8ab929df84c10411b17e5ff088`. The fixture generated a disposable key and verified the complete request body and headers for 20 single-attempt POSTs on loopback. The tests covered both tiers, the empty allowlist, the exact UTF-8 size limits, a guard rejection, and strict decoding of the synthetic schema. They also checked refusal, truncation, tool calls, redirects, and typed dispositions for timeout, throttling, configuration errors, and depleted credits. All HTTP responses came from the loopback fixture.
