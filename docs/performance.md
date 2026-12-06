# Performance

**Living document.** How to measure KeeForge's open, save, and lock cost, and the numbers each change is compared against. Re-run the benchmark and replace the baseline when a change moves it; keep the machine line with the numbers.

## Benchmark

`scripts/perf/benchmark.sh` builds a release benchmark over `Packages/KDBXKit`, `Packages/KDBXXML`, and the app's own model files (symlinked from `KeeForge/Models/`), generates synthetic databases in memory, and times each open and save phase:

```bash
scripts/perf/benchmark.sh                          # every size, ~15 seconds on an M4
scripts/perf/benchmark.sh --sizes 500,2000 --runs 5
scripts/perf/benchmark.sh --json scratch/perf.json --output scratch/perf.md
```

- The databases are KeePassXC-shaped (tab-indented XML, every `<Times>` child, AutoType, five history versions on ~30% of entries, two protected strings per entry). The sizes are 500, 2,000, and 10,000 entries, and 2,000 entries with 20 attachments of 500 KB each.
- The tables use a 1 MiB Argon2d KDF so the KDF does not hide everything else; the KDF table times the real presets on their own.
- The phases mirror `KDBXContainer.read`, `KDBXParser.parse`, `KDBXWriter.write`, and `KDBXContainerWriter.seal` step by step through KDBXKit internals (hence `-enable-testing`). The "check" rows time the production entry points once, so a drifting mirror shows up as a total that no longer matches. The warm-up verifies that both save paths reopen to the same database.
- `--json` writes stable phase ids (`open.document`, `save.serialize`, ...) with every sample, for comparing two runs or gating a release.
- The benchmark covers the parse, model, and write path only. File coordination, Keychain, cache publication, and the derived state the view model builds after unlock are measured with the signposts below on a device.

## Baseline

Recorded before the performance work began. `+dirty` is the uncommitted measurement change itself (signposts and this benchmark); nothing that affects these numbers changed since `5bf9580d`.

- Machine: Apple M4, 10 cores (4P+6E), 24 GiB, macOS Version 27.2.1 (Build 26B131)
- Commit: 52826055+dirty; 2026-12-05T06:50:35Z
- Build: release, `-enable-testing` (`scripts/perf/benchmark.sh`)
- Databases: synthetic KeePassXC-shaped XML, ~30% of entries with 5 history versions, outer cipher AES-256, Argon2d 1 MiB x1 KDF so the tables isolate everything but the KDF
- Median ms of 3 runs after one verified warm-up

### KDF alone (median of 3)

| KDF | ms |
|---|---:|
| Argon2id 64 MiB x10 p4 (new-database Balanced preset) | 122 |
| Argon2id 256 MiB x12 p4 (Maximum preset) | 626 |
| AES-KDF 1,000,000 rounds | 16.0 |

### Databases

- 500 entries: 745 history items, file 0.15 MB, XML 1.69 MB
- 2,000 entries: 3,035 history items, file 0.60 MB, XML 6.84 MB
- 10,000 entries: 15,275 history items, file 3.02 MB, XML 34.36 MB
- 2,000 entries + 20x500 KB att.: 3,035 history items, file 10.37 MB, XML 6.84 MB

### Open (ms)

| phase | 500 entries | 2,000 entries | 10,000 entries | 2,000 entries + 20x500 KB att. |
|---|---:|---:|---:|---:|
| header parse + SHA-256 | 0.01 | 0.01 | 0.03 | 0.01 |
| KDF (cheap) | 0.36 | 0.36 | 0.42 | 0.37 |
| HMAC block verify | 0.08 | 0.31 | 1.78 | 4.84 |
| outer decrypt | 0.02 | 0.05 | 0.33 | 1.15 |
| gunzip | 0.50 | 2.11 | 10.3 | 3.37 |
| inner header + XML copy | 0.05 | 0.15 | 2.05 | 0.55 |
| XML -> KDBXDocument | 895 | 3584 | 17976 | 3576 |
| app model (KDBXParser.model) | 15.9 | 63.5 | 321 | 64.1 |
| EntrySearchIndex | 0.85 | 3.35 | 17.0 | 3.35 |
| **total (phases above)** | 913 | 3656 | 18342 | 3656 |
| check: KDBXParser.parse + index (warm-up run) | 904 | 3651 | 18352 | 3652 |

