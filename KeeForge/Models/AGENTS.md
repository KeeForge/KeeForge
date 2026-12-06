# Models

**Scope:** the KDBX model layer (mapping the database XML to the model, merge, draft edits) over `Packages/KDBXKit`, which owns the container and crypto, `Packages/KDBXXML`, which owns the XML document, and `Packages/OneTimeCodes`, which owns TOTP, Base32, and `otpauth` parsing, and the value types the app and both AutoFill extensions share. The most security-sensitive folder in the repo. Foundation/CryptoKit only (plus `os` for `PerformanceSignpost`): no UIKit/AppKit, no `@MainActor`; callers run parsing, KDF, and merge off the main actor.

## Ownership

The root `AGENTS.md` lists the stable-core files and when they may change. Most invariants are explained at their site; read the type's header comment before editing it. What is easy to get wrong:

- KDBXXML owns all XML reading and emission and KDBXKit owns framing, header, and key derivation. `KDBXParser` (document → model) and `KDBXWriter` (model → document) are the only seams between them and the model, and KeeForge types never enter either package. Nothing else builds KDBX bytes.
- The mapping is where KeeForge's reading of the format lives: which `<String>` keys are standard fields, the TOTP formats, the diverted passkey PEM, the order KeeForge writes strings in, and sealing secrets under the session key. Both packages throw plain errors; their localized text lives in `KDBXKit+Localization.swift` and `KDBXXML+Localization.swift`.
- `DatabaseDraft` is the only way to change a tree. `KPGroup` is a reference type: copy through `deepCopy()` before staging a change.
- A structured field is one the writer emits from the model. Everything else is replayed from `unknownXML` at its recorded insertion index, and its model property is a read-only display copy: an entry's `customIconUUID`, `expiryTime` / `expires`, and all of `Meta/CustomIcons`. Edit those by splicing the preserved XML (`EntryExpiryXML`, `CustomIconXML`, the draft's icon edits) and update the display copy in the same edit.
- `EntryHistoryTrimmer` is the one `HistoryMaxItems` / `HistoryMaxSize` policy, shared by the draft and the merger so they cannot disagree about which versions survive.
- `TagNormalizer` is edit-side only. Parsed `tags` are never deduped, reordered, or rewritten on read; the parser has its own dedupe-free split.
- `PerformanceSignpost` is the one way to mark unlock, save, and lock phases for Instruments. Its intervals carry only a `Phase` case's fixed name, never data (titles, user names, URLs, file names, secrets); add a case for a new phase. `scripts/perf/` symlinks the parser, writer, and model files to time them, so a new dependency of those files needs a symlink there (`docs/performance.md`).
- `UUID.kdbxBase64String` and `Date.kdbxBase64String` in KDBXXML are the single encoders behind both the writer and the spliced fragments.
- The model uses KDBXXML's value types where the meaning is the same, never an app mirror with a mapping: `KPGroup.searchingEnabled` is a `KDBXDocument.InheritableBool` (app-only helpers go in an app extension), and `KPMeta.recycleBin` is the `KDBXDocument.RecycleBin` as read. `KPMeta.recycleBinUUID` is its group, if any; set a bin with `recycleBin = .group(id)`. The package owns the zero-UUID rule.

## Invariants

### Round-trip

- Unknown XML, protected fields, history, the binary pool, custom icons, and unknown outer/inner header fields survive a save byte-exact. An unrelated edit must not change a foreign database.
- Element positions are load-bearing, and KeePass's child order belongs to KDBXXML. Splices that add or replace a fragment (`EntryExpiryXML`, `PreviousParentGroupXML`, `CustomIconXML`, the draft's icon and restore edits) go through the package's `replaceOpaqueChildren` / `replaceOpaqueTimesChildren` on the document element `KDBXWriter.element(of:)` maps, never a hand-counted `insertionIndex`. The order `KDBXWriter` emits strings in is the app's, so a new attachment's slot after `<Notes>` lives beside it (`attachmentInsertionIndexAfterNotes`).
- Optional elements are three-state (`<EnableSearching>`, group `<Tags>` / `<Notes>`, `locationChanged`, `<RecycleBinUUID>`): absent stays absent. Never invent an element the source did not have.
- When an edit makes a preserved element structured, drop the preserved copy (`removeDirectChildren(named:)`) so the model stays tidy. The writer also drops a fragment a typed child replaces, but the in-memory copy would still mislead a later edit.
- Every `KPGroup` construction site forwards `tags`, `hasTagsElement`, `notes`, `hasNotesElement`, or the fields vanish on the next unrelated edit. `GroupScalars` in the compatibility support pins this.
- Imported group names and `String` / `Binary` keys keep their whitespace. Only authoring trims.
- Unknown inner-header fields are re-emitted in their original relative order before the pool, not at their old offsets among pool entries. Deliberate: KDBX 4 defines no ordering and KeePassXC skips unknown IDs.
- `EntryHistoryTrimmer` chooses survivors by recency but keeps storage order. KeePass appends history oldest-first and this app prepends, so choosing by position drops a foreign file's newest versions and sorting rewrites its bytes.

