#!/bin/bash
# The fast repository checks: no Xcode build, no simulator, no repo lock. CI's `repo-checks` job runs the same script.
# Checks run in parallel; a failure prints its output. Usage: ci_scripts/check.sh
# CI runs it on Linux, which skips the two checks of Mac-only scripts; the `repo-checks-mac` job covers those.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
unset NODE_USE_SYSTEM_CA
logs="$(mktemp -d "${TMPDIR:-/tmp}/keeforge-check.XXXXXX")"
trap 'rm -rf "$logs"' EXIT
names=() pids=()

check() { # name command...
  local name="$1"; shift
  "$@" > "$logs/$name" 2>&1 &
  names+=("$name") pids+=("$!")
}

# The DCO app checks pull requests only; this covers commits about to be pushed straight to main.
signed_off() {
  git rev-parse -q --verify origin/main > /dev/null || { echo "no origin/main to compare with"; return 0; }
  local unsigned
  unsigned="$(git log --no-merges --format='%h %s%x09%(trailers:key=Signed-off-by,valueonly,separator=%x2C)' \
    origin/main..HEAD | awk -F '\t' '$2 == "" { print $1 }')"
  [ -z "$unsigned" ] || { echo "commits without Signed-off-by (git commit -s):"; echo "$unsigned"; return 1; }
}
plists() {
  if command -v plutil > /dev/null; then git ls-files -z '*.plist' '*.entitlements' | xargs -0 plutil -lint -s; return; fi
  git ls-files -z '*.plist' '*.entitlements' | python3 -c '
import plistlib, sys
bad = 0
for path in filter(None, sys.stdin.read().split("\0")):
    try:
        plistlib.load(open(path, "rb"))
    except Exception as error:
        bad = 1
        print(f"{path}: {error}")
sys.exit(bad)'
}
mac_check() { if [ "$(uname)" = Darwin ]; then check "$@"; else echo "SKIP $1 (needs macOS)"; fi; }
extension() { cd BrowserExtension && node --test; }

check architecture    python3 ci_scripts/validate_architecture.py --self-test
check agent-docs      python3 ci_scripts/validate_agent_docs.py
check test-schemes    python3 ci_scripts/validate_cloud_test_schemes.py
check release-tour    python3 scripts/release-tour/tour.py check
check string-catalogs swift scripts/normalize-xcstrings.swift --check
check plists          plists
check sign-off        signed_off
check xcresult-tests  ci_scripts/test_validate_xcresult_summary.sh
check affected-tests  python3 ci_scripts/affected_tests.py --self-test
mac_check restore-tests ci_scripts/test_restore_pre_ui_state.sh
mac_check artifact-tests ci_scripts/test_verify_mac_artifact.sh
check xcode-cloud-tests python3 ci_scripts/test_xcode_cloud_check.py
check repo-lock-tests scripts/test_with_repo_lock.sh
check extension-tests extension
if command -v actionlint > /dev/null; then check workflows actionlint -shellcheck=; else echo "SKIP workflows (actionlint is not installed)"; fi

failed=()
for i in "${!pids[@]}"; do
  if wait "${pids[$i]}"; then
    echo "PASS ${names[$i]}"
  else
    echo "FAIL ${names[$i]}"
    failed+=("${names[$i]}")
  fi
done
[ "${#failed[@]}" -eq 0 ] && exit 0
for name in "${failed[@]}"; do printf '\n--- %s\n' "$name"; tail -n 40 "$logs/$name"; done
printf '\nFailed: %s\n' "${failed[*]}"
exit 1
