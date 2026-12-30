# Save state machine

The tables describe what the code does, and `SaveStateMachineTests` pins them. `UploadState` and `LocalSaveState` in `SaveStateMachine.swift` name the states. `Marker.state` and `OwnerState.saveState` are the only code that reads them from a record, and `Marker.apply` and `OwnerState.apply` the only code that writes them back. "Decisions" lists what the maintainer settled.

A save replaces an encrypted file on this device, delivers an encrypted file to a cloud provider, or both. This document lists every state a save can be in, what may happen next, and which other saves are allowed meanwhile.

## Two machines and one admission rule

| Part | One instance per | Owned by | Persisted in |
| --- | --- | --- | --- |
| **Upload delivery** | queued save of a cloud database | `PendingUploadQueue`, `CloudDatabaseSaver` | `pending-uploads/<database>/<operation>.json` |
| **Local replacement** | database with a local original | `PendingLocalSaveStore`, `LocalDatabaseSaver` | `pending-local-save-owners/<database>/owner.json` |
| **Admission** | request to save, merge, change the key, or remove | `SaveAdmission`, asked by both savers, `prepare` and the merge | nothing; it is computed |

- **Not one machine.** The two records have different lifetimes, locks and cardinality: many uploads can be queued for one database, but it has only one local owner. A single state type would be their product, and most of its values would be impossible.
- **Key change is not a third machine.** It is a kind of save that both machines already carry. It changes which transitions are allowed, not which states exist.
- **AutoFill has no machine of its own.** It drives the same two and never sends an upload.
- **File creation stays out.** Its journal has its own phases, never replaces a file, and shares no transitions with the two above.

## Upload delivery

### States

`Marker` stores these as combinations of optional fields. "Rekey" means `keyChange` is set.

| State | Meaning | Stored as today |
| --- | --- | --- |
| Legacy, unidentified | Written before 1.24; its hash may be the base, not the save | no `journalVersion`, `isPayloadFinalized` false or absent |
| Legacy, finalized | Written before 1.24; payload known, remote base unknown | no `journalVersion`, `isPayloadFinalized` true |
| Prepared | Payload retained, cache not proven replaced | `isPayloadFinalized` false, ordinary |
| Local recovery | Cache did not hold the payload after an interruption | as prepared, plus `requiresLocalRecovery` |
| Ready | May be sent. A rekey is ready at once, because its cache is replaced only after the upload | finalized or rekey, with no outstanding attempt |
| Rebinding | Ready, while a key-file preference change is being published | `binding.alternatePreferenceFingerprint` set |
| Held | Google Drive refused before sending; never sent again | `ready` with a provider hold: `uploadRecoveryIssue` is set |
| Sending | An attempt was recorded and may have reached the provider | `uploadAttemptID` set, `attemptIsFenced` not true |
| Unresolved | An ordinary attempt ended without proof of its outcome | as sending, plus `attemptOutcomeUnknown` |
| Confirmed | The provider acknowledged this exact attempt | `confirmedAt` set |
| Unbound | Not tied to a cloud file this version knows; kept, listed and never changed | `binding` missing or not recognized |
| Unreadable | Unknown version or a contradictory combination | anything else |

Three facts belong to a record but are not states:

- **Conflicted** is a cached verdict for the user interface. It blocks siblings that were never sent.
- **Detached** means the database left the list and the record is kept only for export or discard.
- **Live** means a running process is still sending the attempt. It is never persisted; it is known only from `LiveUploads` in the app, or from the attempt's lease in AutoFill.

### Transitions

Any pair not listed is refused and changes nothing.

