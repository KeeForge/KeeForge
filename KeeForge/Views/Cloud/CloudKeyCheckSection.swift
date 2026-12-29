import SwiftUI

/// Shown in Database Details (iOS) and Database Settings (Mac) while a cloud master-key change is unconfirmed.
/// The alerts and the key sheet are in `cloudKeyCheckPrompts`, which must sit where they stay on screen.
struct CloudKeyCheckSection: View {
    let model: CloudKeyCheckViewModel

    var body: some View {
        if model.isPending {
            #if os(macOS)
            MacCloudKeyCheckCard { message; action }
            #else
            Section {
                message
                action
            } header: {
                Text("Master Key Change Not Confirmed")
            }
            #endif
        }
    }

    private var message: some View {
        Text("KeeForge couldn’t confirm that the new master key reached the cloud. Check the cloud copy to find out which key it uses. Until then, keep both keys. You can’t save or sync this database.")
            .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private var action: some View {
        if model.isWorking {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Checking the cloud copy…").foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
        } else {
            Button("Check Cloud Copy") { Task { await model.check() } }
                .disabled(!model.canCheck)
                .accessibilityIdentifier("database-details.cloud-key-check")
        }
        if model.hasUnsavedChanges {
            Text("Discard your unsaved changes before you check the cloud copy.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }
}

#if os(macOS)
/// Spans both settings columns above the tab's own rows, because it concerns the whole database.
private struct MacCloudKeyCheckCard<Content: View>: View {
    @ViewBuilder let content: Content

    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: 12, style: .continuous) }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 15))
                .foregroundStyle(.orange)
                .padding(.top, 1)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 8) {
                Text("Master Key Change Not Confirmed").fontWeight(.semibold)
                content
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(12)
        .background(Color.orange.opacity(0.1), in: shape)
        .overlay { shape.strokeBorder(Color.orange.opacity(0.3), lineWidth: 1) }
        .accessibilityElement(children: .contain)
    }
}
#endif

extension View {
    func cloudKeyCheckPrompts(_ model: CloudKeyCheckViewModel, exportCopy: @escaping () -> Void,
                              changeKeyAgain: @escaping () -> Void, onSettled: @escaping () -> Void) -> some View {
        modifier(CloudKeyCheckPrompts(model: model, exportCopy: exportCopy, changeKeyAgain: changeKeyAgain, onSettled: onSettled))
    }
}

private struct CloudKeyCheckPrompts: ViewModifier {
    @Bindable var model: CloudKeyCheckViewModel
    let exportCopy: () -> Void
    let changeKeyAgain: () -> Void
    let onSettled: () -> Void

    func body(content: Content) -> some View {
        content
            .task { await model.refresh() }
            .alert(title, isPresented: Binding(get: { model.prompt != nil }, set: { if !$0 { model.prompt = nil } }),
                   presenting: model.prompt, actions: actions, message: message)
            .sheet(isPresented: $model.asksForNewKey, onDismiss: { model.closeKeyPrompt() }) { CloudKeyCheckKeySheet(model: model) }
            .onChange(of: model.isPending) { _, isPending in if !isPending { onSettled() } }
    }

    private var title: Text {
        switch model.prompt {
        case .changed: Text("Master Key Changed")
        case .notChanged: Text("Master Key Not Changed")
        case .confirmKeepingOldKey: Text("Keep the Old Master Key?")
        case .otherKey: Text("Cloud Copy Uses Another Key")
        case .confirmStartingAgain: Text("Start Again from the Cloud Copy?")
        case .checkFailed, .needsUnlock: Text("Couldn’t Check the Cloud Copy")
        case .failed, nil: Text("Master Key Change Not Confirmed")
        }
    }

