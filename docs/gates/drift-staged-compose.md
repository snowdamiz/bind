# T9.3 publication on Mesh 61f423a8

The publish fixture exercises `publish_draft` and `publish_landed_draft` in one executable. Keep `from RecordJson import JsonValue` in its entry module. The entry module imports `ParserRuntime.Transform` for `ParserContext`, which also puts `FieldValue` in its type registry. `FieldValue.JsonField` carries `JsonValue`.

Mesh lowers an imported sum type using the importing module's local type registry. Without `JsonValue` in that registry, MIR lowers the payload as an opaque struct. The module merge takes the entry module's definition first. The resulting variant projection tries to load and store an unsized LLVM `%JsonValue`. The compiler reports I0001 in `ParserRuntime_Transform__json_value`. The same failure occurs with the ordinary path alone when the entry module omits the import.

## Reproduce the missing payload layout

Export `MESHC_BIN` and `MESH_RT_LIB_PATH` for the matching compiler and runtime at `61f423a8a32eff8ab929df84c10411b17e5ff088`.

```sh
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
cat > "$scratch/payload.mpl" <<'EOF'
pub type Payload do
  Empty
  Text(String)
end
EOF
cat > "$scratch/projection.mpl" <<'EOF'
from Payload import Payload

pub type Wrapped do
  WrappedValue(Payload)
end

pub fn read(flag :: Bool) -> String do
  let input = if flag do WrappedValue(Text("wide")) else WrappedValue(Empty) end
  case input do
    WrappedValue(raw) ->
      case raw do
        Empty -> "empty"
        Text(text) -> text
      end
  end
end
EOF
cat > "$scratch/main.mpl" <<'EOF'
from Projection import read

fn main() do
  println(read(true))
end
EOF
"$MESHC_BIN" check "$scratch"
if "$MESHC_BIN" build "$scratch" -o "$scratch/failing" > "$scratch/failure.log" 2>&1; then
  exit 1
fi
rg 'I0001|load %Payload' "$scratch/failure.log"
{ printf 'from Payload import Payload\n'; cat "$scratch/main.mpl"; } > "$scratch/fixed"
mv "$scratch/fixed" "$scratch/main.mpl"
"$MESHC_BIN" build "$scratch" -o "$scratch/passing"
"$scratch/passing"
```

The first build emits I0001 in `read` with `load %Payload` from `%boxed_variant_payload`. Type checking succeeds. The build with the added import prints `wide` when run.

## Native checks

Both repository suites passed on PostgreSQL 17.11 with the pinned Mesh compiler and runtime. The publication suite used ClickHouse 26.3.72.6. Its disagreement test uses `1e21`, which Mesh renders as `1e+21` and ClickHouse renders as `1e21`. On the original base, the previous `2.0` expectation failed inside Mesh before the ClickHouse check. [Publication suite](../../lib/registry/tests/verify.py) · [Staging suite](../../services/worker/drift/staged_specs/tests/verify.py)

Export `PG_BINDIR` with the PostgreSQL 17 binary directory before running the suites.

```sh
python3 lib/registry/tests/verify.py
MESHC="$MESHC_BIN" python3 services/worker/drift/staged_specs/tests/verify.py
```

A targeted run reused both fixtures with the combined publication executable. A real Git squash published the draft with the landed commit and line, replay returned the original receipt, and `bind_loader` read the snapshot. A wrong stage ID failed. An HTTP proxy returned the real successful ClickHouse response after changing the PostgreSQL service mapping. The final write transaction refused publication and left the registry unchanged. The landed JSON tests rejected `9223372036854775808` as the expectation for `9223372036854775809`, then published with the exact expectation and retained that token in the loader snapshot.

## First record from the landed release

```sh
MESHC="$MESHC_BIN" python3 -B lib/registry/tests/verify_landed.py
```

The gate uses the local native codec built for the pinned toolchain. A fresh
PostgreSQL 17.11 project stages the exact source indexed at the topic head.
After the squash changes the commit, blob, site ID and line, the publisher
qualifies the staged draft with ClickHouse 26.3.72.6 and publishes one
Storage v1 snapshot. Replaying with ClickHouse offline returns the same
receipt. The hosted loader uses its `bind_loader` login to acquire that pin.
The first record selects version 7 through the known-release path and lands
in the canonical ClickHouse tables with `i01 = 19` as `Nullable(Int64)`. A
record with no authorized release mapping produces no rows.
[First-record gate](../../lib/registry/tests/verify_landed.py)

The fixture supplies the release-to-version authority for the landed SHA.
Production activation still needs tracked-branch sync to call the publisher
and release processing to supply that authority to the loader.