### Save (ms)

| phase | 500 entries | 2,000 entries | 10,000 entries | 2,000 entries + 20x500 KB att. |
|---|---:|---:|---:|---:|
| model -> KDBXDocument (KDBXWriter) | 1.58 | 6.42 | 34.5 | 6.49 |
| XML serialize | 66.2 | 266 | 1348 | 267 |
| inner header + concat | 0.06 | 0.15 | 1.00 | 0.99 |
| gzip | 6.58 | 27.8 | 139 | 163 |
| KDF (cheap) | 0.38 | 0.39 | 0.38 | 0.39 |
| outer encrypt | 0.09 | 0.35 | 1.74 | 6.57 |
| outer header + HMAC blocks | 0.11 | 0.32 | 1.50 | 5.36 |
| **total (phases above)** | 75.3 | 303 | 1530 | 451 |
| check: KDBXWriter.write (warm-up run) | 77.3 | 308 | 1541 | 460 |

Benchmark wall time: 121 s

What the baseline shows: XML parsing is ~98% of open time and grows linearly (about 1.8 ms per entry with its history). The app model, search index, and everything in the container are small beside it. Saving is dominated by XML serialization, then gzip. With the default Balanced KDF, the KDF adds ~0.1 s to every open and save.

## Changes since the baseline

Same machine and benchmark settings as the baseline, median of 3.

- `<Times>` children other than the three typed dates are no longer parsed as dates, and ISO 8601 date text uses two shared formatters instead of creating two per call. XML -> KDBXDocument: 10,000 entries 17,362 -> 1,869 ms, 2,000 entries 3,461 -> 377 ms; open total at 10,000 entries 17,713 -> 2,215 ms. Save unchanged.
- The reader renders a preserved fragment only when it records one, escaping and unescaping are one pass over the UTF-8 bytes, and the reader no longer runs a protocol cast on every child of an entry or group. XML -> KDBXDocument: 10,000 entries 1,788 -> 735 ms, 2,000 entries 352 -> 145 ms; open total at 10,000 entries 2,118 -> 985 ms. XML serialize at 10,000 entries 1,241 -> 917 ms (median of 5). Most of what remains in the read is `XMLParser` itself: libxml2 and bridging each element's name, text, and attribute dictionary to Swift.
- The writer appends into one byte buffer instead of concatenating a string per element, base64-encodes UUIDs, dates, and masked values straight into it, finds each container's fragments with a cursor instead of filtering every fragment at every position, and scans fragments for protected values, invalid characters, and nesting depth byte by byte instead of by `Character`. Output is byte-identical (`WriterOutputTests`). XML serialize: 10,000 entries 905 -> 132 ms, 2,000 entries 178 -> 26.6 ms (median of 5); save total at 10,000 entries 1,070 -> 295 ms, of which gzip is now the largest phase (127 ms).
- An ordinary save takes the header of the version the session opened or last saved from `KDBXContainer.readHeader` and the session's inner-header fields instead of `KDBXParser.parse` with the KDF (`LocalDatabaseSaver.saveHeader`). That removes one KDF and one full open from every app save: with the cheap KDF, 165 ms at 2,000 entries and 817 ms at 10,000 (the open check row), replaced by the 0.02 ms header parse; with the Balanced KDF another 80 ms. The save's own KDF for the rotated salt remains. Merges, recovery, AutoFill and saves after a reload still parse in full.
- gzip deflates the payload in independent 1 MiB chunks in parallel, pigz-style, at the same zlib level 6, into one ordinary gzip stream (`Gzip.compress`). The output depends only on the input and the chunk size, not on the thread count; files are under 1% larger because each chunk starts without the previous chunk's dictionary, and reading is unchanged. gzip at 10,000 entries 124 -> 21.1 ms, 2,000 entries 24.4 -> 7.28 ms, 2,000 + attachments 147 -> 24.5 ms; save total at 10,000 entries 278 -> 176 ms, 2,000 + attachments 189 -> 65.7 ms (median of 5). A payload of one chunk or less (about 300 entries without attachments) gains nothing. Memory: every chunk deflates straight into its own slot of one output buffer, and the slots are then moved together and the buffer shrunk, so the compressed payload is held once, as with the single growing output before; what is added is a deflate state of about 600 KB per running chunk. Measured as peak footprint over the call on random (incompressible) input, which is what large attachments look like: 64 MB in, +66 MB before and +71 MB after; 200 MB in, +202 MB and +208 MB. For 64 MB of compressible XML (3 MB out), +3 MB and +11 MB.