| From | Event | To | Effects |
| --- | --- | --- | --- |
| Prepared, local recovery | cache proven to hold the payload | Ready | persist, publish local head |
| Prepared | cache proven unchanged by the failed replacement | removed | retire |
| Prepared | cache holds something else after an interruption | Local recovery | persist, mark conflicted |
| Legacy, unidentified | cache still holds the recorded base (phase false only) | removed | retire |
| Legacy, unidentified | cache holds anything else | Legacy, finalized | retain payload, mark conflicted |
| Ready | dispatch | Sending | persist, then upload |
| Ready | remote base moved | Ready; Held on Google Drive | mark conflicted (with its lineage; on Google Drive, with the saves it replaces) |
| Ready | parent confirmed | Ready | take over the parent's revision and hash |
| Ready | a newer save that replaces it was confirmed | removed | retire |
| Ready | preference change started | Rebinding | persist |
| Rebinding | preference change confirmed | Ready | persist |
| Sending | acknowledged | Confirmed | persist, publish reference |
| Sending | rejected, with proof that nothing was committed | Ready | persist |
| Sending | refused in the provider's own preflight | Held | persist, mark conflicted |
| Sending, ordinary | ended without proof, or no live sender | Unresolved | persist, mark lineage conflicted |
| Sending, rekey | ended without proof | Sending | record the issue; only Check Cloud Copy settles it |
| Ready or sending rekey, attempted, not live | the user checked: the cloud file is the one sent, or opens with the new key | Confirmed | persist, reconcile |
| Ready or sending rekey, attempted, not live | the user checked: the cloud file is the one from before, and chose to try again | Ready | persist, then dispatch over exactly that file |
| Ready or sending rekey, attempted, not live | the user gave up the change | removed | write a retained backup, retire |
| Confirmed | cache, registry and ancestry proven | removed | retire marker, then payload |
| Ready, held, unresolved, legacy finalized | consumed by a merge whose output is owned | removed | retire |
| Legacy, local recovery, ready, rebinding, held, unresolved | explicit discard while the database is listed | removed | write a retained backup, retire with descendants |
| Any detached record except confirmed | explicit discard of a kept copy | removed | retire; an ordinary attempt becomes unresolved first |

### Invariants

1. An attempt is persisted before the request is sent.
2. Only the response to that attempt confirms it. Equal remote bytes, a changed revision, or a missing file never do. The one exception is a key change that the user settles through Check Cloud Copy (`CloudKeyChangeCheck`).
3. An unresolved attempt is never sent again. A key change without an answer is sent again only when the user asks, and only over the exact file it was meant to replace.
4. A confirmed record leaves only through local reconciliation. It cannot be discarded or merged.
5. A marker is removed durably before its payload.
6. Legacy records are never delivered.

### Rules over the whole queue

One record's state does not decide these. They read every record of the database.

- **Only the newest is sent.** Every payload is the whole database, so a save replaces the queued saves it was built on. This holds only if each of them is ready, was never held, has the same key and builds on the same cloud file; otherwise the chain is sent in order. The replaced records wait beside the upload, share its hold, and are removed, oldest first, only after it is confirmed. One Merge or Discard then settles all of them.
- **Next to send.** One upload at a time. A record waits while another record is a key change, has an uncertain attempt, or is its parent. A record that was never sent also waits while any other record is conflicted. The key epoch and the payload hash must still match.
- **Base check.** The download is skipped only when the revision identifies the content or a recorded hash matches. Otherwise the remote bytes are compared.
- **Conflict.** It marks every record of the database except those being sent or already confirmed. On Google Drive, a moved base holds the record itself and the saves it replaces.
- **Discard.** It takes the record's descendants with it.
- **Reconcile.** A confirmed upload restores the head or a verified descendant, or it is refused.

## Local replacement

`OwnerState` holds one operation, the AutoFill sources waiting to be merged, and a key witness after a key change.

### Operation states

| State | Meaning | Stored as today |
| --- | --- | --- |
| Idle | Nothing in progress | `.idle` |
| Admitted | A save may replace the file once, using its token | `.admitted` |
| Outcome unknown | Replacement was entered; the result is not known | `.recoveryRequired`, no `knownTarget` |
| Installed, unconfirmed | The new file is known to be in place; its durability is not | `.recoveryRequired`, `knownTarget` set |
| Publishing key | A key change replaced the file; its key-file association is not settled | `.recoveryRequired`, purpose `masterKeyChange` |
| Preference | A key-file preference is being published while a key witness exists | `.preference` |
| Retiring | A confirmed discard is removing its snapshot | `retirementID` set |
| Removed | Writes are revoked permanently | `removed`, or the tombstone file |

