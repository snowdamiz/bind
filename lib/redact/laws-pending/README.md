# Pending Mesh obligations (T1.2.3 / D20 / M17)

The active root contains result laws for all 20 existing pure Int/Bool
classifier functions. Section 17's automatic result-law model does not
support String/Bytes and does not establish whole recursive scans over
nominal inputs, callbacks, collections, or Float computations. The
remaining obligations are against the original privacy catalog, not a
numeric proxy or the separate parser/matcher token grammar.

Tracked follow-up: [Bind M17 issue #41](https://github.com/snowdamiz/bind/issues/41).
On the recorded Mesh pin `f8050490b4c5729505fa6028deaa2dd2607fb789`,
the three legacy String/List result-law targets report target-specific
`V0003` (automatic result laws require Int/Bool). The previous scan
result law failed even to inventory: its isolated expected-body type
environment did not admit `Input` (`E0069` in hosted job
[143165986238](https://github.com/snowdamiz/bind/actions/runs/46794688565/job/143165986238)).
The named theorem in `scan.law` now states the same maximal-run
obligation over the real scan and byte-view accessor. The theorem
inventories, but its actual imported byte-view model reports `V0003`:
`helper `byte`: missing checked source owner for kernel model type `Bytes``.
No proof has been established; once the model is supported, the theorem
needs an authored proof, and the independent raw-byte/index obligation
for `byte` below must also be discharged. No active law has been moved.

## Concrete law and theorem obligations

| File | Actual target | Domain still needing qualification |
| --- | --- | --- |
| [strings.law](strings.law) | `key_detector`, `token` | Case-insensitive key classification, canonical replacement strings; String inputs/results and collection membership. |
| [collections.law](collections.law) | `valid_prefixes` | All suffix entries satisfy the configured prefix grammar; List<String>, UTF-8 bytes and collection operations. Valid starting index includes the empty suffix. |
| [scan.law](scan.law) | `long_digits_maximal_run` (imports actual `long_digits` and `byte`) | For a valid byte view and nonnegative offset, the maximal digit run selected by the independent ASCII range and boundary predicates returns its end iff it starts at a digit boundary and contains at least nine digits; otherwise returns the offset. Nominal Input with Bytes/List<Int>, quantified indices and byte-view correctness. |

## Remaining structural and scan obligations

For the statements below, a constructed `Input` has the UTF-8 byte
sequence of its input string in `raw` and `bytes`, with matching length
in `size`. A bounded scan view retains the sequence but restricts
`size` to a nonnegative prefix length. Scan-entry offsets are within
that view; recursive states are those reachable from the relevant entry
point, with valid collection indices and byte operations. These are
explicit proof obligations, not executed theorems.

| Module and functions | Required law or theorem |
| --- | --- |
| Lexer: `input`, `byte`, `text` | Construction preserves UTF-8 bytes and byte length. Byte lookup returns the indexed byte within the view, and the sentinel otherwise. Text slicing yields exactly the selected UTF-8 byte range when decodable, and propagates slice or decoding errors. |
| Lexer: `run`, `fixed` | For a pure predicate and valid bounds, `run` returns the exclusive end of the maximal contiguous accepted run; `fixed` is true iff each byte of the specified range exists in the view and is accepted, including the vacuous empty range. This needs higher-order predicate modeling. |
| Lexer: `prefix_at`, `starts_bytes`, `starts`, `quote_end` | Prefix recognition agrees with equality of the corresponding bounded byte sequences (including the empty prefix). Quoted scanning advances to the first applicable closing quote or the view end while respecting escaped bytes. |
| Context: `plain_key_end`, `read_key`, `json_key` | Plain key scanning stops at the first non-key byte or bound. Quoted key reading respects the existing length and quote rules; a successful JSON key result equals the decoded JSON string, and decoding errors propagate. |
| Context: `line_value_end`, `trim_right`, `compound_end` | Line scanning ends at its delimiter or view end; trimming removes exactly the trailing horizontal whitespace in the delimited range. For a well-formed quoted or nested compound, scanning returns the exclusive end of that compound, with recursive progress. |
| Context: `assignment_value`, `after_key`, `assignment` | For a recognized key with a supported assignment and nonempty value, the result describes the value range, including the correct JSON quoting flag, detector and monotonic resume position. For valid supported assignments, no key or separator is included in the value span. |
| Context: `last_userinfo`, `url_credentials` | Within a recognized URL authority, the candidate userinfo endpoint is the last delimiter in that authority; successful recognition selects the complete userinfo span and preserves the scheme and host outside it. |
| Personal: `local_end`, `domain_end`, `email` | The local and domain scans implement their component grammars with ordered labels. Successful email recognition returns the exclusive endpoint of the accepted address with the surrounding boundary respected. |
| Personal: `luhn`, `number_end`, `grouped_card`, `card` | Luhn agrees with the alternating decimal checksum on the digit subsequence. Numeric boundary and grouped scan agree with their grammar; successful card spans satisfy the supported grouping, length and checksum requirements. |
| Personal: `us_ssn`, `national_phone`, `phone` | Successful spans agree with their respective detector grammars and numeric boundaries, and their endpoints exclude surrounding text. |
| Personal: `octet_end`, `ipv4_end`, `h16_end`, `ipv6_boundary`, `ipv6_end`, `ip` | Octet and hextet scans agree with their bounded grammars. IPv4 uses exactly four octets; IPv6 counts explicit groups and compressed/embedded address components consistently. The public detector preserves its existing IPv6-before-IPv4 selection on accepted addresses. |
| Secrets: `pem_label_end`, `pem_end`, `private_key` | On a recognized private-key block, the span covers the complete block through its matching end delimiter, or the remaining view for an unterminated block with a recognized start. |
| Secrets: `json_header`, `jwt` | The header result agrees with the existing decode and JSON-object checks, including propagation of decode errors by the helper; successful JWT recognition selects the complete candidate. |
| Secrets: `token_prefixes`, `vendor_end`, `vendor_token` | The configured prefix list is the built-ins in their original order followed by supplied entries in order, each converted to Input. Recognition selects the first eligible prefix in that list and returns the end of its recognized token. |
| Heuristics: `histogram`, `log_series`, `log2`, `entropy`, `high_entropy` | Histogram adds exactly the occurrences of the scanned bytes to its initial counts. On the positive ratios reachable from the histogram, the logarithm/entropy approximations need a certified error bound relative to Shannon entropy; the end decision and padding range must agree with the implemented threshold and recognized run. Float reasoning and collection reduction are required. |
| Redact: `secrets_policy`, `ingest_policy`, `guard_policy`, `with_vendor_prefixes` | Exactly the catalog's existing stage-specific flags and empty initial extra prefix list. Prefix configuration accepts iff all entries are valid and changes only that list on success. |
| Redact: `known_masks`, `mask_stop`, `tag_stop`, `existing_token` | Select the existing canonical mask and pseudonym markers from the privacy catalog, with their exact span ends and no partial acceptance as a valid marker. Preserve those markers in scalar scanning. |
| Redact: `span`, `contextual`, `text_match`, `context_span` | Preserve the chosen detector and byte span; render its canonical placeholder and quote only as required by the contextual match. Contextual assignment precedes URL userinfo; primary text selection retains the existing order and vendor/email overlap rule. |
| Redact: `scan`, `scan_gap`, `with_heuristics` | From an ordered valid scan state, recursion makes forward progress. Result spans are ordered, nonempty, bounded and nonoverlapping, with untouched existing markers preserved. Primary detector selections are kept; heuristic selections occupy only the gaps, retaining the existing heuristic precedence. |
| Redact: `scan_value`, `scan_scalar` | The public result agrees with the configured policy and named-field selection for the entire scalar; guard-only digits honor the typed-number flag and do not change always-on secret selection. Return ranges in original UTF-8 bytes. |
| Redact: `render`, `scrub_scalar` | Given ordered disjoint valid spans, render is the concatenation of each untouched region and the corresponding replacement, followed by the original tail, or propagates a slicing error. No selected source bytes are copied as raw values from those ranges. With no hits, return the original scalar unchanged. |

The historical catalog and `tests/classifiers.test.mpl` exercise
these functions through the compiled public APIs. The bounded-view test
checks the byte accessor against independently generated fixture bytes and
checks the scan end against the generated run start/length, including
empty/truncated views, interior offsets and multi-byte prefixes. Finite regression cases do not establish these universal
properties. In particular, the 200 generated positive cases and 200 clean
guard controls do not prove all possible inputs, gateway durability, or
cross-runtime agreement.

Qualify the pending laws on the final recorded Mesh compiler with M17
support before moving them into `laws/`. Keep regression tests running;
the manifest's ordinary verification root remains `["laws"]`. Diagnose
any falsification, compiler crash, failed preservation or checker
disagreement rather than treating such a result as justification for
hiding an active law.
