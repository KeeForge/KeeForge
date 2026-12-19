import Foundation
import KDBXKit

/// A client certificate file being chosen: the picked PKCS#12 file and the
/// passphrase typed for it. Shared by the connect form and the account's
/// certificate sheet, which both clear it when they go away.
@MainActor
@Observable
final class WebDAVClientCertificateInput {
    typealias FileReader = @Sendable (URL) async throws -> Data

    /// Far above any real identity with its chain; bounds what a wrong pick can load.
    nonisolated static let maximumFileSize = 1024 * 1024

    var isChoosingFile = false
    var passphrase = ""
    private(set) var fileName: String?
    private(set) var errorMessage: String?

    private var pkcs12 = Data()
    private let readFile: FileReader
    private var generation = 0

    init(readFile: @escaping FileReader = WebDAVClientCertificateInput.readFile) {
        self.readFile = readFile
    }

    /// The chosen certificate, or nil when no file is chosen. Not yet checked against its passphrase.
    var certificate: WebDAVClientCertificate? {
        fileName == nil ? nil : WebDAVClientCertificate(pkcs12: pkcs12, passphrase: passphrase)
    }

    func chooseFile(at url: URL) async {
        clear()
        let generation = generation
        do {
            let data = try await readFile(url)
            // A newer pick, or leaving the form, supersedes this read.
            guard generation == self.generation else { return }
            pkcs12 = data
            fileName = url.lastPathComponent
        } catch {
            guard generation == self.generation else { return }
            errorMessage = error.localizedDescription
        }
    }

    func clear() {
        generation += 1
        SecureWipe.wipe(&pkcs12)
        pkcs12 = Data()
        passphrase = ""
        fileName = nil
        errorMessage = nil
    }

    private nonisolated static func readFile(_ url: URL) async throws -> Data {
        try await Task.detached(priority: .userInitiated) {
            let hasSecurityScope = url.startAccessingSecurityScopedResource()
            defer {
                if hasSecurityScope { url.stopAccessingSecurityScopedResource() }
            }
            do {
                return try CoordinatedFileReader.readData(from: url, maximumByteCount: maximumFileSize)
            } catch CocoaError.fileReadTooLarge {
                throw CloudProviderError.unknown(WebDAVClientCertificate.unreadableMessage)
            }
        }.value
    }
}

/// The client certificate of one connected WebDAV account: what is stored, replacing it, and removing it.
@MainActor
@Observable
final class WebDAVClientCertificateViewModel {
    enum Stored: Equatable {
        case loading
        case none
        case certificate(WebDAVClientCertificateDetails)
        /// Stored, but it can no longer be opened; it can still be replaced or removed.
        case unreadable
    }

    private(set) var stored: Stored = .loading
    private(set) var isWorking = false
    private(set) var errorMessage: String?
    let input: WebDAVClientCertificateInput

    private let manager: any WebDAVClientCertificateManaging
    private let accountID: String
    private var isEnded = false

    init(
        manager: any WebDAVClientCertificateManaging,
        accountID: String,
        input: WebDAVClientCertificateInput = WebDAVClientCertificateInput()
    ) {
        self.manager = manager
        self.accountID = accountID
        self.input = input
    }

    var canRemove: Bool {
        switch stored {
        case .certificate, .unreadable: isWorking == false
        case .loading, .none: false
        }
    }

    var canSave: Bool { isWorking == false && input.certificate != nil }

    func load() async {
        do {
            stored = try await manager.clientCertificateDetails(accountId: accountID).map(Stored.certificate) ?? .none
        } catch CloudProviderError.notAuthenticated {
            stored = .none
            errorMessage = CloudProviderError.notAuthenticated.localizedDescription
        } catch {
            stored = .unreadable
        }
    }

    /// Returns true once the server accepted the chosen certificate and it is stored.
    func save() async -> Bool {
        guard canSave, let certificate = input.certificate else { return false }
        return await perform { [manager, accountID] in
            try await manager.setClientCertificate(certificate, accountId: accountID)
        }
    }

    func remove() async {
        guard canRemove else { return }
        _ = await perform { [manager, accountID] in
            try await manager.removeClientCertificate(accountId: accountID)
        }
    }

    func end() {
        isEnded = true
        input.clear()
    }

    private func perform(_ operation: () async throws -> Void) async -> Bool {
        isWorking = true
        errorMessage = nil
        defer { isWorking = false }
        do {
            try await operation()
            guard isEnded == false else { return true }
            input.clear()
            await load()
            return true
        } catch {
            if isEnded == false { errorMessage = error.localizedDescription }
            return false
        }
    }
}