Sources are provisional until the shared copy is known to be replaced, then eligible. The key witness is planned, unconfirmed, confirmed, or ready to retire.

### Transitions

| From | Event | To | Effects |
| --- | --- | --- | --- |
| Idle | admit an ordinary save or merge | Admitted | persist before encryption |
| Installed, unconfirmed | admit an ordinary save of exactly that file | Admitted | persist, keep the earlier commit for unwinding |
| Admitted | about to replace, and target and baseline still match | Outcome unknown | persist, then replace |
| Idle, no sources | key change about to replace | Publishing key | persist, then replace |
| Admitted, outcome unknown | proof that nothing was replaced | Idle, or the earlier installed state | persist |
| Outcome unknown | ordinary replacement observed, durability not confirmed | Installed, unconfirmed | persist |
| Outcome unknown | replacement confirmed durable | Idle | remove merged sources, then persist |
| Publishing key | target and association proven | Idle | persist epoch and witness; return older sources to provisional |
| Idle, with a key witness | preference change started | Preference | persist, then write the registry |
| Preference | published or proven unpublished | Idle | persist |
| Any except removed | confirmed discard of an unchanged snapshot | Retiring | persist, then remove the snapshot |
| Retiring | snapshot removed | Idle; Removed if a key record was abandoned | persist |
| Idle, no sources; removed | database removed | Removed | write tombstone, persist |
| Removed | registry removal proven not to have landed | Idle | persist, withdraw tombstone |

### Invariants

1. A save is admitted before anything is encrypted.
2. "Outcome unknown" is written before the replacement, so a crash in between keeps recovery.
3. A thrown error after entering the replacement never proves that nothing was replaced.
4. Merged sources are removed durably before idle becomes visible.
5. Removing a database never destroys a source that has not been resolved.

## Admission

What may start while a cloud database has queued records. Every listed record must allow the request.

| Queued record | Ordinary save | Merge | Key change | Remove from list |
| --- | --- | --- | --- | --- |
| None | yes | yes | yes | yes |
| Ready, held | yes | yes | no | only beside an uncertain record |
| Sending, live | yes, chained onto it | no | no | no |
| Sending, not live | no: wait | no | no | yes, keeping copies |
| Unresolved | no: merge or discard | yes | no | yes, keeping copies |
| Confirmed | yes | no | no | no |
| Legacy, finalized | no | yes | no | no |
| Prepared, local recovery, rebinding, legacy unidentified, unbound, unreadable, any rekey | no | no | no | no |

A rekey whose attempt ended without an answer therefore blocks everything until the user checks the cloud copy. The app shows that as a session state of its own (`DatabaseViewModel.State.awaitingKeyCheck`), derived from the record and never stored.

A local database admits one operation at a time, as the transition table above lists. Two more facts restrict it while it is idle:

| While idle | Ordinary save | Merge | Key change | Preference change | Remove from list |
| --- | --- | --- | --- | --- | --- |
| Provisional source | no | no | no | yes | no |
| Eligible source | yes, the source stays | yes | no | yes | no |
| Planned key witness | no | no | no | no | no |

### After a restart

No upload is live after a restart. The next start finds:

| Stopped in | What happens |
| --- | --- |
| Payload written, no record yet | An unused file. The cache is unchanged and the save was never reported as done |
| Prepared | Ready if the cache holds the payload, otherwise local recovery |
| Ready | The base is checked again, then it is sent |
| Sending, ordinary | Unresolved; never sent again |
| Sending, rekey | Stays until the user checks the cloud copy |
| Held, unresolved, local recovery, legacy | Waits for the user |
| Confirmed | Finishes locally, without contacting the provider |
| Rebinding | Keeps the preference the list holds, then is ready |
| Admitted, outcome unknown | Blocks until the user resolves it in Database Details |
| Installed, unconfirmed | The next save of exactly that file continues |
| Publishing key, preference | Finished or released from the stored intent |
| Retiring | The user repeats the discard |

## Shape of the code

