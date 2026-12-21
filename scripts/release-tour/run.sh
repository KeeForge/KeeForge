#!/bin/bash
# Runs the release tour on this machine and prints a pass/fail table for the checklist.
#
#   scripts/release-tour/run.sh ios|mac [--destination DEST] [--out DIR] [--derived-data DIR] [Class ...]
#
# Without class names it runs every test of the platform's tour. Logs, the result bundle and summary.md go
# to --out (default: the main checkout's scratch/release-tour/<time>-<platform>).
set -euo pipefail

usage() { sed -n '2,7s/^# \{0,1\}//p' "$0"; exit 2; }
platform="${1:-}"
case "$platform" in
  ios) scheme=KeeForgeReleaseTour target=KeeForgeTourUITests destination='platform=iOS Simulator,name=iPhone 18 Pro' deadline=90m ;;
  mac) scheme=KeeForgeMacReleaseTour target=KeeForgeMacTourUITests destination='platform=macOS' deadline=60m ;;
  *) usage ;;
esac
shift

root="$(cd "$(dirname "$0")/../.." && pwd)"
main="$(git -C "$root" worktree list --porcelain | sed -n '1s/^worktree //p')"
out="$main/scratch/release-tour/$(date +%Y%m%d-%H%M%S)-$platform"
derived="$main/scratch/test-derived-data"
selection=()
while [ $# -gt 0 ]; do
  case "$1" in
    --destination) destination="$2"; shift 2 ;;
    --out) out="$2"; shift 2 ;;
    --derived-data) derived="$2"; shift 2 ;;
    -*) usage ;;
    */*) selection+=("-only-testing:$1"); shift ;;
    *) selection+=("-only-testing:$target/$1"); shift ;;
  esac
done
if [ ${#selection[@]} -eq 0 ]; then
  while read -r test; do selection+=("-only-testing:$test"); done < <("$root/scripts/release-tour/tour.py" tests "$platform")
fi

mkdir -p "$out"
cd "$root"
xcodegen generate > "$out/xcodegen.log" 2>&1 || { tail -5 "$out/xcodegen.log" >&2; exit 1; }
already_running=0
scripts/release-tour/server.py status > /dev/null && already_running=1
scripts/release-tour/server.py start
# A server that was already running may serve another tour.
trap '[ "$already_running" = 1 ] || scripts/release-tour/server.py stop' EXIT

status=0
/usr/bin/timeout -k 30 "$deadline" xcodebuild test -project KeeForge.xcodeproj -scheme "$scheme" -destination "$destination" \
  -derivedDataPath "$derived" -resultBundlePath "$out/tour.xcresult" -test-timeouts-enabled YES \
  "${selection[@]}" > "$out/tour.log" 2>&1 || status=$?
[ "$status" -ne 124 ] || echo "hit the $deadline deadline; check the screen for a prompt" >&2
scripts/release-tour/tour.py summary --platform "$platform" "$out/tour.log" | tee "$out/summary.md" || true
echo "Logs: $out"
exit "$status"
