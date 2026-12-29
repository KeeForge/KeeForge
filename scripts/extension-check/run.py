#!/usr/bin/env python3
"""The release's browser extension check, in a disposable macOS VM. Run it on the designated test Mac.

For every browser in BROWSERS: set it up from KeeForge, pair the extension and fill a login from a test vault. The
cases that share Chrome's folder run with them: a Mac that never had Chrome, a Brave setup made with 1.24.0, and
Chrome after Brave is removed. See KeeForgeMacUITests/AGENTS.md.

The app and the extension are released separately, so each is given on its own and named in summary.json: an app
candidate is checked with the extension versions the stores hold, an extension release with the latest released app.

The VM is a clone of a Tart base image and is deleted afterwards. The Mac it runs on is not changed: a browser is
downloaded into the VM or copied there from /Applications.
"""
import argparse, fcntl, hashlib, json, pathlib, plistlib, subprocess, sys, tempfile, time, urllib.request, zipfile

HERE = pathlib.Path(__file__).resolve().parent
SOURCE = HERE.parent.parent / "BrowserExtension"

# The browsers to check, in this order. To add one, add a row: `id` is its HostBrowser raw value, `driver` a tool in
# BrowserExtension/tools, `package` the extension build it loads, and `team` the Apple team that signs it. With `github` the latest release is downloaded,
# otherwise the copy in /Applications is used. Brave comes first: its cases need a Mac that never had Chrome.
BROWSERS = [
    {"id": "brave", "app": "Brave Browser.app", "driver": "e2e-browser.mjs", "package": "chrome", "team": "KL8N8XSYF4",
     "github": ("brave/brave-browser", "Brave-Browser-arm64.dmg")},
    {"id": "chrome", "app": "Google Chrome.app", "driver": "e2e-browser.mjs", "package": "chrome", "team": "EQHXZ8M8AV"},
    {"id": "firefox", "app": "Firefox.app", "driver": "e2e-firefox.mjs", "package": "firefox", "team": "43AQ936H96"},
]
# Further cases, named in guest.sh. Together with one case per browser, all must run and pass.
EXTRA_CASES = {"brave-cannot-create-chrome-folder", "brave-set-up-with-1.24.0", "brave-with-chrome-folder",
               "chrome-after-brave-removed", "firefox-without-mozilla-folder"}
TART = "/opt/homebrew/bin/tart"
SSH = ["-o", "StrictHostKeyChecking=no", "-o", "UserKnownHostsFile=/dev/null", "-o", "LogLevel=ERROR",
       "-o", "BatchMode=yes", "-o", "ConnectTimeout=5"]


def options():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--products", required=True, type=pathlib.Path,
                   help="folder with the KeeForgeMac .xctestrun and Debug/ of a signed build-for-testing of the candidate")
    p.add_argument("--shipped", type=pathlib.Path, help="KeeForge.app 1.24.0, signed like the candidate; without it the upgrade case does not run and the check fails")
    p.add_argument("--app-source", required=True, help="where the app comes from, such as its RC tag; recorded in summary.json")
    p.add_argument("--extension-packages", type=pathlib.Path,
                   help="folder with the chrome.zip and firefox.zip to check, such as build/releases/extension/<version>; without it this source tree is built")
    p.add_argument("--extension-source", help="where those packages come from and how sure that is; required with --extension-packages")
    p.add_argument("--base", required=True, help="Tart base image whose provisioning UDID is on the team")
    p.add_argument("--vm-name", default="keeforge-extension-check")
    p.add_argument("--user", default="admin", help="the VM's account, which logs in by itself")
    p.add_argument("--key", required=True, type=pathlib.Path, help="SSH key of that account")
    p.add_argument("--lock", type=pathlib.Path, help="lock file of the test runner's VM slot, held for the whole run")
    p.add_argument("--out", required=True, type=pathlib.Path, help="new folder for logs, result bundles and summary.json")
    args = p.parse_args()
    if bool(args.extension_packages) != bool(args.extension_source):
        p.error("--extension-packages and --extension-source go together")
    return args


