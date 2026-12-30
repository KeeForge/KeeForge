# Models

**Scope:** the KDBX model layer (mapping the database XML to the model, merge, draft edits) over `Packages/KDBXKit`, which owns the container and crypto, `Packages/KDBXXML`, which owns the XML document, and `Packages/OneTimeCodes`, which owns TOTP, Base32, and `otpauth` parsing, and the value types the app and both AutoFill extensions share. The most security-sensitive folder in the repo. Foundation/CryptoKit only (plus `os` for `PerformanceSignpost`): no UIKit/AppKit, no `@MainActor`; callers run parsing, KDF, and merge off the main actor.

## Ownership

The root `AGENTS.md` lists the stable-core files and when they may change. Most invariants are explained at their site; read the type's header comment before editing it. What is easy to get wrong:

- KDBXXML owns all XML reading and emission and KDBXKit owns framing, header, and key derivation. `KDBXParser` (document → model) and `KDBXWriter` (model → document) are the only seams between them and the model, and KeeForge types never enter either package. Nothing else builds KDBX bytes.
- The mapping is where KeeForge's reading of the format lives: which `<String>` keys are standard fields, the TOTP formats, the diverted passkey PEM, the order KeeForge writes strings in, and sealing secrets under the session key. Both packages throw plain errors; their localized text lives in `KDBXKit+Localization.swift` and `KDBXXML+Localization.swift`.
- `DatabaseDraft` is the only way to change a tree. `KPGroup` is a reference type: copy through `deepCopy()` before staging a change.
- A structured field is one the writer emits from the model. Everything else is replayed from `unknownXML` at its recorded insertion index, and its model property is a read-only display copy: an entry's `customIconUUID`, `expiryTime` / `expires`, and all of `Meta/CustomIcons`. Edit those by splicing the preserved XML (`EntryExpiryXML`, `CustomIconXML`, the draft's icon edits) and update the display copy in the same edit.
- `TagNormalizer` is edit-side only. Parsed `tags` are never deduped, reordered, or rewritten on read.
- `PerformanceSignpost` is the one way to mark unlock, save, and lock phases, and carries only a `Phase` case's fixed name, never data; add a case for a new phase. `scripts/perf/` symlinks the parser, writer, and model files to time them, so a new dependency of those files needs a symlink there (`docs/performance.md`).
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
- `EntryHistoryTrimmer` is the one `HistoryMaxItems` / `HistoryMaxSize` policy, shared by the draft and the merger. It chooses survivors by recency but keeps storage order: KeePass appends history oldest-first and this app prepends, so choosing by position drops a foreign file's newest versions and sorting rewrites its bytes.

### Format and limits

- Read supports KDBX 3.1 and 4.x; write is KDBX 4 only with the ChaCha20 inner stream. 3.1 sources are read-only and the writer throws `unsupportedSourceFormat`.
- The header minor version is `max(required, existing)`, never a downgrade. Group `<Tags>`, `<PreviousParentGroup>`, and custom-icon `<Name>` / `<LastModificationTime>` require 4.1, as in KeePassXC. Naming an icon or recycling an item intentionally upgrades a 4.0 database; downloading or deleting an unnamed icon does not.
- Every save rotates master seed, IV, inner stream key, and KDF salt; only KDF cost parameters carry over.
- `KDBXWriter` reads from the header it saves over only the format version, cipher, compression, KDF parameters, unknown outer fields, inner stream ID, unknown inner fields and (when the draft carries none) the binary pool. A header assembled from `KDBXContainer.readHeader` plus those inner fields therefore writes the same file as one from a full parse (`LocalDatabaseSaver.saveHeader`); a new header input the writer starts reading must be added there too.
- `KDBXContainer.maxDecompressedPayloadSize` is 256 MiB. Reading refuses decompressed output over it, so the writer throws `payloadTooLarge` for a compressed payload over it rather than write a file it could not reopen. Uncompressed payloads have no limit on either side.
- Every parse and write takes an explicit `KDFExecutionPolicy`: `.mainApp` in the apps, `.autoFillExtension` in the extensions. They differ only in peak memory; total work and parallelism are identical so one context never refuses a vault the other opens for being slow. `KDFExecutionPolicy.validate` is the one resource check: `deriveKey` runs it before Argon2, and a caller whose key skipped the KDF (express unlock) runs it on the header before saving under that policy.
- KDF parameters run exactly as stored or are rejected, never clamped. Format-invalid values throw `kdfParameterOutOfRange`; over-budget values throw `kdfResourceLimitExceeded`.
- The writer rejects XML 1.0-invalid scalars in everything it emits before it builds any output, as the final write barrier. `KDBXWriter` rethrows the package's `WriteError` as `DocumentWriteFailure`, which names the entry title or group name at the error's location. Authoring also runs `KDBXDocument.validate(text:)` (`TextError`) before staging, so rejected text never enters the draft or a history snapshot.
- Twofish uses strict PKCS#7 validation. Do not add permissive padding recovery without a sanitized interoperability fixture that proves it is needed.

