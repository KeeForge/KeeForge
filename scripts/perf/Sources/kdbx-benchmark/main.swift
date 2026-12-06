import CryptoKit
import Darwin
import Foundation
import KDBXKit

// KDBX open/save phase benchmark over synthetic KeePassXC-shaped databases.
// Usage: scripts/perf/benchmark.sh --help

struct Options {
    var specs = DatabaseSpec.all
    var runs = 3
    var cipher = KDBXOuterCipher.aes256CBC
    var includeKDF = true
    var markdownPath: String?
    var jsonPath: String?

    static let usage = """
    Usage: benchmark.sh [--sizes LIST] [--runs N] [--cipher aes|chacha] [--no-kdf]
                        [--output FILE.md] [--json FILE.json]

      --sizes   comma-separated: 500, 2000, 10000, 2000+att (2,000 entries and
                20 x 500 KB attachments), or all (default)
      --runs    measured runs per database after one warm-up (default 3)
      --cipher  outer cipher of the generated databases (default aes)
      --no-kdf  skip the realistic-KDF table
      --output  also write the markdown report to FILE.md
      --json    also write machine-readable results to FILE.json
    """

    static func parse(_ arguments: [String]) throws -> Options {
        var options = Options()
        var rest = arguments[...]
        func value(_ flag: String) throws -> String {
            guard let next = rest.popFirst() else { throw BenchmarkError("\(flag) needs a value") }
            return next
        }
        while let flag = rest.popFirst() {
            switch flag {
            case "--sizes":
                let list = try value(flag)
                if list == "all" { options.specs = DatabaseSpec.all; continue }
                options.specs = try list.split(separator: ",").map { token in
                    guard let spec = DatabaseSpec.all.first(where: { $0.id == token }) else {
                        throw BenchmarkError("unknown size \(token); use 500, 2000, 10000, 2000+att or all")
                    }
                    return spec
                }
            case "--runs":
                guard let runs = Int(try value(flag)), runs > 0 else { throw BenchmarkError("--runs needs a positive integer") }
                options.runs = runs
            case "--cipher":
                switch try value(flag) {
                case "aes": options.cipher = .aes256CBC
                case "chacha": options.cipher = .chaCha20
                default: throw BenchmarkError("--cipher is aes or chacha")
                }
            case "--no-kdf": options.includeKDF = false
            case "--output": options.markdownPath = try value(flag)
            case "--json": options.jsonPath = try value(flag)
            case "-h", "--help":
                print(usage)
                exit(0)
            default: throw BenchmarkError("unknown option \(flag)\n\(usage)")
            }
        }
        return options
    }
}

// MARK: - Results

struct PhaseResult: Codable {
    let id: String
    let label: String
    let medianMs: Double
    let samplesMs: [Double]
}

struct DatabaseResult: Codable {
    let id: String
    let label: String
    let entries: Int
    let historyItems: Int
    let attachments: Int
    let fileBytes: Int
    let xmlBytes: Int
    let open: [PhaseResult]
    let save: [PhaseResult]
}

struct KDFResult: Codable {
    let label: String
    let medianMs: Double
}

struct Report: Codable {
    var schemaVersion = 1
    let date: String
    let commit: String
    let machine: String
    let os: String
    let cipher: String
    let runs: Int
    var kdf: [KDFResult]
    var databases: [DatabaseResult]
}

func results(_ samples: PhaseSamples) -> [PhaseResult] {
    samples.order.compactMap { phase in
        samples.median(phase).map {
            PhaseResult(id: phase.id, label: phase.label, medianMs: $0, samplesMs: samples.samples[phase] ?? [])
        }
    }
}

func sysctlString(_ name: String) -> String {
    var size = 0
    guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return "?" }
    var buffer = [CChar](repeating: 0, count: size)
    guard sysctlbyname(name, &buffer, &size, nil, 0) == 0 else { return "?" }
    return String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
}

func sysctlInt(_ name: String) -> Int {
    var value: Int64 = 0
    var size = MemoryLayout<Int64>.size
    return sysctlbyname(name, &value, &size, nil, 0) == 0 ? Int(value) : 0
}

func machineDescription() -> String {
    let cores = "\(sysctlInt("hw.ncpu")) cores (\(sysctlInt("hw.perflevel0.physicalcpu"))P+\(sysctlInt("hw.perflevel1.physicalcpu"))E)"
    return "\(sysctlString("machdep.cpu.brand_string")), \(cores), \(sysctlInt("hw.memsize") >> 30) GiB"
}

