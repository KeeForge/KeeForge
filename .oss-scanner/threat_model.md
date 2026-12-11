# Threat model

KeeForge maintains its full threat model in `docs/threat-model.md`: assets, trust boundaries, assumptions, known limitations, attacker stories and severity calibration. Read it first. `SECURITY.md` lists what is in and out of scope, and `KeeForgeMac/SECURITY.md` covers the Mac-only boundaries: sandbox, SSH agent, browser bridge and direct-build updates. Each folder's `AGENTS.md` records that folder's invariants.

## What this project does and where untrusted input enters
- KeeForge is a KeePass password manager for iPhone, iPad and Mac. It reads and writes KDBX 4.x, reads KDBX 3.1, and ships AutoFill extensions plus a Chrome/Firefox extension that talks to the Mac app through an embedded native-messaging host.
- Untrusted input: database files and key files from any source (before and after decryption: someone who knows the key can still plant hostile content), imported files, cloud and WebDAV/FTP server responses, requesting apps and websites in AutoFill, web pages the browser extension's content script runs on, local processes that reach the Mac's SSH agent or browser-bridge sockets, and update feeds.

## Components that matter most / least
- Most: the KDBX container, crypto and key files (`Packages/KDBXKit`), XML parsing and protected values (`Packages/KDBXXML`), save, backup and sync integrity (`KeeForge/Services/Persistence`, `KeeForge/Services/Cloud`), unlock and saved-key handling (`KeeForge/Services/Security`), AutoFill credential release (`AutoFillExtension`, shared by iOS and Mac), and the browser bridge (`BrowserExtension/src`, `BrowserHost`, the app side under `KeeForgeMac`).
- Also in scope: TOTP (`Packages/OneTimeCodes`), site matching (`Packages/SiteMatching`), remote transports (`Packages/RemoteFileTransports`) and the vendored Twofish code (`Vendor/KeeForgeTwofish`).
- Least: SwiftUI layout, localization catalogs, docs, test helpers and scripts under `scripts/` and `ci_scripts/`.

## How to exercise it
- This image runs Linux, and the apps need Xcode. Built here: `Packages/SiteMatching` (`swift test --package-path Packages/SiteMatching`) and `Vendor/KeeForgeTwofish`. The browser extension's tests run with `cd BrowserExtension && node --test`, and `BrowserExtension/tools/mock-host.mjs` stands in for the app.
- KDBXKit, KDBXXML, OneTimeCodes and RemoteFileTransports use CryptoKit, CommonCrypto, Security or Network and do not build on Linux. Their tests and fixtures are under each package's `Tests/` directory; the app's tests are under `KeeForgeTests/`.
- The browser bridge's wire contract is `docs/browser-bridge-protocol.md`, with shared conformance fixtures in `TestFixtures/browser-bridge/`.

## How you rate severity
- Use the "Severity calibration" table at the end of `docs/threat-model.md`. In short: Critical is broadly reachable extraction of unlocked vault secrets or an update-signature bypass. High is an authentication bypass that releases vault contents, a passkey used for the wrong relying party, a browser-bridge or AutoFill release to the wrong site or app, or code execution from a vault or key file opened through an ordinary supported flow. Medium is recoverable vault unavailability an attacker can trigger, data loss from a realistic save or sync race, or meaningful metadata leakage. Low is limited non-secret disclosure.
- Memory-safety bugs in the C code (Twofish, Argon2) reached from a file that has not yet been authenticated are High. A parser crash on attacker-supplied bytes with no memory corruption is Medium if it blocks a vault from opening, otherwise Low.
- A save or merge that silently loses or corrupts vault data is at least Medium. A conflict the saver correctly refuses is a working control, not a bug.

## Anything to leave alone
- The out-of-scope list in `SECURITY.md`: third-party services, jailbroken devices, physical access to an unlocked device, and weaknesses in the KDBX format itself.
- Anything that needs control of an already unlocked app process, or root or kernel access.
- Behavior already listed under "Assumptions, limitations, and open questions" in `docs/threat-model.md` (for example FTP's plaintext transport, OneDrive's large-upload conflict window, plaintext held briefly while a database opens or saves), unless the code does worse than the stated limitation.
- Favicon requests to DuckDuckGo when the user turns them on, and copying a secret the user chose to copy.
