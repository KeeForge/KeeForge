#!/usr/bin/env python3
"""Choose the unit tests a pull request runs. The merge queue runs every test, so this need not catch everything.

Compares HEAD with --base and prints the choice as `name=value` lines for GITHUB_OUTPUT:
  mode      all, some, or none (nothing the unit test jobs build has changed)
  tests     xcodebuild arguments: -only-testing: for each suite, or for the whole target
  packages  the Packages/ to test, separated by spaces

A changed Swift file selects the suites that mention a top-level type it declares. A type more than HUB suites mention
would select most of them, so it selects only the suites named after it, unless that leaves the file with none. Any path
this script does not know selects everything.

Usage: affected_tests.py --platform ios|mac --base COMMIT
       affected_tests.py --self-test
"""

import argparse
import re
import subprocess
import sys
import tempfile
from pathlib import Path

HUB = 10
TARGETS = {"ios": "KeeForgeTests", "mac": "KeeForgeMacTests"}
# Runs whenever anything is built: it reads the string catalogs, which most changes touch, and takes a second.
ALWAYS = "LocalizationTests"

# First match wins: "swift" selects by type, "build" only builds, "none" affects no unit test job, "package" adds that
# package's own tests, and "unless named" is "none" for a path the DEFINITIONS do not name.
RULES = [
    (r"KeeForge\.xcodeproj/", "none"),  # CI regenerates it
    # The build and the suites the other files select exercise these two; the merge queue runs the rest.
    (r"project\.yml$|\.github/workflows/tests\.yml$", "build"),
    (r"Packages/[^/]+/(Tests|scripts)/", "package"),
    (r"Packages/[^/]+/Sources/.*\.swift$", "package swift"),
    (r"(KeeForge|KeeForgeMac|AutoFillExtension|BrowserHost|KeeForgeTests)/.*\.swift$", "swift"),
    (r"(KeeForgeUITests|KeeForgeMacUITests|TourUITests)/.*\.swift$", "build"),
    (r"(KeeForge/Resources|AutoFillExtension)/.*\.xcstrings$", "build"),
    (r".*\.xcassets/|KeeForge\.icon/", "build"),
    (r".*\.md$|LICENSE$|docs/", "none"),
    (r"ci_scripts/(check|run_perf_gate)\.sh$|BrowserExtension/tools/", "none"),  # tests.yml names them for other jobs
    (r"BrowserExtension/|\.agents/|\.claude/|\.github/|ci_scripts/|scripts/", "unless named"),
]
# Files that say what the jobs run and bundle. An "unless named" path that one of them names affects every test.
DEFINITIONS = ("project.yml", ".github/workflows/tests.yml")

COMMENT = re.compile(r"^\s*//.*$", re.M)
WORD = re.compile(r"[A-Za-z_]\w*")
# Top-level declarations only: nested types and private ones have common names, and are reached through their outer type.
MODIFIERS = r"(?:(?!private|fileprivate)@?\w+(?:\([^)]*\))? )*?"
TYPE = re.compile(rf"^{MODIFIERS}(?:class|struct|enum|protocol|actor|typealias) (\w+)", re.M)
EXTENSION = re.compile(rf"^{MODIFIERS}extension (\w+)(.*?^}}|.*)", re.M | re.S)
FUNCTION = re.compile(rf"^{MODIFIERS}func (\w+)", re.M)
MEMBER = re.compile(rf"^ {{4}}{MODIFIERS}(?:func|var|let) (\w+)", re.M)
SUITE = re.compile(r"\s*(?:@\w+ |final )*class (\w+Tests)\b")


def git(root, *arguments):
    return subprocess.run(["git", *arguments], cwd=root, check=True, capture_output=True, text=True).stdout


def declared(text, app_types):
    """The types, and the other names, that lead to this file's code from elsewhere."""
    text = COMMENT.sub("", text)
    types, others = set(TYPE.findall(text)), set(FUNCTION.findall(text))
    for name, body in EXTENSION.findall(text):
        if name in app_types:
            types.add(name)
        else:  # A system type such as String, whose own name says nothing.
            others |= set(MEMBER.findall(body))
    return types, others


def suites_in(text, platform):
    """The suites a test file declares for one platform's CI build."""
    left_out = {{"ios": "#if os(macOS)", "mac": "#if os(iOS)"}[platform], "#if KEEFORGE_DIRECT_DOWNLOAD"}
    suites, excluded = set(), []
    for line in text.splitlines():
        if line.startswith("#if"):
            excluded.append(line.strip() in left_out)
        elif line.startswith("#else") and excluded:
            excluded[-1] = False  # Naming a suite the build lacks does no harm.
        elif line.startswith("#endif") and excluded:
            excluded.pop()
        elif not any(excluded):
            match = SUITE.match(line)
            if match:
                suites.add(match[1])
    return suites


def rule_for(path, definitions):
    rule = next((rule for pattern, rule in RULES if re.match(pattern, path)), "all")
    if rule == "unless named":
        named = any(re.search(rf"(?<![\w-]){re.escape(path)}(?!\w)", text) for text in definitions)
        return "all" if named else "none"
    return rule