func format(_ ms: Double) -> String {
    if ms >= 100 { return String(format: "%.0f", ms) }
    if ms >= 10 { return String(format: "%.1f", ms) }
    return String(format: "%.2f", ms)
}

func megabytes(_ bytes: Int) -> String { String(format: "%.2f MB", Double(bytes) / 1_048_576) }

var markdown = ""
@MainActor func emit(_ line: String = "") {
    print(line)
    fflush(stdout)
    markdown += line + "\n"
}

@MainActor func emitTable(_ title: String, _ databases: [DatabaseResult], _ phases: KeyPath<DatabaseResult, [PhaseResult]>) {
    emit("### \(title)")
    emit()
    emit("| phase | " + databases.map(\.label).joined(separator: " | ") + " |")
    emit("|---|" + databases.map { _ in "---:" }.joined(separator: "|") + "|")
    var rows: [(String, String)] = []
    for database in databases {
        for phase in database[keyPath: phases] where !rows.contains(where: { $0.0 == phase.id }) {
            rows.append((phase.id, phase.label))
        }
    }
    for (id, label) in rows {
        let cells = databases.map { database in
            database[keyPath: phases].first { $0.id == id }.map { format($0.medianMs) } ?? "-"
        }
        emit("| \(label) | " + cells.joined(separator: " | ") + " |")
    }
    emit()
}

// MARK: - Suites

func argon2id(iterations: UInt64, memoryMiB: UInt64, parallelism: UInt32) -> KDBXVariantMap {
    KDBXKeyDerivation.argon2(.init(variant: .id, iterations: iterations, memoryBytes: memoryMiB << 20,
                                       parallelism: parallelism, salt: Data(repeating: 7, count: 32))).parameters
}

/// KDF cost alone; the database tables use a 1 MiB Argon2 to isolate the rest.
func kdfSuite(key: BenchmarkKey) throws -> [KDFResult] {
    let parallelism = UInt32(min(ProcessInfo.processInfo.processorCount, 4))
    let settings: [(String, KDBXVariantMap)] = [
        ("Argon2id 64 MiB x10 p\(parallelism) (new-database Balanced preset)", argon2id(iterations: 10, memoryMiB: 64, parallelism: parallelism)),
        ("Argon2id 256 MiB x12 p\(parallelism) (Maximum preset)", argon2id(iterations: 12, memoryMiB: 256, parallelism: parallelism)),
        ("AES-KDF 1,000,000 rounds", try KDBXKeyDerivation.aesKDF(rounds: 1_000_000, seed: Data(repeating: 3, count: 32)).parameters),
    ]
    return try settings.map { label, parameters in
        var samples = PhaseSamples()
        let phase = Phase(id: "kdf", label: label)
        for _ in 0..<3 { try timed(phase, &samples) { _ = try key.derive(parameters) } }
        return KDFResult(label: label, medianMs: samples.median(phase) ?? .nan)
    }
}

func entryCounts(_ group: KPGroup) -> (entries: Int, history: Int) {
    let entries = group.allEntries
    return (entries.count, entries.reduce(0) { $0 + $1.history.count })
}

