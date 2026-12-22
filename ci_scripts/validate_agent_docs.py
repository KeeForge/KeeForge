#!/usr/bin/env python3
"""Fail when an AGENTS.md has text after "## See also": per-change notes pile up there and load into every session."""

import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
LINK_BULLET = re.compile(r"- (?:`|\[)")


def violations(path: str, text: str) -> list[str]:
    failures, in_see_also = [], False
    for number, line in enumerate(text.splitlines(), 1):
        if line.startswith("## "):
            in_see_also = line.strip() == "## See also"
        elif in_see_also and line.strip() and not LINK_BULLET.match(line):
            failures.append(f"{path}:{number}: only links go under See also; put a rule in its own section")
    return failures


def main() -> int:
    assert violations("A", "## See also\n\n- `b.md`\n- A rule.")
    assert not violations("A", "- A rule.\n## See also\n- `b.md`\n- [c](c.md)")
    files = subprocess.run(
        ["git", "ls-files", "-z", "AGENTS.md", "*/AGENTS.md"], cwd=ROOT, check=True, capture_output=True, text=True
    ).stdout.split("\0")
    failures = [f for path in files if path for f in violations(path, (ROOT / path).read_text())]
    print("\n".join(failures) or "AGENTS.md checks passed", file=sys.stderr if failures else sys.stdout)
    return bool(failures)


if __name__ == "__main__":
    sys.exit(main())
