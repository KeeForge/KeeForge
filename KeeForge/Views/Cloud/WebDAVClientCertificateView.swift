import SwiftUI
import UniformTypeIdentifiers

/// The rows that choose a client certificate file, for a grouped form's section.
struct WebDAVClientCertificateRows: View {
    @Bindable var input: WebDAVClientCertificateInput
    @State private var isPassphraseVisible = false
    @FocusState private var isPassphraseFocused: Bool
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        if let fileName = input.fileName {
            HStack {
                Label {
                    Text(verbatim: fileName).lineLimit(1).truncationMode(.middle)
                } icon: {
                    Image(systemName: "checkmark.seal")
                }
                Spacer()
                Button("Remove", role: .destructive) { input.clear() }
                    .buttonStyle(.borderless)
                    .accessibilityIdentifier("webdav.certificate.clear")
            }
            passphraseRow
        } else {
            WebDAVClientCertificateChooseButton(input: input)
        }
        if let errorMessage = input.errorMessage {
            WebDAVClientCertificateError(message: errorMessage)
        }
    }

    @ViewBuilder
    private var passphraseRow: some View {
        #if os(iOS)
        let layout = dynamicTypeSize >= .xxLarge
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
            : AnyLayout(HStackLayout(spacing: 12))
        layout {
            Text("Passphrase")
                .onTapGesture { isPassphraseFocused = true }
                // The field carries this name itself.
                .accessibilityHidden(true)
            passphraseField(prompt: Text(verbatim: "")).focused($isPassphraseFocused)
        }
        #else
        // A grouped Mac form shows the field's title as its label.
        passphraseField(prompt: nil).macFormFieldStyle()
        #endif
    }

    private func passphraseField(prompt: Text?) -> some View {
        PasswordInputRow(
            title: String(localized: "Passphrase"),
            text: $input.passphrase,
            isVisible: $isPassphraseVisible,
            fieldAccessibilityIdentifier: "webdav.certificate.passphrase-field",
            visibilityAccessibilityIdentifier: "webdav.certificate.passphrase-visibility-button",
            usesPasswordAutoFill: false,
            prompt: prompt
        )
    }
}

struct WebDAVClientCertificateChooseButton: View {
    let input: WebDAVClientCertificateInput

    var body: some View {
        Button("Choose Certificate File…") { input.isChoosingFile = true }
            .accessibilityIdentifier("webdav.certificate.choose")
    }
}

extension View {
    /// The file picker behind the choose button. Attach it to the form, which outlives the button.
    func webDAVClientCertificateImporter(_ input: WebDAVClientCertificateInput) -> some View {
        fileImporter(
            isPresented: Binding(get: { input.isChoosingFile }, set: { input.isChoosingFile = $0 }),
            allowedContentTypes: [.pkcs12]
        ) { result in
            guard case .success(let url) = result else { return }
            Task { await input.chooseFile(at: url) }
        }
    }
}

private struct WebDAVClientCertificateError: View {
    let message: String

    var body: some View {
        Label {
            Text(message).foregroundStyle(Theme.State.danger)
        } icon: {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.State.danger)
        }
        .accessibilityIdentifier("webdav.certificate.error")
    }
}

/// Shows, replaces and removes the client certificate of one WebDAV account.
struct WebDAVClientCertificateView: View {
    @State private var viewModel: WebDAVClientCertificateViewModel
    @State private var confirmsRemoval = false
    @Environment(\.dismiss) private var dismiss
    private let accountName: String

    /// Nil for an account whose provider has no client certificates.
    init?(account: CloudAccount) {
        guard let manager = Self.manager(for: account) else { return nil }
        self.init(accountName: account.displayName,
                  viewModel: WebDAVClientCertificateViewModel(manager: manager, accountID: account.id))
    }

    init(accountName: String, viewModel: WebDAVClientCertificateViewModel) {
        self.accountName = accountName
        _viewModel = State(initialValue: viewModel)
    }

    static func manager(for account: CloudAccount) -> (any WebDAVClientCertificateManaging)? {
        CloudProviderRegistry.provider(for: account.provider) as? any WebDAVClientCertificateManaging
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    storedCertificate
                } header: {
                    Text(verbatim: accountName)
                }

                Section {
                    WebDAVClientCertificateRows(input: viewModel.input)
                } header: {
                    Text("New Certificate")
                } footer: {
                    Text("KeeForge checks the certificate with the server before saving it. It is kept in the Keychain on this device and presented only to this server.")
                }
            }
            .macGroupedForm()
            .webDAVClientCertificateImporter(viewModel.input)
            .navigationTitle("Client Certificate")
            .navigationBarTitleDisplayMode(.inline)
            .disabled(viewModel.isWorking)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                        .disabled(viewModel.isWorking)
                        .accessibilityIdentifier("webdav.certificate.close")
                }
                ToolbarItem(placement: .confirmationAction) {
                    if viewModel.isWorking {
                        ProgressView().controlSize(.small)
                    } else {
                        Button("Save") {
                            Task { if await viewModel.save() { dismiss() } }
                        }
                        .disabled(viewModel.canSave == false)
                        .accessibilityIdentifier("webdav.certificate.save")
                    }
                }
            }
        }
        .errorAlert("Client Certificate", message: $viewModel.errorMessage)
        .interactiveDismissDisabled(viewModel.isWorking)
        .task { await viewModel.load() }
        .onDisappear { viewModel.end() }
        .macSheetFrame(minWidth: 480, minHeight: 360)
    }

    @ViewBuilder
    private var storedCertificate: some View {
        switch viewModel.stored {
        case .loading:
            ProgressView()
        case .none:
            Text("No client certificate").foregroundStyle(.secondary)
                .accessibilityIdentifier("webdav.certificate.none")
        case .certificate(let details):
            VStack(alignment: .leading, spacing: 2) {
                if let name = details.name { Text(verbatim: name) }
                if let date = details.expirationDate {
                    let day = date.formatted(date: .abbreviated, time: .omitted)
                    Text(details.isExpired ? "Expired \(day)" : "Expires \(day)")
                        .font(.footnote)
                        .foregroundStyle(details.isExpired ? Theme.State.danger : Color.secondary)
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("webdav.certificate.details")
            removeButton
        case .unreadable:
            Text("KeeForge can't open the stored certificate. Choose it again.")
                .foregroundStyle(Theme.State.danger)
            removeButton
        }
    }

    private var removeButton: some View {
        Button("Remove…", role: .destructive) { confirmsRemoval = true }
            .disabled(viewModel.canRemove == false)
            .accessibilityIdentifier("webdav.certificate.remove")
            .confirmationDialog("Remove Client Certificate?", isPresented: $confirmsRemoval) {
                Button("Remove", role: .destructive) { Task { await viewModel.remove() } }
                    .accessibilityIdentifier("webdav.certificate.remove.confirm")
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("KeeForge can't sync with a server that requires this certificate until you choose one again.")
            }
    }
}
