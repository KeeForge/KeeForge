#!/usr/bin/env bash
# Release performance gate: builds and runs the KDBX open/save benchmark
# (scripts/perf/benchmark.sh, release build) and judges it against
# docs/performance-budgets.json with ci_scripts/perf_gate.py. Prints a markdown
# summary and exits 0 when it passes, 1 on a regression, 2 when it cannot run.
#
# A tracked phase fails when it exceeds its absolute budget, or, on a machine
# class with a stored baseline, when it is more than the regression limit
# slower than that baseline. On any other machine only the absolute budgets
# apply. A failed attempt is rerun (--attempts, default 2) and each phase is
# judged on its fastest median, so a transient load spike does not fail it.
#
# Usage: run_perf_gate.sh [--candidate {version}-b{repoBuild} | --output-dir DIR] [--attempts N]
#        run_perf_gate.sh --record-baseline [--output-dir DIR]
#        run_perf_gate.sh --self-test
#
#   --candidate        save the evidence in that candidate's evidence/ directory
#                      (ci_scripts/release_dir.sh) as perf-gate.md, perf-gate.log
#                      and perf-gate-run{N}.json/.md; a rerun gets perf-gate-2...
#   --output-dir       save it there instead (default: <main>/scratch/perf-gate/<time>)
#   --record-baseline  run once and store the result as this machine class's
#                      baseline in docs/performance-budgets.json (commit that change)
#
# Run it on an otherwise idle Mac: it needs no Xcode lock, but a concurrent
# build or test run slows the phases it times.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
BUDGETS="$REPO_ROOT/docs/performance-budgets.json"
GATE=(python3 "$SCRIPT_DIR/perf_gate.py")

die() { echo "run_perf_gate: $*" >&2; exit 2; }

candidate="" output_dir="" attempts=2 record=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --candidate) candidate="${2:-}"; [[ -n "$candidate" ]] || die "--candidate needs {version}-b{repoBuild}"; shift 2 ;;
    --output-dir) output_dir="${2:-}"; [[ -n "$output_dir" ]] || die "--output-dir needs a directory"; shift 2 ;;
    --attempts) attempts="${2:-}"; [[ "$attempts" =~ ^[1-9]$ ]] || die "--attempts needs 1-9"; shift 2 ;;
    --record-baseline) record=1; shift ;;
    --self-test) exec "${GATE[@]}" self-test ;;
    -h|--help) sed -n '2,/^$/s/^# \{0,1\}//p' "${BASH_SOURCE[0]}"; exit 0 ;;
    *) die "unknown option: $1 (see --help)" ;;
  esac
done
[[ -z "$candidate" || -z "$output_dir" ]] || die "use --candidate or --output-dir, not both"
(( ! record )) || [[ -z "$candidate" ]] || die "--record-baseline is not candidate evidence"

# The tree the gate ran on, uncommitted changes included, so a candidate can
# compare it with its commit's HEAD^{tree} as it does for the KDBX gates.
source_tree() {
  local index
  index="$(mktemp "${TMPDIR:-/tmp}/keeforge-perf-gate-index.XXXXXX")"
  cp "$(git -C "$REPO_ROOT" rev-parse --path-format=absolute --git-path index)" "$index"
  GIT_INDEX_FILE="$index" git -C "$REPO_ROOT" add -A
  GIT_INDEX_FILE="$index" git -C "$REPO_ROOT" write-tree
  rm -f "$index"
}

if [[ -n "$candidate" ]]; then
  output_dir="$("$SCRIPT_DIR/release_dir.sh" --repo "$REPO_ROOT" "$candidate")/evidence"
elif [[ -z "$output_dir" ]]; then
  main="$(git -C "$REPO_ROOT" worktree list --porcelain | sed -n '1s/^worktree //p')"
  output_dir="$main/scratch/perf-gate/$(date +%Y%m%d-%H%M%S)"
fi
mkdir -p "$output_dir"
output_dir="$(cd "$output_dir" && pwd)"

# Never overwrite evidence a recorded verdict may cite.
name="perf-gate" n=1
while [[ -e "$output_dir/$name.md" || -e "$output_dir/$name.log" ]]; do n=$((n + 1)); name="perf-gate-$n"; done
log="$output_dir/$name.log"

read -r -a settings <<<"$("${GATE[@]}" settings --budgets "$BUDGETS")" || die "cannot read $BUDGETS"
commit="$(git -C "$REPO_ROOT" rev-parse HEAD)"
tree="$(source_tree)"
dirty=""; git -C "$REPO_ROOT" diff --quiet HEAD -- || dirty=" (uncommitted changes)"

reports=()
run_benchmark() {
  local attempt="$1" json="$output_dir/$name-run$1.json"
  echo "Benchmark attempt $attempt: scripts/perf/benchmark.sh ${settings[*]}" >>"$log"
  if ! "$REPO_ROOT/scripts/perf/benchmark.sh" "${settings[@]}" --json "$json" --output "$output_dir/$name-run$attempt.md" >>"$log" 2>&1; then
    die "the benchmark failed; see $log"
  fi
  reports+=(--report "$json")
}

if (( record )); then
  run_benchmark 1
  "${GATE[@]}" record --budgets "$BUDGETS" "${reports[@]}" --commit "$(git -C "$REPO_ROOT" rev-parse --short HEAD)$dirty" \
    --date "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  exit 0
fi

status=1
for (( attempt = 1; attempt <= attempts; attempt++ )); do
  run_benchmark "$attempt"
  set +e
  "${GATE[@]}" check --budgets "$BUDGETS" "${reports[@]}" --summary "$output_dir/$name.md" \
    --context "Commit=$commit$dirty" --context "Source tree=$tree" \
    --context "Benchmark=scripts/perf/benchmark.sh ${settings[*]} (release build)" \
    --context "Evidence=$output_dir/$name.md, $name.log, $name-run*.json" >"$output_dir/$name.stdout"
  status=$?
  set -e
  (( status == 1 )) || break
  (( attempt == attempts )) || echo "Attempt $attempt failed; rerunning to see whether the slowdown reproduces." >>"$log"
done
cat "$output_dir/$name.stdout"
rm -f "$output_dir/$name.stdout"
if [[ -n "${GITHUB_STEP_SUMMARY:-}" && -f "$output_dir/$name.md" ]]; then
  cat "$output_dir/$name.md" >>"$GITHUB_STEP_SUMMARY"
fi
exit "$status"