### Secrets

- Native KeePass TOTP uses `TimeOtp-Secret`, `-Hex`, `-Base32`, or `-Base64` in that precedence order. `TOTPConfig.keePassSecretField` keeps the active field and `decodedSecret` keeps the effective bytes for non-Base32 secrets. An unchanged draft preserves that field; a new secret is written as Base32.
- `TimeOtp-Algorithm` is written with KeePass's `HMAC-SHA-*` names; `KDBXParser` also accepts the short names that earlier KeeForge versions wrote. `TOTPAlgorithm.rawValue` remains the short `otpauth` and KeeOTP token.
- `TOTPGenerator` is the app's one entry point for a sealed `TOTPConfig`: it decrypts, wipes its buffer, and owns the placeholder for a secret that does not resolve. `OneTimeCodes` works on plain bytes, and `OTPAuthURI` there is the strict enrollment parser only; the lenient readers of stored TOTP fields stay in `KDBXParser`.
- Secrets stay sealed as `EncryptedValue` under the session key until the point of use. `EncryptedValue` re-seals with a fresh nonce, so equal secrets never have equal ciphertext: compare plaintext.
- The passkey private key PEM is diverted out of `customFields` into `KPEntry.passkeyPrivateKey` at parse time and re-emitted by `KDBXWriter` at its stored custom-field position. It is decrypted only at signing time.
- `EntryDraftPayload.protectedCustomFieldKeys` is the complete protection set for supplied custom fields when present; nil preserves existing protection for callers that do not edit it. Non-custom and diverted passkey protection survives. AutoFill passkey registration supplies its `KPEX_PASSKEY_*` keys.
- The composite key travels as a `SymmetricKey`. Transient key material in `Data` or arrays is wiped with `SecureWipe`, and only buffers this code created and uniquely owns (a shared buffer copies on mutation, so the wipe misses the original).
- Pre-size multi-append key buffers with `Data(capacity:)`, or a reallocation leaves the earlier bytes unwiped.
- `ExpressUnlock.parse` must open exactly what the KDF path opens. It offers an `ExpressUnlockKey` only when its binding (HMAC under the composite key over the canonically encoded KDF parameters) matches, and falls back to the KDF on `hmacMismatch`. The binding covers every KDF parameter with its type tag, unknown types included, so it covers everything `KDBXKeyDerivation.deriveKey` reads. The `transformedKey:` seam of `KDBXParser.parse(data:sessionKey:transformedKey:)` takes only `deriveKey` output or a key bound this way. The writer's `transformedKey:` seam takes only `deriveKey` output for the parameters it hands over (the rotated salt included); `ExpressUnlock.write` keeps that output as the saved version's key.
- `FieldReferenceResolver` is read-side only (display, copy, AutoFill fill). Never run it on an edit, save, or export path: a resolved value written back replaces the reference with its target. Only `removingReferences(to:of:in:)` is safe there: it drops references and writes no value. Unresolvable references stay literal, as in KeePass. A reference that reads or matches a password or protected string resolves only with `.protectedValues` clearance, claimed after the device-owner gate or AutoFill's authentication; the default clearance reads nothing protected and reports `.needsProtectedValue`.
- A password import preview holds plaintext; keep it only while the import screen is open.
- YubiKey challenge-response follows KeePassXC: the challenge is the KDF salt PKCS#7-padded to 64 bytes and the key is `SHA256(preKey || SHA256(response))`. On KDBX 3.1 (unlock only) the challenge is the master seed, the KDF runs on the plain composite key, and `SHA256(response)` joins the final key after it (`HardwareKeyUnlock.kdbx3Factor`, never kept in the session). A KDBX 4 file with the legacy AES-KDF UUID is accepted because KeePassXC writes it.
- A composite key from `ChallengeResponseKey.compositeKey(preKey:response:challenge:)` is pinned to that challenge in memory. Every write with it keeps the KDF salt (`KDBXContainerWriter.KDFSaltRotation.keep`) and refuses (`challengeChanged`) any parameters whose salt asks another challenge, so a save can never produce a file only an unknown response opens. The master seed, IV and inner stream key still rotate. `DatabaseDraft.write(header:compositeKey:transformedKey:)` is the one funnel; do not add a write path that bypasses it.

