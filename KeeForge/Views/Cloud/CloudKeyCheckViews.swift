import SwiftUI

#if os(iOS)
/// The reminder in a database opened read-only. On the Mac, `MacDatabaseStatus` carries the same notice.
struct CloudKeyCheckBanner: View {
    let model: CloudKeyCheckViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(model.noticeText)
                .font(.subheadline.weight(.semibold))
                .fixedSize(horizontal: false, vertical: true)
            Button("Check Cloud Copy") { Task { await model.check() } }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(PlatformDesign.followsIOSDesign ? .capsule : .automatic)
                .disabled(!model.canCheck)
                .accessibilityIdentifier("cloud-key-check-banner.check")
        }
        .vaultNoticeCard()
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("cloud-key-check-banner")
    }
}
#endif

/// On the unlock form: the new key does not open the copy on this device until the change is settled.
/// The form refreshes the model when it appears; an empty view never gets `onAppear`.
struct CloudKeyCheckUnlockNote: View {
    let model: CloudKeyCheckViewModel

    var body: some View {
        if model.isPending {
            Label("Your master key change isn’t confirmed yet. Unlock with the old key.", systemImage: "exclamationmark.triangle.fill")
                .font(.footnote)
                .foregroundStyle(Theme.State.warning)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("unlock.key-change-note")
        }
    }
}

/// Stands in for the open database until its unconfirmed key change is checked.
struct CloudKeyCheckScreen: View {
    let session: DatabaseViewModel
    let reconnect: () -> Void
    var onSettled: () -> Void = {}
    @State private var exportRequest: DatabaseExportRequest?

    private var model: CloudKeyCheckViewModel { session.cloudKeyCheck }

    var body: some View {
        page
            .modifier(CloudKeyCheckPrompts(model: model, exportCopy: { exportRequest = .currentCopy(session.databaseReference) },
                                           onSettled: onSettled))
            .databaseExporter(request: $exportRequest)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("cloud-key-check-screen")
    }

    #if os(macOS)
    private var page: some View {
        MacLockedPageLayout {
            VStack(spacing: 0) {
                MacLockedPageHeader(tile: .symbol(symbol), title: title, subtitle: session.databaseDisplayName)
                Text(message)
                    .font(.system(size: 13))
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 14)
                VStack(spacing: 10) { actions }
                    .frame(width: 240)
                    .controlSize(.large)
                    .padding(.top, 22)
            }
            .frame(width: 420)
        } footer: { EmptyView() }
    }
    #else
    private var page: some View {
        ScrollView {
            VStack(spacing: 0) {
                Image(systemName: symbol)
                    .font(.largeTitle)
                    .foregroundStyle(Theme.State.warning)
                    .accessibilityHidden(true)
                Text(title)
                    .font(.title2.weight(.bold))
                    .accessibilityAddTraits(.isHeader)
                    .padding(.top, 16)
                Text(message)
                    .foregroundStyle(.secondary)
                    .padding(.top, 8)
                VStack(spacing: Theme.Spacing.cardGap) { actions }
                    .controlSize(.large)
                    .padding(.top, 28)
            }
            .multilineTextAlignment(.center)
            .padding(.horizontal, 22)
            .padding(.vertical, 24)
            .frame(maxWidth: 440)
            .containerRelativeFrame(.vertical, alignment: .center) { height, _ in height }
            .frame(maxWidth: .infinity)
        }
        .scrollBounceBehavior(.basedOnSize)
        .background(UnlockViewBackground())
        .databaseNavigationTitle(session.databaseDisplayName, subtitle: "")
    }
    #endif

    private var symbol: String { model.checkFailure == nil ? "key.fill" : "exclamationmark.icloud.fill" }

    private var title: String {
        model.checkFailure == nil
            ? String(localized: "Finish Your Master Key Change")
            : String(localized: "Couldn’t Check the Cloud Copy")
    }

    private var message: String {
        switch model.checkFailure {
        case nil:
            String(localized: "KeeForge couldn’t confirm that the new master key reached the cloud. Check the cloud copy to continue. Keep both keys until then.")
        case .unreachable:
            String(localized: "Check your connection and try again. Until then, you can look up your passwords but not change anything.")
        case .signInNeeded:
            String(localized: "Sign in to your cloud account again. Until then, you can look up your passwords but not change anything.")
        }
    }

    @ViewBuilder private var actions: some View {
        if model.isWorking {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Checking the cloud copy…").foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
        } else {
            if model.checkFailure == .signInNeeded {
                button("Reconnect \(session.databaseReference.cloudProviderKind?.displayName ?? String(localized: "cloud"))", action: reconnect)
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("cloud-key-check-screen.reconnect")
            } else {
                button(model.checkFailure == nil ? "Check Cloud Copy" : "Try Again") { Task { await model.check() } }
                    .buttonStyle(.borderedProminent)
                    .disabled(!model.canCheck)
                    .accessibilityIdentifier("cloud-key-check-screen.check")
            }
            if model.offersReadOnly {
                button("Open Read-Only") { model.continueReadOnly() }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("cloud-key-check-screen.read-only")
            }
        }
        button("Lock") { session.lockRequest(force: true, manuallyTriggered: true, cause: .manual) }
            .buttonStyle(.bordered)
            .accessibilityIdentifier("cloud-key-check-screen.lock")
    }

    private func button(_ title: LocalizedStringKey, action: @escaping () -> Void) -> some View {
        Button(action: action) { Text(title).frame(maxWidth: .infinity) }
            .buttonBorderShape(.capsule)
    }
}

private struct CloudKeyCheckPrompts: ViewModifier {
    @Bindable var model: CloudKeyCheckViewModel
    let exportCopy: () -> Void
    let onSettled: () -> Void

    func body(content: Content) -> some View {
        content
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
        case .failed, nil: Text("Master Key Change Not Confirmed")
        }
    }

    @ViewBuilder
    private func actions(_ prompt: CloudKeyCheckViewModel.Prompt) -> some View {
        switch prompt {
        case .changed:
            Button("OK") { model.acknowledgeChange() }
        case .notChanged:
            Button("Try Again") { Task { await model.tryAgain() } }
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
        case .failed:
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
                    if let hardwareKey = model.newHardwareKey {
                        LabeledContent("Hardware Key", value: hardwareKey.title)
                            .accessibilityIdentifier("cloud-key-check.hardware-key")
                    }
                } footer: {
                    if let error = model.keyError {
                        Text(verbatim: error).foregroundStyle(Theme.State.warning)
                            .accessibilityIdentifier("cloud-key-check.error")
                    } else if let hardwareKey = model.newHardwareKey {
                        Text(verbatim: HardwareKeyService.prompt(for: hardwareKey.transport))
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
