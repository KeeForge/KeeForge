import SwiftUI

struct AutoFillPasskeyCreatorView: View {
    private struct AlertState: Identifiable {
        enum Kind {
            case warningAndCancel
            case error
        }

        let kind: Kind
        let message: String

        var id: String {
            "\(kind)-\(message)"
        }
    }

    let context: CredentialProviderPasskeyCreatorContext
    let onSave: @Sendable (CredentialProviderPasskeyDestination) async -> CredentialProviderEntrySaveOutcome
    let onCancel: () -> Void

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var title: String
    /// The entry the passkey is added to; nil creates a new one.
    @State private var existingEntry: KPEntry?
    @State private var isChoosingEntry = false
    @State private var isSaving = false
    @State private var inlineWarningMessage: String?
    @State private var alertState: AlertState?

    init(
        context: CredentialProviderPasskeyCreatorContext,
        onSave: @escaping @Sendable (CredentialProviderPasskeyDestination) async -> CredentialProviderEntrySaveOutcome,
        onCancel: @escaping () -> Void
    ) {
        self.context = context
        self.onSave = onSave
        self.onCancel = onCancel
        _title = State(initialValue: context.initialTitle)
    }

    var body: some View {
        #if os(macOS)
        // Swapped in place: the credential panel hosts one view at a time.
        if isChoosingEntry, let choices = context.existingEntries {
            entryPicker(choices)
        } else {
            creator
        }
        #else
        creator
            .sheet(isPresented: $isChoosingEntry) {
                if let choices = context.existingEntries {
                    entryPicker(choices)
                }
            }
        #endif
    }

    private func entryPicker(_ choices: CredentialProviderPasskeyEntryChoices) -> some View {
        AutoFillSearchView(
            entries: choices.matches,
            searchEntries: choices.allEntries,
            possibleEntries: choices.possibleMatches,
            customIcons: choices.customIcons,
            title: "Choose Entry",
            sharedCopyDate: choices.sharedCopyDate,
            onSelect: choose,
            onSelectPossible: choose,
            onCancel: { isChoosingEntry = false }
        )
    }

    private func choose(_ entry: KPEntry) {
        existingEntry = entry
        isChoosingEntry = false
    }

