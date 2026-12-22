#!/usr/bin/env python3
"""Check source, target-membership and test-suite boundaries before generated projects reach local or CI builds."""

import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]

COMPATIBILITY_TESTS = "KeeForgeTests/KDBXCompatibilityTests.swift"
# The KeePassXC format gate runs this whole class; cloud upload, journal and sync flows have their own suites.
CLOUD_MACHINERY = re.compile(
    r"\b(?:PendingUploadQueue|PendingUploadDrainer|CloudDatabaseSaver|CloudSyncCoordinator|LiveUploads"
    r"|CloudUpload\w*|\w+CloudProvider|DatabaseListStore\.addCloud)\b"
)

# String and comment contents, blanked so the rules below see only code.
NON_CODE = re.compile(
    r'"""(?:\\.|(?!""").)*"""|#"(?:(?!"#).)*"#|"(?:\\.|[^"\\\n])*"|//[^\n]*|/\*.*?\*/', re.DOTALL
)
LEGACY_SWIFTUI = re.compile(r"\bObservableObject\b|@Published\b|\bNavigationView\b")
FORCE_UNWRAP = re.compile(r"(?<=[\w)\]}])!(?!=)|\b(?:try|as)!")
# `URL(string: "literal")!`, and the implicitly unwrapped types in AppKit override signatures.
ALLOWED_UNWRAP = re.compile(r'\bURL\(string: ""\)!|(?::|->) (?:[A-Z][\w.]*|\(any [\w.]+\))!')
ALLOW_LIST = re.compile(r"# >>> SHARED AUTOFILL ALLOW-LIST.*?\n(.*?)# <<< SHARED AUTOFILL ALLOW-LIST", re.DOTALL)


def app_sources() -> list[Path]:
    files = subprocess.run(
        ["git", "ls-files", "-z", "--cached", "--others", "--exclude-standard", "*.swift"],
        cwd=ROOT, check=True, capture_output=True, text=True,
    ).stdout.split("\0")
    skipped = ("scripts/", "ci_scripts/", "Vendor/")
    return [ROOT / f for f in files if f and "Tests" not in f and not f.startswith(skipped) and (ROOT / f).exists()]


def code_violations(path: str, source: str) -> list[str]:
    code = NON_CODE.sub(lambda match: ('""' if match[0][0] in '"#' else "") + "\n" * match[0].count("\n"), source)
    failures = []
    for number, line in enumerate(code.splitlines(), 1):
        if match := LEGACY_SWIFTUI.search(line):
            failures.append(f"{path}:{number}: use @Observable and NavigationStack, not {match[0]}")
        if FORCE_UNWRAP.search(ALLOWED_UNWRAP.sub("", line)):
            failures.append(f"{path}:{number}: no force unwraps, try! or as! outside tests")
    return failures


def allow_list_violations(project: str) -> list[str]:
    lists = [
        [line.strip() for line in block.splitlines() if line.strip() and not line.strip().startswith("#")]
        for block in ALLOW_LIST.findall(project)
    ]
    if len(lists) != 2 or not lists[0]:
        return ["project.yml: expected two marked shared AutoFill allow-lists"]
    if lists[0] == lists[1]:
        return []
    different = sorted(set(lists[0]) ^ set(lists[1])) or ["same entries, different order"]
    return ["project.yml: the iOS and Mac shared AutoFill allow-lists differ: " + "; ".join(different)]


def violations(path: str, source: str) -> list[str]:
    failures = []
    for number, line in enumerate(source.splitlines(), 1):
        if path.startswith("KeeForge/ViewModels/") and re.match(
            r"\s*(?:@\w+\s+|public\s+|internal\s+)?import\s+(?:SwiftUI|AppKit)\b", line
        ):
            failures.append(f"{path}:{number}: view models must not import SwiftUI or AppKit")
        if path == "KeeForge/Views/Settings/SettingsView.swift" and re.search(
            r"\bSettingsService\.\w+\s*=(?!=)", line
        ):
            failures.append(f"{path}:{number}: persist preferences through AppSettingsViewModel")
        if path == COMPATIBILITY_TESTS and (match := CLOUD_MACHINERY.search(line)):
            failures.append(
                f"{path}:{number}: {match.group(0)} drives cloud saving; KDBXCompatibilityTests is the KeePassXC "
                "format gate, so put this test in a cloud suite such as CloudSaveReopenTests"
            )
    return failures


