import SwiftUI

/// What Merge from File shows on every platform: the file, its key when this
/// database's own does not open it, and every change before anything is saved.
struct FileMergeForm: View {
    @Bindable var model: FileMergeViewModel
    let chooseFile: () -> Void
    let chooseKeyFile: () -> Void

    @State private var isPasswordVisible = false

    var body: some View {
        Form {
            if let outcome = model.outcome {
                finishedSection(outcome)
            } else {
                sourceSection
                if model.needsKey { keySections }
                if let changes = model.changes {
                    if !changes.removed.isEmpty { removedSection(changes.removed) }
                    if !changes.notKept.isEmpty { notKeptSection(changes.notKept) }
                    changesSection(changes)
                }
            }
        }
        .formStyle(.grouped)
        .disabled(model.activity != nil)
        .onChange(of: model.needsKey) { isPasswordVisible = false }
    }

    private var sourceSection: some View {
        Section {
            if let fileName = model.fileName {
                LabeledContent("File", value: fileName)
                    .accessibilityIdentifier("file-merge.file-name")
            }
            Button(action: chooseFile) {
                if model.fileName == nil { Text("Choose File…") } else { Text("Choose Another File…") }
            }
            .accessibilityIdentifier("file-merge.choose-file")
        } header: {
            Text("Other Copy")
        } footer: {
            if model.fileName == nil {
                Text("Choose another copy of this database, for example one you changed on a different device. KeeForge only reads that file, and shows every change before it saves anything.")
            }
        }
    }

    @ViewBuilder
    private var keySections: some View {
        Section {
            PasswordInputRow(
                title: String(localized: "Master password"),
                text: $model.password,
                isVisible: $isPasswordVisible,
                fieldAccessibilityIdentifier: "file-merge.password-field",
                visibilityAccessibilityIdentifier: "file-merge.password-visibility-button",
                // This password belongs to an existing file, so none may be suggested.
                usesPasswordAutoFill: false
            )
            .macFormFieldStyle()
            .onSubmit { Task { await model.openWithKey() } }

            if let keyFileName = model.keyFileName {
                LabeledContent("Key File", value: keyFileName)
                Button("Clear Key File", role: .destructive) { model.clearKeyFile() }
                    .accessibilityIdentifier("file-merge.keyfile.clear")
            } else {
                Button("Select Key File…", action: chooseKeyFile)
                    .accessibilityIdentifier("file-merge.keyfile.select")
            }
        } header: {
            Text("Unlock Other Copy")
        } footer: {
            Text("This copy has a different master key. KeeForge uses what you enter here once and doesn’t store it.")
        }
    }

    private func removedSection(_ removed: [DatabaseFileMerge.Change]) -> some View {
        Section {
            ForEach(removed, id: \.self) { ChangeRow(change: $0) }
        } header: {
            Text("Removed (\(removed.count))")
                .foregroundStyle(Theme.State.danger)
                .accessibilityIdentifier("file-merge.removed")
        } footer: {
            Text("The other copy deleted these permanently. They are removed here too, not moved to the Recycle Bin.")
        }
    }

    private func notKeptSection(_ notKept: [DatabaseFileMerge.Change]) -> some View {
        Section {
            ForEach(notKept, id: \.self) { ChangeRow(change: $0) }
        } header: {
            Text("Current Version Not Kept (\(notKept.count))")
                .foregroundStyle(Theme.State.warning)
                .accessibilityIdentifier("file-merge.not-kept")
        } footer: {
            Text("The other copy has a newer version of these entries, and this database’s history limits leave no room for the version you have now. Only the backup will hold it.")
        }
    }

    @ViewBuilder
    private func changesSection(_ changes: DatabaseFileMerge.Changes) -> some View {
        if changes.isEmpty {
            Section {
                Text("There is nothing to merge. This database already has everything from the other copy.")
                    .accessibilityIdentifier("file-merge.nothing-to-merge")
            }
        } else {
            Section {
                changeList("Added (\(changes.added.count))", changes.added, identifier: "file-merge.added")
                changeList("Updated (\(changes.updated.count))", changes.updated, identifier: "file-merge.updated")
                changeList("Moved (\(changes.moved.count))", changes.moved, identifier: "file-merge.moved")
                if changes.historyVersionsAdded > 0 {
                    Text("Earlier Versions Added to History (\(changes.historyVersionsAdded))")
                        .accessibilityIdentifier("file-merge.history")
                }
                if changes.hasUnlistedChanges {
                    Text("Other details change, such as icons or the record of deleted items.")
                }
            } header: {
                Text("Changes")
            } footer: {
                if changes.notKept.isEmpty {
                    Text("Replaced versions stay in each entry’s history. KeeForge keeps a backup of the current version.")
                } else {
                    Text("KeeForge keeps a backup of the current version.")
                }
            }
        }
    }

