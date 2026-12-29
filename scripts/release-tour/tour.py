#!/usr/bin/env python3
"""The release tour's checklist: which tests cover it, and what their logs say.

    tour.py tests ios|mac           the -only-testing identifiers of a platform's tour
    tour.py summary [--platform ios|mac|upgrade|upgrade-cloud ...] LOG...
                                    a markdown table with one row per checklist item, from xcodebuild
                                    logs or folders of them; exit 1 unless every covered item passed
    tour.py check                   checks that TourUITests/checklist.json and the tests agree

An item passes when every step declared for it in TourUITests and every suite test listed for it in
checklist.json ran and passed. A declared step without a result is NOT RUN, so a crash cannot pass.
An item with a "service" is covered by the serviceStep steps, which run once per server kind.
A step or test that ran more than once counts by its last result; an earlier failure is shown.
Standard library only.
"""

import argparse
import json
import re
import sys
from collections import defaultdict
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
TOUR = ROOT / "TourUITests"
UPGRADES = {"upgrade": "UpgradeCheckUITests", "upgrade-cloud": "UpgradeCloudCheckUITests"}
TARGETS = {"ios": "KeeForgeTourUITests", "mac": "KeeForgeMacTourUITests"}
FOLDERS = {"ios": "iOS", "mac": "Mac"}
STEP = re.compile(r'\bstep\("([^"]+)", "([^"]+)"\)')
SERVICE_STEP = re.compile(r'\bserviceStep\(service, "([^"]+)"\)')
CLASS = re.compile(r"^(?:final )?class (\w+)\s*:\s*(\w+)", re.M)
TEST_CASE = re.compile(r"^Test Case '-\[(\w+)\.(\w+) (\w+)\]' (passed|failed)")
PLATFORM_NAMES = {"ios": "iPhone/iPad", "mac": "Mac", "upgrade": "Upgrade", "upgrade-cloud": "Cloud upgrade"}


def load_items():
    return json.loads((TOUR / "checklist.json").read_text())["items"]


def sources(platform):
    if platform in UPGRADES:
        return [TOUR / f"iOS/{UPGRADES[platform]}.swift"]
    return [path for path in sorted((TOUR / FOLDERS[platform]).glob("*.swift")) if path.stem not in UPGRADES.values()]


def declared_steps(platform):
    """item id -> step titles, in source order. A title with an interpolation is a pattern."""
    steps = defaultdict(list)
    for path in sources(platform):
        for item, title in STEP.findall(path.read_text()):
            if title not in steps[item]:
                steps[item].append(title)
        titles = SERVICE_STEP.findall(path.read_text())
        for item in load_items():
            if titles and "service" in item:
                steps[item["id"]] += titles
    return steps


def test_classes(platform):
    names = []
    for path in sources(platform):
        parts = CLASS.split(path.read_text())
        for index in range(1, len(parts), 3):
            if re.search(r"^    func test\w+\(", parts[index + 2], re.M):
                names.append(parts[index])
    return names


def suite_tests(item, platform):
    return item.get("tests", {}).get(platform, [])


def tests(platform):
    identifiers = [f"{TARGETS[platform]}/{name}" for name in test_classes(platform)]
    for item in load_items():
        identifiers += [test for test in suite_tests(item, platform) if test not in identifiers]
    return identifiers


def read_logs(paths):
    files = []
    for path in map(Path, paths):
        files += sorted(path.rglob("*.log")) if path.is_dir() else [path]
    if not files:
        sys.exit("no logs found")
    steps, suites, destinations = defaultdict(list), defaultdict(list), defaultdict(set)
    for file in files:
        for line in file.read_text(errors="replace").splitlines():
            found = line.find("TOUR|")
            if found >= 0:
                fields = line[found:].split("|", 5)
                if len(fields) == 6:
                    _, result, destination, item, title, detail = fields
                    platform = "mac" if destination.startswith("Mac") else "ios"
                    destinations[platform].add(destination)
                    steps[(platform, item, title)].append((result, detail))
                continue
            match = TEST_CASE.match(line)
            if match:
                target, name, test, result = match.groups()
                suites[(target, name)].append((test, result))
    return steps, suites, destinations


def suite_result(suites, identifier):
    target, name, *test = identifier.split("/")
    last = {}
    failed_before = False
    for ran, result in suites.get((target, name), []):
        if not test or test[0] == ran:
            failed_before |= last.get(ran) == "failed"
            last[ran] = result
    if not last:
        return "NOT RUN", ""
    failed = sorted(ran for ran, result in last.items() if result == "failed")
    if failed:
        return "FAIL", ", ".join(failed)
    return "PASS", "passed on a rerun" if failed_before else ""


