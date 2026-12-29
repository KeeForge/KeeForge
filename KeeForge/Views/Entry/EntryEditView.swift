#if os(iOS)
import OneTimeCodes
import SwiftUI

/// The iOS entry editor. The Mac editor is `MacEntryEditorView`, inline in the detail column.
struct EntryEditView: View {
    typealias Completion = EntryEditCompletion

    @State private var formViewModel: EntryEditViewModel
    @Bindable var databaseViewModel: DatabaseViewModel
    let onComplete: (Completion) -> Void

    @State private var showDiscardConfirmation = false
    @State private var showDeleteConfirmation = false
    @State private var showPasswordGenerator = false
    @State private var isPasswordVisible: Bool
    @State private var secretAction = EntrySecretAction()
    @State private var coordinator: DatabaseEditorCoordinator
    /// False for the workspace's coordinator, which outlives this view across a layout change.
    private let ownsCoordinator: Bool

    @State private var isTOTPSecretVisible: Bool
    @State private var revealedCustomFieldIDs: Set<UUID> = []
    @State private var revealedStandardFields: Set<ProtectedStandardField> = []
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ScaledMetric(relativeTo: .body) private var customFieldNameWidth: CGFloat = 120
    /// Fields whose name is wider than the name column, so it sits above the value.
    @State private var wideCustomFieldNameIDs: Set<UUID> = []
    @State private var isManualTOTPEntryActive = false
    @State private var showTOTPScanner = false
    @State private var showTOTPSetupLink = false
    @State private var showGroupPicker = false
    @State private var showRemoveTOTPConfirmation = false
    @State private var showAttachmentImporter = false
    @State private var showCustomFieldOrder = false
    @State private var attachmentLoadCoordinator = AttachmentLoadCoordinator()
    @State private var attachmentErrorMessage: String?
    /// String mirror for the numeric period field; committed to the view
    /// model only when it parses to a positive integer. Focus loss and submit
    /// snap unparsable text back to the view model's value, so the field
    /// never keeps showing a period that Save would not write.
    @State private var totpPeriodText: String
    @FocusState private var isTOTPPeriodFieldFocused: Bool

    private var isSavingInProgress: Bool {
        coordinator.isSavingInProgress
    }

    private var isImportingAttachments: Bool {
        attachmentLoadCoordinator.isLoading
    }

    private var isEntryInRecycleBin: Bool {
        guard case .edit(let entryID) = formViewModel.mode else { return false }
        return databaseViewModel.isEntryInRecycleBin(entryID: entryID)
    }

    init(
        formViewModel: EntryEditViewModel,
        databaseViewModel: DatabaseViewModel,
        coordinator: DatabaseEditorCoordinator? = nil,
        onComplete: @escaping (Completion) -> Void = { _ in }
    ) {
        _formViewModel = State(initialValue: formViewModel)
        ownsCoordinator = coordinator == nil
        _coordinator = State(
            initialValue: coordinator ?? DatabaseEditorCoordinator(entry: formViewModel, database: databaseViewModel)
        )
        _isPasswordVisible = State(initialValue: formViewModel.isPasswordInitiallyVisible)
        _isTOTPSecretVisible = State(initialValue: formViewModel.isPasswordInitiallyVisible)
        _totpPeriodText = State(initialValue: String(formViewModel.totpPeriod))
        self.databaseViewModel = databaseViewModel
        self.onComplete = onComplete
    }

