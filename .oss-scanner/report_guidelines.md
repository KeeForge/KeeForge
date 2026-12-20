# How we would like reports written

## Layout and length
- Under one page, with these sections in this order: Summary, Severity, Affected platforms, Trigger, Impact, Evidence, Suggested fix.
- One root cause per report. Start the title with the component, for example "KDBXKit: ..." or "Browser extension: ...".

## What every report should state
- The exact file and line of the faulty code, and the path from the untrusted input (see `.oss-scanner/threat_model.md`) to that code.
- The attacker's starting position: what they control and what they must already know or have, such as the database key, a local process, or a malicious web page.
- Affected platforms: iPhone/iPad app, Mac app, iOS or Mac AutoFill, Mac browser bridge, or browser extension (Chrome, Firefox or both).
- The severity, using the "Severity calibration" table in `docs/threat-model.md`, and the row it matches.
- Whether a reproduction actually ran in this image or the finding comes only from reading the code. Most of the app builds only with Xcode, so state which. Do not present an untested Apple-platform path as reproduced.
- If the finding contradicts something `docs/threat-model.md` claims, quote the claim.

## Style
- Plain Markdown with code blocks for reproducers; no tables.
- State facts and evidence. Leave out generic background on password managers or vulnerability classes.