### Format and limits

- Read supports KDBX 3.1 and 4.x; write is KDBX 4 only with the ChaCha20 inner stream. 3.1 sources are read-only and the writer throws `unsupportedSourceFormat`.
- The header minor version is `max(required, existing)`, never a downgrade. Group `<Tags>`, `<PreviousParentGroup>`, and custom-icon `<Name>` / `<LastModificationTime>` require 4.1, as in KeePassXC. Naming an icon or recycling an item intentionally upgrades a 4.0 database; downloading or deleting an unnamed icon does not.
- Every save rotates master seed, IV, inner stream key, and KDF salt; only KDF cost parameters carry over.
- `KDBXWriter` reads from the header it saves over only the format version, cipher, compression, KDF parameters, unknown outer fields, inner stream ID, unknown inner fields and (when the draft carries none) the binary pool. A header assembled from `KDBXContainer.readHeader` plus those inner fields therefore writes the same file as one from a full parse (`LocalDatabaseSaver.saveHeader`); a new header input the writer starts reading must be added there too.
- `KDBXContainer.maxDecompressedPayloadSize` is 256 MiB. Reading refuses decompressed output over it, so the writer throws `payloadTooLarge` for a compressed payload over it rather than write a file it could not reopen. Uncompressed payloads have no limit on either side.
- Every parse and write takes an explicit `KDFExecutionPolicy`: `.mainApp` in the apps, `.autoFillExtension` in the extensions (both defined in `KDFExecutionPolicy+App.swift`). They differ only in peak memory (4 GiB vs 512 MiB); total work (64 GiB) and parallelism (256) are identical so one context never refuses a vault the other opens. `KDFExecutionPolicy.validate` is the one resource check: `deriveKey` runs it before Argon2, and a caller whose key skipped the KDF (express unlock) runs it on the header before saving under that policy.
- KDF parameters run exactly as stored or are rejected, never clamped. Format-invalid values throw `kdfParameterOutOfRange`; over-budget values throw `kdfResourceLimitExceeded`.
- The writer rejects XML 1.0-invalid scalars in everything it emits before it builds any output, as the final write barrier. `KDBXWriter` rethrows the package's `WriteError` as `DocumentWriteFailure`, which names the entry title or group name at the error's location. Authoring also runs `KDBXDocument.validate(text:)` (`TextError`) before staging, so rejected text never enters the draft or a history snapshot.
- Twofish uses strict PKCS#7 validation. Do not add permissive padding recovery without a sanitized interoperability fixture that proves it is needed.

### Secrets

