#!/bin/bash
# The everyday steps on the real Dropbox and OneDrive (KeeForgeTests/RealCloudServiceTests.swift), with accounts
# a person signed in to KeeForge on a simulator kept for this.
#
#   scripts/release-tour/real-services.sh sign-in          # once: opens KeeForge there for the owner to sign in
#   scripts/release-tour/real-services.sh run [--out DIR]  # each release: about two minutes
#
# It touches only "/KeeForge release check" in each account, and only the file it creates there: one small
# generated database a run, which nothing deletes. The sign-ins stay in that simulator's keychain on this Mac;
# deleting the simulator, or removing the accounts in KeeForge's settings there, ends them.
# Needs the app keys in BuildConfig.local.xcconfig. Never sign in to a provider from a script.
set -euo pipefail

simulator="KeeForge real accounts"
tests=(testDropbox testOneDrive)

usage() { sed -n '2,11s/^# \{0,1\}//p' "$0"; exit 2; }
root="$(cd "$(dirname "$0")/../.." && pwd)"
main="$(git -C "$root" worktree list --porcelain | sed -n '1s/^worktree //p')"
out="$main/scratch/real-services/$(date +%Y%m%d-%H%M%S)"
derived="$main/scratch/real-services/build"
command="${1:-}"
[ $# -eq 0 ] || shift
while [ $# -gt 0 ]; do
  case "$1" in
    --out) out="$2"; shift 2 ;;
    *) usage ;;
  esac
done

find_simulator() { xcrun simctl list devices available | sed -n "s/^ *$simulator (\([0-9A-F-]*\)).*/\1/p" | head -1; }

build() { # xcodebuild arguments...
  mkdir -p "$out"
  local settings="$root/BuildConfig.local.xcconfig" status=0
  if [ ! -f "$settings" ] && [ -f "$main/BuildConfig.local.xcconfig" ]; then cp "$main/BuildConfig.local.xcconfig" "$settings"; fi
  (cd "$root" && xcodegen generate) > "$out/xcodegen.log" 2>&1 || { tail -5 "$out/xcodegen.log" >&2; exit 1; }
  /usr/bin/timeout -k 30 30m xcodebuild "$@" -project "$root/KeeForge.xcodeproj" -scheme KeeForge \
    -destination "platform=iOS Simulator,id=$device" -derivedDataPath "$derived" > "$out/xcodebuild.log" 2>&1 || status=$?
  return "$status"
}

device="$(find_simulator)"
case "$command" in
  sign-in)
    [ -n "$device" ] || device="$(xcrun simctl create "$simulator" "iPhone 18 Pro")"
    build build || { grep -E "error:" "$out/xcodebuild.log" | sort -u | head; echo "Logs: $out"; exit 1; }
    xcrun simctl bootstatus "$device" -b > /dev/null
    xcrun simctl install "$device" "$derived/Build/Products/Debug-iphonesimulator/KeeForge.app"
    xcrun simctl launch "$device" com.keevault.app > /dev/null
    # Xcode 27 shows simulators in Device Hub, earlier versions in Simulator.
    viewer="$(xcode-select -p)/Applications/Simulator.app"
    [ -d "$viewer" ] || viewer="$(xcode-select -p)/Applications/DeviceHub.app"
    open "$viewer" --args -CurrentDeviceUDID "$device"
    echo "KeeForge is open on the simulator \"$simulator\", in $(basename "$viewer" .app). In it, for Dropbox and then OneDrive:"
    echo "Add Database, choose the service, sign in, then close the file list without choosing a file."
    ;;
  run)
    [ -n "$device" ] || { echo "nobody has signed in yet: run $0 sign-in" >&2; exit 2; }
    selection=()
    for test in "${tests[@]}"; do selection+=("-only-testing:KeeForgeTests/RealCloudServiceTests/$test"); done
    export TEST_RUNNER_KEEFORGE_REAL_SERVICES=1
    status=0
    # One at a time on the simulator itself: a clone would not have the sign-ins.
    build test -parallel-testing-enabled NO -test-timeouts-enabled YES -default-test-execution-time-allowance 300 \
      -resultBundlePath "$out/result.xcresult" "${selection[@]}" || status=$?
    log="$out/xcodebuild.log"
    grep -E "^REAL\||\.swift:[0-9]+: error:|^xcodebuild: error:|Test Case .*(passed|failed|skipped)" "$log" | awk '!seen[$0]++' | tee "$out/summary.txt" || true
    passed="$(grep -cE "Test Case .*RealCloudServiceTests.* passed" "$log" || true)"
    [ "$status" -ne 0 ] || [ "$passed" -eq "${#tests[@]}" ] || status=1
    echo "$passed of ${#tests[@]} services passed. Logs: $out"
    exit "$status"
    ;;
  *) usage ;;
esac
