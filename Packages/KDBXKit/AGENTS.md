# KDBXKit

**Scope:** the KDBX container as a standalone Swift package: outer and inner headers, key derivation (AES-KDF, Argon2), composite keys and key files, HMAC block framing, outer ciphers, compression, and the inner random stream for protected values. Reading yields `KDBXContainer.Payload` (header plus XML); writing seals XML the caller serialized. The XML itself is `../KDBXXML`; KeeForge's model and everything above it live in `KeeForge/Models/`.

## Invariants

- No KeeForge types, no UI frameworks, no app policy. The package depends only on Foundation, CryptoKit, CommonCrypto, Security, zlib, argon2, and `Vendor/KeeForgeTwofish`.
- No user-facing text. Errors are plain enums; the app gives them localized descriptions (`KeeForge/Models/KDBXKit+Localization.swift`). Adding an error case means adding its message there, in every shipped locale.
- No logging or printing: the package handles keys and decrypted payloads.
- Resource limits come from the caller as a `KDFExecutionPolicy`. The app's presets are in `KeeForge/Models/KDFExecutionPolicy+App.swift`.
- Saving is `prepareHeader` → caller serializes against `header.innerStreamKey` → `seal`. Every prepared header has fresh seeds, IV, inner stream key, and KDF salt, and a ChaCha20 inner stream.
- Wipe transient key material with `SecureWipe`, under the rules in its header comment.
- A read holds one full-size buffer per stage: HMAC blocks are authenticated as slices of the file and appended into a reserved buffer, ChaCha20 decrypts in place, gzip output is reserved from the trailer's size hint (only for gzip input, capped at the limit and at deflate's maximum expansion), and the XML is shifted to the front of the decrypted payload so `Payload.xml` stays zero-based. `seal` likewise frames slices of the encrypted payload into one reserved output, and ChaCha20 encrypts in place. Keep new steps from adding a whole-payload copy; the AutoFill extension has a hard memory limit.
- `Gzip.compress` deflates fixed 1 MiB chunks in parallel (`concurrentPerform`) at zlib's default level, each a raw deflate stream ended by a full flush (the last by the final block), behind one gzip header and a combined CRC-32 and ISIZE trailer. The output depends only on the input and the chunk size, never on the thread count, so keep the chunk size fixed. Every chunk deflates straight into its own slot of one output buffer reserved up front (zlib's tight bound per chunk, redone with the conservative bound if a chunk ever overflows), and the slots are then moved together and the buffer shrunk, so the peak stays at about one compressed payload plus a deflate state per running chunk; do not give chunks buffers of their own that live until a final join, which holds the compressed payload twice. The input is the caller's and is never copied. `GzipTests` checks the output with stock zlib inflate.
- ChaCha20 makes four blocks at a time in SIMD lanes into one keystream buffer that is overwritten in place; `wipe()` zeroes it with the key words. `ChaCha20ReferenceTests` checks it against the old one-block implementation kept as an oracle.

## Public surface

- `KDBXContainer` reads (`readHeader`, `read`) and `KDBXContainerWriter` writes (`prepareHeader`, `seal`). `KDBXKeyDerivation`, `KDBXVariantMap`, `KDBXOuterCipher`, `KDBXInnerStream`, `KDBXKeyFile` (reading key files and generating new XML 2.0 ones), `KDBXCrypto` (composite keys only), `KDFExecutionPolicy`, and `SecureWipe` are the supporting types. Hashing, ciphers, gzip, and byte reading stay internal; widen the surface only for a caller that needs it.
- The header keeps raw values (cipher UUID, compression flags, stream ID, the variant map with unknown types) so a foreign file round-trips and an unknown value can be reported. Typed views (`cipher`, `compression`, `keyDerivation`) are computed from them.
- KDBX 3.1 is mapped onto the KDBX 4 header shape and read through the same calls; it is never written.

## Tests

- `Tests/KDBXKitTests` covers the package on its own, with `@testable import KDBXKit`. Prefer known-answer vectors from independent sources over round trips: a round trip cannot catch a wrong cipher or KDF. `Tests/KDBXKitTests/Fixtures/README.md` lists the fixtures.
- Fixture KDF outputs are precomputed constants, because the fixtures' Argon2 settings take minutes in a debug build. Regenerate them if a fixture changes.
- `scripts/coverage.sh` runs the suite and fails below its line, region, and function floors. Swift has no branch records, so region coverage is the branch measure. Raise a floor when coverage rises; never lower one to land a change. The remaining uncovered regions are library-call failures that cannot happen with valid sizes and compiler regions after `while true` loops.
- CI runs the script in the `macos-unit-tests` job (`../../.github/workflows/tests.yml`). Locally, run it under the repo Xcode lock.
- App tests do not link the package; they import it and get its symbols from the host app, since a second copy would make thrown errors fail type matches. They cover what the app adds on top: the model, saves, localization, and the KeePassXC gate in `KDBXCompatibilityTests`.
