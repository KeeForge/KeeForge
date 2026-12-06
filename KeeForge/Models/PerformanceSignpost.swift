import os

/// Signpost intervals around unlock, save, and lock phases, for Instruments'
/// os_signpost instrument (subsystem `KeeForge`, category `Performance`).
/// Each interval carries only its fixed `Phase` name: never a title, user
/// name, URL, file name, or secret. `docs/performance.md` explains profiling.
enum PerformanceSignpost {
    enum Phase: CaseIterable, Sendable {
        case unlockFileRead
        case unlockCachePublish
        case unlockDecryptAndParse
        case keyDerivation
        case containerDecrypt
        case xmlParse
        case modelBuild
        case derivedStateRebuild
        case unlockKeychainPublish
        case save
        case saveFileRead
        case saveHeaderRead
        case saveEncrypt
        case saveFileReplace
        case saveCache
        case credentialStoreRefresh
        case lock

        var name: StaticString {
            switch self {
            case .unlockFileRead: "Unlock file read"
            case .unlockCachePublish: "Unlock cache publish"
            case .unlockDecryptAndParse: "Unlock decrypt and parse"
            case .keyDerivation: "Key derivation"
            case .containerDecrypt: "Container decrypt"
            case .xmlParse: "XML parse"
            case .modelBuild: "Model build"
            case .derivedStateRebuild: "Derived state rebuild"
            case .unlockKeychainPublish: "Unlock keychain publish"
            case .save: "Save"
            case .saveFileRead: "Save file read"
            case .saveHeaderRead: "Save header read"
            case .saveEncrypt: "Save encrypt"
            case .saveFileReplace: "Save file replace"
            case .saveCache: "Save cache"
            case .credentialStoreRefresh: "Credential store refresh"
            case .lock: "Lock"
            }
        }
    }

    struct Interval: Sendable {
        fileprivate let phase: Phase
        fileprivate let state: OSSignpostIntervalState

        func end() {
            PerformanceSignpost.signposter.endInterval(phase.name, state)
        }
    }

    static let signposter = OSSignposter(subsystem: "KeeForge", category: "Performance")

    /// Starts an interval; pair with `defer { interval.end() }`. Costs a
    /// flag check when no tool is recording.
    static func begin(_ phase: Phase) -> Interval {
        Interval(phase: phase, state: signposter.beginInterval(phase.name, id: signposter.makeSignpostID()))
    }

    static func measure<T>(_ phase: Phase, _ body: () throws -> T) rethrows -> T {
        let interval = begin(phase)
        defer { interval.end() }
        return try body()
    }

    static func measure<T>(
        _ phase: Phase,
        isolation: isolated (any Actor)? = #isolation,
        _ body: () async throws -> T
    ) async rethrows -> T {
        let interval = begin(phase)
        defer { interval.end() }
        return try await body()
    }
}