def step_result(steps, platform, item, title):
    pattern = re.compile(re.sub(r"\\\\\\\(.*?\\\)", ".+", re.escape(title)))
    results = [result for (where, which, name), found in steps.items()
               if (where, which) == (platform, item) and pattern.fullmatch(name) for result in [found]]
    if not results:
        return "NOT RUN", ""
    for found in results:
        if found[-1][0] != "PASS":
            return found[-1]
    if any(result != "PASS" for found in results for result, _ in found):
        return "PASS", "passed on a rerun; " + results[0][-1][1]
    return results[0][-1]


def summary(platforms, paths):
    steps, suites, destinations = read_logs(paths)
    if not platforms:
        platforms = [platform for platform in ("ios", "mac") if destinations[platform]]
        platforms += [name for name in UPGRADES if any(item == name for _, item, _ in steps)]
    ran = sorted(set().union(*destinations.values())) if destinations else []
    print(f"Release tour on {', '.join(ran) or 'no destination'}\n")
    print("| Item | " + " | ".join(PLATFORM_NAMES[platform] for platform in platforms) + " | Still by hand |")
    print("| --- |" + " --- |" * (len(platforms) + 1))
    problems, evidence, complete = [], [], True
    for item in load_items():
        cells = []
        for platform in platforms:
            if platform not in item["platforms"]:
                cells.append("–")
                continue
            where = "ios" if platform in UPGRADES else platform
            checks = [(title, step_result(steps, where, item["id"], title)) for title in declared_steps(platform)[item["id"]]]
            checks += [(test, suite_result(suites, test)) for test in suite_tests(item, platform)]
            states = [result for _, (result, _) in checks]
            state = "FAIL" if "FAIL" in states else "NOT RUN" if "NOT RUN" in states else "PASS"
            complete &= state == "PASS"
            cells.append(state if state == "PASS" else f"**{state}**")
            for title, (result, detail) in checks:
                line = f"- {item['id']}, {PLATFORM_NAMES[platform]}, {title}: {result}" + (f". {detail}" if detail else "")
                (evidence if result == "PASS" else problems).append(line)
        if set(cells) - {"–"} or (item.get("manual") and not set(platforms) <= set(UPGRADES)):
            print(f"| {item['title']} (`{item['id']}`) | " + " | ".join(cells) + f" | {item.get('manual', '')} |")
    if problems:
        print("\nNot passed:\n\n" + "\n".join(problems))
    print("\nEvidence:\n\n" + "\n".join(evidence))
    return complete


def check():
    items = {item["id"]: item for item in load_items()}
    errors = []
    for platform in ("ios", "mac", *UPGRADES):
        steps = declared_steps(platform)
        errors += [f"{platform}: step for unknown item '{item}'" for item in steps if item not in items]
        for name, item in items.items():
            covered = bool(steps.get(name) or suite_tests(item, platform))
            if covered != (platform in item["platforms"]):
                errors.append(f"{platform}: '{name}' is {'covered but not listed' if covered else 'listed but not covered'}")
        for path in sources(platform):
            calls = len(re.findall(r"^\s*(?:try )?(?:step|serviceStep)\(", path.read_text(), re.M))
            literal = len(re.findall(r'^\s*(?:try )?(?:step\("[^"]+"|serviceStep\(service), "[^"]+"\)', path.read_text(), re.M))
            if calls != literal:
                errors.append(f"{path.name}: every step needs a literal item and title")
    for item in items.values():
        if "service" in item:
            if item["id"] != f"everyday-{item['service']}":
                errors.append(f"'{item['id']}': an item with a service is named everyday-<service>")
            for platform in item["platforms"]:
                if not any(re.search(rf"service: TourServer.Service {{ \.{item['service']} }}\n    func test", path.read_text()) for path in sources(platform)):
                    errors.append(f"{platform}: no test runs the everyday steps on {item['service']}")
        for platform, identifiers in item.get("tests", {}).items():
            for identifier in identifiers:
                target, name, *_ = identifier.split("/")
                if not any(re.search(rf"\bclass {name}\b", path.read_text()) for path in (ROOT / target).glob("*.swift")):
                    errors.append(f"{identifier} does not exist")
    if errors:
        sys.exit("Release tour check failed:\n" + "\n".join(errors))
    print(f"Release tour check passed: {len(items)} items")


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    commands = parser.add_subparsers(dest="command", required=True)
    commands.add_parser("tests").add_argument("platform", choices=("ios", "mac"))
    summarize = commands.add_parser("summary")
    summarize.add_argument("--platform", action="append", choices=("ios", "mac", *UPGRADES), default=[])
    summarize.add_argument("logs", nargs="+")
    commands.add_parser("check")
    arguments = parser.parse_args()
    if arguments.command == "tests":
        print("\n".join(tests(arguments.platform)))
    elif arguments.command == "summary":
        sys.exit(0 if summary(arguments.platform, arguments.logs) else 1)
    else:
        check()


if __name__ == "__main__":
    main()
