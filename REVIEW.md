# Code Review

What a KeeForge review looks for. `AGENTS.md` and the changed folder's `AGENTS.md` hold the rules the code has to follow.

## What is important

KeeForge holds people's only copy of their passwords, so rank these first:

- **Data loss or corruption.** Trace save, sync, merge and rekey through cancellation, background locking, concurrent edits, partial failures and recovery, with on-disk data from shipped versions.
- **Secret exposure.** Plaintext reaching disk, logs, the clipboard, the network, another process or a web page; authentication or lock gates that can be skipped.
- **KDBX compatibility.** Files other KeePass apps cannot open, or data they wrote that KeeForge drops.
- **A broken unlock, AutoFill or save** on a shipped platform.

Label everything else as minor, and report at most five minor findings.

## How to review

- Review the current PR head, the full diff, and affected callers. On re-review, verify earlier findings in code and check for new regressions; recheck the head before posting or approving.
- Look closely at changes to the stable core listed in `AGENTS.md`, the save paths (`KeeForge/Services/AGENTS.md`) and the browser bridge (`docs/threat-model.md`).
- Check iPhone, iPad, Mac, and AutoFill parity where affected. Shared SwiftUI and passing unit tests do not establish native layout, keyboard/focus behavior, or usable recovery actions. Check localized copy against the actual behavior.
- For browser extension changes, check Chrome and Firefox: they differ in visibility tracking, document targeting and extension URLs (`BrowserExtension/DESIGN.md`), and Node tests do not establish real-browser behavior.
- Use focused tests or production-code reproductions for suspected bugs. Regression tests should fail on the broken behavior and exercise relevant persistence/cache effects, not mock them away. Check KDBX interoperability when format or save behavior changes.
- When a bug follows a pattern, search for its other instances and report them together.
- Skip what checks already cover (`ci_scripts/check.sh`), the generated `KeeForge.xcodeproj` and `TestFixtures/Merge/`, and pure reordering in `.xcstrings`.

## Reporting

- Order findings by severity. Give each a file and line, the trigger, the user impact, and the evidence.
- State the reviewed revision, the validation performed, and the remaining UI, device and hardware gaps; skipped tests and green CI do not prove untested behavior.
- When asked to post findings, use inline comments on the relevant code. Post reviews, approve, or resolve discussions only within the user's authorization.