def unpack_extension(args, target):
    """Unpacks each extension build into target/<package> and returns what it is."""
    folder, source = args.extension_packages, args.extension_source
    if not folder:
        subprocess.run(["bash", str(SOURCE / "tools/build.sh")], check=True, stdout=subprocess.DEVNULL)
        folder, source = SOURCE / "build", "this source tree"
    builds = {}
    for package in sorted({b["package"] for b in BROWSERS}):
        archive, unpacked = folder / f"{package}.zip", target / package
        with zipfile.ZipFile(archive) as file:
            file.extractall(unpacked)
        manifest = json.loads((unpacked / "manifest.json").read_text())
        builds[package] = {"version": manifest["version"], "source": source, "sha256": hashlib.sha256(archive.read_bytes()).hexdigest()}
        if package == "chrome":
            # Stores assign the ID. An unpacked copy needs the development key to get one that KeeForge accepts.
            manifest["key"] = json.loads((SOURCE / "manifest.json").read_text())["key"]
            (unpacked / "manifest.json").write_text(json.dumps(manifest, indent=2))
    return builds


def download(browser, target):
    """The latest stable release, checked against the digest GitHub publishes for it."""
    repository, name = browser["github"]
    with urllib.request.urlopen(f"https://api.github.com/repos/{repository}/releases/latest", timeout=30) as reply:
        release = json.load(reply)
    asset = next(a for a in release["assets"] if a["name"] == name)
    subprocess.run(["curl", "-fsSL", "--max-time", "600", "-o", str(target), asset["browser_download_url"]], check=True)
    if "sha256:" + hashlib.sha256(target.read_bytes()).hexdigest() != asset["digest"]:
        sys.exit(f"{name} does not match its published digest")


def node_files():
    """Homebrew's Node and the libraries it loads, relative to /opt/homebrew."""
    root = pathlib.Path("/opt/homebrew")
    pending, formulas = ["node"], set()
    while pending:
        name = pending.pop()
        if name in formulas or not (root / "opt" / name).exists():
            continue
        formulas.add(name)
        keg = (root / "opt" / name).resolve()
        binaries = [*keg.glob("lib/*.dylib"), *([keg / "bin/node"] if name == "node" else [])]
        for binary in binaries:
            listing = subprocess.run(["otool", "-L", str(binary)], capture_output=True, text=True).stdout
            pending += [line.split("/opt/homebrew/opt/")[1].split("/")[0] for line in listing.splitlines()
                        if "/opt/homebrew/opt/" in line]
    kegs = {str((root / "opt" / f).resolve().relative_to(root)) for f in formulas}
    return ["bin/node", *sorted(f"opt/{f}" for f in formulas), *sorted(kegs)]


class VM:
    def __init__(self, args):
        self.args, self.process, self.ip = args, None, None

    def ssh(self, command, **kwargs):
        kwargs.setdefault("stdin", subprocess.DEVNULL)
        return subprocess.run(["ssh", *SSH, "-i", str(self.args.key), f"{self.args.user}@{self.ip}", command], **kwargs)

    def send(self, folder, names, target):
        tar = subprocess.Popen(["tar", "-C", str(folder), "-cf", "-", *names], stdout=subprocess.PIPE)
        self.ssh(f"mkdir -p {target} && tar -C {target} -xf -", stdin=tar.stdout, check=True)
        if tar.wait() != 0:
            sys.exit(f"could not send {names} to the VM")

    def start(self):
        name = self.args.vm_name
        if name in subprocess.run([TART, "list", "-q"], capture_output=True, text=True, check=True).stdout.split():
            sys.exit(f"a VM named {name} already exists")
        subprocess.run([TART, "clone", self.args.base, name], check=True)
        # Wide enough that the browsers' notification banners, top right, never cover KeeForge's centered windows.
        subprocess.run([TART, "set", name, "--random-mac", "--display", "1920x1200"], check=True)
        self.process = subprocess.Popen([TART, "run", "--no-graphics", "--no-audio", "--no-clipboard", name],
                                        stdin=subprocess.DEVNULL)
        deadline = time.time() + 300
        while time.time() < deadline:
            self.ip = subprocess.run([TART, "ip", name], capture_output=True, text=True).stdout.strip()
            if self.ip and self.ssh("stat -f %Su /dev/console", capture_output=True, text=True).stdout.strip() == self.args.user:
                return
            time.sleep(3)
        sys.exit("the VM did not reach its desktop within 5 minutes")

    def delete(self):
        if self.process:
            subprocess.run([TART, "stop", "--timeout", "15", self.args.vm_name])
            self.process.wait(timeout=60)
            subprocess.run([TART, "delete", self.args.vm_name])


