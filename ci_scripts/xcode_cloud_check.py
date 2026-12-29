#!/usr/bin/env python3
"""Checks that Xcode Cloud sees this repository and built a release candidate. Read-only.

    xcode_cloud_check.py updates                    before tagging: Xcode Cloud receives GitHub's updates
    xcode_cloud_check.py run --rc-tag TAG           after tagging: a run started for that tag, commit and build number
    xcode_cloud_check.py uploads --rc-tag TAG       later: both archives finished and both builds were processed

Exits 0 when the check passes, 1 when it fails and 2 when it could not be made. --out writes the result as JSON for
the candidate manifest.

The App Store Connect key comes from APP_STORE_CONNECT_KEY_PATH, APP_STORE_CONNECT_KEY_ID and
APP_STORE_CONNECT_ISSUER_ID, and is never printed. GitHub is read with `gh`. The API does not show Xcode Cloud's
Next Build Number: read it in App Store Connect before tagging whenever the last tag had no run.
"""
import argparse, base64, json, os, re, subprocess, sys, time, urllib.error, urllib.request
from datetime import datetime, timezone

API = "https://api.appstoreconnect.apple.com/v1/"
REPOSITORY, BUNDLE_ID, WORKFLOW = "KeeForge/KeeForge", "com.keevault.app", "Tests (RC)"
ARCHIVES = {"Archive - iOS": "IOS", "Archive - macOS": "MAC_OS"}


class Unavailable(Exception):
    """The check could not be made; says nothing about the candidate."""


# MARK: decisions, tested in test_xcode_cloud_check.py

def judge_updates(github, apple, changes):
    """github, apple: sets of full ref names. changes: {ref: time of its creation or deletion}, ISO 8601 UTC.

    Xcode Cloud can miss a single update for good, so an old difference is only reported. Differences newer than
    the newest creation it has seen mean that updates stopped arriving.
    """
    seen = max((when for ref, when in changes.items() if ref in github and ref in apple), default="")
    differences = sorted(((changes.get(ref, ""), ref, "missing in Xcode Cloud" if ref in github else "deleted on GitHub, still in Xcode Cloud")
                          for ref in github ^ apple))
    newer = [item for item in differences if item[0] > seen]
    return {"passed": bool(seen) and not newer, "lastSeen": seen,
            "unseen": [" ".join(item) for item in newer],
            "oldDifferences": [f"{ref} {what}" for when, ref, what in differences if when <= seen]}


def judge_run(runs, tag, sha, build):
    """runs: [{number, sha, ref, progress, status, id}]. A manual start names the release branch, not the tag."""
    of_commit = [run for run in runs if run["sha"] == sha]
    if not of_commit:
        return {"passed": False, "pending": True, "reason": f"no {WORKFLOW} run for {tag} ({sha[:8]})"}
    version = tag[len("rc/"):].rsplit("-b", 1)[0]
    branch = "release/" + ".".join(version.split(".")[:2])
    good = [run for run in of_commit if run["number"] == build and run["ref"] in (tag, branch)]
    if not good:
        found = ", ".join(f"build {run['number']} from {run['ref']}" for run in of_commit)
        return {"passed": False, "pending": False, "reason": f"expected build {build} from {tag}, found {found}"}
    run = max(good, key=lambda item: item["number"])
    return {"passed": True, "pending": False, "run": run, "startedManually": run["ref"] == branch}


def judge_uploads(actions, builds, version, build, mac_uploaded_locally=False):
    """actions: {name: (progress, status)}. builds: [{platform, version, build, state}] of the app with this build number."""
    problems, waiting = [], []
    for name, platform in ARCHIVES.items():
        progress, status = actions.get(name, (None, None))
        if platform == "MAC_OS" and mac_uploaded_locally:
            pass
        elif progress is None:
            problems.append(f"{name} did not run")
        elif progress != "COMPLETE":
            waiting.append(f"{name} is {progress}")
        elif status != "SUCCEEDED":
            problems.append(f"{name} {status}")
        uploads = [b for b in builds if b["platform"] == platform and b["build"] == str(build)]
        match = [b for b in uploads if b["version"] == version]
        if uploads and not match:
            problems.append(f"{platform} build {build} is version {uploads[0]['version']}, not {version}")
        elif not match or match[0]["state"] == "PROCESSING":
            waiting.append(f"{platform} {version} ({build}) is not processed yet")
        elif match[0]["state"] != "VALID":
            problems.append(f"{platform} {version} ({build}) is {match[0]['state']}")
    return {"passed": not problems and not waiting, "pending": bool(waiting) and not problems,
            "reason": "; ".join(problems + waiting), "builds": builds}


