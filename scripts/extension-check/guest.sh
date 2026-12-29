#!/bin/bash
# The part of the browser extension check that runs inside the disposable VM; run.py copies it there. Changes the
# browsers and the KeeForge data of the Mac it runs on, so it refuses to start anywhere else.
#   guest.sh <seconds per test>     in ~/extension-check: Products/, BrowserExtension/ (the drivers), extension/<package>/
#                                   (the build to load), browsers/, shipped/ (optional)
set -u
limit=$1; cd "$HOME/extension-check" || exit 2
[ "$(sysctl -n kern.hv_vmm_present)" = 1 ] || { echo "RESULT setup FAIL not a virtual machine"; exit 2; }
support="$HOME/Library/Application Support"; app="$PWD/Products/Debug/KeeForge.app"; tests=KeeForgeMacUITests/MacExtensionReleaseUITests
mkdir -p results; status=0; upgraded=0; passed=" "
say() { echo "RESULT $1 $2 ${3:-}"; if [ "$2" = PASS ]; then passed="$passed$1 "; else status=1; fi; }
die() { say setup FAIL "$1"; exit 1; }
did_pass() { case "$passed" in *" $1 "*) return 0;; esac; return 1; }

[ ! -e "$support/Google" ] || die "the VM already has a Google folder"
/opt/homebrew/bin/node --version >/dev/null || die "Node does not run"
launcher="$HOME/Library/Application Scripts/com.keevault.app.uitests.xctrunner"
mkdir -p "$launcher" && cp BrowserExtension/tools/e2e-client-launcher.sh "$launcher/keeforge-e2e-client" && chmod 755 "$launcher/keeforge-e2e-client"

# A new clone indexes and sets itself up after its first login, which makes the first tests time out.
for _ in $(seq 36); do sysctl -n vm.loadavg | awk '{ exit !($2 < 3) }' && break; sleep 5; done
echo "load before the first test: $(sysctl -n vm.loadavg)"

# Sets the current browser from its row in browsers.tsv.
browser_row() { IFS=$'\t' read -r id bundle driver team package < <(grep "^$1	" browsers/browsers.tsv); }
# Installs the current browser and opens it once, as its owner would before setting it up. A Firefox that was never
# opened normally also does not start under automation.
install_browser() {
  local installed="/Applications/$bundle" problem=""
  [ ! -e "$installed" ] || { say "$id" FAIL "the VM already has it"; return 1; }
  if [ -e "browsers/$id.dmg" ]; then
    mkdir -p mnt; hdiutil attach -nobrowse -quiet -mountpoint mnt "browsers/$id.dmg" && cp -R "mnt/$bundle" /Applications/ || problem="did not install"
    hdiutil detach -quiet mnt
  else mv "browsers/$bundle" /Applications/ || problem="did not install"; fi
  [ -n "$problem" ] || codesign --verify --deep -R "=anchor apple generic and certificate leaf[subject.OU] = \"$team\"" "$installed" || problem="not signed by its maker"
  # A copy marked as downloaded opens to a question that nobody answers here, so ask Gatekeeper and drop the mark.
  [ -n "$problem" ] || spctl --assess --type execute "$installed" || problem="refused by Gatekeeper"
  [ -z "$problem" ] || { say "$id" FAIL "$problem"; return 1; }
  xattr -dr com.apple.quarantine "$installed" 2>/dev/null
  executable=$(plutil -extract CFBundleExecutable raw "$installed/Contents/Info.plist")
  echo "VERSION $id $(plutil -extract CFBundleShortVersionString raw "$installed/Contents/Info.plist")"
  open "$installed"; sleep 12; pkill -x "$executable"; sleep 2
}
install_app() { rm -rf "$app"; cp -R "$1" "$app"; open "$app"; sleep 8; pkill -x KeeForge; } # A VM's first launch comes up blocked.
run_test() { # case, test, extra environment
  local name=$1 test=$2 log="results/$1.log"; shift 2
  env TEST_RUNNER_EXTENSION_CHECK=1 "TEST_RUNNER_EXTENSION_CHECK_TOOLS=$PWD/BrowserExtension/tools" "TEST_RUNNER_EXTENSION_CHECK_BROWSER=$id" \
    "TEST_RUNNER_EXTENSION_CHECK_EXECUTABLE=/Applications/$bundle/Contents/MacOS/$executable" "TEST_RUNNER_EXTENSION_CHECK_DRIVER=$driver" \
    "TEST_RUNNER_EXTENSION_CHECK_EXTENSION=$PWD/extension/$package" "$@" \
    xcodebuild test-without-building -xctestrun Products/*.xctestrun -destination platform=macOS,arch=arm64 \
    -test-timeouts-enabled YES -maximum-test-execution-time-allowance "$limit" \
    -resultBundlePath "results/$name.xcresult" "-only-testing:$tests/$test" > "$log" 2>&1
  # A skipped or missing test also ends well, so ask for the pass itself.
  if grep -q "Test Case .*$test\]' passed" "$log"; then say "$name" PASS
  else say "$name" FAIL "$(grep -m1 -o 'error: .*' "$log" | cut -c1-300)"; return 1; fi
}

brave_cases() {
  # If this changes, Brave creates the folder itself and KeeForge's New Folder step is no longer needed.
  if [ -d "$support/Google" ] && [ ! -e "$support/Google/Chrome" ]; then say brave-cannot-create-chrome-folder PASS
  else say brave-cannot-create-chrome-folder FAIL "opening Brave now leaves other folders; review the New Folder step"; fi
  if [ -d shipped/KeeForge.app ]; then
    install_app shipped/KeeForge.app
    run_test brave-set-up-with-1.24.0 testShippedVersionLeavesAGrantBraveNeverReads && upgraded=1
    install_app candidate.app
  else say brave-set-up-with-1.24.0 NOT-RUN "no 1.24.0 app given"; fi
  run_test brave testSetsUpPairsAndFills TEST_RUNNER_EXTENSION_CHECK_NEW_FOLDER=1 "TEST_RUNNER_EXTENSION_CHECK_UPGRADED=$upgraded"
  if did_pass brave; then run_test brave-with-chrome-folder testSetsUpWithItsFolderPairsAndFills
  else say brave-with-chrome-folder NOT-RUN "needs brave"; fi
}

firefox_cases() {
  # Firefox reads Mozilla but does not create it. If that changes, its New Folder step is no longer needed.
  if [ -e "$support/Mozilla" ]; then say firefox-without-mozilla-folder FAIL "opening Firefox now creates Mozilla; review the New Folder step"
  else run_test firefox-without-mozilla-folder testSetsUpPairsAndFills TEST_RUNNER_EXTENSION_CHECK_NEW_FOLDER=1; fi
  # Firefox itself gets a result even when the case above fails.
  mkdir -p "$support/Mozilla"
  run_test firefox testSetsUpWithItsFolderPairsAndFills
}

cp -R "$app" candidate.app; install_app candidate.app
# One browser's failure must not hide the others' results.
for name in $(cut -f1 browsers/browsers.tsv); do
  browser_row "$name"; install_browser || continue
  case "$name" in
    brave) brave_cases;;
    firefox) firefox_cases;;
    *) run_test "$name" testSetsUpPairsAndFills;;
  esac
  if [ "$name" = chrome ]; then
    if did_pass brave-with-chrome-folder && did_pass chrome; then run_test chrome-after-brave-removed testChromeConnectsAfterBraveIsRemoved
    else say chrome-after-brave-removed NOT-RUN "needs brave-with-chrome-folder and chrome"; fi
  fi
done
exit $status
