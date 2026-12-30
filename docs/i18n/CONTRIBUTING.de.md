# Mitwirken bei KeeForge

<a href="../../CONTRIBUTING.md">English</a> | Deutsch | <a href="CONTRIBUTING.fr.md">Français</a> | <a href="CONTRIBUTING.es.md">Español</a> | <a href="CONTRIBUTING.zh-Hans.md">简体中文</a> | <a href="CONTRIBUTING.zh-Hant.md">繁體中文</a> | <a href="CONTRIBUTING.ja.md">日本語</a> | <a href="CONTRIBUTING.it.md">Italiano</a> | <a href="CONTRIBUTING.ru.md">Русский</a>

Danke, dass du KeeForge besser machst.

## Bevor du loslegst

- Öffne bei größeren Änderungen zuerst ein Issue, damit Umfang und Vorgehen besprochen werden können.
- Lies [`AGENTS.md`](../../AGENTS.md) und danach die ordnerlokale `README.md`, die dem Code am nächsten liegt, den du ändern willst.
- Halte Änderungen fokussiert. Sicherheitsrelevante Änderungen an Parser, Writer, Krypto, Geheimnisverwaltung und Speicherpfaden erfordern gezielte Tests.
- Wenn du die Nachrichten zwischen der Browsererweiterung, ihrem Native-Messaging-Host und der Mac-App änderst, aktualisiere [`docs/browser-bridge-protocol.md`](../../docs/browser-bridge-protocol.md) im selben Commit. Änderst du, welche Origins akzeptiert werden oder welche Einträge zu einer Website passen, aktualisiere auch die Konformitäts-Fixtures in [`TestFixtures/browser-bridge/`](../../TestFixtures/browser-bridge/).

## Voraussetzungen

