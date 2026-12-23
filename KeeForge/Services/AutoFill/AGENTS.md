# AutoFill Services

**Scope:** helpers shared by the app and both AutoFill extensions: saving a new entry, matching entries to a request, publishing credential identities, password generation, and the extension memory pre-flight. Every file here is on the shared allow-lists; the dual-list rule is in `../AGENTS.md`.

## Ownership

- `AutoFillSaveCoordinator.destinationGroup(in:preferredGroupID:)`: the one decision of which group a new AutoFill entry goes into. Database Details and the creators display the same resolution; do not resolve it anywhere else.
- `CredentialIdentityStoreManager`: every mutation of the system credential identity store. `CredentialRecordIdentifier` is the sole encoder and parser of the database-tagged record identifier.
- `Packages/SiteMatching` (`../../../Packages/SiteMatching/AGENTS.md`): what a request matches, host normalization, registrable domains, and which hosts may be published. `CredentialMatcher` is the app's bridge to it; published identities and the pickers both read URLs through it.

## Invariants

### Saving

- A new entry never goes into the synthetic KDBX Root: other KeePass apps cannot read entries there. The fallback is the first top-level group, and the configured group is used only while it exists outside the recycle bin. A group that stops resolving is not cleared from the setting.
- The extension never performs provider IO. A pending key epoch or uncertain attempt blocks mutation while valid cached credentials can still fill. App reconciliation must not replace the journal's immutable snapshots with a mutable cache alias.
- Save outcomes distinguish a known installed change with unconfirmed durability from an indeterminate effect. Preserve known installed state, but do not publish identities, active-pointer success or registration completion for a warning. Provisional cloud markers are dropped only for affirmative local pre-replacement failure/conflict, never an opaque error; this does not prove a cloud upload had no effect.
- After a save, identities are published and the active AutoFill pointer moves only if the reference has AutoFill enabled.
- The extension saves with `KDFExecutionPolicy.autoFillExtension`.

### Credential identities

- Every operation reads `CredentialIdentityStoreCapabilities` first. Per-database aggregation is reachable only when `supportsIncrementalUpdates` is true.
- Where macOS reports it false (recorded on 26.5, not re-verified), every refresh is a whole-store replace and every targeted removal degrades to clearing the store, so the store holds one database's identities. The gate is the runtime flag, not `#if os(macOS)`. macOS 27.0.1 reports it true. Platform facts are in `../../../AutoFillExtension/AGENTS.md`.
- Enumeration throws when any returned object lacks `ASCredentialIdentity` conformance. An unreadable store is a third state, never an empty one: nothing may be inferred from it. macOS 27.0.1 and a physical iPhone on iOS 27.0.1 return only such objects once the store is non-empty (an empty store still enumerates as empty).
- With an unreadable store the database registry stands in for its contents, because only AutoFill-enabled databases publish. A refresh replaces the whole store when no other database is AutoFill-enabled, and otherwise only saves additively. Every targeted removal clears the whole store, as on a store without incremental updates.
- The additive save cannot drop its own database's stale identities. With two or more AutoFill-enabled databases on such an OS, a deleted or changed entry's suggestion stays until a removal or Clear AutoFill Entries empties the store; tapping it in the extension is one such removal. Do not reach for private selectors on the returned objects to close this gap.
- An enumerated identity without a readable `recordIdentifier` forces the additive path: unknown system identities are never deleted by a refresh. Clear AutoFill Entries removes them.
- The mutation queue is per process. The app and extension can overlap, so a refresh must be idempotent; the worst case is a briefly stale suggestion until the database's next refresh.
- A password identity is a `.URL` identifier `https://<host>`; a one-time-code identity is a `.domain` identifier with the exact host. Only the host is published: no path, port, query, or user info reaches the system store, and never the registrable domain, because the host is all the system list shows to tell subdomains apart.
- Expired entries are never published.
- Identities are built only from unlocked entries, so a site-matching rule change that alters them reaches the store at each database's next unlock. Until then the earlier suggestions stay, and a tapped one still fills the entry its record identifier names.
- An in-session refresh passes `skippingUnchangedPublication` and is skipped only when this process's last store write was the same database's identical identity set and no mutation, in the app or an extension, has happened since (each stamps a token in the App Group defaults). Unlocks, `populateCredentialStoreIfUnlocked` and the locked republish never skip, because the system can change the store on its own (a provider switched off and on) without a trace.

