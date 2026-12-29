#!/bin/bash
# The upgrade check: install a shipped version, save a database in it, install this tree's build over it,
# then open, save and relaunch. A device checks a local database (TourUITests/iOS/UpgradeCheckUITests.swift).
# A simulator also checks a WebDAV database with a change still waiting to upload (UpgradeCloudCheckUITests.swift).
#
#   scripts/release-tour/upgrade.sh --from v1.23.0 --destination 'platform=iOS,name=<device>'
#   scripts/release-tour/upgrade.sh --from v1.23.0 --destination 'platform=iOS Simulator,name=<simulator>'
#
# Use only the designated test device: the check replaces the KeeForge installed there, resets its database
# list, deletes the databases in its Documents folder, and leaves the candidate and the test runner installed.
# The device must be awake and unlocked, with UI Automation enabled.
#
#   --out DIR     where logs and the summary go (default: the main checkout's scratch/upgrade-check/<time>)
#   --work DIR    where both versions are built, kept for the next run (default: a folder deleted at the end)
set -euo pipefail

from="" destination="" out="" work=""
while [ $# -gt 0 ]; do
  case "$1" in
    --from) from="$2"; shift 2 ;;
    --destination) destination="$2"; shift 2 ;;
    --out) out="$2"; shift 2 ;;
    --work) work="$2"; shift 2 ;;
    *) sed -n '2,15s/^# \{0,1\}//p' "$0"; exit 2 ;;
  esac
done
[ -n "$from" ] && [ -n "$destination" ] || { sed -n '2,15s/^# \{0,1\}//p' "$0"; exit 2; }

root="$(cd "$(dirname "$0")/../.." && pwd)"
main="$(git -C "$root" worktree list --porcelain | sed -n '1s/^worktree //p')"
scratch="$main/scratch/upgrade-check"
out="${out:-$scratch/$(date +%Y%m%d-%H%M%S)}"
keep_builds=1
# The cloud check's server is on this machine, which only a simulator can reach.
cloud=0
case "$destination" in *Simulator*) cloud=1 ;; esac
[ -n "$work" ] || { keep_builds=0; work="$scratch/build-$$"; }
old="$work/$from"
mkdir -p "$out" "$work"
git -C "$root" rev-parse --verify --quiet "$from^{commit}" >/dev/null || { echo "no such version: $from" >&2; exit 2; }