    @ViewBuilder
    private func changeList(_ title: LocalizedStringKey, _ changes: [DatabaseFileMerge.Change], identifier: String) -> some View {
        if !changes.isEmpty {
            DisclosureGroup {
                ForEach(changes, id: \.self) { ChangeRow(change: $0) }
            } label: {
                Text(title).accessibilityIdentifier(identifier)
            }
        }
    }

    private func finishedSection(_ outcome: FileMergeOutcome) -> some View {
        Section {
            switch outcome {
            case .saved:
                Label("The changes are merged and saved.", systemImage: "checkmark.circle.fill")
                    .accessibilityIdentifier("file-merge.finished")
            case .savedWithWarning(let message):
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(Theme.State.warning)
                    .accessibilityIdentifier("file-merge.finished-with-warning")
            case .unconfirmed(let message):
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(Theme.State.warning)
                    .accessibilityIdentifier("file-merge.unconfirmed")
            }
        } header: {
            if case .unconfirmed = outcome { Text("Save Not Confirmed") } else { Text("Changes Merged") }
        } footer: {
            Text("The other copy was not changed.")
        }
    }
}

private struct ChangeRow: View {
    let change: DatabaseFileMerge.Change

    var body: some View {
        Label {
            VStack(alignment: .leading, spacing: Theme.Spacing.textLine) {
                Text(change.displayTitle)
                if !change.location.isEmpty {
                    Text(change.location)
                        .font(PlatformDesign.followsIOSDesign ? Theme.Font.footnote : .caption)
                        .foregroundStyle(.secondary)
                }
            }
        } icon: {
            switch change.kind {
            case .entry: Image(systemName: "key").accessibilityHidden(true)
            case .group: Image(systemName: "folder").accessibilityLabel("Group")
            }
        }
        .accessibilityElement(children: .combine)
    }
}

struct FileMergeErrorBanner: View {
    let message: String

    var body: some View {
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
        .accessibilityIdentifier("file-merge.error")
    }
}

#if os(iOS)
/// Pushed from `DatabaseDetailsView` inside its `NavigationStack`, like `PasswordImportView`.
struct FileMergeView: View {
    let session: DatabaseViewModel

    private enum Picker { case database, keyFile }

    @Environment(\.dismiss) private var dismiss
    @State private var model: FileMergeViewModel
    @State private var picker = Picker.database
    @State private var isPickerPresented = false

    init(session: DatabaseViewModel) {
        self.init(session: session, model: FileMergeViewModel(session: session))
    }

    init(session: DatabaseViewModel, model: FileMergeViewModel) {
        self.session = session
        _model = State(initialValue: model)
    }

    var body: some View {
        FileMergeForm(model: model, chooseFile: { present(.database) }, chooseKeyFile: { present(.keyFile) })
            .navigationTitle("Merge from File")
            .navigationBarTitleDisplayMode(.inline)
            .navigationBarBackButtonHidden(model.activity == .merging)
            .interactiveDismissDisabled(model.activity == .merging)
            .safeAreaInset(edge: .top, spacing: 0) {
                if let errorMessage = model.errorMessage {
                    FileMergeErrorBanner(message: errorMessage)
                        .padding(.horizontal)
                        .padding(.vertical, 8)
                }
            }
            .overlay {
                if let activity = model.activity {
                    ProgressView(activity == .merging ? "Merging" : "Reading File")
                        .padding()
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
            }
            .toolbar { ToolbarItem(placement: .confirmationAction) { confirmButton } }
            .fileImporter(
                isPresented: $isPickerPresented,
                allowedContentTypes: picker == .database
                    ? DocumentPickerService.databasePickerContentTypes : DocumentPickerService.keyFilePickerContentTypes
            ) { result in
                guard case .success(let url) = result else { return }
                let picker = picker
                Task {
                    switch picker {
                    case .database: await model.loadFile(at: url)
                    case .keyFile: await model.selectKeyFile(at: url)
                    }
                }
            }
            .onChange(of: session.state == .unlocked) { _, isUnlocked in
                if !isUnlocked { model.discard() }
            }
            .defersCloudUpdate(session)
            .onDisappear { model.discard() }
    }

    @ViewBuilder
    private var confirmButton: some View {
        if model.outcome != nil {
            Button("Done") { dismiss() }
                .accessibilityIdentifier("file-merge.done")
        } else if model.needsKey {
            Button("Open") { Task { await model.openWithKey() } }
                .disabled(!model.canUseKey)
                .accessibilityIdentifier("file-merge.open")
        } else {
            Button("Merge") {
                Task {
                    await model.merge()
                    if model.outcome == .saved { HapticService.success() }
                }
            }
            .disabled(!model.canMerge)
            .accessibilityIdentifier("file-merge.merge")
        }
    }

    private func present(_ picker: Picker) {
        self.picker = picker
        isPickerPresented = true
    }
}
#endif