    private var creator: some View {
        NavigationStack {
            #if os(macOS)
            VStack(spacing: 0) {
                AutoFillMacHeader {
                    HStack {
                        Text("New Passkey")
                            .font(.headline)
                        Spacer()
                    }
                }
                form
                AutoFillMacFooter {
                    cancelButton
                        .keyboardShortcut(.cancelAction)
                    saveButton
                        .keyboardShortcut(.defaultAction)
                }
            }
            #else
            form
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    AutoFillCreatorSaveBar(
                        title: "Save Passkey",
                        isSaving: isSaving,
                        accessibilityIdentifier: "autofill-passkey-creator.save"
                    ) {
                        Task {
                            await save()
                        }
                    }
                }
            #endif
        }
        .alert(item: $alertState) { state in
            Alert(
                title: Text(state.kind == .warningAndCancel ? "Database Changed" : "Couldn't Save"),
                message: Text(state.message),
                dismissButton: .default(Text("OK")) {
                    if state.kind == .warningAndCancel {
                        onCancel()
                    }
                }
            )
        }
    }

    private var cancelButton: some View {
        Button("Cancel", action: onCancel)
            .disabled(isSaving)
            .accessibilityIdentifier("autofill-passkey-creator.cancel")
    }

    #if os(macOS)
    @ViewBuilder
    private var saveButton: some View {
        if isSaving {
            ProgressView()
        } else {
            Button("Save Passkey") {
                Task {
                    await save()
                }
            }
            .accessibilityIdentifier("autofill-passkey-creator.save")
        }
    }
    #endif

    private var form: some View {
        Form {
            if let inlineWarningMessage {
                Section {
                    Text(inlineWarningMessage)
                        .foregroundStyle(Theme.State.warning)
                        .accessibilityIdentifier("autofill-passkey-creator.database-changed-warning")
                }
            }

            Section {
                LabeledContent("Website", value: context.relyingPartyIdentifier)
                    .accessibilityIdentifier("autofill-passkey-creator.relying-party")
                LabeledContent("Username", value: context.userName)
                    .accessibilityIdentifier("autofill-passkey-creator.username")
                LabeledContent("Database", value: context.databaseName)
                    .accessibilityIdentifier("autofill-passkey-creator.database")
                if existingEntry == nil {
                    LabeledContent("Group", value: context.destinationGroupName)
                        .accessibilityIdentifier("autofill-passkey-creator.group")
                }
            } footer: {
                if context.awaitsWriteBack {
                    Text("KeeForge adds this passkey to the database file the next time you unlock the database in the app.")
                        .accessibilityIdentifier("autofill-passkey-creator.write-back-note")
                }
            }

            if let existingEntry {
                existingEntrySection(existingEntry)
            } else {
                newEntrySection
            }
        }
        .macGroupedForm()
        .navigationTitle("New Passkey")
        .passkeyNavigationTitleStyle()
        .disabled(isSaving)
        #if os(iOS)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                cancelButton
            }
        }
        #endif
    }

    @ViewBuilder
    private var newEntrySection: some View {
        Section {
            VStack(alignment: .leading, spacing: 6) {
                Text("Title")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                titleField
                    .macFormFieldStyle()
                    .macLabelsHidden()
                    .accessibilityIdentifier("autofill-passkey-creator.title-field")
            }
            .padding(.vertical, 2)
        }

        if context.existingEntries != nil {
            Section {
                Button("Add to Existing Entry…") { isChoosingEntry = true }
                    .accessibilityIdentifier("autofill-passkey-creator.choose-entry")
            } footer: {
                Text("Entries that already have a passkey aren’t listed.")
            }
        }
    }

    private func existingEntrySection(_ entry: KPEntry) -> some View {
        Section {
            LabeledContent("Entry") {
                VStack(alignment: dynamicTypeSize.isAccessibilitySize ? .leading : .trailing, spacing: 2) {
                    Text(entry.title.isEmpty ? String(localized: "(untitled)") : entry.title)
                    if !entry.username.isEmpty {
                        Text(entry.username)
                            .font(.caption)
                    }
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("autofill-passkey-creator.existing-entry")

            Button("Choose Another Entry…") { isChoosingEntry = true }
                .accessibilityIdentifier("autofill-passkey-creator.choose-entry")
            Button("Create New Entry Instead") { existingEntry = nil }
                .accessibilityIdentifier("autofill-passkey-creator.new-entry")
        } footer: {
            Text("KeeForge adds the passkey to this entry and leaves everything else in it unchanged.")
        }
    }

    @ViewBuilder
    private var titleField: some View {
        #if os(iOS)
        TextField("Title", text: $title)
            .textInputAutocapitalization(.words)
            .autocorrectionDisabled()
        #else
        TextField("Title", text: $title)
        #endif
    }

    private func save() async {
        guard !isSaving else { return }
        isSaving = true
        inlineWarningMessage = nil
        defer {
            isSaving = false
        }

        let destination: CredentialProviderPasskeyDestination = existingEntry.map { .existingEntry(id: $0.id) }
            ?? .newEntry(title: title)
        switch await onSave(destination) {
        case .completed:
            break
        case .showWarningAndCancel(let message):
            inlineWarningMessage = message
            alertState = AlertState(kind: .warningAndCancel, message: message)
        case .showError(let message):
            alertState = AlertState(kind: .error, message: message)
        }
    }
}

private extension View {
    @ViewBuilder
    func passkeyNavigationTitleStyle() -> some View {
        #if os(iOS)
        navigationBarTitleDisplayMode(.inline)
        #else
        self
        #endif
    }
}
