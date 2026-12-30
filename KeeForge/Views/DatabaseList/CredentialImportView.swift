import SwiftUI

/// Import Items: the passwords, verification codes, notes, cards
/// and passkeys another app exported to KeeForge through the system's
/// credential exchange, and the group they go into. Presented by
/// `PasskeyImportCoordinator` on the destination database; the export is read
/// once, when the screen appears, and its secrets are dropped when the screen
/// goes away or the database locks.
struct CredentialImportView: View {
    let session: DatabaseViewModel
    let onFinished: () -> Void

    @State private var model: CredentialImportViewModel
    @State private var showGroupPicker = false
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    #if os(macOS)
    @Environment(MacWorkspacePresentation.self) private var presentation: MacWorkspacePresentation?
    #endif

    init(session: DatabaseViewModel, token: UUID, onFinished: @escaping () -> Void) {
        self.init(session: session,
                  model: Self.makeModel(session: session, loader: { try await Self.readExport(token: token) }),
                  onFinished: onFinished)
    }

    init(session: DatabaseViewModel, model: CredentialImportViewModel, onFinished: @escaping () -> Void) {
        self.session = session
        self.onFinished = onFinished
        _model = State(initialValue: model)
    }

    static func makeModel(session: DatabaseViewModel, loader: @escaping CredentialImportViewModel.Loader) -> CredentialImportViewModel {
        CredentialImportViewModel(
            destinationGroupID: initialDestination(in: session),
            existingPasskeys: { [weak session] in
                PasskeyImport.identities(of: session?.passkeyEntries ?? [])
            },
            duplicateCandidates: { [weak session] in
                session?.credentialImportDuplicateCandidates ?? ItemImportDuplicateCandidates()
            },
            importOperation: { [weak session] drafts, groupID in
                guard let session else {
                    throw DatabaseViewModel.PasswordImportFailure.sessionUnavailable
                }
                return try await session.importEntries(drafts, into: groupID)
            },
            loader: loader
        )
    }

    private var isSessionUnlocked: Bool {
        session.state == .unlocked
    }

    /// The Mac window has one inline editor; the import waits until it is closed.
    private var isBlockedByOpenEditor: Bool {
        #if os(macOS)
        presentation?.currentEntryEditor(in: session) != nil
        #else
        false
        #endif
    }