func databaseSuite(_ spec: DatabaseSpec, options: Options, key: BenchmarkKey, cheapKDF: KDBXVariantMap) throws -> DatabaseResult {
    let generated = try Generator.generate(spec, cipher: options.cipher, kdfParameters: cheapKDF, key: key)
    var open = PhaseSamples()
    var save = PhaseSamples()

    // Warm-up: time the production entry points once and verify the round trip.
    let sessionKey = SymmetricKey(size: .bits256)
    let publicOpenStart = nowNs()
    let parsed = try KDBXParser.parse(data: generated.file, sessionKey: sessionKey) { try key.derive($0) }
    _ = EntrySearchIndex(entries: parsed.rootGroup.allEntries)
    let publicOpenMs = milliseconds(since: publicOpenStart)
    let counts = entryCounts(parsed.rootGroup)
    guard counts.entries == spec.entries, counts.history == generated.historyItems else {
        throw BenchmarkError("\(spec.label): opened \(counts.entries) entries and \(counts.history) history items")
    }
    let publicSaveStart = nowNs()
    let publicFile = try KDBXWriter.write(rootGroup: parsed.rootGroup, meta: parsed.meta, header: parsed.header,
                                          sessionKey: sessionKey) { try key.derive($0) }
    let publicSaveMs = milliseconds(since: publicSaveStart)
    var warmUp = PhaseSamples()
    let opened = Opened(header: parsed.header, rootGroup: parsed.rootGroup, meta: parsed.meta, sessionKey: sessionKey)
    let phasedFile = try savePhased(opened, key: key, samples: &warmUp)
    // Container-level reopen keeps the warm-up cheap; both writers must
    // produce the same XML length (only the inner stream keys differ).
    let reopenedXML = try [publicFile, phasedFile].map { file in
        try KDBXContainer.read(data: file) { try key.derive($0) }
    }
    guard reopenedXML[0].xml.count == reopenedXML[1].xml.count,
          reopenedXML.allSatisfy({ $0.header.innerHeaderBinaryFields.count == spec.attachments }) else {
        throw BenchmarkError("\(spec.label): the phased save differs from KDBXWriter.write")
    }

    for _ in 0..<options.runs {
        let openStart = nowNs()
        let opened = try openPhased(generated.file, key: key, samples: &open)
        open.add(.openTotal, milliseconds(since: openStart))
        let openedCounts = entryCounts(opened.rootGroup)
        guard openedCounts.entries == counts.entries, openedCounts.history == counts.history else {
            throw BenchmarkError("\(spec.label): the phased open differs from KDBXParser.parse")
        }
        let saveStart = nowNs()
        _ = try savePhased(opened, key: key, samples: &save)
        save.add(.saveTotal, milliseconds(since: saveStart))
    }
    open.add(.openPublic, publicOpenMs)
    save.add(.savePublic, publicSaveMs)
    return DatabaseResult(id: spec.id, label: spec.label, entries: spec.entries, historyItems: generated.historyItems,
                          attachments: spec.attachments, fileBytes: generated.file.count, xmlBytes: generated.xmlBytes,
                          open: results(open), save: results(save))
}

// MARK: - Entry point

// Keeps the run on performance cores; a default-QoS thread can land on an
// efficiency core and double a phase.
pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0)

do {
    let options = try Options.parse(Array(CommandLine.arguments.dropFirst()))
    let key = BenchmarkKey()
    let cheapKDF = KDBXKeyDerivation.argon2(.init(variant: .d, iterations: 1, memoryBytes: 1 << 20, parallelism: 1,
                                                      salt: Data(repeating: 7, count: 32))).parameters
    let started = nowNs()
    var report = Report(
        date: ISO8601DateFormatter().string(from: .now),
        commit: ProcessInfo.processInfo.environment["KDBX_BENCHMARK_COMMIT"] ?? "unknown",
        machine: machineDescription(),
        os: ProcessInfo.processInfo.operatingSystemVersionString,
        cipher: options.cipher.displayName,
        runs: options.runs,
        kdf: [],
        databases: []
    )

    emit("## KDBX open/save benchmark")
    emit()
    emit("- Machine: \(report.machine), macOS \(report.os)")
    emit("- Commit: \(report.commit); \(report.date)")
    emit("- Build: release, `-enable-testing` (`scripts/perf/benchmark.sh`)")
    emit("- Databases: synthetic KeePassXC-shaped XML, ~30% of entries with 5 history versions, outer cipher \(report.cipher), Argon2d 1 MiB x1 KDF so the tables isolate everything but the KDF")
    emit("- Median ms of \(options.runs) runs after one verified warm-up")
    emit()

    if options.includeKDF {
        report.kdf = try kdfSuite(key: key)
        emit("### KDF alone (median of 3)")
        emit()
        emit("| KDF | ms |")
        emit("|---|---:|")
        for result in report.kdf { emit("| \(result.label) | \(format(result.medianMs)) |") }
        emit()
    }

    for spec in options.specs {
        report.databases.append(try databaseSuite(spec, options: options, key: key, cheapKDF: cheapKDF))
    }
    emit("### Databases")
    emit()
    for database in report.databases {
        emit("- \(database.label): \(database.historyItems.formatted()) history items, file \(megabytes(database.fileBytes)), XML \(megabytes(database.xmlBytes))")
    }
    emit()
    emitTable("Open (ms)", report.databases, \.open)
    emitTable("Save (ms)", report.databases, \.save)
    emit("Benchmark wall time: \(String(format: "%.0f", milliseconds(since: started) / 1000)) s")

    if let path = options.markdownPath {
        try markdown.write(toFile: path, atomically: true, encoding: .utf8)
    }
    if let path = options.jsonPath {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(report).write(to: URL(fileURLWithPath: path))
    }
} catch {
    FileHandle.standardError.write(Data("kdbx-benchmark: \(error)\n".utf8))
    exit(1)
}