    @ViewBuilder
    private func actions(_ prompt: CloudKeyCheckViewModel.Prompt) -> some View {
        switch prompt {
        case .changed:
            Button("OK") { model.acknowledgeChange() }
        case .notChanged:
            Button("Try Again") { Task { if await model.tryAgain() { changeKeyAgain() } } }
                .accessibilityIdentifier("cloud-key-check.try-again")
            Button("Keep Old Key") { Task { await model.show(.confirmKeepingOldKey) } }
                .accessibilityIdentifier("cloud-key-check.keep-old")
            Button("Not Now", role: .cancel) {}
        case .confirmKeepingOldKey:
            Button("Keep Old Key", role: .destructive) { Task { await model.keepOldKey() } }
                .accessibilityIdentifier("cloud-key-check.keep-old.confirm")
            Button("Cancel", role: .cancel) {}
        case .otherKey:
            Button("Export Copy…") { exportCopy() }
            Button("Start Again from Cloud Copy…") { Task { await model.show(.confirmStartingAgain) } }
                .accessibilityIdentifier("cloud-key-check.start-again")
            Button("Not Now", role: .cancel) {}
        case .confirmStartingAgain:
            Button("Start Again", role: .destructive) { Task { await model.startAgain() } }
                .accessibilityIdentifier("cloud-key-check.start-again.confirm")
            Button("Cancel", role: .cancel) {}
        case .checkFailed, .needsUnlock, .failed:
            Button("OK", role: .cancel) {}
        }
    }

    private func message(_ prompt: CloudKeyCheckViewModel.Prompt) -> Text {
        switch prompt {
        case .changed: Text("The cloud copy uses the new master key. Use it to unlock this database from now on.")
        case .notChanged: Text("The cloud copy still uses the old master key. You can try the change again or keep the old key.")
        case .confirmKeepingOldKey: Text("KeeForge discards the key change and keeps a backup of it on this device. In rare cases the earlier upload can still arrive. If the database later asks for a different key, use the new one.")
        case .otherKey: Text("Neither the old nor the new master key opens the cloud copy. It may have been changed on another device. Your copy is still on this device.")
        case .confirmStartingAgain: Text("KeeForge replaces the copy on this device with the cloud copy and keeps a backup. You need the cloud copy’s master key to open it.")
        case .checkFailed: Text("KeeForge couldn’t download the cloud copy. Nothing was changed. Check your connection and try again.")
        case .needsUnlock: Text("The cloud copy has been saved again since the change. Unlock this database, then check again.")
        case .failed(let reason): Text(verbatim: reason)
        }
    }
}

struct CloudKeyCheckKeySheet: View {
    @Bindable var model: CloudKeyCheckViewModel
    @State private var isPasswordVisible = false
    @State private var picksKeyFile = false
    @State private var pickerAlert: DocumentPickerService.SelectionAlert?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    // In the form, because a bar title this long is cut off on a phone.
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Enter the New Master Key").font(.headline)
                        Text("The cloud copy has been saved again since the change. Enter the new master key to check whether it opens the cloud copy.")
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Section {
                    PasswordInputRow(title: String(localized: "Master password"), text: $model.newPassword, isVisible: $isPasswordVisible,
                                     fieldAccessibilityIdentifier: "cloud-key-check.password",
                                     visibilityAccessibilityIdentifier: "cloud-key-check.password-visibility")
                        .macFormFieldStyle()
                    LabeledContent("Key File", value: model.keyFileName ?? String(localized: "None"))
                    Button("Select Key File") { picksKeyFile = true }
                        .accessibilityIdentifier("cloud-key-check.key-file")
                } footer: {
                    if let error = model.keyError {
                        Text(verbatim: error).foregroundStyle(Theme.State.warning)
                            .accessibilityIdentifier("cloud-key-check.error")
                    }
                }
            }
            .macGroupedForm()
            .disabled(model.isWorking)
            .navigationTitle("Master Key")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { model.closeKeyPrompt() }
                        .disabled(model.isWorking)
                }
                ToolbarItem(placement: .confirmationAction) {
                    if model.isWorking {
                        ProgressView().controlSize(.small)
                    } else {
                        Button("Check") { Task { await model.checkNewKey() } }
                            .disabled(!model.canCheckNewKey)
                            .accessibilityIdentifier("cloud-key-check.check")
                    }
                }
            }
            .fileImporter(isPresented: $picksKeyFile, allowedContentTypes: DocumentPickerService.keyFilePickerContentTypes) { result in
                switch result {
                case .success(let url): model.selectKeyFile(url)
                case .failure(let error): pickerAlert = DocumentPickerService.pickerFailureAlert(for: error)
                }
            }
            .alert(item: $pickerAlert) { Alert(title: Text($0.title), message: Text($0.message), dismissButton: .default(Text("OK"))) }
        }
        .interactiveDismissDisabled(model.isWorking)
        .macSheetFrame(minWidth: 480, minHeight: 320)
    }
}