def packages_with_dependents(root, changed):
    manifests = {path.parent.name: path.read_text() for path in root.glob("Packages/*/Package.swift")}
    selected, previous = set(changed), None
    while selected != previous:
        previous = set(selected)
        selected |= {name for name, text in manifests.items() if any(f'"../{other}"' in text for other in previous)}
    return selected


def select(root, platform, base):
    """Returns (mode, suites, packages, reasons)."""
    root = Path(root)
    all_packages = {path.parent.name for path in root.glob("Packages/*/Package.swift")}
    changed = [path for path in git(root, "diff", "--name-only", "--no-renames", "-z", base, "HEAD").split("\0") if path]
    definitions = [(root / path).read_text() for path in DEFINITIONS]
    rules = {path: rule_for(path, definitions) for path in changed}
    unknown = [path for path, rule in rules.items() if rule == "all"]
    if unknown:
        return "all", set(), all_packages, [f"{path} affects every test" for path in unknown]
    if all(rule == "none" for rule in rules.values()):
        return "none", set(), set(), ["no unit test job builds what changed"]

    old = {}
    for path, rule in rules.items():
        if "swift" in rule and git(root, "ls-tree", base, "--", path):
            old[path] = git(root, "show", f"{base}:{path}")
    sources = {path: (root / path).read_text() for path in git(root, "ls-files", "-z", "*.swift").split("\0") if path}
    app_types = set()
    for text in [*sources.values(), *old.values()]:
        app_types |= set(TYPE.findall(COMMENT.sub("", text)))

    mentions = {}  # suite -> every word its file uses
    for path, text in sources.items():
        if path.startswith("KeeForgeTests/") and f'"{Path(path).name}"' not in excluded_sources(definitions[0], platform):
            for suite in suites_in(text, platform):
                mentions[suite] = set(WORD.findall(COMMENT.sub("", text)))

    suites, reasons = {ALWAYS}, []
    for path in (path for path, rule in rules.items() if "swift" in rule):
        text = sources.get(path, "") + "\n" + old.get(path, "")
        own = [suites_in(text, name) for name in TARGETS] if path.startswith("KeeForgeTests/") else []
        # A suite file selects its own suites, those of this platform; a test helper is a source like any other.
        found = set().union(*own) & set(mentions) if any(own) else suites_for(*declared(text, app_types), mentions)
        reasons.append(f"{path}: {', '.join(sorted(found)) or 'no suite mentions it'}")
        suites |= found

    changed_packages = {path.split("/")[1] for path, rule in rules.items() if "package" in rule}
    return "some", suites, packages_with_dependents(root, changed_packages), reasons


def excluded_sources(project, platform):
    """The quoted `excludes` of the Mac test target; the iOS one leaves out no suite."""
    return project[project.index("  KeeForgeMacTests:"):] if platform == "mac" else ""


def suites_for(types, others, mentions):
    found, type_users = set(), set()
    for name in types | others:
        users = {suite for suite, words in mentions.items() if name in words}
        if name in types:
            type_users |= users
            # Short names such as Entry begin many unrelated suites' names.
            found |= {suite for suite in mentions if suite == f"{name}Tests" or (len(name) > 5 and suite.startswith(name))}
        if len(users) <= HUB:
            found |= users
    return found or type_users


def output(platform, mode, suites, packages):
    target = TARGETS[platform]
    tests = [f"-only-testing:{target}/{suite}" for suite in sorted(suites)] or [f"-only-testing:{target}"]
    return "\n".join([f"mode={mode}", f"tests={' '.join(tests)}", f"packages={' '.join(sorted(packages))}"])