def self_test():
    checks = [
        ("KeeForge/ViewModels/FutureWorkflow.swift", "import SwiftUI", True),
        ("KeeForge/ViewModels/FutureWorkflow.swift", "@preconcurrency import SwiftUI", True),
        ("KeeForge/ViewModels/FutureWorkflow.swift", "import AppKit", True),
        ("KeeForge/ViewModels/FutureWorkflow.swift", "import Foundation\nimport Observation", False),
        ("KeeForge/Views/Settings/SettingsView.swift", "SettingsService.clipboardTimeout = value", True),
        ("KeeForge/Views/Settings/SettingsView.swift", "SettingsService.clipboardTimeout == value", False),
        ("KeeForge/Views/Entry/EntryEditView.swift", "import SwiftUI", False),
        (COMPATIBILITY_TESTS, "try PendingUploadQueue.update(stored)", True),
        (COMPATIBILITY_TESTS, "let provider = GoogleDriveCloudProvider()", True),
        (COMPATIBILITY_TESTS, "try DatabaseListStore.addCloud(provider: p)", True),
        (COMPATIBILITY_TESTS, "try await AutoFillSaveCoordinator.saveNewEntry(draftPayload: d)", False),
        ("KeeForgeTests/CloudSaveReopenTests.swift", "try PendingUploadQueue.update(stored)", False),
    ]
    for path, source, expected in checks:
        assert bool(violations(path, source)) == expected, (path, source)
    code_checks = [
        ("class A: ObservableObject {}", True),
        ("@Published var a = 1", True),
        ("NavigationView { }", True),
        ("// NavigationView was here", False),
        ("let a = b!", True),
        ("let a = b![0]", True),
        ("let a = f()!.c", True),
        ("let a = try! f()", True),
        ("let a = b as! C", True),
        ('let a = URL(string: "https://example.com")!', False),
        ("let a = URL(string: text)!", True),
        ("func f(_ panel: QLPreviewPanel!) -> (any QLPreviewItem)! {", False),
        ("if a != b, !c { }", False),
        ('let a = "Done!"', False),
        ('let a = """\nHi there!\n"""\nlet b = c!', True),
        ("/* a! */ let b = 1", False),
    ]
    for source, expected in code_checks:
        assert bool(code_violations("App.swift", source)) == expected, source
    marked = "# >>> SHARED AUTOFILL ALLOW-LIST >>>\n# note {0}\n- path: {1}\n# <<< SHARED AUTOFILL ALLOW-LIST <<<\n"
    assert not allow_list_violations(marked.format(1, "A") + marked.format(2, "A"))
    assert allow_list_violations(marked.format(1, "A") + marked.format(1, "B"))
    assert allow_list_violations(marked.format(1, "A"))


def main() -> int:
    if "--self-test" in sys.argv:
        self_test()
    paths = sorted((ROOT / "KeeForge/ViewModels").rglob("*.swift"))
    paths.append(ROOT / "KeeForge/Views/Settings/SettingsView.swift")
    paths.append(ROOT / COMPATIBILITY_TESTS)
    failures = [
        failure
        for path in paths
        for failure in violations(str(path.relative_to(ROOT)), path.read_text())
    ]
    for path in app_sources():
        failures += code_violations(str(path.relative_to(ROOT)), path.read_text())
    failures += allow_list_violations((ROOT / "project.yml").read_text())
    if failures:
        print("\n".join(failures), file=sys.stderr)
        return 1
    print("Source, target-membership and test-suite boundary checks passed")
    return 0


if __name__ == "__main__":
    sys.exit(main())