## Before and after

The baseline above against `d7eced11`, after every change below: same machine, same benchmark settings, median of 3 runs. The save rows were re-measured (median of 5) after parallel gzip. The phase rows not shown moved by less than a millisecond or two.

| phase (ms) | 500 entries | 2,000 entries | 10,000 entries | 2,000 entries + 20x500 KB att. |
|---|---:|---:|---:|---:|
| **Open total**, before | 913 | 3656 | 18342 | 3656 |
| **Open total**, after | 40.6 | 158 | 797 | 166 |
| XML -> KDBXDocument | 895 -> 35.2 | 3584 -> 137 | 17976 -> 691 | 3576 -> 140 |
| app model (KDBXParser.model) | 15.9 -> 3.37 | 63.5 -> 13.2 | 321 -> 67.6 | 64.1 -> 13.6 |
| **Save total**, before | 75.3 | 303 | 1530 | 451 |
| **Save total**, after | 12.1 | 37.4 | 176 | 65.7 |
| XML serialize | 66.2 -> 5.69 | 266 -> 23.0 | 1348 -> 117 | 267 -> 23.3 |
| gzip | 6.58 -> 4.42 | 27.8 -> 7.28 | 139 -> 21.1 | 163 -> 24.5 |

- Opening is about 23 times faster at every size; saving is 8.7 times faster at 10,000 entries and 6.9 times with large attachments. What remains in an open is mostly `XMLParser` itself; in a save, the XML serializer, then gzip.
- The KDF table did not change in code: the Balanced preset measured 122 ms in the baseline run and 80 ms now (the baseline run was noisier). The app no longer runs a second KDF and a full open for every save, which the benchmark's save phases do not include (see the list above).
- Outside the benchmark (each measured in its commit message): ChaCha20 decryption is about three times faster (73 -> 24 ms for 7.9 MB) and a read holds one full-size buffer per stage; unlock, save and lock rebuild the search and tag indexes once instead of two or three times; entry lists cache their sort order and decoded custom icons (a 10,000-entry redraw no longer re-sorts for 44 ms); lock no longer republishes AutoFill identities; an unlock computes one SHA-512 instead of five and leaves an already-current AutoFill copy unwritten; an ordinary local save hashes its bytes twice instead of about twelve times; AutoFill reads the database while the Face ID or Touch ID prompt is up.

## Release performance gate

`ci_scripts/run_perf_gate.sh` runs this benchmark (2,000, 10,000, and 2,000 + attachments, 5 runs, plus the KDF table) and judges it against [performance-budgets.json](performance-budgets.json). Every candidate must pass it (`gates.perf`, `.agents/skills/prepare-release/references/candidate.md`); `ci_scripts/AGENTS.md` has the rules.

