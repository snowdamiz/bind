#!/usr/bin/env bash
# CI gate: Secret scanning via gitleaks (T0.1.7).
# Scans working tree files (`gitleaks dir`) and optionally git history (`gitleaks git`),
# always including merge-result diffs (`-m`) and redacting matched secrets from logs.

set -euo pipefail

ROOT="."
CONFIG=""
SCAN_GIT=0
LOG_OPTS=""
NORMALIZED_LOG_OPTS=""
REPORT_PATH=""

usage() {
  cat <<'EOF'
Usage: scripts/ci/gate-secrets.sh [--root DIR] [--config FILE] [--git] [--log-opts RANGE] [--report-path FILE]

Environment:
  GITLEAKS_BIN    Explicit path to gitleaks binary (overrides PATH lookup)
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --root)
      ROOT="${2:?--root requires a directory argument}"
      shift 2
      ;;
    --config)
      CONFIG="${2:?--config requires a file argument}"
      shift 2
      ;;
    --git)
      SCAN_GIT=1
      shift
      ;;
    --log-opts)
      SCAN_GIT=1
      LOG_OPTS="${2:?--log-opts requires a git log option argument}"
      shift 2
      ;;
    --report-path)
      REPORT_PATH="${2:?--report-path requires a file argument}"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "ERROR: unknown argument: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

if [ ! -d "$ROOT" ]; then
  echo "ERROR: root directory does not exist: $ROOT" >&2
  exit 2
fi

if [ -z "$CONFIG" ]; then
  SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
  if [ -f "$ROOT/.gitleaks.toml" ]; then
    CONFIG="$ROOT/.gitleaks.toml"
  elif [ -f "$REPO_ROOT/.gitleaks.toml" ]; then
    CONFIG="$REPO_ROOT/.gitleaks.toml"
  else
    echo "FAIL [secret-scan]: .gitleaks.toml configuration not found" >&2
    exit 1
  fi
fi

if [ ! -f "$CONFIG" ]; then
  echo "FAIL [secret-scan]: gitleaks config file does not exist: $CONFIG" >&2
  exit 1
fi

GITLEAKS="${GITLEAKS_BIN:-}"
if [ -n "$GITLEAKS" ]; then
  if [ ! -x "$GITLEAKS" ]; then
    echo "FAIL [secret-scan]: GITLEAKS_BIN is not executable: $GITLEAKS" >&2
    exit 1
  fi
else
  if ! GITLEAKS="$(command -v gitleaks 2>/dev/null)"; then
    echo "FAIL [secret-scan]: 'gitleaks' binary not found in PATH" >&2
    exit 1
  fi
fi

