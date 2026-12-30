import SwiftUI

/// Merge into Entry…: pick the entry that stays, then review the merge.
/// iPhone and iPad push the review; the Mac sheet swaps it in place and draws
/// its own buttons, because its AppKit shell shows no toolbar.
struct EntryMergeView: View {
    @State private var model: EntryMergeViewModel
    private let onFinished: () -> Void

    init(model: EntryMergeViewModel, onFinished: @escaping () -> Void) {
        _model = State(initialValue: model)
        self.onFinished = onFinished
    }

    var body: some View {
        content
            .task { await model.loadTargets() }
            // The choices belong to the two entries as shown, so a newer cloud copy waits.
            .onAppear { model.session.setEditorIsOpen(true, editorID: model.id) }
            .onDisappear {
                model.concealValues()
                model.session.setEditorIsOpen(false, editorID: model.id)
            }
    }

    #if os(iOS)
    private var content: some View {
        NavigationStack {
            EntryMergeTargetList(model: model)
                .searchable(text: $model.searchText, placement: .navigationBarDrawer(displayMode: .always))
                .navigationTitle("Merge into Entry")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel", action: onFinished)
                            .accessibilityIdentifier("entry-merge.cancel")
                    }
                }
                .navigationDestination(item: $model.pickedID) { _ in
                    EntryMergeReview(model: model)
                        .navigationTitle("Review Merge")
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar {
                            ToolbarItem(placement: .confirmationAction) { mergeButton }
                        }
                }
        }
    }
    #else
    private var content: some View {
        VStack(alignment: .leading, spacing: 12) {
            if model.pickedID == nil {
                TextField("Search entries", text: $model.searchText)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityIdentifier("entry-merge.search")
                EntryMergeTargetList(model: model)
            } else {
                EntryMergeReview(model: model)
            }
            HStack {
                if model.pickedID != nil {
                    Button("Back") { model.pickedID = nil }
                        .accessibilityIdentifier("entry-merge.back")
                }
                Spacer()
                Button("Cancel", action: onFinished)
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("entry-merge.cancel")
                if model.pickedID != nil {
                    mergeButton
                        .keyboardShortcut(.defaultAction)
                }
            }
        }
    }
    #endif

    private var mergeButton: some View {
        Button("Merge") {
            model.merge()
            onFinished()
        }
        .disabled(model.canMerge == false)
        .accessibilityIdentifier("entry-merge.confirm")
    }
}

// MARK: - Entry that stays

struct EntryMergeTargetList: View {
    let model: EntryMergeViewModel

    var body: some View {
        let targets = model.targets
        List {
            if targets.suggested.isEmpty == false {
                Section("Suggested") {
                    rows(targets.suggested)
                }
            }
            if targets.others.isEmpty == false {
                Section {
                    rows(targets.others)
                } header: {
                    if targets.suggested.isEmpty == false {
                        Text("Other Entries")
                    }
                }
            }
            if model.omitsPasskeyEntries, model.hasTargets {
                Section {
                } footer: {
                    Text("Entries that already have a passkey aren’t listed.")
                }
            }
        }
        .overlay {
            if model.hasLoadedTargets == false {
                ProgressView()
            } else if model.hasTargets == false {
                ContentUnavailableView("No Entries to Merge With", systemImage: "arrow.triangle.merge")
            } else if targets.suggested.isEmpty, targets.others.isEmpty {
                ContentUnavailableView.search(text: model.searchText)
            }
        }
    }

    private func rows(_ entries: [KPEntry]) -> some View {
        ForEach(entries) { entry in
            Button {
                model.pickedID = entry.id
            } label: {
                EntryMergeSummaryRow(entry: entry, session: model.session)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("entry-merge.target")
            .macHoverHighlight()
        }
    }
}

private struct EntryMergeSummaryRow: View {
    let entry: KPEntry
    let session: DatabaseViewModel
    #if os(iOS)
    @ScaledMetric(relativeTo: .body) private var iconSize = Theme.Size.entryIcon
    #endif