def self_test():
    with tempfile.TemporaryDirectory() as directory:
        root = Path(directory)

        def write(files):
            for path, text in files.items():
                (root / path).parent.mkdir(parents=True, exist_ok=True)
                if text is None:
                    (root / path).unlink()
                else:
                    (root / path).write_text(text)

        def commit():
            git(root, "add", "-A")
            git(root, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "x", "--no-gpg-sign")

        def suite(name, body=""):
            return f"final class {name}: XCTestCase {{\n    func test() {{ {body} }}\n}}\n"

        git(root, "init", "-q")
        write({
            "project.yml": '  KeeForgeMacTests:\n      excludes:\n        - "DropTests.swift"\n      - path: BrowserExtension/vectors.json\n',
            ".github/workflows/tests.yml": "run: ci_scripts/used.py\n",
            "Packages/Low/Package.swift": "", "Packages/High/Package.swift": '.package(path: "../Low")',
            "Packages/Low/Sources/Low/Low.swift": "public struct LowType {}\n",
            "KeeForge/Hub.swift": "struct HubType {}\n", "KeeForge/Lonely.swift": "struct LonelyHub {}\n",
            "KeeForge/Leaf.swift": "struct LeafType {}\n", "KeeForge/Text.swift": "extension String {\n    func shout() {}\n}\n",
            "KeeForge/More.swift": "extension LeafType {\n    func extra() {}\n}\n",
            "KeeForge/View.swift": "struct SomeView {}\n",
            "KeeForgeTests/DropTests.swift": suite("DropTests", "LeafType()"),
            "KeeForgeTests/HubTypeTests.swift": suite("HubTypeTests", "HubType()"),
            "KeeForgeTests/MacTests.swift": f"#if os(macOS)\n{suite('MacTests', 'LeafType()')}#endif\n",
            "KeeForgeTests/PhoneTests.swift": f"#if os(iOS)\n{suite('PhoneTests', 'LeafType()')}#endif\n",
            "KeeForge/Else.swift": "struct ElseType {}\n",
            "KeeForgeTests/ElseTests.swift": f"#if os(macOS)\n#else\n{suite('ElseTests', 'ElseType()')}#endif\n",
            "KeeForgeTests/WordTests.swift": suite("WordTests", '"a".shout(); LowType()'),
            **{f"KeeForgeTests/Many{i}Tests.swift": suite(f"Many{i}Tests", "HubType(); LonelyHub()") for i in range(HUB + 1)},
        })
        commit()
        start = git(root, "rev-parse", "HEAD").strip()
        many = {f"Many{i}Tests" for i in range(HUB + 1)}
        edit = "// edited\n"
        cases = [
            # name, changed files, platform, mode, suites besides ALWAYS, packages
            ("own and mentioning suites", {"KeeForge/Leaf.swift": "struct LeafType { }\n"}, "ios", "some", {"DropTests", "PhoneTests"}, set()),
            ("suites the Mac target leaves out", {"KeeForge/Leaf.swift": "struct LeafType { }\n"}, "mac", "some", {"MacTests"}, set()),
            ("a hub selects its own suite", {"KeeForge/Hub.swift": "struct HubType { }\n"}, "ios", "some", {"HubTypeTests"}, set()),
            ("a hub without a suite selects its users", {"KeeForge/Lonely.swift": "struct LonelyHub { }\n"}, "ios", "some", many, set()),
            ("an extension of an app type", {"KeeForge/More.swift": edit}, "mac", "some", {"MacTests"}, set()),
            ("an extension of a system type", {"KeeForge/Text.swift": edit}, "ios", "some", {"WordTests"}, set()),
            ("a suite in an #else", {"KeeForge/Else.swift": edit}, "ios", "some", {"ElseTests"}, set()),
            ("a deleted file", {"KeeForge/Leaf.swift": None}, "mac", "some", {"MacTests"}, set()),
            ("a view no suite mentions", {"KeeForge/View.swift": edit}, "ios", "some", set(), set()),
            ("a changed suite", {"KeeForgeTests/WordTests.swift": suite("WordTests", "1")}, "ios", "some", {"WordTests"}, set()),
            ("a package and its dependents", {"Packages/Low/Sources/Low/Low.swift": "public struct LowType { }\n"}, "mac", "some", {"WordTests"}, {"Low", "High"}),
            ("package tests only", {"Packages/High/Tests/T.swift": edit}, "mac", "some", set(), {"High"}),
            ("strings only", {"KeeForge/Resources/Localizable.xcstrings": "{}"}, "ios", "some", set(), set()),
            ("documentation", {"docs/a.md": "x", "KeeForge/AGENTS.md": "x", "ci_scripts/other.py": "x"}, "ios", "none", None, set()),
            ("a script the jobs run", {"ci_scripts/used.py": "x"}, "ios", "all", None, {"Low", "High"}),
            ("a file the project bundles", {"BrowserExtension/vectors.json": "x"}, "ios", "all", None, {"Low", "High"}),
            ("the project definition", {"project.yml": "  KeeForgeMacTests:\n"}, "ios", "some", set(), set()),
            ("an unknown path", {"New/thing.txt": "x", "docs/a.md": "x"}, "ios", "all", None, {"Low", "High"}),
        ]
        failures = 0
        for name, files, platform, mode, suites, packages in cases:
            git(root, "checkout", "-q", "--detach", start)
            write(files)
            commit()
            expected = (mode, set() if suites is None else suites | {ALWAYS}, packages)
            actual = select(root, platform, start)[:3]
            if actual != expected:
                failures += 1
                print(f"FAIL {name}: expected {expected}, got {actual}")
    whole = output("mac", "all", set(), {"B", "A"})
    if whole != "mode=all\ntests=-only-testing:KeeForgeMacTests\npackages=A B":
        failures += 1
        print(f"FAIL output: {whole}")
    print(f"affected_tests self-test: {len(cases) + 1 - failures} passed, {failures} failed")
    return 1 if failures else 0


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--platform", choices=TARGETS)
    parser.add_argument("--base", help="the commit to compare HEAD with")
    parser.add_argument("--self-test", action="store_true")
    arguments = parser.parse_args()
    if arguments.self_test:
        return self_test()
    if not arguments.platform or not arguments.base:
        parser.error("--platform and --base are required")
    mode, suites, packages, reasons = select(".", arguments.platform, arguments.base)
    print("\n".join(reasons), file=sys.stderr)
    print(output(arguments.platform, mode, suites, packages))
    return 0


if __name__ == "__main__":
    sys.exit(main())
