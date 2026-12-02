# Service mapping decision obligations (D20)

The recovered result laws target the actual functions, not substitutes.
On Mesh `768c8edf54514d732982a986853ab7a8d55eeb86`, the
[decisions.law](../laws-pending/decisions.law) result laws and the
[scope.law](../laws-pending/scope.law) theorem bind but receive
target-specific `V0003` diagnostics. The active root contains no executable
law yet. No previously verified requirement has been removed.

The scope theorem retains the whole original requirement for every
`ServiceScope` and path, including invalid paths, the whole-repository
fallback, and include union minus exclude union. Its reference checks each
list recursively instead of using the implementation's `List.any`.
The pinned compiler cannot admit the imported String-bearing types into
its proof model. The theorem is a pending requirement, not a checked proof.

See [pending law qualifications](../laws-pending/README.md) for the
specific diagnostics and the [gate receipt](../../../../docs/gates/service-paths.md)
for compiled behavior.

The following source-level arguments cover the remaining pure decisions,
including the ones composed with native Regex/JSON operations. They assume
the documented Mesh collection, string, regex and JSON semantics. The
compiled regressions must check those assumptions as well.

## Path and glob decisions

* A literal path is a valid repository path with no `*`, `?`, bracket,
  brace or extglob syntax. `has_wildcard` is exactly the disjunction of
  the two character memberships; `unsupported_glob` is exactly the set
  of bracket/brace characters and extglob introducers. The validation law
  states the equivalent segmented predicate: nonempty bounded relative
  paths, no empty or dot segments, no backslash, NUL or drive prefix.
* For a valid literal file path, removing the last slash-separated
  component gives precisely its directory (empty for a root file).
  `directory_glob` emits `**` for that root, otherwise appends exactly
  `/**` after validating both the directory and the longer resulting
  glob. It cannot emit a wildcard-containing directory as a literal.
* A valid glob with no wildcard becomes an exact path. An all-repository
  glob or a literal directory followed by `/**` becomes a directory
  tree. Exact matches require string equality, and the tree predicate
  requires the directory plus a slash prefix, with equality to the
  directory itself allowed only in workspace-selection mode. Thus a
  sibling with the same initial characters is not a descendant.
* For a remaining wildcard glob, induction over the segments shows that
  `path_regex` joins the segment languages with literal slash separators.
  `segment_regex` maps `*` and `?` to zero-or-more and exactly one
  non-slash character respectively, and escapes the remaining regex
  metacharacters admitted by validation. A nonterminal `**` consumes zero
  or more complete slash-terminated segments; a terminal `**` consumes
  any suffix. Consecutive `**` segments collapse without changing that
  language. On the terminal wildcard-directory case the optional slash
  and suffix allow the directory itself only in selection mode.
  Anchoring the compiled regex at both ends prohibits substring matches.
  These equivalences are on valid repo paths, not arbitrary raw input.
* A stored mapping is compilable only with a valid service ID, a nonempty
  include list and a combined list length at most 512. Every glob must
  compile; failure propagates via `?`. With no mapping, scope compilation
  yields exactly `WholeRepository`. In either variant the scope law
  requires a valid path before considering membership.

## Workspace selection and manifest detection

* Each workspace source independently compiles all positive patterns
  and each pattern with one leading `!` removed into its negative list.
  The length and syntax validation apply to both lists. The optional
  leading `./` and trailing slash normalize a directory selector;
  explicit root selection is represented by the exact `.` marker.
  For a nonroot directory the selection predicate is membership in at
  least one include and no exclude; the root uses only an explicit
  positive root marker and is subject to the exclude test. Hence the
  result is independent of order within a source. Filtering by the
  disjunction of the npm and pnpm predicates takes their union, not an
  intersection or a cross-source exclusion.
* Manifest validation visits every supplied path and rejects a
  nonliteral path or a last component other than `package.json`.
  Equality between the set cardinality and input length is equivalent
  to path uniqueness. The running size sum is monotone in the
  nonnegative source lengths and bounded at every step; by induction it
  rejects exactly when a per-file or combined size cap is exceeded.
  The root manifest is read only for workspace patterns; the selected
  manifests are parsed as JSON objects. A missing name yields no package;
  malformed selected names or dependencies fail through `?`. The
  workspace array accepts at most 64 strings; the dependency map supplies
  only its keys with a count limit. Unselected package text is not
  parsed. Neither parser executes source.
* For selected named packages, the name-to-directory map contains one
  entry for each unique name. The duplicate-name test rejects any loss
  of cardinality. Each output mapping looks up its own directory first,
  then the local names in exactly its declared dependencies, excluding
  self and names absent from the selected map. It sorts those names
  using the comparator law before lookup. Since this involves no recursive
  dependency traversal, cycles and transitive-only dependencies cannot
  add extra globs; dependency object order cannot affect the output.

## Swift, Xcode and proposal finishing

* A Swift target first requires a literal `Package.swift` manifest path.
  An explicit `.` gives the package directory; another explicit literal
  path is relative to it. Otherwise a valid one-segment name gives
  `Sources/<name>`. Joining only nonempty components, then using
  `directory_glob`, keeps each proposed scope repository-relative.
  An Xcode project requires a literal path ending in `.xcodeproj` and
  uses its last component without that suffix as the name and its
  parent as the directory.
* A service ID is valid exactly when it has at most 1024 code points,
  contains a non-whitespace character after trimming, and contains
  no NUL. The ID is not normalized. Detection rejects the combined
  manifest count or observed list count above 512, any invalid observed
  or generated ID, and any duplicate generated ID across sources.
  The three families of mappings are otherwise concatenated and sorted
  by their exact distinct service IDs. For each mapping, the observed
  flag is membership in the set of supplied IDs. Consequently input
  manifest order, dependency-key order and observed order/multiplicity
  cannot change the successful proposal list; a name differing only by
  case or surrounding whitespace is not exact membership.

The recovered [workspace fixture](../tests/service_paths.test.mpl) and
[additional decisions fixture](../tests/decisions.test.mpl) call the
compiled detection, validation and scope APIs. See the
[gate receipt](../../../../docs/gates/service-paths.md) for execution status.