    var body: some View {
        HStack(spacing: Theme.Spacing.iconText) {
            #if os(iOS)
            FaviconEntryIconView(entry: entry, customIcon: session.customIcon(for: entry), size: iconSize)
            #else
            FaviconView(entry: entry, size: 28, customIconData: session.customIconData(for: entry))
            #endif
            VStack(alignment: .leading, spacing: Theme.Spacing.textLine) {
                Text(entry.title.isEmpty ? String(localized: "(untitled)") : entry.title)
                    .font(PlatformDesign.followsIOSDesign ? Theme.Font.rowTitle : .body)
                Group {
                    let username = session.resolvingFieldReferences(of: .username, in: entry)
                    if username.isEmpty == false {
                        Text(username)
                    }
                    if let path = session.folderPath(forEntryID: entry.id), path.isEmpty == false {
                        Text(path)
                            .lineLimit(1)
                            .truncationMode(.head)
                    }
                }
                .font(PlatformDesign.followsIOSDesign ? Theme.Font.footnote : .caption)
                .foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Review

struct EntryMergeReview: View {
    let model: EntryMergeViewModel

    var body: some View {
        if let source = model.source, let target = model.target, model.preview != nil {
            Form {
                Section("Keep") {
                    EntryMergeSummaryRow(entry: target, session: model.session)
                        .accessibilityIdentifier("entry-merge.review.target")
                }
                Section {
                    EntryMergeSummaryRow(entry: source, session: model.session)
                        .accessibilityIdentifier("entry-merge.review.source")
                    Button("Swap Entries", systemImage: "arrow.up.arrow.down") {
                        model.swapEntries()
                    }
                    .accessibilityIdentifier("entry-merge.swap")
                } header: {
                    Text("Moves to Recycle Bin")
                } footer: {
                    if model.keepsTargetVersion {
                        Text("The entry you keep stores its current version in its history.")
                    }
                }
                ForEach(model.conflicts, id: \.self) { field in
                    conflictSection(field, source: source, target: target)
                }
                if model.hasConcealableValues {
                    Section {
                        Button(model.showsProtectedValues ? "Hide Protected Values" : "Show Protected Values") {
                            model.toggleProtectedValues()
                        }
                        .disabled(model.revealAction.isAuthenticating)
                        .accessibilityIdentifier("entry-merge.reveal")
                    }
                }
                additionsSection
            }
            .macGroupedForm()
        } else {
            ContentUnavailableView("Entry Unavailable", systemImage: "key.slash")
        }
    }

    private func conflictSection(_ field: EntryMergeField, source: KPEntry, target: KPEntry) -> some View {
        Section(field.title) {
            option(field, side: .target, entry: target)
            option(field, side: .source, entry: source)
        }
    }

    private func option(_ field: EntryMergeField, side: EntryMergeViewModel.Side, entry: KPEntry) -> some View {
        let isChosen = model.choice(for: field) == side
        return Button {
            model.choose(side, for: field)
        } label: {
            HStack(spacing: Theme.Spacing.iconText) {
                VStack(alignment: .leading, spacing: Theme.Spacing.textLine) {
                    value(of: field, side: side, entry: entry)
                    Text(origin(of: entry, side: side))
                        .font(PlatformDesign.followsIOSDesign ? Theme.Font.footnote : .caption)
                        .foregroundStyle(Color.secondary)
                }
                Spacer(minLength: 0)
                Image(systemName: isChosen ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(isChosen ? Color.accentColor : Color.secondary)
                    .accessibilityHidden(true)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isChosen ? [.isButton, .isSelected] : .isButton)
        .accessibilityIdentifier("entry-merge.\(field.rawValue).\(side == .target ? "keep" : "take")")
    }

    @ViewBuilder
    private func value(of field: EntryMergeField, side: EntryMergeViewModel.Side, entry: KPEntry) -> some View {
        if field == .verificationCode {
            if let config = entry.totpConfig, let sessionKey = model.session.sessionKey {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    Text(verbatim: TOTPGenerator.generateCode(config: config, sessionKey: sessionKey, date: context.date))
                        .font(.body.monospacedDigit())
                }
            } else {
                Text(verbatim: TOTPGenerator.placeholderCode)
            }
        } else if let text = model.value(of: field, on: side) {
            if field == .password {
                PasswordDisplayText(text)
            } else {
                Text(text)
                    .unhyphenated()
            }
        } else {
            PasswordConcealedText(accessibilityLabel: String(localized: "Hidden protected field"))
        }
    }

    /// Both entries can share a title, so the side is said in words too.
    private func origin(of entry: KPEntry, side: EntryMergeViewModel.Side) -> String {
        let name = side == .target ? String(localized: "Entry you keep") : String(localized: "Entry you merge")
        guard let date = entry.lastModificationTime else { return name }
        return name + " · " + String(localized: "Modified \(date.formatted(date: .abbreviated, time: .omitted))")
    }

    @ViewBuilder
    private var additionsSection: some View {
        Section("Added to the Entry You Keep") {
            if model.additions.isEmpty {
                Text("Nothing else")
                    .foregroundStyle(.secondary)
            }
            ForEach(model.additions, id: \.self) { addition in
                if let count = addition.count {
                    LabeledContent(addition.title) { Text(count, format: .number) }
                } else {
                    Text(addition.title)
                }
            }
        }
    }
}

private extension EntryMergeField {
    var title: LocalizedStringKey {
        switch self {
        case .title: "Title"
        case .username: "Username"
        case .password: "Password"
        case .verificationCode: "Verification Code"
        }
    }
}

private extension EntryMergeAddition {
    var title: LocalizedStringKey {
        switch self {
        case .title: "Title"
        case .username: "Username"
        case .password: "Password"
        case .verificationCode: "Verification Code"
        case .passkey: "Passkey"
        case .notes: "Notes"
        case .websites: "Websites"
        case .customFields: "Custom Fields"
        case .tags: "Tags"
        case .attachments: "Attachments"
        }
    }

    var count: Int? {
        switch self {
        case .websites(let count), .customFields(let count), .tags(let count), .attachments(let count): count
        default: nil
        }
    }
}

#if os(iOS)
/// Identifies the entry being merged, so `sheet(item:)` has an `Identifiable` to key on.
struct PendingEntryMerge: Identifiable {
    let entryID: UUID

    var id: UUID { entryID }
}

/// The Merge into Entry item of an entry row's context menu. Hands the request
/// back, because the sheet's host differs per list.
struct EntryRowMergeAction: View {
    let entryID: UUID
    let viewModel: DatabaseViewModel
    let onMerge: (PendingEntryMerge) -> Void

    var body: some View {
        if EntryRowActions(entryID: entryID, session: viewModel).canMerge {
            Button("Merge into Entry…", systemImage: "arrow.triangle.merge") {
                onMerge(PendingEntryMerge(entryID: entryID))
            }
            .accessibilityIdentifier(EntryRowActions.mergeIdentifier)
        }
    }
}

/// Hosts the merge sheet for a list, outside the branches a changed list flips.
struct EntryMergeSheet: ViewModifier {
    @Binding var pending: PendingEntryMerge?
    let viewModel: DatabaseViewModel

    func body(content: Content) -> some View {
        content.sheet(item: $pending) { merge in
            EntryMergeView(model: EntryMergeViewModel(sourceID: merge.entryID, session: viewModel)) {
                pending = nil
            }
        }
    }
}
#endif