- Native KeePass TOTP uses `TimeOtp-Secret`, `-Hex`, `-Base32`, or `-Base64` in that precedence order. `TOTPConfig.keePassSecretField` keeps the active field and `decodedSecret` keeps the effective bytes for non-Base32 secrets. An unchanged draft preserves that field; a new secret is written as Base32.
- `TimeOtp-Algorithm` uses KeePass's `HMAC-SHA-*` names. `TOTPAlgorithm.rawValue` remains the short `otpauth` and KeeOTP token. `KDBXWriter` writes `keePassName`; `KDBXParser` also accepts the short names that earlier KeeForge versions wrote.
- One-time codes are split at the session key. `OneTimeCodes` works on plain bytes; `TOTPGenerator` is the app's one entry point for a `TOTPConfig`: it decrypts (`decodedSecret` before the Base32 `secret`), wipes its decrypted buffer, and owns the `"------"` placeholder for a secret that does not resolve. `TOTPAlgorithm` is a typealias for the package's enum, and `TOTPGenerator.base32Decode` forwards to it, so `KDBXParser` builds without importing the package.
- The parser's stored-TOTP readers (lenient stored `otpauth`, KeeOTP query, `TimeOtp-*` precedence and per-encoding decode, legacy `TOTP Seed`) and the writer's TOTP fields still live in `KDBXParser` and `KDBXWriter`, not the package. `OTPAuthURI` is the strict enrollment parser only.
- Secrets stay sealed as `EncryptedValue` under the session key until the point of use. `EncryptedValue` re-seals with a fresh nonce, so equal secrets never have equal ciphertext: compare plaintext.
- The passkey private key PEM is diverted out of `customFields` into `KPEntry.passkeyPrivateKey` at parse time and re-emitted by `KDBXWriter` at its stored custom-field position. It is decrypted only at signing time.
- `EntryDraftPayload.protectedCustomFieldKeys` is the complete protection set for supplied custom fields when present; nil preserves existing protection for callers that do not edit it. Non-custom and diverted passkey protection survives. AutoFill passkey registration supplies its `KPEX_PASSKEY_*` keys.
- The composite key travels as a `SymmetricKey`. Transient key material in `Data` or arrays is wiped with `SecureWipe`, and only buffers this code created and uniquely owns (a shared buffer copies on mutation, so the wipe misses the original).
- Pre-size multi-append key buffers with `Data(capacity:)`, or a reallocation leaves the earlier bytes unwiped.
- `ExpressUnlock.parse` must open exactly what the KDF path opens. It offers an `ExpressUnlockKey` only when its binding (HMAC under the composite key over the canonically encoded KDF parameters) matches, and falls back to the KDF on `hmacMismatch`. The binding covers every KDF parameter with its type tag, unknown types included, so it covers everything `KDBXKeyDerivation.deriveKey` reads. The `transformedKey:` seam of `KDBXParser.parse(data:sessionKey:transformedKey:)` takes only `deriveKey` output or a key bound this way. The writer's `transformedKey:` seam takes only `deriveKey` output for the parameters it hands over (the rotated salt included); `ExpressUnlock.write` keeps that output as the saved version's key.
- `FieldReferenceResolver` is read-side only (display, copy, AutoFill fill). Never run it on an edit, save, or export path: a resolved value written back replaces the reference with its target. Unresolvable references stay literal, as in KeePass. A reference that reads or matches a password or protected string resolves only with `.protectedValues` clearance, claimed after the device-owner gate or AutoFill's authentication; the default clearance reads nothing protected and reports `.needsProtectedValue`.
- A password import preview holds plaintext; keep it only while the import screen is open. Files over `PasswordImport.maximumFileSize` (16 MiB) are refused before parsing.

### Draft edits

- Custom fields retain their KDBX String-element order through parse, edits, history, merge, and write. Payloads without an order preserve the existing sequence; missing keys are ignored and new unlisted keys append alphabetically. Other clients may choose their own display order.

- Recycling stores the standard optional `<PreviousParentGroup>` reference in opaque XML at KeePass's position. Recovery reparents only from the recycle subtree to a destination outside it, preserving fields, subtree contents, and modification times. Recovery permits duplicate sibling names to avoid renaming restored data.
- Only a reparent writes `LocationChanged`: move, and recycle (which is a move). New objects get `locationChanged == creationTime`. `LastModificationTime` does not change on a move.
- `<EnableSearching>` gates both `KPGroup.autoFillEntries` and the search corpus in `DatabaseViewModel`, resolved in the same inheritance order. Change both together. Browsing and the tag browser use `allEntries`.
- Choosing a standard icon removes the `<CustomIconUUID>` element as well as the display copy: a custom icon outranks `<IconID>` in KeePass and would hide the choice.
- Custom-icon rename/delete edits splice only the addressed icon in the preserved XML. Multiple preserved `<CustomIcons>` containers are supported when the UUID is unique across them; duplicate UUIDs refuse the edit. Deletion resets live and historical entry references to icon 0 and group references to icon 48, preserves history contents/timestamps, and adds an icon tombstone. The merger honors those tombstones, ignores deleted icons during content/history comparisons, copies complete remote icon XML (including names), and replaces an icon both sides hold when the remote `LastModificationTime` is newer. As in KeePass's `MergeInCustomIcons`, an icon modified after its tombstone survives and the tombstone is dropped.
- `addEntryCustomIcon` splices into the preserved `<CustomIcons>` fragment and never rebuilds it. A fragment it cannot splice fails the edit; rebuilding from decoded icons would drop data this app does not model.
- `EntryDraftPayload.attachments` and `.expiry` are `nil` for "leave alone", so a caller that never shows them (AutoFill) cannot drop or rewrite them. An expiry equal to the current one is a no-op.
- The binary pool is append-only: refs are never renumbered and entries never removed, so a removed attachment's bytes stay for history. New files reuse an identical pool entry or append with the `0x01` flag KeePassXC writes. Dangling refs resolve to `nil`.
- An append is refused if it would take an index a dangling ref already names (`attachmentWouldClaimMissingReference`), or take the pool past `KDBXContainer.maxDecompressedPayloadSize` whatever the compression, since compression can be enabled later (`attachmentsTooLarge`).
- `restoreEntryVersion` takes user-visible fields and expiry XML from the snapshot; `id`, `creationTime`, location, other `unknownXML`, and `customIconUUID` stay with the live entry.
- `creatingEntries(_:inGroup:)` must leave the same tree and `pendingEdits` as one `.createEntry` per draft in order.