    var body: some View {
        NavigationStack {
            Form {
                if let summary = model.summary {
                    summarySection(summary)
                } else if let preview = model.preview {
                    previewSection(preview)
                    if preview.likelyDuplicateItems.isEmpty == false {
                        duplicatesSection(preview.likelyDuplicateItems.count)
                    }
                    if model.itemsToImport.isEmpty == false {
                        itemsSection(model.itemsToImport)
                    }
                    if preview.passkeys.items.isEmpty == false {
                        passkeysSection(preview.passkeys.items)
                    }
                    if preview.items.skippedItems.isEmpty == false {
                        skippedItemsSection(preview.items.skippedItems)
                    }
                    if preview.passkeys.skippedPasskeys.isEmpty == false {
                        skippedSection(preview.passkeys.skippedPasskeys)
                    }
                    if model.hasAnythingToImport {
                        destinationSection
                    }
                }
            }
            .macGroupedForm()
            .disabled(model.isLoading || model.isImporting)
            .navigationTitle("Import Items")
            .navigationBarTitleDisplayMode(.inline)
            .safeAreaInset(edge: .top, spacing: 0) {
                if let errorMessage = model.errorMessage {
                    errorBanner(errorMessage)
                        .padding(.horizontal)
                        .padding(.top, 8)
                        .padding(.bottom, 6)
                }
            }
            .overlay {
                if model.isImporting {
                    progressBadge("Importing Entries")
                } else if model.isLoading {
                    progressBadge("Reading Export")
                }
            }
            .toolbar {
                if model.summary == nil {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel", action: onFinished)
                            .disabled(model.isImporting)
                            .accessibilityIdentifier("passkey-import.cancel")
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Import") {
                            Task { await performImport() }
                        }
                        .disabled(model.canImport == false || session.isReadOnly || isBlockedByOpenEditor)
                        .accessibilityIdentifier("passkey-import.import")
                    }
                } else {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done", action: onFinished)
                            .accessibilityIdentifier("passkey-import.done")
                    }
                }
            }
        }
        .interactiveDismissDisabled(model.isImporting)
        .sheet(isPresented: $showGroupPicker) {
            MoveToGroupPickerView(
                options: session.groupDestinationOptions(currentGroupID: model.destinationGroupID),
                navigationTitle: "Select Group"
            ) { groupID in
                model.destinationGroupID = groupID
            }
        }
        .task {
            await model.load()
        }
        .onChange(of: isSessionUnlocked) { _, isUnlocked in
            if isUnlocked == false {
                model.discardPreview()
            }
        }
        .defersCloudUpdate(session)
        .macSheetCancellation { model.discardPreview() }
        .onDisappear {
            model.discardPreview()
        }
        .macSheetFrame(minWidth: 520, minHeight: 520)
    }

    private func performImport() async {
        guard isSessionUnlocked, isBlockedByOpenEditor == false else { return }
        await model.performImport()
        #if os(iOS)
        if model.summary != nil {
            HapticService.success()
        }
        #endif
    }

    // MARK: - Sections

    private func previewSection(_ preview: CredentialImportPreview) -> some View {
        Section {
            if preview.sourceName.isEmpty == false {
                LabeledContent("Exported By", value: preview.sourceName)
                    .accessibilityIdentifier("passkey-import.source")
            }
            LabeledContent("Entries to Import") {
                Text(model.itemsToImport.count, format: .number)
                    .accessibilityIdentifier("passkey-import.entry-count")
            }
            LabeledContent("Passkeys to Import") {
                Text(preview.passkeys.items.count, format: .number)
                    .accessibilityIdentifier("passkey-import.import-count")
            }
            if preview.items.skippedItems.isEmpty == false {
                LabeledContent("Items That Can’t Be Imported") {
                    Text(preview.items.skippedItems.count, format: .number)
                        .accessibilityIdentifier("passkey-import.skipped-item-count")
                }
            }
            if preview.passkeys.skippedPasskeys.isEmpty == false {
                LabeledContent("Passkeys That Can’t Be Imported") {
                    Text(preview.passkeys.skippedPasskeys.count, format: .number)
                        .accessibilityIdentifier("passkey-import.skipped-count")
                }
            }
            if preview.otherCredentialCount > 0 {
                LabeledContent("Other Items Not Imported") {
                    Text(preview.otherCredentialCount, format: .number)
                        .accessibilityIdentifier("passkey-import.other-count")
                }
            }
        } header: {
            Text("Preview")
        } footer: {
            VStack(alignment: .leading, spacing: 6) {
                if model.hasAnythingToImport == false {
                    Text("There is nothing new to import.")
                }
                if preview.otherCredentialCount > 0 {
                    Text("KeeForge imports passwords, verification codes, notes, custom fields, credit cards, Wi-Fi networks, SSH keys and passkeys. The export’s other items, such as addresses and identity documents, are not imported.")
                }
            }
        }
    }

    private func duplicatesSection(_ count: Int) -> some View {
        Section {
            LabeledContent("Likely Duplicates") {
                Text(count, format: .number)
                    .accessibilityIdentifier("passkey-import.duplicate-count")
            }
            Toggle("Skip Likely Duplicates", isOn: $model.skipsLikelyDuplicates)
                .accessibilityIdentifier("passkey-import.skip-duplicates")
        } footer: {
            Text("These items have the same website and user name, Wi-Fi network name or SSH key as an entry already in this database, or as an earlier item of the export.")
        }
    }

    private func itemsSection(_ items: [ItemImportPreview.Item]) -> some View {
        Section("Entries") {
            ForEach(items.indices, id: \.self) { index in
                importRow(title: items[index].title, subtitle: items[index].detail, detail: "")
                    .accessibilityIdentifier("passkey-import.entry")
            }
        }
    }

    private func passkeysSection(_ items: [PasskeyImportPreview.Item]) -> some View {
        Section("Passkeys") {
            ForEach(items.indices, id: \.self) { index in
                importRow(title: items[index].title, subtitle: items[index].relyingPartyID, detail: items[index].userName)
                    .accessibilityIdentifier("passkey-import.item")
            }
        }
    }

    private func skippedItemsSection(_ skipped: [ItemImportPreview.SkippedItem]) -> some View {
        Section("Items That Can’t Be Imported") {
            ForEach(skipped.indices, id: \.self) { index in
                importRow(title: skipped[index].title, subtitle: "", detail: skipped[index].reason.title)
                    .accessibilityIdentifier("passkey-import.skipped-item-row")
            }
        }
    }

    private func skippedSection(_ skipped: [PasskeyImportPreview.SkippedPasskey]) -> some View {
        Section("Passkeys That Can’t Be Imported") {
            ForEach(skipped.indices, id: \.self) { index in
                importRow(title: skipped[index].title, subtitle: skipped[index].relyingPartyID,
                          detail: skipped[index].reason.title)
                    .accessibilityIdentifier("passkey-import.skipped-row")
            }
        }
    }

    /// Every string here but a skip reason comes from the other app, so it is
    /// shown verbatim.
    private func importRow(title: String, subtitle: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: title)
                .lineLimit(2)
            if subtitle.isEmpty == false {
                Text(verbatim: subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            if detail.isEmpty == false {
                Text(verbatim: detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private var destinationGroupLabel: some View {
        Label(destinationGroupName, systemImage: "folder")
            .foregroundStyle(.secondary)
    }

    private var destinationSection: some View {
        Section {
            LabeledContent("Database", value: session.databaseReference.displayName)
                .accessibilityIdentifier("passkey-import.database")
            Button {
                showGroupPicker = true
            } label: {
                HStack {
                    if dynamicTypeSize.isAccessibilitySize {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Import Into")
                            destinationGroupLabel
                        }

                        Spacer()
                    } else {
                        Text("Import Into")

                        Spacer()

                        destinationGroupLabel
                    }

                    Image(systemName: "chevron.right")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("passkey-import.destination")
            .macHoverHighlight()
        } header: {
            Text("Destination")
        } footer: {
            VStack(alignment: .leading, spacing: 6) {
                if session.isReadOnly {
                    Text(session.readOnlyExplanation)
                } else {
                    Text("Imported items are added as new entries. Existing entries are not changed.")
                }
                if isBlockedByOpenEditor {
                    Text("Finish editing the open entry first.")
                        .foregroundStyle(Theme.State.warning)
                }
            }
        }
    }

    private func summarySection(_ summary: CredentialImportViewModel.Summary) -> some View {
        Section {
            LabeledContent("Imported") {
                Text(summary.importedCount, format: .number)
                    .accessibilityIdentifier("passkey-import.imported-count")
            }
            LabeledContent("Skipped") {
                Text(summary.skippedCount, format: .number)
                    .accessibilityIdentifier("passkey-import.summary-skipped-count")
            }
        } header: {
            Text("Import Finished")
        } footer: {
            switch summary.outcome {
            case .saved:
                EmptyView()
            case .awaitingConflictResolution:
                Text("This database changed outside KeeForge, so the imported entries are not saved yet. Choose how to resolve the save conflict to finish saving them.")
            case .saveFailed(let message):
                Text("The imported entries were added but not saved: \(message) Use Retry Save on the database to save them.")
                    .accessibilityIdentifier("passkey-import.save-failed")
            }
        }
    }

    private var destinationGroupName: String {
        session.group(withID: model.destinationGroupID)?.name ?? ""
    }

    private func progressBadge(_ title: LocalizedStringKey) -> some View {
        ProgressView(title)
            .padding()
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func errorBanner(_ message: String) -> some View {
        Label {
            Text(message)
                .font(.subheadline.weight(.semibold))
                .fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: "exclamationmark.triangle.fill")
        }
        .foregroundStyle(Theme.State.danger)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(Theme.State.dangerSoft, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(Theme.State.danger.opacity(0.35), lineWidth: 1)
        )
        .accessibilityIdentifier("passkey-import.error")
    }

    /// The top of the visible tree, unless that is not a place entries can go.
    private static func initialDestination(in session: DatabaseViewModel) -> UUID {
        let options = session.groupDestinationOptions(currentGroupID: nil)
        if let rootID = session.workspaceRootGroupID, options.contains(where: { $0.id == rootID }) {
            return rootID
        }
        return options.first?.id ?? UUID()
    }

    nonisolated private static func readExport(token: UUID) async throws -> ExchangedCredentialBatch {
        guard #available(iOS 26.4, macOS 26.4, *) else { throw CredentialImportViewModel.LoadFailure.systemUpdateRequired }
        return try await CredentialExchange.importBatch(token: token)
    }
}

extension View {
    /// Verification-code links and credential exports report to the same
    /// host, and sibling `.alert(item:)` modifiers collide, so both share one.
    func incomingAlerts(
        enrollment: Binding<TOTPEnrollmentAlert?>,
        passkeyImport: Binding<PasskeyImportAlert?>
    ) -> some View {
        alert(item: Binding<IncomingAlert?>(
            get: {
                enrollment.wrappedValue.map(IncomingAlert.enrollment)
                    ?? passkeyImport.wrappedValue.map(IncomingAlert.passkeyImport)
            },
            set: { alert in
                guard alert == nil else { return }
                if enrollment.wrappedValue != nil {
                    enrollment.wrappedValue = nil
                } else {
                    passkeyImport.wrappedValue = nil
                }
            }
        )) { $0.alertContent }
    }
}

private enum IncomingAlert: Identifiable {
    case enrollment(TOTPEnrollmentAlert)
    case passkeyImport(PasskeyImportAlert)

    var id: String {
        switch self {
        case .enrollment(let alert): "enrollment-\(alert.id)"
        case .passkeyImport(let alert): "passkey-import-\(alert.id)"
        }
    }

    var alertContent: Alert {
        switch self {
        case .enrollment(let alert):
            alert.alertContent
        case .passkeyImport(let alert):
            Alert(title: Text(alert.title), message: Text(alert.message), dismissButton: .default(Text("OK")))
        }
    }
}