validate_git_history_input() {
  local repo="$1"
  local raw_opts="$2"
  NORMALIZED_LOG_OPTS=""

  if [ -z "$raw_opts" ]; then
    if ! git -C "$repo" rev-list --all --max-count=1 >/dev/null 2>&1; then
      echo "FAIL [secret-scan]: unable to enumerate git history in '$repo'" >&2
      return 1
    fi
    # Include merge-result diffs (-m) when scanning full git history.
    NORMALIZED_LOG_OPTS="-m --all"
    return 0
  fi

  case "$raw_opts" in
    *$'\n'*|*$'\r'*)
      echo "FAIL [secret-scan]: --log-opts must be a single line" >&2
      return 1
      ;;
  esac

  local -a opt_args=()
  IFS=$' \t' read -r -a opt_args <<< "$raw_opts"
  if [ "${#opt_args[@]}" -eq 0 ]; then
    echo "FAIL [secret-scan]: --log-opts must not be empty or whitespace-only" >&2
    return 1
  fi

  local has_dashdash=0
  local has_merge_diff=0
  local has_rev_or_all=0
  local idx=0
  local arg next_arg left right ref
  while [ "$idx" -lt "${#opt_args[@]}" ]; do
    arg="${opt_args[$idx]}"
    if [ "$arg" = "--" ]; then
      has_dashdash=1
      break
    fi

    if [[ "$arg" == -* ]]; then
      case "$arg" in
        -m)
          has_merge_diff=1
          ;;
        --all)
          has_rev_or_all=1
          ;;
        --first-parent)
          ;;
        -n|--max-count)
          idx=$((idx + 1))
          if [ "$idx" -ge "${#opt_args[@]}" ]; then
            echo "FAIL [secret-scan]: --log-opts option '$arg' requires a positive integer argument" >&2
            return 1
          fi
          next_arg="${opt_args[$idx]}"
          if [[ ! "$next_arg" =~ ^[1-9][0-9]*$ ]]; then
            echo "FAIL [secret-scan]: --log-opts option '$arg' requires a positive integer, got '$next_arg'" >&2
            return 1
          fi
          ;;
        --max-count=*|-n*)
          if [[ ! "$arg" =~ ^(--max-count=|-n)[1-9][0-9]*$ ]]; then
            echo "FAIL [secret-scan]: --log-opts option '$arg' requires a positive integer" >&2
            return 1
          fi
          ;;
        --since=*|--after=*|--until=*|--before=*)
          if [ -z "${arg#*=}" ]; then
            echo "FAIL [secret-scan]: --log-opts option '$arg' requires a value" >&2
            return 1
          fi
          ;;
        *)
          echo "FAIL [secret-scan]: disallowed or unsafe git option in --log-opts: '$arg'" >&2
          return 1
          ;;
      esac
      idx=$((idx + 1))
      continue
    fi

    if [[ "$arg" == *..* ]]; then
      if [[ "$arg" == *...* ]]; then
        left="${arg%%...*}"
        right="${arg#*...}"
      else
        left="${arg%%..*}"
        right="${arg#*..}"
      fi
      if [ -z "$left" ] || [ -z "$right" ] || [[ "$right" == *..* ]]; then
        echo "FAIL [secret-scan]: malformed git revision range in --log-opts" >&2
        return 1
      fi
      if ! git -C "$repo" rev-parse --verify --quiet "${left}^{commit}" >/dev/null 2>&1 || \
         ! git -C "$repo" rev-parse --verify --quiet "${right}^{commit}" >/dev/null 2>&1; then
        echo "FAIL [secret-scan]: unknown or non-commit revision in --log-opts range" >&2
        return 1
      fi
      has_rev_or_all=1
    else
      ref="${arg#^}"
      if [ -z "$ref" ] || ! git -C "$repo" rev-parse --verify --quiet "${ref}^{commit}" >/dev/null 2>&1; then
        echo "FAIL [secret-scan]: unknown or non-commit revision in --log-opts: '$arg'" >&2
        return 1
      fi
      has_rev_or_all=1
    fi

    idx=$((idx + 1))
  done

  if [ "$has_rev_or_all" = "0" ]; then
    echo "FAIL [secret-scan]: --log-opts must specify at least one commit revision, range, or --all" >&2
    return 1
  fi

  # Always include -m so git log emits per-parent diffs for merge commits,
  # ensuring secrets introduced during merge conflict resolution are scanned.
  local -a final_args=()
  if [ "$has_merge_diff" = "0" ]; then
    final_args=(-m "${opt_args[@]}")
  else
    final_args=("${opt_args[@]}")
  fi

  if [ "$has_dashdash" = "1" ]; then
    if ! git -C "$repo" rev-list --max-count=1 "${final_args[@]}" >/dev/null 2>&1; then
      echo "FAIL [secret-scan]: invalid --log-opts git history input" >&2
      return 1
    fi
  else
    if ! git -C "$repo" rev-list --max-count=1 "${final_args[@]}" -- >/dev/null 2>&1; then
      echo "FAIL [secret-scan]: invalid --log-opts git history input" >&2
      return 1
    fi
  fi

  # Normalize to single ASCII space delimiters so gitleaks's strings.Split(logOpts, " ")
  # produces the exact token array validated by git rev-list above.
  NORMALIZED_LOG_OPTS="$(IFS=' '; printf '%s' "${final_args[*]}")"
}

echo "INFO [secret-scan]: using gitleaks $(NO_COLOR=1 "$GITLEAKS" version) with config $CONFIG"

common_args=(
  --config "$CONFIG"
  --redact=100
  --no-banner
  --exit-code 1
)

if [ -n "$REPORT_PATH" ]; then
  common_args+=(--report-format json --report-path "$REPORT_PATH")
fi

echo "INFO [secret-scan]: scanning working tree '$ROOT'"
NO_COLOR=1 "$GITLEAKS" dir "${common_args[@]}" "$ROOT"

if [ "$SCAN_GIT" = "1" ]; then
  if ! git -C "$ROOT" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    echo "FAIL [secret-scan]: --git requested but '$ROOT' is not a git work tree" >&2
    exit 1
  fi

  if ! validate_git_history_input "$ROOT" "$LOG_OPTS"; then
    exit 1
  fi

  git_args=("${common_args[@]}" --log-opts "$NORMALIZED_LOG_OPTS")
  echo "INFO [secret-scan]: scanning git history ($NORMALIZED_LOG_OPTS)"

  gitleaks_err="$(mktemp)"
  trap 'rm -f "${gitleaks_err:-}"' EXIT
  if ! NO_COLOR=1 "$GITLEAKS" git "${git_args[@]}" "$ROOT" 2>"$gitleaks_err"; then
    cat "$gitleaks_err" >&2
    exit 1
  fi
  cat "$gitleaks_err" >&2
  # Defensively strip ANSI CSI sequences in addition to NO_COLOR=1 before checking for git errors.
  if LC_ALL=C sed $'s/\033\\[[0-9;]*[[:alpha:]]//g' "$gitleaks_err" | grep -qE '(^|[[:space:]])ERR[[:space:]]+(\[git\]|error=)'; then
    echo "FAIL [secret-scan]: gitleaks reported git errors while scanning history" >&2
    exit 1
  fi
fi

echo "PASS [secret-scan]: no secrets detected"