### Matching

- `KPGroup.autoFillEntries` is the single filter for groups whose `<EnableSearching>` resolves to false. All three sources call it: `DatabaseViewModel.credentialStoreEntries` (run by the manager's queue through `populate(fromTree:…)`), `AutoFillSaveCoordinator.credentialStoreEntries`, and the extension's own parse. It walks the tree with one accumulator; keep its pre-order. `DatabaseViewModel.autoFillExcludedGroupIDs` must resolve inheritance the same way (`../../ViewModels/AGENTS.md`).
- An `.app` service identifier (an App ID such as `TEAMID.com.example.app`) is never parsed as a host: `SiteRequest.host` is nil for it (rule R2). Reverse-DNS App IDs end in real TLDs and would strictly match an unrelated website.
- An `.app` service identifier becomes `SiteRequest.app` only behind the iOS/macOS 26.2 availability check in `SiteRequest(_:)`.
- Entries saved before that rule hold a raw App ID as a URL. Read entry URLs for AutoFill through `CredentialMatcher.webURLs(of:)`, which drops such a field without rewriting the entry.
- Expired entries never become candidates: interactive and strict matching filter them before matching. `listsRequestedSite` checks exact normalized host membership regardless of expiry; the caller handles expiry for a suggestion.
- Registrable-domain boundaries come from the embedded Public Suffix List (`swift-psl`, through `SiteMatching`), not from string heuristics. Password identities publish `SiteHost.isPublishable` hosts, one-time-code identities `SiteHost(publishableWebURL:)`, and passkeys compare `SiteHost.relyingPartyKey`. The package's `AGENTS.md` is the specification for all of them (rules P1–P4 and K1–K2); check a matching report against it first.

### Memory pre-flight and settings

- `AutoFillMemoryLimit.check` compares only the header's Argon2 memory parameter against the process's remaining memory. Do not price in the file size or parse cost: a false refusal breaks a vault that opens today. It does not cover a file too large to read, and does nothing on macOS.
- `PasswordGenerator` samples passphrase words independently with Swift’s uniform integer sampling and `SystemRandomNumberGenerator`. The unchanged EFF long wordlist must be bundled in all four product targets; never substitute a smaller fallback list. The generator skips the hyphenated entries, and `PasswordStrengthEstimator` rates a phrase of those words by word count, not by its characters.
- When excluded characters empty every enabled set, character mode generates `""` and `hasCharacters` is false; the generator surfaces say so and disable Use and Copy instead of re-enabling a set. AutoFill and the browser bridge's suggested password, which have no generator UI to explain it, generate through `PasswordGenerator.unattended`, which drops the exclusions in that case.
- `AutoFillDiagnostics` is DEBUG-only and logs event names, flags, and counts. Never pass entry data, URLs, or secrets to it.

## Tests

- A store change needs a case for each of the three shapes: incremental and readable, non-incremental (`supportsIncrementalUpdatesValue = false`), and incremental but unreadable (`enumerationError`).
- In a unit-test host the manager mutates nothing unless a store override is installed: the host is the real signed app, and its system store is the developer's own.
- `AutoFillSaveCoordinator` has no class of its own: its tests are `CredentialProviderSaveTests`, `CredentialProviderPickerCreationTests`, `CredentialProviderRegistrationTests`, and `CloudSaveReopenTests` for a save flow that ends by reopening the database, never `KDBXCompatibilityTests`. Host, domain, and match-tier rules are tested in `../../../Packages/SiteMatching/Tests`.
- Which pages the system offers an identity on is undocumented and can only be checked with a signed build on a device; the simulator's identity store is not a substitute.

## See also

- `../AGENTS.md`, `../Cloud/AGENTS.md`, `../Persistence/AGENTS.md`
- `../../../AutoFillExtension/AGENTS.md`: request handling and platform limits