### Draft edits

- Custom fields retain their KDBX String-element order through parse, edits, history, merge, and write. Payloads without an order preserve the existing sequence; missing keys are ignored and new unlisted keys append alphabetically. Other clients may choose their own display order.
- Recycling stores the standard optional `<PreviousParentGroup>` reference in opaque XML at KeePass's position. Recovery reparents only from the recycle subtree to a destination outside it, preserving fields, subtree contents, and modification times. Recovery permits duplicate sibling names to avoid renaming restored data.
- Only a reparent writes `LocationChanged`: move, and recycle (which is a move). New objects get `locationChanged == creationTime`. `LastModificationTime` does not change on a move.
- `<EnableSearching>` gates both `KPGroup.autoFillEntries` and the search corpus in `DatabaseViewModel`, resolved in the same inheritance order. Change both together. Browsing and the tag browser use `allEntries`.
- Custom-icon edits splice only the addressed icon in the preserved XML and never rebuild the fragment; one that cannot be spliced, or whose UUID is duplicated across `<CustomIcons>` containers, refuses the edit. Deletion resets live and historical entry references to icon 0 and group references to icon 48, preserves history contents and timestamps, and adds an icon tombstone. The merger honors those tombstones, ignores deleted icons in content and history comparisons, copies complete remote icon XML, and replaces an icon both sides hold when the remote `LastModificationTime` is newer. As in KeePass's `MergeInCustomIcons`, an icon modified after its tombstone survives and the tombstone is dropped.
- `EntryDraftPayload.attachments` and `.expiry` are `nil` for "leave alone", so a caller that never shows them (AutoFill) cannot drop or rewrite them. An expiry equal to the current one is a no-op.
- The binary pool is append-only: refs are never renumbered and entries never removed, so a removed attachment's bytes stay for history. Dangling refs resolve to `nil`, and an append never takes an index a dangling ref already names.

### Merge

- `EntryMerge` (merging two entries of one database) and `KDBXMerger` (syncing two copies of a database) are unrelated. `.mergeEntry` updates the target and recycles the source in one `EntryEdit`, so neither half can be saved alone. `EntryMerge` holds the rules, and the review previews with the same code that applies them. Two different passkeys are refused, never dropped. The source's icon, unknown XML and history stay with the recycled source: its versions in the target's history would hide the baseline `KDBXMerger` needs to keep a moved passkey when the target was edited on another device.
- `KDBXMerger` mirrors KeePass 2.x Synchronize / KeePassXC: UUID matching across the tree, newest `LastModificationTime` wins per entry with the loser pushed to history, `LocationChanged` decides moves, tombstones are unioned with timestamp-gated deletion and edit-after-delete resurrection. It declines rather than guesses when a diverged binary pool is referenced, because refs are never renumbered; merging the same remote twice is a no-op.
- One exception to whole-entry merging: when history proves a side only added a passkey and the other side was edited from the same version, the passkey goes onto the other side's entry, because AutoFill adds it to a copy that can be older than the file. Without that proof (history off or trimmed) the newer entry wins whole. The result is dated after both sides so every device adopts it.
- Both sides must be parsed with the same session key. The result aliases neither input.
- `PreviousParentGroup` follows the `LocationChanged` winner independently of content/scalars, including an absent or malformed reference. It is location metadata, so differences alone do not create entry history.

## Tests

Classes in `../../KeeForgeTests/` are named `<Type>Tests`. Non-obvious mappings:

- Any change to parse/write behaviour, draft edits, protected fields, or unknown XML also updates `KDBXCompatibilityTests` and `Support/KDBXCompatibilitySupport.swift`, which emit the artifacts the external `keepassxc-cli` gate consumes.
- `ChallengeResponseKeyTests` covers `HardwareKey.swift`; `AttachmentTests` covers `BinaryPool` and the draft's attachment edits; the passkey classes are in `PasskeyTests.swift`. Merge also has `KDBXMergerOracleTests` (KeePassXC reference fixtures). Algorithm, Base32 and `otpauth` known answers, and the XML document itself, are tested in their packages' `Tests`.
- Fixtures that pin format behaviour are described in `../../TestFixtures/README.md`.

## See also

- `../AGENTS.md`: when a change must update the compatibility tests
- `../ViewModels/AGENTS.md`, `../Services/AGENTS.md`: session, save paths, and callers of the draft and merger
- `../../AutoFillExtension/AGENTS.md`: the extension that shares these sources
- `../../docs/README.md`, `../../docs/threat-model.md`, `../../Vendor/KeeForgeTwofish/README.md`, `../../ci_scripts/AGENTS.md`