### Merge

- `KDBXMerger` mirrors KeePass 2.x Synchronize / KeePassXC: UUID matching across the tree, newest `LastModificationTime` wins per entry with the loser pushed to history, `LocationChanged` decides moves, tombstones are unioned with timestamp-gated deletion and edit-after-delete resurrection.
- Both sides must be parsed with the same session key. The result aliases neither input.
- `PreviousParentGroup` follows the `LocationChanged` winner independently of content/scalars, including an absent or malformed reference. It is location metadata, so differences alone do not create entry history.
- It declines rather than guesses. The only blocker is a diverged binary pool that something references, because the merged tree is written with the local pool and refs are never renumbered.
- A local pool that only extends the remote's is not divergence, unless a remote ref (history included) points into the extension.
- Merging the same remote twice is a no-op. Summary counters are deltas against local, and a losing version is pushed only when an equal snapshot is not already in history.

### Interoperability choices

- YubiKey challenge-response follows KeePassXC: the challenge is the KDF salt PKCS#7-padded to 64 bytes and the key is `SHA256(preKey || SHA256(response))`. KDBX 4 only (3.1 folds the response in after the KDF); a KDBX 4 file with the legacy AES-KDF UUID is accepted because KeePassXC writes it.
- `PasskeyCredential` reads KeePassXC `KPEX_PASSKEY_*` fields with ordered fallback to the legacy Strongbox / older KeePassXC names.
- `OTPAuthURI` (in `OneTimeCodes`) keeps the trimmed input verbatim in `rawURI` for the protected `otp` field KeePassXC reads.
- `ApplePasswordsCSVImporter` rejects a CSV with any column it does not know, so no column is dropped unseen.

## Tests

Classes in `../../KeeForgeTests/` are named `<Type>Tests`. Non-obvious mappings:

- Any change to parse/write behaviour, draft edits, protected fields, or unknown XML also updates `KDBXCompatibilityTests` and `Support/KDBXCompatibilitySupport.swift`; see `../AGENTS.md`. Those tests emit the artifacts the external `keepassxc-cli` gate consumes.
- Model saves: `KDBXWriterTests`. The document ↔ model mapping through XML: `KDBXRoundTripTests`, `KDBXParserTests`, `ChaCha20Tests`; the XML document itself is tested in `../../Packages/KDBXXML/Tests`. Merge: `KDBXMergerTests` plus `KDBXMergerOracleTests` (KeePassXC reference fixtures).
- `ExpressUnlockTests` covers `ExpressUnlockKey.swift`, including every bundled fixture opened through the cached key.
- `TOTPGeneratorTests` covers the adapter only; algorithm, Base32, `otpauth`, and KeeOTP query known answers are in `../../Packages/OneTimeCodes/Tests`.
- `ChallengeResponseKeyTests` covers `HardwareKey.swift`; `AttachmentTests` covers `BinaryPool` and the draft's attachment edits; `PasskeyCredentialTests` and `PasskeyCryptoTests` are in `PasskeyTests.swift`.
- Fixtures that pin format behaviour are described in `../../TestFixtures/README.md`.

## See also

- `../AGENTS.md`: when a change must update the compatibility tests
- `../ViewModels/AGENTS.md`, `../Services/AGENTS.md`: session, save paths, and callers of the draft and merger
- `../../AutoFillExtension/AGENTS.md`: the extension that shares these sources
- `../../docs/README.md`, `../../docs/threat-model.md`, `../../Vendor/KeeForgeTwofish/README.md`, `../../ci_scripts/AGENTS.md`