# MARK: reading

def raw_signature(der):
    """The 64-byte r||s form of an ECDSA P-256 signature that openssl writes as DER."""
    if der[0] != 0x30 or der[2] != 0x02:
        raise Unavailable("unexpected signature format")
    length = der[3]
    r, rest = der[4:4 + length], der[4 + length:]
    s = rest[2:2 + rest[1]]
    return b"".join(int.from_bytes(part, "big").to_bytes(32, "big") for part in (r, s))


class AppStoreConnect:
    def __init__(self):
        try:
            path, key, issuer = (os.environ["APP_STORE_CONNECT_" + name] for name in ("KEY_PATH", "KEY_ID", "ISSUER_ID"))
        except KeyError as missing:
            raise Unavailable(f"{missing.args[0]} is not set")
        self.path, self.key, self.issuer, self.token, self.expires = os.path.expanduser(path), key, issuer, None, 0

    def bearer(self):
        if time.time() > self.expires - 60:
            encode = lambda data: base64.urlsafe_b64encode(data).rstrip(b"=")
            now = int(time.time())
            self.expires = now + 600
            message = b".".join(encode(json.dumps(part).encode()) for part in (
                {"alg": "ES256", "kid": self.key, "typ": "JWT"},
                {"iss": self.issuer, "iat": now, "exp": self.expires, "aud": "appstoreconnect-v1"}))
            signed = subprocess.run(["/usr/bin/openssl", "dgst", "-sha256", "-sign", self.path], input=message, capture_output=True)
            if signed.returncode:
                raise Unavailable("the App Store Connect key could not sign")
            self.token = (message + b"." + encode(raw_signature(signed.stdout))).decode()
        return self.token

    def get(self, url):
        if not url.startswith(API):
            url = API + url
        request = urllib.request.Request(url, headers={"Authorization": "Bearer " + self.bearer()})
        try:
            with urllib.request.urlopen(request, timeout=30) as reply:
                return json.load(reply)
        except urllib.error.HTTPError as error:
            raise Unavailable(f"App Store Connect answered {error.code} for {url[len(API):].split('?')[0]}")
        except OSError:
            raise Unavailable("App Store Connect cannot be reached")

    def pages(self, url):
        """Every page's records, with the included records by (type, id)."""
        data, included = [], {}
        while url:
            page = self.get(url)
            data += page["data"]
            included.update({(item["type"], item["id"]): item for item in page.get("included", [])})
            url = page.get("links", {}).get("next")
            if url and not url.startswith(API):
                raise Unavailable("App Store Connect named another host")
        return data, included

    def workflow(self):
        apps, _ = self.pages(f"apps?filter[bundleId]={BUNDLE_ID}")
        if len(apps) != 1:
            raise Unavailable(f"{len(apps)} apps have the bundle ID {BUNDLE_ID}")
        self.app = apps[0]["id"]
        product = self.get(f"apps/{self.app}/ciProduct")["data"]["id"]
        found = [w["id"] for w in self.pages(f"ciProducts/{product}/workflows?limit=50")[0] if w["attributes"]["name"] == WORKFLOW]
        if len(found) != 1:
            raise Unavailable(f"{len(found)} workflows are named {WORKFLOW}")
        return found[0]

    def refs(self):
        repository = self.get(f"ciWorkflows/{self.workflow()}/repository")["data"]["id"]
        records, _ = self.pages(f"scmRepositories/{repository}/gitReferences?limit=200")
        return {r["attributes"]["canonicalName"] for r in records if not r["attributes"]["isDeleted"]}

    def runs(self):
        records, included = self.pages(f"ciWorkflows/{self.workflow()}/buildRuns?limit=200&include=sourceBranchOrTag")
        result = []
        for record in records:
            values, link = record["attributes"], (record["relationships"].get("sourceBranchOrTag") or {}).get("data")
            ref = included.get(("scmGitReferences", link["id"])) if link else None
            result.append({"id": record["id"], "number": values["number"], "progress": values["executionProgress"],
                           "status": values["completionStatus"], "sha": (values.get("sourceCommit") or {}).get("commitSha"),
                           "ref": ref["attributes"]["name"] if ref else None})
        return result

    def actions(self, run):
        records, _ = self.pages(f"ciBuildRuns/{run}/actions?limit=50")
        return {r["attributes"]["name"]: (r["attributes"]["executionProgress"], r["attributes"]["completionStatus"]) for r in records}

    def builds(self, number):
        records, included = self.pages(f"builds?filter[app]={self.app}&filter[version]={number}&include=preReleaseVersion&limit=50")
        result = []
        for record in records:
            release = included[("preReleaseVersions", record["relationships"]["preReleaseVersion"]["data"]["id"])]["attributes"]
            result.append({"id": record["id"], "platform": release["platform"], "version": release["version"],
                           "build": record["attributes"]["version"], "state": record["attributes"]["processingState"]})
        return result


