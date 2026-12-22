#!/usr/bin/env bash
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/keeforge-host-fixture.XXXXXX")"
trap 'rm -rf "$TMP_DIR"' EXIT
host="${TMP_DIR}/keeforge-browser-host"
touch "$host"
chmod +x "$host"
die() { echo "error: $*" >&2; exit 1; }
# Load the production functions without running the artifact CLI.
# Not `source <(...)`: the bash 3.2 that macOS ships reads nothing from it.
eval "$(sed -n '/^bundle_hardening() {/,/^codesign --verify --deep/p' "${SCRIPT_DIR}/verify_mac_artifact.sh" | sed '$d')"
app="${TMP_DIR}/KeeForge.app"
mkdir "$app"
codesign() {
  local target="${!#}"
  if [[ "$*" == *--verify* ]]; then [[ "$CASE" != signature ]]; return; fi
  if [[ "$target" == "$app" ]]; then
    if [[ "$*" == *--entitlements* ]]; then cat "${TMP_DIR}/app.plist"; return; fi
    echo 'TeamIdentifier=FIXTURE'
    return 0
  fi
  if [[ "$*" == *--entitlements* ]]; then cat "${TMP_DIR}/fixture.plist"; return; fi
  if [[ "$CASE" == host-team ]]; then echo 'TeamIdentifier=OTHER'; else echo 'TeamIdentifier=FIXTURE'; fi
  [[ "$CASE" == runtime ]] || echo 'flags=0x10000(runtime)'
  return 0
}
passed=0
for CASE in valid missing signature runtime sandbox group extra cs debug malformed host-team app-missing-group app-other-group; do
  export CASE
  python3 - "${TMP_DIR}/fixture.plist" "$CASE" "${TMP_DIR}/app.plist" <<'PY'
import plistlib, sys
case = sys.argv[2]
host_team = "OTHER" if case == "host-team" else "FIXTURE"
e = {"com.apple.security.app-sandbox": True, "com.apple.security.application-groups": [host_team + ".com.keevault.app"]}
app = {"com.apple.security.app-sandbox": True, "com.apple.security.application-groups": ["group.com.keevault.shared", "FIXTURE.com.keevault.app"]}
if case == "app-missing-group": app["com.apple.security.application-groups"] = ["group.com.keevault.shared"]
if case == "app-other-group": app["com.apple.security.application-groups"].append("OTHER.com.keevault.app")
with open(sys.argv[3], "wb") as f:
    plistlib.dump(app, f)
if case == "sandbox": e["com.apple.security.app-sandbox"] = False
if case == "group": e["com.apple.security.application-groups"].append("group.com.keevault.shared")
if case == "extra": e["unexpected"] = True
if case == "cs": e["com.apple.security.cs.allow-jit"] = True
if case == "debug": e["get-task-allow"] = True
with open(sys.argv[1], "wb") as f:
    f.write(b"bad plist" if case == "malformed" else plistlib.dumps(e))
PY
  target="$host"
  [[ "$CASE" != missing ]] || target="${TMP_DIR}/absent"
  if (verify_browser_host "$target" "$app") >"${TMP_DIR}/result" 2>&1; then
    [[ "$CASE" == valid ]] || { echo "FAIL: accepted $CASE" >&2; exit 1; }
  else
    [[ "$CASE" != valid ]] || { cat "${TMP_DIR}/result" >&2; exit 1; }
    case "$CASE" in
      missing) expected_err="browser host executable is missing" ;;
      signature) expected_err="browser host signature is invalid" ;;
      runtime) expected_err="hardened runtime is missing" ;;
      cs|debug) expected_err="code-signing exception entitlement is present" ;;
      sandbox|group|extra|malformed) expected_err="browser host entitlements do not match the relay boundary" ;;
      host-team) expected_err="browser host and app signing teams differ" ;;
      app-missing-group|app-other-group) expected_err="app entitlements do not list the browser host group" ;;
      *) echo "FAIL: unhandled negative case $CASE" >&2; exit 1 ;;
    esac
    grep -Fq "$expected_err" "${TMP_DIR}/result" \
      || { echo "FAIL: $CASE failed with unexpected message (expected '$expected_err'):" >&2; cat "${TMP_DIR}/result" >&2; exit 1; }
  fi
  passed=$((passed + 1))
done
echo "browser host artifact fixtures: ${passed} passed"

# Real Mach-O fixtures: the version check parses the embedded section itself.
command -v clang >/dev/null 2>&1 || die "clang is required for the browser host version fixtures"
printf 'int main(void) { return 0; }\n' >"${TMP_DIR}/main.c"
version_passed=0
for VERSION_CASE in universal thin version build missing; do
  python3 - "${TMP_DIR}/info.plist" "$VERSION_CASE" <<'PY'
import plistlib, sys
case = sys.argv[2]
info = {"CFBundleIdentifier": "com.keevault.app.browser-host", "CFBundleShortVersionString": "1.2.3", "CFBundleVersion": "9"}
if case == "version": info["CFBundleShortVersionString"] = "1.2.4"
if case == "build": info["CFBundleVersion"] = "10"
with open(sys.argv[1], "wb") as f:
    plistlib.dump(info, f)
PY
  arch_flags=(-arch arm64 -arch x86_64)
  [[ "$VERSION_CASE" != thin ]] || arch_flags=(-arch arm64)
  section_flags=(-Wl,-sectcreate,__TEXT,__info_plist,"${TMP_DIR}/info.plist")
  [[ "$VERSION_CASE" != missing ]] || section_flags=()
  clang "${arch_flags[@]}" ${section_flags[@]+"${section_flags[@]}"} -o "${TMP_DIR}/versioned-host" "${TMP_DIR}/main.c" \
    || die "could not build the $VERSION_CASE fixture"
  if (verify_browser_host_version "${TMP_DIR}/versioned-host" 1.2.3 9) >"${TMP_DIR}/result" 2>&1; then
    [[ "$VERSION_CASE" == universal || "$VERSION_CASE" == thin ]] || { echo "FAIL: accepted host $VERSION_CASE" >&2; exit 1; }
  else
    [[ "$VERSION_CASE" != universal && "$VERSION_CASE" != thin ]] || { cat "${TMP_DIR}/result" >&2; exit 1; }
  fi
  version_passed=$((version_passed + 1))
done
echo "browser host version fixtures: ${version_passed} passed"