- **Pure core.** `SaveStateMachine.swift` holds both state types, their events, both transition functions and `SaveAdmission`. Events carry their data, so "confirmed without a receipt" cannot be written. The core has no I/O, clock, UUID creation or global state. It is compiled into both apps and both AutoFill extensions.
- **Typed at the edge.** `Marker` and `OwnerState` are the on-disk format. A combination the tables do not name decodes to unreadable and blocks changes.
- **One hold with a reason.** `Marker.hold` reads `isConflicted` and `uploadRecoveryIssue` as one optional hold: a provider issue, or a conflict. The stored Boolean cannot tell a changed base from trouble in a related upload, so both decode to a conflict.
- **One writer.** Callers send an event, and the store persists it before they act on it.
- **Facts, not decisions.** Hashes, leases, bindings and file identities are checked by the adapters, which pass the result as part of the event.
- **One cloud commit.** The app and AutoFill replace the shared copy through `PendingUploadQueue.install`. AutoFill never contacts a provider.

## Rules the adapters keep

The tables rely on these. The adapters are the two stores, the two savers and `DatabaseListStore`.

### What counts as proof

- Only an observation made before the replacement proves that nothing was replaced. A permission error, a timeout, a cancellation, a missing file, or the old bytes still being there does not.
- A failed directory sync or a coordination error after the replacement leaves a committed save. The caller takes over the new hash, key and association, shows a warning, and does not encrypt again.
- A record that cannot be read is a recovery state, never an empty store.
- A record whose write was visible but not confirmed counts as written. It is reported as a bookkeeping warning, not as a failed save.
- An fsync result is what the system reports. Nothing here proves survival of a power loss, and the file, the database list and the Keychain are not one transaction.

### Locks

- **Order:** file coordination, then the database list lock, then the owner lock or the upload commit lock. Code that holds a list lock before it needs coordination, or coordination before it needs the list, only tries the second lock and gives up. It never waits.
- Key derivation, parsing and awaits run outside the locks. The final check of the target and its replacement run under one owner lock, so a removal comes either before the replacement and prevents it, or after it.
- Commit locks live outside the payload directory. A lock file is never removed while its directory exists, because two callers could then hold different files.
- A merge announces its new upload only after all its locks are released, so its own drainer does not compete with it.

### Local sources and merges

- A source is an immutable encrypted file with its own hash and key epoch. A merge lists the exact sources it read. It removes only those, and only after the merged file was observed again in place.
- Sources that arrive later stay. After a key change, older sources go back to provisional and are not merged by themselves.
- An ordinary save beside an unconfirmed one keeps at most one earlier commit, to restore if it is refused. It is not a history.

### Cloud merges

- A merge authenticates the queued payloads and a freshly downloaded cloud file, then writes over exactly that file. It takes over only the records it read, after its own output is durable.
- A merge from an open session also binds the exact shared copy, its reference and the key epoch, for one use. Any change to them refuses the merge and keeps the sources.
- The revision and hash recorded for the earlier file do not carry over to the merged baseline, so the bytes are compared before sending, even if the baselines look equal.
- Reload and Sync Now download a separate read-only copy while uploads are waiting. They never replace the shared copy.

### Keys and the shared copy

- A key change needs no sources and no other operation. It publishes its barrier before the replacement.
- Keys go to the Keychain only while the commit or the read they come from still matches the current reference, key epoch, target and exact ciphertext. The check and the effect run under the same locks, on a background worker.
- One permit per attempt goes from pending to claimed or closed. Locking, a timeout, a cancellation or a newer action closes a pending permit. A claimed one may still take effect, so its result is uncertain until the worker ends.
- The shared copy is replaced only by a file that was read or written under the current epoch. While an upload or an owner is unsettled, only its proven output may be published.
- The key witness is retired once the file, the key-file association and the merged sources are all durable. A certificate is written first, so an interrupted retirement finishes without reading the file again. After that, a restored older file opens as any other file: there is no permanent protection against going back.
- A key-file preference change touches one field by compare-and-set. It never changes the key epoch, a source or the date of the key change.
- Quick-unlock dates share one mutex per process. The app and the extensions can still overwrite each other's update.