def gh(path, *arguments):
    done = subprocess.run(["gh", "api", *arguments, f"repos/{REPOSITORY}/{path}"], capture_output=True, text=True)
    if done.returncode:
        raise Unavailable("gh could not read " + path.split("?")[0])
    return json.loads(done.stdout)


def github_refs():
    """Every branch and tag on GitHub, and when each recently changed ref was created or deleted."""
    refs, changes = set(), {}
    for kind in ("heads", "tags"):
        for page in gh(f"git/matching-refs/{kind}/?per_page=100", "--paginate", "--slurp"):
            for ref in page:
                refs.add(ref["ref"])
                if ref["object"]["type"] == "tag" and ref["ref"].startswith("refs/tags/rc/"):
                    changes[ref["ref"]] = ref["object"]["sha"]
    # Only the newest candidate tags matter, and each date costs a request.
    newest = sorted(changes, key=lambda name: [int(n) for n in re.findall(r"\d+", name)], reverse=True)[:5]
    changes = {name: gh(f"git/tags/{changes[name]}")["tagger"]["date"] for name in newest}
    for kind in ("branch_creation", "branch_deletion"):
        for change in gh(f"activity?activity_type={kind}&per_page=100"):
            changes[change["ref"]] = max(change["timestamp"], changes.get(change["ref"], ""))
    return refs, changes


def candidate(tag):
    match = re.fullmatch(r"rc/(\d+\.\d+\.\d+)-b(\d+)", tag)
    if not match:
        raise Unavailable(f"{tag} is not a candidate tag")
    reference = gh(f"git/ref/tags/{tag}")["object"]
    if reference["type"] != "tag":
        raise Unavailable(f"{tag} is not an annotated tag")
    return match[1], int(match[2]), gh(f"git/tags/{reference['sha']}")["object"]["sha"]


def poll(check, minutes):
    """Repeats a pending check until it settles or the time is up; a pending check then counts as failed."""
    deadline = time.time() + minutes * 60
    while True:
        result = check()
        if not result.get("pending") or time.time() + 60 > deadline:
            return result
        time.sleep(60)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("check", choices=("updates", "run", "uploads"))
    parser.add_argument("--rc-tag")
    parser.add_argument("--wait", type=int, default=0, metavar="MINUTES", help="how long to wait for a pending result")
    parser.add_argument("--mac-uploaded-locally", action="store_true",
                        help="the Mac archive failed and the Mac App Store build was uploaded from the release Mac")
    parser.add_argument("--out", help="write the result as JSON")
    args = parser.parse_args()
    if args.check != "updates" and not args.rc_tag:
        parser.error("--rc-tag is required")
    try:
        connect = AppStoreConnect()
        if args.check == "updates":
            github, changes = github_refs()
            result = judge_updates(github, connect.refs(), changes)
        else:
            version, build, sha = candidate(args.rc_tag)
            result = poll(lambda: judge_run(connect.runs(), args.rc_tag, sha, build), args.wait if args.check == "run" else 0)
            if args.check == "uploads" and result["passed"]:
                run = result["run"]
                result = poll(lambda: judge_uploads(connect.actions(run["id"]), connect.builds(build), version, build,
                                                    args.mac_uploaded_locally), args.wait)
                result["run"] = run
            result.update({"rcTag": args.rc_tag, "commitSHA": sha, "repoBuild": build})
    except Unavailable as problem:
        print(f"NOT CHECKED {args.check}: {problem}")
        return 2
    result.update({"check": args.check, "checkedAt": datetime.now(timezone.utc).isoformat(timespec="seconds")})
    if args.out:
        with open(args.out, "w", encoding="utf-8") as file:
            json.dump(result, file, indent=2, sort_keys=True)
            file.write("\n")
    print(f"{'PASS' if result['passed'] else 'FAIL'} {args.check}{': ' + result['reason'] if result.get('reason') else ''}")
    for line in result.get("unseen", []):
        print("  not seen by Xcode Cloud:", line)
    if result.get("oldDifferences"):
        print(f"  {len(result['oldDifferences'])} older differences, which do not matter")
    if result.get("run"):
        print(f"  run {result['run']['number']} from {result['run']['ref']}: {result['run']['progress']} {result['run']['status'] or ''}")
    return 0 if result["passed"] else 1


if __name__ == "__main__":
    sys.exit(main())