session=""
close_session() {
  local id
  id="$(printf '%s' "$session" | sed -n 's/.*"id": *"\([^"]*\)".*/\1/p')"
  [ -z "$id" ] || tour_server "close?session=$id" >/dev/null 2>&1 || true
  [ "$started_server" = 0 ] || "$root/scripts/release-tour/server.py" stop || true
}

run() { # name, deadline, command...
  local name="$1" deadline="$2" status=0
  shift 2
  echo "== $name"
  /usr/bin/timeout -k 30 "$deadline" "$@" > "$out/$name.log" 2>&1 || status=$?
  [ "$status" -eq 0 ] && return 0
  [ "$status" -eq 124 ] && echo "$name: hit its $deadline deadline; check the device's screen for a prompt" >&2
  grep -E "error:|TOUR\|FAIL" "$out/$name.log" | sort -u | head -20 >&2 || true
  echo "$name failed ($status): $out/$name.log" >&2
  return "$status"
}

# Both builds take the private signing settings the tree has.
if [ ! -d "$old" ]; then git -C "$root" worktree add --detach "$old" "$from" > "$out/checkout.log" 2>&1; fi
started_server=0
trap 'close_session; git -C "$root" worktree remove --force "$old" >/dev/null 2>&1; [ "$keep_builds" = 1 ] || rm -rf "$work"' EXIT
settings="$root/BuildConfig.local.xcconfig"
[ -f "$settings" ] || settings="$main/BuildConfig.local.xcconfig"
if [ -f "$settings" ]; then cp "$settings" "$old/"; fi
(cd "$old" && xcodegen generate) > "$out/xcodegen.log" 2>&1

run build-shipped 45m xcodebuild build -project "$old/KeeForge.xcodeproj" -scheme KeeForge -configuration Debug \
  -destination "$destination" -derivedDataPath "$work/shipped" -allowProvisioningUpdates
run build-candidate 45m xcodebuild build-for-testing -project "$root/KeeForge.xcodeproj" -scheme KeeForgeReleaseTour \
  -destination "$destination" -derivedDataPath "$work/candidate" -allowProvisioningUpdates

products="$work/candidate/Build/Products"
shipped_app="$(find "$work/shipped/Build/Products" -maxdepth 2 -name KeeForge.app -print -quit)"
candidate_app="$(find "$products" -maxdepth 2 -name KeeForge.app -print -quit)"
xctestrun="$(ls -t "$products"/KeeForgeReleaseTour_*.xctestrun | head -1)"
[ -n "$shipped_app" ] && [ -n "$candidate_app" ] || { echo "a build has no KeeForge.app" >&2; exit 1; }

# The same tests, with the shipped version as the app they install.
before="$products/upgrade-before.xctestrun"
/usr/bin/python3 - "$xctestrun" "$before" "$shipped_app" <<'PYTHON'
import plistlib, sys
source, target, app = sys.argv[1:]
with open(source, "rb") as file:
    plan = plistlib.load(file)
targets = [t for c in plan.get("TestConfigurations", []) for t in c["TestTargets"]] or [t for n, t in plan.items() if n != "__xctestrun_metadata__"]
for entry in targets:
    current = entry.get("UITargetAppPath")
    if current:
        entry["UITargetAppPath"] = app
        entry["DependentProductPaths"] = [app if path == current else path for path in entry.get("DependentProductPaths", [])]
with open(target, "wb") as file:
    plistlib.dump(plan, file)
PYTHON

version() { /usr/bin/plutil -extract CFBundleShortVersionString raw "$1/Info.plist"; }
build() { /usr/bin/plutil -extract CFBundleVersion raw "$1/Info.plist"; }
{
  echo "Shipped:   $from ($(git -C "$root" rev-parse --short "$from^{commit}")), version $(version "$shipped_app") build $(build "$shipped_app")"
  echo "Candidate: $(git -C "$root" describe --always --dirty), version $(version "$candidate_app") build $(build "$candidate_app")"
  echo "Where:     $destination"
} | tee "$out/versions.txt"

tour_server() { /usr/bin/curl -fsS -m 120 -X POST -H 'X-KeeForge-Tour: 1' "http://127.0.0.1:47824/$1"; }
if [ "$cloud" = 1 ]; then
  "$root/scripts/release-tour/server.py" status >/dev/null || started_server=1
  "$root/scripts/release-tour/server.py" start
  session="$(tour_server 'open?service=webdav&dav=test.kdbx:upgrade-cloud.kdbx')"
  # xcodebuild hands TEST_RUNNER_ variables to the tests without the prefix.
  export TEST_RUNNER_TOUR_SESSION="$session"
fi

test_phase() { # name, xctestrun, tests
  local tests=("-only-testing:KeeForgeTourUITests/UpgradeCheckUITests/$3")
  [ "$cloud" = 0 ] || tests+=("-only-testing:KeeForgeTourUITests/UpgradeCloudCheckUITests/$3")
  run "$1" 20m xcodebuild test-without-building -xctestrun "$2" -destination "$destination" \
    -test-timeouts-enabled YES -resultBundlePath "$out/$1.xcresult" "${tests[@]}"
}
platforms=(--platform upgrade)
[ "$cloud" = 0 ] || platforms+=(--platform upgrade-cloud)
status=0
test_phase before-update "$before" testBeforeUpdate && test_phase after-update "$xctestrun" testAfterUpdate || status=$?

logs=()
for phase in before-update after-update; do [ ! -f "$out/$phase.log" ] || logs+=("$out/$phase.log"); done
"$root/scripts/release-tour/tour.py" summary "${platforms[@]}" "${logs[@]}" 2>&1 | tee "$out/summary.md" || status=1
echo "Logs: $out"
exit "$status"
