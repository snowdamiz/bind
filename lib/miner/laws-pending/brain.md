# Brain D20 obligations (T2.6.4 / M17)

The scalar laws in `../laws/brain.law` are active candidates. The
String/Map/custom-token laws in `brain.law` have the documented domain
gap tracked by [M17 #41](https://github.com/snowdamiz/bind/issues/41).
Their classification, and the active-law verdicts, require the actual
pinned checker; none has been observed here. These are new obligations,
not removed previously passing laws. The compiled regressions below
also remain required.

## Structural proof arguments on reachable inputs

Domain: distinct, nonnegative replay-wide line IDs smaller than the signed
Int maximum, nonnegative nondecreasing arrival times, weight in 0..100,
branch threshold >= 2, a single already closed arrival window for one
project. Window sizes are representable without count/frequency-product
overflow. Internal lists are nonempty when head/index operations require
it, are append-ordered by arrival, and have equal token width within a
partition. Frequency and branch counts are computed from that partition.

- **`add_line`, `mine_brain_window` — disjoint exhaustive partitions.**
  Induct on the observation prefix. The initial map/singleton list is
  empty. Rejection appends precisely one singleton with a fresh ID and
  no trace or sample. Acceptance appends exactly once to the uniquely
  determined width-and-scope key (decimal width plus colon followed by
  the entire scope), and preserves all other buckets. The accepted
  trace is the one scan's ordered spans, from which its tokens are
  projected. Empty bodies have a tracked empty trace; oversized body,
  scope or token count have none.
- **`count_words`, `select_root`, `root_key` — root criterion.**
  Induct on the lines at a fixed position: only a literal increments
  that spelling/adjacency key, so each count is exactly its number of
  occurrences there. Induct on the positions in a line: the map of
  frequency to position list contains each literal position once, and
  no variable position. The peak is its maximal frequency (zero for
  no literals). Reduce over those buckets with the active scalar
  preference law: after each step the best eligible bucket maximizes
  (position count, frequency), starting with the empty candidate.
  Distinct bucket frequencies make any nonempty maximum unique.
  Positions are append-ordered. The root key contains each explicitly
  numbered position and JSON-escaped spelling/adjacency; JSON quoting
  and numeric position delimiters prevent boundary collisions. Equal
  root keys share those exact literals and positions.
- **`describe_column`, `complete_root` — parent criterion.**
  Induct on members at the column: the set accumulates all distinct
  literal keys, the peak is their maximum partition frequency, and the
  mask flag is the disjunction of nonliteral occurrences. A masked
  column reports zero branches, otherwise cardinality is the set size.
  All members agree on a literal exactly when branches == 1. Thus
  parent selection retains only unanimous higher-frequency literals.
  Only columns not in the root and not higher than the root frequency
  are eligible children.
- **`child_order`, `child_groups` — child recursion and termination.**
  Order is ascending branches, descending peak frequency, then
  ascending position (scalar comparison law). Each recursion removes
  one column. Zero-branch or >= threshold columns are discarded;
  one branch retains a unanimous literal. For multiple eligible
  branches, append-reduce by the position's literal key divides
  members into disjoint exhaustive sublists, each unanimous on the
  new literal. Recompute remaining cardinalities and sort within each
  sublist; inherited literals remain unanimous under restriction.
  Induct on the remaining column count: each leaf is nonempty,
  each parent member appears exactly once among its leaves, and
  every retained literal is identical at that position in every
  leaf member.
- **`mine_partition`, `finish_group` — final member pattern and ID.**
  Root-key partitioning is disjoint/exhaustive by the append argument.
  Compose it with the child induction above. In each leaf, precisely
  retained positions have original literals; all others are one
  wildcard per position, preserving first-member adjacency. The
  template has exactly the original width, and every literal agrees
  with every assigned member, allowing the same scorer projection.
  Counts, member IDs and traces are positional projections of the
  same nonempty ordered list. First-seen and cluster ID come from its
  first member, so disjoint leaf memberships and distinct replay
  IDs imply unique positive cluster IDs even across windows. Samples
  are the first <=20 bodies, using Drain's existing byte-bounded
  `sample_prefix`. Every rejected singleton obeys the same count/ID
  requirement without retained samples or trace.

The inductive arguments are reviewable proof sketches, not compiler
proof artifacts. In particular the collection invariants still need
checker support under M17. The three restored tests, additional tests
in `../tests/brain.test.mpl`, and actual native adapter integration
tests exercise the boundary, root choice, branching, scope and width,
masking, byte provenance, rejection and cluster metadata.