    private var editorForm: some View {
        Form {
            basicsSections

            if formViewModel.createDestinationGroupID != nil {
                Section("Group") {
                    destinationGroupRow
                }
            }

            if formViewModel.showsLoginFields {
                Section("One-Time Password") {
                    if isTOTPConfigurationVisible {
                        totpConfigurationRows
                    } else {
                        totpEntryPathRows
                    }
                }
            }

            Section("Notes") {
                notesEditor
            }

            if leadsWithTemplateFields == false {
                customFieldsSection
            }

            EntryEditAttachmentsSection(
                formViewModel: formViewModel,
                databaseViewModel: databaseViewModel,
                isImporterPresented: $showAttachmentImporter,
                isImporting: isImportingAttachments
            )

            Section("Expiration") {
                expirationRows
            }

            if formViewModel.passkeyCredential != nil || formViewModel.unknownXMLNodeCount > 0 {
                Section("Preserved Read-Only Data") {
                    if let passkey = formViewModel.passkeyCredential {
                        LabeledContent("Passkey Relying Party", value: passkey.relyingParty)
                        LabeledContent("Passkey Username", value: passkey.username)
                    }

                    if formViewModel.unknownXMLNodeCount > 0 {
                        Text("Unknown KeePass XML will be preserved when you save this entry.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            if case .edit = formViewModel.mode {
                Section {
                    Button("Delete Entry", role: .destructive) {
                        showDeleteConfirmation = true
                    }
                    .disabled(coordinator.isSubmitting)
                    .accessibilityIdentifier("entry-edit.delete")
                    // Attached to the button (not the Form) so iOS anchors the
                    // dialog to its source control instead of an arbitrary
                    // popover in the middle of the screen.
                    .confirmationDialog(
                        "Delete Entry",
                        isPresented: $showDeleteConfirmation,
                        titleVisibility: .visible
                    ) {
                        if !isEntryInRecycleBin {
                            Button("Move to Recycle Bin", role: .destructive) {
                                deleteTapped(sendToRecycleBin: true)
                            }
                        }
                        Button("Delete Permanently", role: .destructive) {
                            deleteTapped(sendToRecycleBin: false)
                        }
                        Button("Cancel", role: .cancel) {}
                    } message: {
                        Text(isEntryInRecycleBin
                            ? "This entry is already in the Recycle Bin. It will be permanently deleted."
                            : "Choose how to remove this entry.")
                    }
                }
            }
        }
    }

    private var presentedForm: some View {
        editorForm
        .navigationTitle(navigationTitle)
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(true)
        .disabled(isSavingInProgress)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") {
                    cancelTapped()
                }
                .disabled(isSavingInProgress)
                .accessibilityIdentifier("entry-edit.cancel")
            }

            ToolbarItem(placement: .confirmationAction) {
                Button(confirmButtonTitle) {
                    saveTapped()
                }
                .disabled(isSaveDisabled)
                .accessibilityIdentifier("entry-edit.save")
            }
        }
        .overlay {
            if coordinator.isSubmitting && databaseViewModel.isSaving == false {
                ZStack {
                    Color.black.opacity(0.14)
                        .ignoresSafeArea()

                    VStack(spacing: 12) {
                        ProgressView()
                            .controlSize(.large)
                        Text("Saving changes...")
                            .font(.headline)
                    }
                    .padding(.horizontal, 24)
                    .padding(.vertical, 20)
                    .background(
                        RoundedRectangle(cornerRadius: 22, style: .continuous)
                            .fill(.regularMaterial)
                    )
                    .shadow(color: .black.opacity(0.08), radius: 20, y: 8)
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel("Saving changes")
                .accessibilityIdentifier("entry-edit.saving-overlay")
            }
        }
        .sheet(isPresented: $showPasswordGenerator) {
            PasswordGeneratorSheet { password in
                formViewModel.password = password
            }
        }
        .sheet(isPresented: $showTOTPScanner) {
            TOTPQRScannerSheet { uri in
                formViewModel.applyOTPAuthURI(uri)
            }
        }
        .modifier(EntryCustomFieldOrderSheet(
            isPresented: $showCustomFieldOrder,
            form: formViewModel
        ))
        .modifier(EntryAttachmentImporter(
            isPresented: $showAttachmentImporter,
            databaseViewModel: databaseViewModel,
            formViewModel: formViewModel,
            loadCoordinator: attachmentLoadCoordinator,
            errorMessage: $attachmentErrorMessage
        ))
        .sheet(isPresented: $showTOTPSetupLink) {
            TOTPSetupLinkSheet { link in
                formViewModel.applySetupLink(link)
            }
        }
        .sheet(isPresented: $showGroupPicker) {
            // Options are resolved when the picker is built, not when the row
            // was tapped, so it reflects the tree as it is now.
            MoveToGroupPickerView(
                options: databaseViewModel.groupDestinationOptions(
                    currentGroupID: formViewModel.createDestinationGroupID
                ),
                navigationTitle: "Select Group"
            ) { groupID in
                formViewModel.setCreateDestination(
                    to: groupID,
                    inheritedTags: databaseViewModel.inheritedTags(forGroupID: groupID)
                )
            }
        }
    }

    var body: some View {
        presentedForm
        .onChange(of: totpPeriodText) { _, newValue in
            if let period = Int(newValue), period > 0 {
                formViewModel.totpPeriod = period
            }
        }
        .onChange(of: formViewModel.totpPeriod) { _, newValue in
            if Int(totpPeriodText) != newValue {
                totpPeriodText = String(newValue)
            }
        }
        .onChange(of: isTOTPPeriodFieldFocused) { _, isFocused in
            if isFocused == false {
                snapBackInvalidTOTPPeriodText()
            }
        }
        .onAppear { coordinator.activate() }
        .onChange(of: formViewModel.password) { secretAction.invalidate() }
        .onChange(of: formViewModel.totpSecret) { secretAction.invalidate() }
        .onChange(of: formViewModel.customFields) { secretAction.invalidate() }
        .onChange(of: formViewModel.mode) { secretAction.invalidate() }
        .onChange(of: coordinator.conflictHasSettled) { _, _ in
            coordinator.completeAfterConflictIfSettled(onComplete: onComplete)
        }
        .onChange(of: formViewModel.isDirty) { _, _ in
            coordinator.synchronizeUnsavedChanges()
        }
        .onChange(of: pendingEditorLockRequest != nil) { _, isPending in
            // Anything presented above the editor would swallow the prompt.
            guard isPending else { return }
            showPasswordGenerator = false
            showTOTPScanner = false
            showTOTPSetupLink = false
            showGroupPicker = false
            showDeleteConfirmation = false
            showRemoveTOTPConfirmation = false
            showDiscardConfirmation = false
            showAttachmentImporter = false
            showCustomFieldOrder = false
            attachmentErrorMessage = nil
        }
        .onDisappear {
            secretAction.invalidate()
            isPasswordVisible = false
            isTOTPSecretVisible = false
            revealedCustomFieldIDs = []
            revealedStandardFields = []
            if ownsCoordinator { coordinator.deactivate() }
        }
        .alert(
            "Save your changes before locking?",
            isPresented: Binding(
                get: { pendingEditorLockRequest != nil },
                set: { _ in }
            )
        ) {
            Button("Save and Lock") {
                guard let request = pendingEditorLockRequest else { return }
                saveTapped(resuming: request)
            }
            .disabled(formViewModel.canSave == false || isImportingAttachments)
            Button("Discard and Lock", role: .destructive) {
                guard let request = pendingEditorLockRequest else { return }
                coordinator.discard(resuming: request, onComplete: onComplete)
            }
            Button("Keep Editing", role: .cancel) {
                Task { await coordinator.continueEditingAfterLockRequest() }
            }
        } message: {
            Text(verbatim: formViewModel.saveBeforeLockMessage)
        }
        .alert("Discard changes?", isPresented: $showDiscardConfirmation) {
            Button("Discard Changes", role: .destructive) {
                coordinator.discard(onComplete: onComplete)
            }
            Button("Keep Editing", role: .cancel) {}
        } message: {
            Text("Your entry changes haven't been saved to this database draft yet.")
        }
        .alert(
            "Couldn’t Update Entry",
            isPresented: isErrorPresented
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(coordinator.errorMessage ?? "")
        }
    }

    private var isErrorPresented: Binding<Bool> {
        Binding(
            get: { coordinator.errorMessage != nil },
            set: { isPresented in
                if isPresented == false {
                    coordinator.errorMessage = nil
                }
            }
        )
    }

    private var isSaveDisabled: Bool {
        formViewModel.canSave == false || isSavingInProgress || isImportingAttachments
    }

    private func togglePasswordVisibility() {
        let password = formViewModel.password
        toggleProtectedFieldVisibility(
            $isPasswordVisible,
            reason: String(localized: "View password"),
            isCurrentSource: { formViewModel.password == password }
        )
    }

    private func standardFieldVisibility(_ field: ProtectedStandardField) -> Binding<Bool> {
        Binding(
            get: { revealedStandardFields.contains(field) },
            set: { isVisible in
                if isVisible {
                    revealedStandardFields.insert(field)
                } else {
                    revealedStandardFields.remove(field)
                }
            }
        )
    }

    private func toggleStandardFieldVisibility(_ field: ProtectedStandardField) {
        let value = formViewModel.value(of: field)
        toggleProtectedFieldVisibility(
            standardFieldVisibility(field),
            reason: String(localized: "View protected field"),
            isCurrentSource: { formViewModel.value(of: field) == value }
        )
    }

    /// A protected Notes stays out of the editor until revealed: a masked multi-line field cannot be edited in place.
    @ViewBuilder
    private var notesEditor: some View {
        if formViewModel.isProtected(.notes) && revealedStandardFields.contains(.notes) == false {
            HStack(spacing: 12) {
                Text(verbatim: PasswordVisualStyle.concealedText)
                    .font(.body.monospaced())
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityLabel(Text("Notes"))
                    .accessibilityIdentifier("entry-edit.notes-field")
                notesVisibilityButton
            }
        } else {
            HStack(alignment: .top, spacing: 12) {
                TextEditor(text: $formViewModel.notes)
                    .frame(minHeight: 180)
                    .accessibilityIdentifier("entry-edit.notes-field")
                if formViewModel.isProtected(.notes) {
                    notesVisibilityButton
                }
            }
        }
    }

    private var notesVisibilityButton: some View {
        let isVisible = revealedStandardFields.contains(.notes)
        let title = String(localized: "Notes")
        return Button {
            toggleStandardFieldVisibility(.notes)
        } label: {
            Image(systemName: isVisible ? "eye.slash.fill" : "eye.fill")
                .frame(width: 30, height: 30)
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(isVisible ? "Hide \(title)" : "Show \(title)")
        .accessibilityIdentifier("entry-edit.notes-visibility-button")
    }

    private func toggleTOTPSecretVisibility() {
        let secret = formViewModel.totpSecret
        toggleProtectedFieldVisibility(
            $isTOTPSecretVisible,
            reason: String(localized: "View verification code secret"),
            isCurrentSource: { formViewModel.totpSecret == secret }
        )
    }

    /// Reveal is gated behind device-owner authentication in edit mode; a
    /// create-mode value was typed this session, so hiding and re-showing it
    /// stays ungated.
    private func toggleProtectedFieldVisibility(
        _ isVisible: Binding<Bool>,
        reason: String,
        isCurrentSource: @escaping @MainActor () -> Bool
    ) {
        if isVisible.wrappedValue {
            HapticService.tap()
            isVisible.wrappedValue = false
            return
        }

        let currentSession = EntrySecretAction.currentSession(databaseViewModel)
        guard !secretAction.isAuthenticating, currentSession(), isCurrentSource() else { return }
        guard formViewModel.requiresAuthenticationToRevealPassword,
              databaseViewModel.secretAccess.requiresAuthentication else {
            HapticService.tap()
            isVisible.wrappedValue = true
            return
        }

        secretAction.perform(
            authenticate: {
                try await databaseViewModel.secretAccess.authenticate(reason: reason)
            },
            isCurrent: { currentSession() && isCurrentSource() },
            disclose: {
                HapticService.success()
                isVisible.wrappedValue = true
            }
        )
    }

    @ViewBuilder
    private var additionalURLRows: some View {
        ForEach($formViewModel.additionalURLs) { $additionalURL in
            additionalURLRow($additionalURL)
        }

        Button {
            formViewModel.addAdditionalURL()
        } label: {
            Label("Add Another URL", systemImage: "plus")
        }
        .accessibilityIdentifier("entry-edit.additional-url.add")
    }

    private func additionalURLRow(_ additionalURL: Binding<EntryEditViewModel.AdditionalURL>) -> some View {
        let id = additionalURL.wrappedValue.id
        let index = formViewModel.additionalURLs.firstIndex { $0.id == id } ?? 0
        // Numbered like the detail screen, where the first further URL is "URL 2".
        let title = String(localized: "URL \(index + 2)")
        let removeLabel = String(localized: "Remove URL \(index + 2)")

        return basicFieldRow("URL \(index + 2)", inline: true) {
            HStack {
                TextField(title, text: additionalURL.value)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .textContentType(.URL)
                    .accessibilityIdentifier("entry-edit.additional-url.field.\(index)")

                // Borderless so a tap elsewhere in the row does not trigger it.
                Button(role: .destructive) {
                    formViewModel.removeAdditionalURL(id: id)
                } label: {
                    Image(systemName: "minus.circle.fill")
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(removeLabel)
                .accessibilityIdentifier("entry-edit.additional-url.remove.\(index)")
            }
        }
    }

    /// One name/value row, with the field's protection and removal in a menu.
    private func customFieldRow(_ field: Binding<EntryEditViewModel.CustomField>) -> some View {
        let id = field.wrappedValue.id
        let index = formViewModel.customFields.firstIndex { $0.id == id } ?? 0
        let name = field.wrappedValue.key.trimmingCharacters(in: .whitespacesAndNewlines)
        let valueLabel = name.isEmpty ? String(localized: "Field Value") : name
        let stacksName = dynamicTypeSize.isAccessibilitySize || wideCustomFieldNameIDs.contains(id)
        let nameColumnWidth = customFieldNameWidth
        // One AnyLayout for both arrangements, so the name field keeps focus
        // while typing moves it between them.
        let layout = stacksName
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6))
            : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: Theme.Spacing.iconText))

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: Theme.Spacing.iconText) {
                layout {
                    TextField(String(localized: "Field Name"), text: field.key)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .frame(maxWidth: stacksName ? .infinity : nameColumnWidth, alignment: .leading)
                        .background(alignment: .leading) {
                            Text(verbatim: field.wrappedValue.key)
                                .fixedSize()
                                .hidden()
                                .accessibilityHidden(true)
                                .onGeometryChange(for: Bool.self) { $0.size.width > nameColumnWidth } action: { isWide in
                                    if isWide {
                                        wideCustomFieldNameIDs.insert(id)
                                    } else {
                                        wideCustomFieldNameIDs.remove(id)
                                    }
                                }
                        }
                        .accessibilityIdentifier("entry-edit.custom-field.name-field.\(index)")
                        // The Reorder sheet is the visible way to move a field;
                        // VoiceOver gets the same steps here.
                        .accessibilityAction(named: Text("Move Up")) {
                            formViewModel.moveCustomField(id: id, offset: -1)
                        }
                        .accessibilityAction(named: Text("Move Down")) {
                            formViewModel.moveCustomField(id: id, offset: 1)
                        }

                    customFieldValueInput(field, index: index, valueLabel: valueLabel)
                        // Opens on digits but, unlike a number pad, can switch to letters.
                        .keyboardType(field.wrappedValue.opensNumericKeyboard ? .numbersAndPunctuation : .default)
                        .foregroundStyle(Theme.labelSecondary)
                }

                customFieldMenu(field, index: index, name: name)
            }

            if let message = formViewModel.customFieldValidationMessage(for: field.wrappedValue) {
                Text(message)
                    .font(.subheadline)
                    .foregroundStyle(Theme.State.danger)
                    .accessibilityIdentifier("entry-edit.custom-field.error.\(index)")
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(valueLabel)
        .accessibilityIdentifier(
            formViewModel.customFieldAccessibilityIdentifier(for: field.wrappedValue, fallbackIndex: index)
        )
    }

    @ViewBuilder
    private func customFieldValueInput(
        _ field: Binding<EntryEditViewModel.CustomField>,
        index: Int,
        valueLabel: String
    ) -> some View {
        let id = field.wrappedValue.id
        if field.wrappedValue.isProtected {
            PasswordInputRow(
                title: valueLabel,
                text: field.value,
                isVisible: customFieldVisibility(id),
                fieldAccessibilityIdentifier: "entry-edit.custom-field.value-field.\(index)",
                visibilityAccessibilityIdentifier: "entry-edit.custom-field.value-visibility-button.\(index)",
                onVisibilityToggle: { toggleCustomFieldVisibility(id) },
                usesPasswordAutoFill: false,
                axis: .vertical
            )
        } else {
            TextField(String(localized: "Field Value"), text: field.value, axis: .vertical)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .accessibilityLabel(valueLabel)
                .accessibilityIdentifier("entry-edit.custom-field.value-field.\(index)")
        }
    }

    private func customFieldMenu(
        _ field: Binding<EntryEditViewModel.CustomField>,
        index: Int,
        name: String
    ) -> some View {
        let id = field.wrappedValue.id
        let menuLabel = name.isEmpty ? String(localized: "Field Options") : String(localized: "Options for \(name)")
        return Menu {
            Toggle(isOn: Binding(
                get: { field.wrappedValue.isProtected },
                set: { setCustomFieldProtection(id, isProtected: $0) }
            )) {
                Label("Protect Field", systemImage: "lock")
            }
            .accessibilityIdentifier("entry-edit.custom-field.protection.\(index)")

            Divider()

            Button("Remove Field", systemImage: "trash", role: .destructive) {
                revealedCustomFieldIDs.remove(id)
                formViewModel.removeCustomField(id: id)
            }
            .accessibilityIdentifier("entry-edit.custom-field.remove.\(index)")
        } label: {
            Image(systemName: "ellipsis.circle")
                .frame(width: 30, height: 30)
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(menuLabel)
        .accessibilityIdentifier("entry-edit.custom-field.menu.\(index)")
    }

    private func customFieldVisibility(_ id: UUID) -> Binding<Bool> {
        Binding(
            get: { revealedCustomFieldIDs.contains(id) },
            set: { isVisible in
                if isVisible {
                    revealedCustomFieldIDs.insert(id)
                } else {
                    revealedCustomFieldIDs.remove(id)
                }
            }
        )
    }

    private func setCustomFieldProtection(_ id: UUID, isProtected: Bool) {
        guard let field = formViewModel.customFields.first(where: { $0.id == id }),
              field.isProtected != isProtected else { return }
        let currentSession = EntrySecretAction.currentSession(databaseViewModel)
        let update: @MainActor () -> Void = {
            guard let index = formViewModel.customFields.firstIndex(where: { $0.id == id }) else { return }
            revealedCustomFieldIDs.remove(id)
            formViewModel.customFields[index].isProtected = isProtected
        }
        guard currentSession() else { return }
        if isProtected || !formViewModel.requiresAuthenticationToRevealPassword
            || !databaseViewModel.secretAccess.requiresAuthentication {
            update()
            return
        }
        secretAction.perform(
            authenticate: {
                try await databaseViewModel.secretAccess.authenticate(reason: String(localized: "View protected field"))
            },
            isCurrent: { currentSession() && formViewModel.customFields.first(where: { $0.id == id }) == field },
            disclose: update
        )
    }

    private func toggleCustomFieldVisibility(_ id: UUID) {
        guard let field = formViewModel.customFields.first(where: { $0.id == id }) else { return }
        toggleProtectedFieldVisibility(
            customFieldVisibility(id),
            reason: String(localized: "View protected field"),
            isCurrentSource: { formViewModel.customFields.first(where: { $0.id == id }) == field }
        )
    }

    private var hasTOTPConfiguration: Bool {
        formViewModel.hasTOTPSecret
    }

    private var isTOTPConfigurationVisible: Bool {
        hasTOTPConfiguration || isManualTOTPEntryActive
    }

    @ViewBuilder
    private var totpEntryPathRows: some View {
        Button {
            showTOTPScanner = true
        } label: {
            Label("Scan QR Code", systemImage: "qrcode.viewfinder")
        }
        .accessibilityIdentifier("entry-edit.totp.scan-qr")

        Button {
            showTOTPSetupLink = true
        } label: {
            Label("Enter Setup Link", systemImage: "link")
        }
        .accessibilityIdentifier("entry-edit.totp.enter-link")

        Button {
            isManualTOTPEntryActive = true
        } label: {
            Label("Enter Setup Key", systemImage: "keyboard")
        }
        .accessibilityIdentifier("entry-edit.totp.enter-key")
    }

    @ViewBuilder
    private var totpConfigurationRows: some View {
        if let preview = formViewModel.totpPreview {
            basicFieldRow("Current Code", inline: true) {
                TOTPPreviewRow(preview: preview)
            }
        } else if hasTOTPConfiguration, formViewModel.unsupportedTOTPDigitsMessage == nil {
            Text("Enter a valid secret key to see the current code.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("entry-edit.totp.preview-unavailable")
        }

        basicFieldRow("Secret Key") {
            PasswordInputRow(
                title: String(localized: "Secret Key"),
                text: $formViewModel.totpSecret,
                isVisible: $isTOTPSecretVisible,
                fieldAccessibilityIdentifier: "entry-edit.totp.secret-field",
                visibilityAccessibilityIdentifier: "entry-edit.totp.secret-visibility-button",
                onVisibilityToggle: toggleTOTPSecretVisibility,
                usesPasswordAutoFill: false
            )
        }

        basicFieldRow("Period (Seconds)", inline: true) {
            TextField(String(localized: "Period (Seconds)"), text: $totpPeriodText)
                .keyboardType(.numberPad)
                .focused($isTOTPPeriodFieldFocused)
                .onSubmit(snapBackInvalidTOTPPeriodText)
                .accessibilityIdentifier("entry-edit.totp.period-field")
        }

        // Only what the entry's storage format can hold is offered, plus the
        // current value — an enrolled URI may carry any digit count in 1...9,
        // and an untagged selection renders the picker blank.
        Picker("Digits", selection: $formViewModel.totpDigits) {
            ForEach(
                Array(Set(formViewModel.supportedTOTPDigits + [formViewModel.totpDigits])).sorted(),
                id: \.self
            ) { digits in
                Text(verbatim: String(digits)).tag(digits)
            }
        }
        .accessibilityIdentifier("entry-edit.totp.digits-picker")

        if let message = formViewModel.unsupportedTOTPDigitsMessage {
            Text(message)
                .font(.subheadline)
                .foregroundStyle(Theme.State.danger)
                .accessibilityIdentifier("entry-edit.totp.digits-error")
        }

        Picker("Algorithm", selection: $formViewModel.totpAlgorithm) {
            Text(verbatim: "SHA-1").tag(TOTPAlgorithm.sha1)
            Text(verbatim: "SHA-256").tag(TOTPAlgorithm.sha256)
            Text(verbatim: "SHA-512").tag(TOTPAlgorithm.sha512)
        }
        .accessibilityIdentifier("entry-edit.totp.algorithm-picker")

        Button("Remove Verification Code", role: .destructive) {
            showRemoveTOTPConfirmation = true
        }
        .accessibilityIdentifier("entry-edit.totp.remove")
        // Anchored to the button for the same reason as the delete dialog.
        .confirmationDialog(
            "Remove Verification Code",
            isPresented: $showRemoveTOTPConfirmation,
            titleVisibility: .visible
        ) {
            Button("Remove", role: .destructive) {
                formViewModel.removeTOTP()
                isManualTOTPEntryActive = false
                totpPeriodText = String(formViewModel.totpPeriod)
            }
            .accessibilityIdentifier("entry-edit.totp.remove-confirm")
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The verification code will no longer be generated for this entry.")
        }
    }

    @ViewBuilder
    private var expirationRows: some View {
        Toggle("Expires", isOn: $formViewModel.expires)
            .accessibilityIdentifier("entry-edit.expiry.toggle")

        if formViewModel.expires {
            DatePicker(
                "Expiry Date",
                selection: $formViewModel.expiryDate,
                displayedComponents: [.date, .hourAndMinute]
            )
            .accessibilityIdentifier("entry-edit.expiry.date-picker")

            Menu {
                Button("In 1 Month") { formViewModel.applyExpiryPreset(months: 1) }
                    .accessibilityIdentifier("entry-edit.expiry.preset.1")
                Button("In 3 Months") { formViewModel.applyExpiryPreset(months: 3) }
                    .accessibilityIdentifier("entry-edit.expiry.preset.3")
                Button("In 6 Months") { formViewModel.applyExpiryPreset(months: 6) }
                    .accessibilityIdentifier("entry-edit.expiry.preset.6")
                Button("In 1 Year") { formViewModel.applyExpiryPreset(months: 12) }
                    .accessibilityIdentifier("entry-edit.expiry.preset.12")
            } label: {
                // Without the full-width shape only the label itself opens
                // the menu, though the row looks like one button.
                Label("Presets", systemImage: "calendar.badge.clock")
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .accessibilityIdentifier("entry-edit.expiry.presets")

            if formViewModel.isExpiryDateInPast {
                Label("This date has passed, so the entry will show as expired.", systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote)
                    .foregroundStyle(Theme.State.danger)
                    .accessibilityIdentifier("entry-edit.expiry.past-warning")
            }
        }
    }

    /// Focus loss / submit for the period mirror: unparsable text snaps back
    /// to the committed value; valid input has already been committed by the
    /// text `onChange`.
    private func snapBackInvalidTOTPPeriodText() {
        if Int(totpPeriodText).map({ $0 > 0 }) != true {
            totpPeriodText = String(formViewModel.totpPeriod)
        }
    }

    /// The tags this entry already carries, one removable pill each, above the
    /// field. Nothing renders before the first tag lands, so a fresh entry
    /// opens on a plain field rather than an empty container.
    ///
    /// Declared an accessibility container for the same reason as the
    /// suggestion strip below — the pills keep their own identifiers.
    @ViewBuilder
    private var appliedTagStrip: some View {
        if formViewModel.tags.isEmpty == false {
            FlowLayout(spacing: 6) {
                ForEach(Array(formViewModel.tags.enumerated()), id: \.offset) { index, tag in
                    appliedTagChip(tag, fallbackIndex: index)
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("entry-edit.tags")
        }
    }

    private func appliedTagChip(_ tag: String, fallbackIndex: Int) -> some View {
        Button {
            formViewModel.removeTag(tag)
        } label: {
            TagCapsule(tag: tag, trailingSystemImage: "xmark")
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text("Remove tag \(tag)"))
        .accessibilityIdentifier(
            "entry-edit.tag.\(TagAccessibility.identifierSuffix(for: tag, fallbackIndex: fallbackIndex))"
        )
    }

    /// The database's other tags, one tap each, wrapped under the tag field.
    /// Nothing at all renders when there is nothing left to offer — a database
    /// without tags, or an entry that already carries or inherits every one of
    /// them, shows the plain field with no empty husk below it.
    ///
    /// The strip carries a container identifier but is also declared an
    /// accessibility container, so the chips keep their own identifiers instead
    /// of inheriting the strip's (see `AGENTS.md`).
    @ViewBuilder
    private var tagSuggestionStrip: some View {
        let suggestions = formViewModel.tagSuggestions
        if suggestions.isEmpty == false {
            FlowLayout(spacing: 6) {
                // Enumerated for the identifier fallback index, which is what
                // gives an emoji-only tag — one that normalizes to nothing — a
                // usable identifier.
                ForEach(Array(suggestions.enumerated()), id: \.offset) { index, tag in
                    tagSuggestionChip(tag, fallbackIndex: index)
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("entry-edit.tag-suggestions")
        }
    }

    private func tagSuggestionChip(_ tag: String, fallbackIndex: Int) -> some View {
        Button {
            formViewModel.appendTagSuggestion(tag)
        } label: {
            TagCapsule(tag: tag, systemImage: "plus")
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text("Add tag \(tag)"))
        .accessibilityIdentifier(
            "entry-edit.tag-suggestion.\(TagAccessibility.identifierSuffix(for: tag, fallbackIndex: fallbackIndex))"
        )
    }

    private var navigationTitle: String {
        switch formViewModel.mode {
        case .create:
            String(localized: "New Entry")
        case .edit:
            String(localized: "Edit Entry")
        }
    }

    /// Creating an entry (new or duplicated) reads "Create", matching the New
    /// Database and New Group flows; editing an existing entry keeps "Save".
    private var confirmButtonTitle: String {
        switch formViewModel.mode {
        case .create:
            String(localized: "Create")
        case .edit:
            String(localized: "Save")
        }
    }

    /// Where a New Entry form will save. Only create mode has one: an entry
    /// being edited moves through the Move to Group flow instead.
    @ViewBuilder
    private var destinationGroupRow: some View {
        Button {
            showGroupPicker = true
        } label: {
            HStack {
                Label(destinationGroupName, systemImage: "folder")

                Spacer()

                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("entry-edit.group")
    }

    private var destinationGroupName: String {
        guard let groupID = formViewModel.createDestinationGroupID else { return "" }
        return databaseViewModel.group(withID: groupID)?.name ?? ""
    }

    /// Basics in the design's cards: the fields, the URLs, and the tags.
    @ViewBuilder
    private var basicsSections: some View {
        Section("Basics") {
            if formViewModel.offersTemplates {
                templatePicker
            }
            identityFields
        }
        if leadsWithTemplateFields {
            customFieldsSection
        }
        if formViewModel.showsLoginFields {
            Section {
                urlFields
            }
        }
        Section("Tags") {
            tagFieldContent
        }
    }

    @ViewBuilder
    private var identityFields: some View {
        basicFieldRow("Title") {
            TextField("Title", text: $formViewModel.title)
                .textInputAutocapitalization(.words)
                .accessibilityIdentifier("entry-edit.title-field")
        }

        if formViewModel.showsLoginFields {
            loginFields
        }
    }

    /// A template's own fields are what the entry is for, so they come right after the title.
    private var leadsWithTemplateFields: Bool {
        formViewModel.template.fields.isEmpty == false
    }

    private var templatePicker: some View {
        Picker("Type", selection: Binding(
            get: { formViewModel.template },
            set: { formViewModel.applyTemplate($0) }
        )) {
            ForEach(EntryTemplate.allCases) { template in
                Text(template.displayName).tag(template)
            }
        }
        .accessibilityIdentifier("entry-edit.template")
    }

    @ViewBuilder
    private var loginFields: some View {
        basicFieldRow("Username", inline: true) {
            if formViewModel.isProtected(.username) {
                PasswordInputRow(
                    title: String(localized: "Username"),
                    text: $formViewModel.username,
                    isVisible: standardFieldVisibility(.username),
                    fieldAccessibilityIdentifier: "entry-edit.username-field",
                    visibilityAccessibilityIdentifier: "entry-edit.username-visibility-button",
                    onVisibilityToggle: { toggleStandardFieldVisibility(.username) },
                    usesPasswordAutoFill: false
                )
            } else {
                TextField("Username", text: $formViewModel.username)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .accessibilityIdentifier("entry-edit.username-field")
            }
        }

        basicFieldRow("Password") {
            PasswordInputRow(
                title: String(localized: "Password"),
                text: $formViewModel.password,
                isVisible: $isPasswordVisible,
                fieldAccessibilityIdentifier: "entry-edit.password-field",
                visibilityAccessibilityIdentifier: "entry-edit.password-visibility-button",
                onVisibilityToggle: togglePasswordVisibility
            ) {
                Button {
                    showPasswordGenerator = true
                } label: {
                    Image(systemName: "wand.and.stars")
                        .frame(width: 30, height: 30)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Generate password")
                .accessibilityIdentifier("entry-edit.password-generator-button")
            }

            PasswordStrengthIndicator(password: formViewModel.password)
        }
    }

    @ViewBuilder
    private var urlFields: some View {
        basicFieldRow("URL", inline: true) {
            if formViewModel.isProtected(.url) {
                PasswordInputRow(
                    title: String(localized: "URL"),
                    text: $formViewModel.url,
                    isVisible: standardFieldVisibility(.url),
                    fieldAccessibilityIdentifier: "entry-edit.url-field",
                    visibilityAccessibilityIdentifier: "entry-edit.url-visibility-button",
                    onVisibilityToggle: { toggleStandardFieldVisibility(.url) },
                    usesPasswordAutoFill: false
                )
            } else {
                TextField("URL", text: $formViewModel.url)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .textContentType(.URL)
                    .accessibilityIdentifier("entry-edit.url-field")
            }
        }

        additionalURLRows
    }

    @ViewBuilder
    private var tagFieldContent: some View {
        appliedTagStrip

        // Single-line on purpose: Return has to submit the tag rather than
        // insert a newline, which is the only visible hint that tags are
        // committed one at a time.
        TextField("Add a tag", text: $formViewModel.pendingTagText)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .onSubmit { formViewModel.commitPendingTag() }
            .accessibilityIdentifier("entry-edit.tags-field")

        tagSuggestionStrip
    }

    /// Reorder sits in the section header, as the design does.
    @ViewBuilder
    private var customFieldsSection: some View {
        let reorder = Button("Reorder Fields") { showCustomFieldOrder = true }
            .disabled(formViewModel.customFields.count < 2)
            .accessibilityIdentifier("entry-edit.custom-field.reorder")
        Section {
            ForEach($formViewModel.customFields) { $field in
                customFieldRow($field)
            }

            Button {
                formViewModel.addCustomField()
            } label: {
                Label("Add Field", systemImage: "plus")
            }
            .accessibilityIdentifier("entry-edit.custom-field.add")
        } header: {
            HStack {
                Text("Custom Fields")
                Spacer()
                reorder
                    .font(Theme.Font.subhead)
                    .textCase(nil)
            }
        }
    }

    /// `inline` sets a short field as a label/value row, the design's row for
    /// a fact with a short value.
    @ViewBuilder
    private func basicFieldRow<Content: View>(
        _ title: LocalizedStringKey,
        inline: Bool = false,
        @ViewBuilder content: () -> Content
    ) -> some View {
        if inline {
            LabeledContent {
                content()
                    .multilineTextAlignment(.trailing)
                    .foregroundStyle(Theme.labelSecondary)
            } label: {
                Text(title)
            }
        } else {
            VStack(alignment: .leading, spacing: 6) {
                Text(title)
                    .font(.caption)
                    .foregroundStyle(.secondary)

                content()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 2)
        }
    }

    private func cancelTapped() {
        if formViewModel.isDirty {
            showDiscardConfirmation = true
        } else {
            coordinator.discard(onComplete: onComplete)
        }
    }

    private var pendingEditorLockRequest: DatabaseViewModel.PendingLockRequest? {
        coordinator.pendingLockRequest
    }

    private func saveTapped(resuming lockRequest: DatabaseViewModel.PendingLockRequest? = nil) {
        Task { await coordinator.save(resuming: lockRequest, onComplete: onComplete) }
    }

    private func deleteTapped(sendToRecycleBin: Bool) {
        Task { await coordinator.delete(sendToRecycleBin: sendToRecycleBin, onComplete: onComplete) }
    }
}

/// The live code for the form's TOTP settings, laid out like the entry
/// detail's `TOTPSection`.
private struct TOTPPreviewRow: View {
    let preview: EntryEditViewModel.TOTPPreview
    /// Ticks start on a whole second so the code changes on its period
    /// boundary instead of up to a second late.
    private let tickStart = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
    @ScaledMetric(relativeTo: .title3) private var ringSize = Theme.Size.badge

    var body: some View {
        TimelineView(.periodic(from: tickStart, by: 1)) { context in
            let code = preview.code(at: context.date)
            let secondsRemaining = preview.secondsRemaining(at: context.date)
            HStack(spacing: Theme.Spacing.tileGap) {
                CountdownRing(
                    progress: Double(secondsRemaining) / Double(preview.period),
                    seconds: secondsRemaining,
                    showsSeconds: false
                )
                .frame(width: ringSize, height: ringSize)
                .accessibilityLabel(Text("\(secondsRemaining) seconds remaining"))

                Text(code)
                    .font(Theme.Font.codeRow)
                    .foregroundStyle(.tint)
                    .contentTransition(.numericText())
                    .accessibilityIdentifier("entry-edit.totp.preview-code")

                CopyButton(text: code, accessibilityID: "entry-edit.totp.preview-copy")
                    .accessibilityLabel("Copy Verification Code")
            }
        }
    }
}

/// Paste-friendly `otpauth://` enrollment: `onApply` parses and fills the
/// entry form, returning the parse error to surface inline instead of
/// applying anything.
private struct TOTPSetupLinkSheet: View {
    let onApply: (String) -> OTPAuthURIError?

    @Environment(\.dismiss) private var dismiss
    @State private var linkText = ""
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            Form {
                linkField

                if let errorMessage {
                    Text(errorMessage)
                        .font(.subheadline)
                        .foregroundStyle(Theme.State.danger)
                        .accessibilityIdentifier("entry-edit.totp.link-error")
                }
            }
            .navigationTitle("Enter Setup Link")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        dismiss()
                    }
                    .accessibilityIdentifier("entry-edit.totp.link-cancel")
                }

                ToolbarItem(placement: .confirmationAction) {
                    Button("Apply") {
                        applyTapped()
                    }
                    .disabled(linkText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityIdentifier("entry-edit.totp.link-apply")
                }
            }
        }
        .presentationDetents([.medium])
    }

    private var linkField: some View {
        TextField(text: $linkText, prompt: Text(verbatim: "otpauth://totp/…")) {
            Text("Setup Link")
        }
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
        .keyboardType(.URL)
        .accessibilityIdentifier("entry-edit.totp.link-field")
    }

    private func applyTapped() {
        if let error = onApply(linkText) {
            errorMessage = EntryEditViewModel.setupLinkMessage(for: error)
        } else {
            dismiss()
        }
    }
}
#endif