- iOS 18+ und macOS 15+
- Xcode 26+
- [XcodeGen](https://github.com/yonaskolb/XcodeGen)
- Swift 6 mit Strict Concurrency
- Swift-Package-Abhängigkeiten: [argon2](https://github.com/P-H-C/phc-winner-argon2), [SwiftyDropbox](https://github.com/dropbox/SwiftyDropbox), [Microsoft Authentication Library](https://github.com/AzureAD/microsoft-authentication-library-for-objc), [swift-psl](https://github.com/ameshkov/swift-psl), [YubiKit](https://github.com/Yubico/yubikit-swift) und das mitgelieferte [KeeForgeTwofish](../../Vendor/KeeForgeTwofish)-Paket
- Nur für die Browsererweiterung in `BrowserExtension/`: Node.js mit WebCrypto-X25519, Python 3 zum Paketieren sowie Chrome und Firefox für die Prüfungen in echten Browsern; keine npm-Pakete

## Aus dem Quellcode bauen

```bash
cp BuildConfig.local.example.xcconfig BuildConfig.local.xcconfig
# Für Builds mit Cloud-Anbietern DROPBOX_APP_KEY und ONEDRIVE_CLIENT_ID eintragen.
xcodegen generate
open KeeForge.xcodeproj
```

Für iPhone und iPad wähle einen Simulator oder ein Gerät mit iOS 18+ und starte das Schema `KeeForge`. Für Mac starte das Schema `KeeForgeMac` auf macOS 15 oder neuer.

Für die Verifikation über die Kommandozeile bevorzuge den kleinsten relevanten Test-Ausschnitt:

```bash
xcodebuild test -project KeeForge.xcodeproj -scheme KeeForge \
  -destination 'platform=iOS Simulator,name=iPhone 17 Pro' \
  -only-testing:KeeForgeTests/DatabaseViewModelTests -quiet

xcodebuild test -project KeeForge.xcodeproj -scheme KeeForgeMac \
  -destination 'platform=macOS' \
  -only-testing:KeeForgeMacTests/DatabaseViewModelTests -quiet
```

Die Mac-Browsererweiterung in `BrowserExtension/` ist reines JavaScript ohne Pakete. `tools/ci.sh` führt alle ihre Prüfungen aus, auch in echtem Chrome und Firefox; ihre Node-Tests allein sind die schnelle Teilmenge:

```bash
BrowserExtension/tools/ci.sh
cd BrowserExtension && node --test
```

Wie du sie in einen Browser lädst und was jede Prüfung abdeckt, steht in [`BrowserExtension/README.md`](../../BrowserExtension/README.md).

## Entwicklungs-Workflow

1. Forke das Repository und erstelle einen Topic-Branch von `main`.
2. Mache die kleinste zusammenhängende Änderung, die das Problem löst.
3. Ergänze oder aktualisiere Tests und nutze dabei das kleinste relevante Test-Target sowie `-only-testing:`.
4. Trage benutzerrelevante Hinweise zu Features und Bugfixes für alle Plattformen unter `## Unreleased` in [`CHANGELOG.md`](../../CHANGELOG.md) ein.
5. Öffne einen Pull Request, der die Verhaltensänderung beschreibt und erklärt, wie sie verifiziert wurde.

Ein Maintainer reviewt jeden Pull Request, bevor er gemergt wird. KeeForge nutzt Squash-Merges — halte den Pull Request also fokussiert und gib ihm einen klaren Titel.

### Welchen Branch anvisieren

Ziel ist standardmäßig `main` — für alles.

Während ein Release vorbereitet wird, gibt es zusätzlich einen aktiven `release/{major}.{minor}`-Branch, der
auf TestFlight soakt. Ziele nur dann auf diesen Branch, wenn ein Maintainer dich darum bittet — er ist
Fixes für Bugs vorbehalten, die im Release-Kandidaten gefunden wurden, und jeder Commit dort erzwingt einen
neuen Build und startet das Testfenster neu. Maintainer portieren diese Fixes separat nach `main`; reiche
dieselbe Änderung nicht gegen beide Branches ein.

Drei Status-Checks müssen bestehen, bevor ein Pull Request gemergt werden kann:

- **unit-tests** — führt die Unit-Suite `KeeForgeTests` über GitHub Actions auf einem iOS-Simulator aus.
- **macos-unit-tests** — führt die geteilten Unit-Tests als `KeeForgeMacTests` unter macOS aus.
- **DCO** — prüft, ob jeder Commit signiert (Sign-off) ist (siehe unten).

Pull Requests führen außerdem den Check **browser-extension** aus, `BrowserExtension/tools/ci.sh` gegen einen Ersatz für die Mac-App; er ist noch nicht verpflichtend.

## Developer Certificate of Origin

KeeForge nutzt das [Developer Certificate of Origin 1.1](https://developercertificate.org/) (DCO). Mit dem Sign-off eines Commits bestätigst du, dass du das Recht hast, den Beitrag unter der Open-Source-Lizenz dieses Repositorys einzureichen.

Signiere jeden Commit mit Gits Option `-s`:

```bash
git commit -s -m "fix: describe the change"
```

Das hängt einen Trailer wie diesen an die Commit-Nachricht an:

```text
Signed-off-by: Dein Name <deine.email@example.com>
```

Der Sign-off ist eine Bestätigung, keine kryptografische Signatur; `git commit -s` ist etwas anderes als `git commit -S`.

Wenn bereits Commits ohne Sign-off existieren, ergänze ihn beim Rebase auf den aktuellen `main`-Branch:

```bash
git fetch origin
git rebase --signoff origin/main
```

Da ein Rebase die Commit-Historie umschreibt, aktualisiere den Contributor-Branch danach bei Bedarf mit `git push --force-with-lease`.

## Lizenzierung

Mit dem Einreichen eines Beitrags stimmst du zu, dass er unter denselben GNU-GPL-Bedingungen lizenziert wird, die auch dieses Repository abdecken. Außerdem sicherst du zu, dass du den Beitrag selbst erstellt hast oder anderweitig das Recht hast, ihn unter diesen Bedingungen einzureichen.

Reiche keinen Code aus einer inkompatiblen Quelle ein. Weise im Pull Request auf Code Dritter, generierte Assets oder anderes Material mit eigenen Lizenz- oder Attributionsanforderungen hin.

---

Die übrige Entwicklerdokumentation — [`AGENTS.md`](../../AGENTS.md) und die ordnerlokalen `README.md`-Dateien — wird nur auf Englisch gepflegt. Maßgeblich ist im Zweifel die [englische Fassung dieses Dokuments](../../CONTRIBUTING.md).