- Each tracked phase (the open and save totals, and at 10,000 entries the XML parse, app model, search index, model -> document, serialize, and gzip, plus the Balanced KDF) has an absolute budget of about 4x the numbers above, enforced on every machine. It catches a gross regression such as the one the baseline shows, even on a slower Mac or a CI runner. The gzip and save-total budgets were left where they were before parallel gzip, which scales with the core count, so a runner with few cores still passes.
- On a machine class with a recorded baseline, a phase also fails when it is more than 25% (and 2 ms) slower than that baseline. The baseline is the Apple M4 Mac mini, re-recorded with parallel gzip on top of `63606604`.
- After a change that moves these numbers on purpose, re-record the baseline with `ci_scripts/run_perf_gate.sh --record-baseline` on the baseline machine and update the tables here in the same commit.

The gate covers the parse, model, and write path only. File coordination, Keychain, AutoFill publication, and drawing are checked on a device with the signposts below, during each candidate's soak (`.agents/skills/prepare-release/references/soak.md`).

## Profiling unlock, save, and lock

The app marks its phases with `OSSignposter` intervals in subsystem `KeeForge`, category `Performance` (`KeeForge/Models/PerformanceSignpost.swift`). An interval carries only its fixed phase name, never data. When nothing records them, each costs a flag check.

| Interval | Covers |
|---|---|
| Unlock file read | Reading the local file, or resolving the cloud copy (download included) |
| Unlock cache publish | Refreshing the shared AutoFill copy after a local read |
| Unlock decrypt and parse | Everything below, on a detached task, plus the file digest |
| Key derivation | The KDF, when no express-unlock key applies (absent on an express unlock) |
| Container decrypt | `KDBXContainer.read`: HMAC, decrypt, gunzip, and the KDF when it runs inside |
| XML parse | `KDBXDocument.read`, protected values included |
| Model build | `KDBXParser.model` |
| Derived state rebuild | The view model's indexes, search corpus, and tags (also after every edit) |
| Unlock keychain publish | Storing the quick-unlock keys for the version just read |
| Save | The whole `saveDraft`, until the result is applied |
| Save file read / Save header read | Reading the current file and, only when the session holds no header for that exact version, re-opening it in full for its header |
| Save encrypt | Building, serializing, and encrypting the new file |
| Save file replace | The coordinated, SHA-checked replacement |
| Save cache | Refreshing the shared AutoFill copy |
| Credential store refresh | Preparing AutoFill credential identities on the main actor (the store write runs later, off it) |
| Lock | `DatabaseViewModel.lock` |

On a device:

1. Build a Release configuration and run it under Instruments (Product → Profile in Xcode, or `xcrun xctrace record --template 'Time Profiler' --device <name> --attach KeeForge`).
2. Add the **os_signpost** instrument to the Time Profiler template; the Logging template includes it. Filter it to subsystem `KeeForge`. (Points of Interest shows only the `PointsOfInterest` category, so these intervals appear under os_signpost, not there.)
3. Unlock a test database (never a personal one: Time Profiler symbols do not show secrets, but a trace is a file you may share), make an edit, save, and lock.
4. The os_signpost track shows each interval on its thread; its summary lists count, total, and longest duration per name. Select an interval and the Time Profiler call tree below narrows to that range, which shows what inside a phase is slow.
5. Main-thread work shows as an interval on the main thread; anything above ~100 ms there is a visible hitch.

Measure on the slowest device you support and with a realistic database. Simulator numbers do not transfer: the simulator runs on the Mac's cores.

## After a release: Xcode Organizer

Xcode → Window → Organizer → the app → **Metrics** and **Reports** show field data from App Store and TestFlight installs whose users share analytics with developers. The direct Mac build reports nothing there.

- **Hangs** (Reports → Hangs): main-thread hangs over 250 ms with symbolicated stacks, ranked by occurrence. A stack inside unlock or save points at work that belongs off the main actor.
- **Launch Time** (Metrics): time to first frame, by percentile and device class.
- **Memory** (Metrics): peak and suspended memory. Large databases raise peak memory during parse; the AutoFill extension has a much lower limit than the app (`AutoFillMemoryLimit`).
- Metrics arrive per version after a day or two and only above a usage threshold, so compare versions after both have settled. Compare the 90th percentile, not the median: slow devices and large vaults are where users notice.