### Renewed bookmarks

- Renewing a stale bookmark changes only that field, needs an idle owner without sources, and returns a receipt that is never stored. It gives no right to write, to publish keys or to take a source.
- A save, a merge and their follow-up reads resolve without renewing, and keep the access they were granted until the shared copy is refreshed. A merge publishes a bookmark for the file it installed before it removes the sources.

### Recovery and export

- Reading and exporting stay possible while saving is blocked, and also while the database is locked. An export is the exact encrypted file, needs the key of its time, and never permits a deletion.
- Discard is a separate confirmed step for exactly the snapshot shown. It never touches later sources or the unlocked draft. Giving up a key record revokes writes for good.
- An unlocked session can always export its unsaved changes as an encrypted copy, which is opened again and compared before it is offered.
- A legacy upload without a known cloud base may be exported or merged, never sent.

### Limits of the providers

- Dropbox and OneDrive replacements are not sent again after a lost response. OneDrive may send a new file again, because that request never replaces one.
- An FTP mismatch found before the installation proves that nothing was committed. An HTTP 412 from WebDAV or OneDrive does not: the system may have sent the request twice, and the answer can belong to the second one.
- FTP, weak WebDAV validators and OneDrive uploads over 4 MiB cannot make the server compare the file at the moment it is replaced.
- Creating a file has its own journal and is not covered here.

## Decisions

Made by the maintainer on 2026-12-28:

1. **A key change whose upload got no answer has a way out:** Check Cloud Copy. It landed separately, before the migration.
2. **A conflict stops marking uploads that are being sent or already confirmed.** PR #353 already made this change: `markConflictedLineage` skips both, and works from the generations that were inspected.
3. **Two held uploads keep blocking each other during the migration.** One rule for one and for several is chosen afterwards.
4. **Unused code is deleted.** Done.

## Known bugs

Each is pinned as it behaves today, so a fix shows up as a deliberate change.

1. **Fixed:** AutoFill reported an unknown result when `prepare` refused a save before anything was written.
2. **Fixed in #353:** a conflict mark could spoil a successful upload by changing the record's generation while it was being sent.
3. **Fixed:** a key change without an answer had no way out.
4. **Merge is offered but always refused in local recovery.** Discard, which keeps a backup, is the only exit.
5. **Unrelated save errors can be hidden** by the general recovery warning while a confirmed upload waits for local cleanup.
6. **Some reads skip records they cannot decode.** `listMarkers` ignores them while `readJournal` stops. The pending badge and Discard use the lenient one.
7. **Revision and hash are compared in a different order** when opening and when uploading, so the two can disagree about whether the cloud file changed.

## Tests

`SaveStateMachineTests` pins these parts against the stores:

- the admission of an ordinary save, a merge, a key change and a removal beside every kind of queued upload record,
- the admission of an ordinary save, a merge without sources, a key change, a preference change and a removal after a restart in every persisted owner state, and that a refused request leaves `owner.json` untouched,
- fixed upload and owner records in the shape 1.24.0 writes, including that rewriting an upload record keeps every field,
- what draining does after a restart in every upload state, and that nothing is sent twice,
- that a held upload is never sent again, and that a local replacement is recorded as unknown before it runs.

`CloudKeyChangeCheckTests` covers the ways out of a key change without an answer. The known bugs are pinned in the suite of the type that has them, each with a comment that names its number.

`testAnUploadAcceptsOnlyTheListedTransitions` checks every event in every state. `testAnUploadIsDiscardedMergedAndRemovedOnlyAsListed` checks who may retire a record. `testALocalSaveAcceptsOnlyTheListedTransitions` does the same for the local replacement. `QueuedSaveChainTests` covers several queued saves, including an interruption between the confirmation and the cleanup.

Killing the app during an upload was tested on the iPhone simulator, not on a device: an ordinary save the provider had stored, one it had not, and a key change it had stored. After a restart nothing was sent twice and every payload was still there. Signed file access, the Keychain on a device and power loss need their own checks.