def main():
    args = options()
    if len(list(args.products.glob("*.xctestrun"))) != 1:
        sys.exit("--products must hold exactly one .xctestrun")
    missing = [b["app"] for b in BROWSERS if "github" not in b and not pathlib.Path("/Applications", b["app"]).exists()]
    if missing:
        sys.exit(f"not in /Applications: {', '.join(missing)}")
    args.out.mkdir(parents=True)
    lock = None
    if args.lock:
        lock = open(args.lock, "a")
        print("waiting for the VM slot", flush=True)
        fcntl.flock(lock, fcntl.LOCK_EX)
    vm = VM(args)
    with tempfile.TemporaryDirectory() as scratch:
        downloads = [b for b in BROWSERS if "github" in b]
        for browser in downloads:
            download(browser, pathlib.Path(scratch) / f"{browser['id']}.dmg")
        listing = "".join("\t".join((b["id"], b["app"], b["driver"], b["team"], b["package"])) + "\n" for b in BROWSERS)
        (pathlib.Path(scratch) / "browsers.tsv").write_text(listing)
        extension = unpack_extension(args, pathlib.Path(scratch) / "extension")
        info = plistlib.loads((args.products / "Debug/KeeForge.app/Contents/Info.plist").read_bytes())
        app = {"version": info["CFBundleShortVersionString"], "build": info["CFBundleVersion"], "source": args.app_source}
        try:
            vm.start()
            vm.ssh('sudo mkdir -p /opt/homebrew && sudo chown -R "$(id -un)" /opt/homebrew', check=True)
            vm.send("/opt/homebrew", node_files(), "/opt/homebrew")
            vm.send(args.products, [next(args.products.glob("*.xctestrun")).name, "Debug"], "extension-check/Products")
            vm.send(SOURCE, ["."], "extension-check/BrowserExtension")
            vm.send(scratch, ["extension"], "extension-check")
            vm.send("/Applications", [b["app"] for b in BROWSERS if "github" not in b], "extension-check/browsers")
            vm.send(scratch, ["browsers.tsv", *(f"{b['id']}.dmg" for b in downloads)], "extension-check/browsers")
            if args.shipped:
                vm.send(args.shipped.parent, [args.shipped.name], "extension-check/shipped")
            vm.send(HERE, ["guest.sh"], "extension-check")
            macos = vm.ssh("sw_vers -productVersion", capture_output=True, text=True).stdout.strip()
            done = vm.ssh("bash extension-check/guest.sh 240", stdout=subprocess.PIPE, text=True, timeout=1800)
            with open(args.out / "results.tar", "wb") as file:
                vm.ssh("tar -C extension-check -cf - results", stdout=file)
            subprocess.run(["tar", "-C", str(args.out), "-xf", str(args.out / "results.tar")], check=True)
            (args.out / "results.tar").unlink()
        finally:
            vm.delete()
    lines = [line.split(" ", 3) + ["", ""] for line in done.stdout.splitlines()]
    versions = {line[1]: " ".join(line[2:]).strip() for line in lines if line[0] == "VERSION"}
    rows = [dict(zip(("case", "result", "detail"), line[1:4])) for line in lines if line[0] == "RESULT"]
    # Every case must have run and passed; an empty table is a failure.
    expected = EXTRA_CASES | {b["id"] for b in BROWSERS}
    passed = done.returncode == 0 and {r["case"] for r in rows if r["result"] == "PASS"} == expected
    summary = {"verdict": "passed" if passed else "failed", "app": app, "extension": extension, "macOS": macos, "browsers": versions, "cases": rows}
    (args.out / "summary.json").write_text(json.dumps(summary, indent=2) + "\n")
    print(f"\nBrowser extension check: {summary['verdict']} (KeeForge {app['version']} ({app['build']}), extension "
          + ", ".join(f"{b['version']} for {name}" for name, b in extension.items()) + f"; macOS {macos}; "
          + ", ".join(f"{name} {version}" for name, version in versions.items()) + ")")
    for row in rows:
        print(f"  {row['result']:8} {row['case']} {row['detail']}")
    return 0 if passed else 1


if __name__ == "__main__":
    sys.exit(main())
