import AppKit
import SwiftUI

/// The unlocked workspace's window toolbar, one per unlocked session. Item
/// identifiers double as the accessibility identifiers the UI tests query.
@MainActor
final class MacWorkspaceToolbar: NSObject, NSToolbarDelegate, NSSearchFieldDelegate {
    static let identifier = NSToolbar.Identifier("MacDatabaseWorkspace")

    enum Item {
        static let toggleSidebar = NSToolbarItem.Identifier("sidebar.left")
        static let readOnly = NSToolbarItem.Identifier("database.read-only-indicator")
        static let add = NSToolbarItem.Identifier("entry-list.add-entry")
        static let databaseStatus = NSToolbarItem.Identifier("workspace.database-status")
        static let databaseSettings = NSToolbarItem.Identifier("database-details.button")
        static let syncNow = NSToolbarItem.Identifier("database.cloud-sync-now")
        static let lock = NSToolbarItem.Identifier("lock.button")
        static let search = NSToolbarItem.Identifier("workspace.search")
        static let title = NSToolbarItem.Identifier("workspace.database-title")
        static let sidebarSeparator = NSToolbarItem.Identifier("workspace.sidebar-separator")
        static let listSeparator = NSToolbarItem.Identifier("workspace.list-separator")
    }

    /// The boards' layout: the sidebar toggle over the sidebar, search and New
    /// Entry (the glasses in a read-only database) over the entry list, between
    /// the split's tracking separators, and the database's name centred over the
    /// detail, whose header has Edit. The status card's line and buttons join the
    /// detail only while the sidebar is hidden.
    static let itemIdentifiers: [NSToolbarItem.Identifier] = [
        Item.toggleSidebar, Item.sidebarSeparator, Item.search, Item.add, Item.readOnly, Item.listSeparator,
        .flexibleSpace, Item.title, .flexibleSpace,
        Item.databaseStatus, Item.databaseSettings, Item.syncNow, Item.lock,
    ]
    static let statusItemIdentifiers: [NSToolbarItem.Identifier] = [
        Item.databaseStatus, Item.databaseSettings, Item.syncNow, Item.lock,
    ]

    let session: DatabaseViewModel
    let toolbar = NSToolbar(identifier: MacWorkspaceToolbar.identifier)
    let searchItem = NSSearchToolbarItem(itemIdentifier: Item.search)
    let statusLineView = MacStatusLineView()
    let titleView = MacToolbarTitleView()
    private(set) var items: [NSToolbarItem.Identifier: NSToolbarItem] = [:]
    private let presentation: MacWorkspacePresentation
    private let observation = MacObservation()
    private var controls: [NSControl] = []
    private weak var listPane: NSView?
    private var listFrameObserver: NSObjectProtocol?
    private var detailFrameObserver: NSObjectProtocol?
    private var isSidebarCollapsed = false

    /// `splitView` is the workspace split whose dividers the separators track.
    init(session: DatabaseViewModel, presentation: MacWorkspacePresentation, splitView: NSSplitView) {
        self.session = session
        self.presentation = presentation
        super.init()
        // One toolbar per unlock; its field lands in the window some time after the toolbar is installed.
        let searchField = MacToolbarSearchField()
        let initialFocus = MacInitialFocus(isEnabled: true)
        searchField.onMoveToWindow = { initialFocus.fieldDidMoveToWindow($0) }
        searchItem.searchField = searchField
        makeItems(splitView: splitView)
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = false
        toolbar.autosavesConfiguration = false
        observation.start(reading: { [weak self] in
            self?.readState()
        }, onChange: { [weak self] state in
            guard let state else { return }
            self?.apply(state)
        })
    }

    isolated deinit {
        for observer in [listFrameObserver, detailFrameObserver].compactMap(\.self) {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    /// The toolbar's buttons after the search field, in toolbar order, for the window's key-view loop.
    var keyViewButtons: [NSView] {
        Self.itemIdentifiers.filter { $0 != Item.search }.compactMap { items[$0]?.view as? NSButton }
    }

    func focusSearch() {
        if toolbar.isVisible == false { toolbar.isVisible = true }
        searchItem.beginSearchInteraction()
    }

    // MARK: - NSToolbarDelegate

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { Self.itemIdentifiers }
    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { Self.itemIdentifiers }

    func toolbar(
        _ toolbar: NSToolbar,
        itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier,
        willBeInsertedIntoToolbar flag: Bool
    ) -> NSToolbarItem? {
        items[itemIdentifier]
    }

    // MARK: - Search

    func controlTextDidChange(_ notification: Notification) {
        pushSearchText()
    }

    @objc private func searchFieldDidChange(_ sender: NSSearchField) {
        pushSearchText()
    }

    private func pushSearchText() {
        let text = searchItem.searchField.stringValue
        guard session.searchText != text else { return }
        session.searchText = text
        // Only for a typed query: opening a group ends the search but keeps its entry selected.
        session.workspace.selectedEntryID = nil
    }

    // MARK: - State

    private struct State {
        var isSaving: Bool
        var isFrozen: Bool
        var isReadOnly: Bool
        var status: MacDatabaseStatus
        var isSidebarCollapsed: Bool
        var canNewEntry: Bool
        var searchText: String
        var databaseName: String
    }

    private func readState() -> State {
        let commands = DatabaseCommands(session: session, openEditor: presentation.openEditor(in: session))
        return State(
            isSaving: session.isSaving,
            isFrozen: presentation.freezesWorkspace(session),
            isReadOnly: session.isReadOnly,
            status: MacDatabaseStatus.make(session: session, presentation: presentation),
            isSidebarCollapsed: presentation.isSidebarCollapsed,
            canNewEntry: commands.canNewEntry,
            searchText: session.searchText,
            databaseName: session.databaseDisplayName
        )
    }

    private func apply(_ state: State) {
        for control in controls { control.isEnabled = state.isSaving == false }
        searchItem.searchField.isEnabled = state.isFrozen == false
        enable(Item.add, state.canNewEntry && state.isFrozen == false)
        enable(Item.databaseSettings, state.status.canShowSettings)
        enable(Item.syncNow, state.status.canSyncNow)
        enable(Item.lock, state.status.canLock)
        for identifier in Self.statusItemIdentifiers { items[identifier]?.isHidden = state.isSidebarCollapsed == false }
        isSidebarCollapsed = state.isSidebarCollapsed
        updateSearchFieldWidth()
        if state.status.offersSyncNow == false { items[Item.syncNow]?.isHidden = true }
        statusLineView.update(state.status.line, short: true)
        items[Item.readOnly]?.isHidden = state.isReadOnly == false
        items[Item.add]?.isHidden = state.isReadOnly
        titleView.titleField.stringValue = state.databaseName
        titleView.readOnlyButton.isHidden = state.isReadOnly == false
        titleView.needsLayout = true
        updateSidebarToggle(isSidebarCollapsed: state.isSidebarCollapsed)
        let placeholder = Self.searchPlaceholder(databaseName: state.databaseName, isSidebarCollapsed: state.isSidebarCollapsed)
        if searchItem.searchField.placeholderString != placeholder {
            searchItem.searchField.placeholderString = placeholder
        }
        let searchLabel = Self.searchPlaceholder(databaseName: state.databaseName, isSidebarCollapsed: false)
        if searchItem.searchField.accessibilityLabel() != searchLabel {
            searchItem.searchField.setAccessibilityLabel(searchLabel)
        }
        if searchItem.searchField.stringValue != state.searchText {
            searchItem.searchField.stringValue = state.searchText
        }
    }

    /// The search field takes what the list column leaves beside New Entry (and,
    /// with the sidebar hidden, the window controls and the sidebar toggle), so
    /// focusing it never pushes the list separator and it stays a field.
    static func searchFieldWidth(listWidth: CGFloat, isSidebarCollapsed: Bool) -> CGFloat {
        let neighbours: CGFloat = isSidebarCollapsed ? 140 + 36 : 36
        return min(max(listWidth - neighbours - 32, 90), 260)
    }

    private func updateSearchFieldWidth() {
        let width = Self.searchFieldWidth(listWidth: listPane?.frame.width ?? 320, isSidebarCollapsed: isSidebarCollapsed)
        if searchItem.preferredWidthForSearchField != width { searchItem.preferredWidthForSearchField = width }
    }

    /// The narrower field beside the window controls drops the name (SidebarHidden board); its label keeps it.
    static func searchPlaceholder(databaseName: String, isSidebarCollapsed: Bool) -> String {
        isSidebarCollapsed ? String(localized: "Search") : String(localized: "Search \(databaseName)")
    }

    static func sidebarToggleLabel(isSidebarCollapsed: Bool) -> String {
        isSidebarCollapsed ? String(localized: "Show Sidebar") : String(localized: "Hide Sidebar")
    }

    private func updateSidebarToggle(isSidebarCollapsed: Bool) {
        guard let item = items[Item.toggleSidebar] else { return }
        let label = Self.sidebarToggleLabel(isSidebarCollapsed: isSidebarCollapsed)
        guard item.label != label else { return }
        item.label = label
        item.toolTip = label
        item.menuFormRepresentation?.title = label
        item.view?.toolTip = label
        item.view?.setAccessibilityLabel(label)
    }

    private func enable(_ identifier: NSToolbarItem.Identifier, _ isEnabled: Bool) {
        (items[identifier]?.view as? NSControl)?.isEnabled = isEnabled
        items[identifier]?.menuFormRepresentation?.isEnabled = isEnabled
    }

    // MARK: - Actions

    private var statusActions: MacDatabaseStatusActions {
        MacDatabaseStatusActions(session: session, presentation: presentation)
    }

    @objc private func lockDatabase(_ sender: Any?) { statusActions.lock() }
    @objc private func newEntry(_ sender: Any?) {
        DatabaseCommands(session: session, openEditor: presentation.openEditor(in: session)).newEntry()
    }
    @objc private func showDatabaseSettings(_ sender: Any?) { statusActions.showSettings() }
    @objc private func syncCloudNow(_ sender: Any?) { statusActions.syncNow() }

    @objc private func explainReadOnly(_ sender: Any?) { statusActions.explainReadOnly(from: toolbarWindow) }

    private var toolbarWindow: NSWindow? {
        items.values.lazy.compactMap { $0.view?.window }.first ?? NSApp.keyWindow
    }

    // MARK: - Items

    private func makeItems(splitView: NSSplitView) {
        items[Item.sidebarSeparator] = NSTrackingSeparatorToolbarItem(
            identifier: Item.sidebarSeparator, splitView: splitView, dividerIndex: 0)
        items[Item.listSeparator] = NSTrackingSeparatorToolbarItem(
            identifier: Item.listSeparator, splitView: splitView, dividerIndex: 1)
        addButton(Item.toggleSidebar, symbol: "sidebar.left", label: Self.sidebarToggleLabel(isSidebarCollapsed: false),
                  target: nil, action: #selector(NSSplitViewController.toggleSidebar(_:)))

        let statusItem = NSToolbarItem(itemIdentifier: Item.databaseStatus)
        // The toolbar draws its item background to the view's edges.
        statusLineView.edgeInsets = NSEdgeInsets(top: 0, left: 10, bottom: 0, right: 10)
        statusItem.view = statusLineView
        // Plain text beside the buttons' shared background (SidebarHidden board).
        statusItem.isBordered = false
        statusItem.label = String(localized: "Status")
        statusLineView.setAccessibilityIdentifier(Item.databaseStatus.rawValue)
        items[Item.databaseStatus] = statusItem
        addButton(Item.databaseSettings, symbol: "slider.horizontal.3", label: String(localized: "Database Settings"),
                  target: self, action: #selector(showDatabaseSettings(_:)))
        addButton(Item.syncNow, symbol: "arrow.triangle.2.circlepath", label: String(localized: "Sync Now"),
                  target: self, action: #selector(syncCloudNow(_:)))
        addButton(Item.lock, symbol: "lock.fill", label: String(localized: "Lock Database"),
                  target: self, action: #selector(lockDatabase(_:)))

        let readOnly = addButton(Item.readOnly, symbol: "eyeglasses", label: String(localized: "Read-only database"),
                                 target: self, action: #selector(explainReadOnly(_:)))
        // Toolbar glass ignores contentTintColor, so the colour goes into the symbol.
        readOnly.image = readOnly.image?.withSymbolConfiguration(
            NSImage.SymbolConfiguration(paletteColors: [MacToolbarTitleView.readOnlyTint]))
        readOnly.contentTintColor = MacToolbarTitleView.readOnlyTint

        addButton(Item.add, symbol: "plus", label: String(localized: "New Entry"),
                  target: self, action: #selector(newEntry(_:)))

        searchItem.label = String(localized: "Search")
        let detailPane = splitView.arrangedSubviews.count > 2 ? splitView.arrangedSubviews[2] : nil
        titleView.centerReference = detailPane
        titleView.readOnlyButton.target = self
        titleView.readOnlyButton.action = #selector(explainReadOnly(_:))
        detailPane?.postsFrameChangedNotifications = true
        if let detailPane {
            detailFrameObserver = NotificationCenter.default.addObserver(
                forName: NSView.frameDidChangeNotification, object: detailPane, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.titleView.needsLayout = true }
            }
        }
        let titleItem = NSToolbarItem(itemIdentifier: Item.title)
        titleItem.view = titleView
        // Plain text, between flexible spaces.
        titleItem.isBordered = false
        titleItem.label = String(localized: "Database")
        items[Item.title] = titleItem

        listPane = splitView.arrangedSubviews.count > 1 ? splitView.arrangedSubviews[1] : nil
        listPane?.postsFrameChangedNotifications = true
        if let listPane {
            listFrameObserver = NotificationCenter.default.addObserver(
                forName: NSView.frameDidChangeNotification, object: listPane, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.updateSearchFieldWidth() }
            }
        }
        searchItem.searchField.placeholderString = Self.searchPlaceholder(databaseName: session.databaseDisplayName,
                                                                          isSidebarCollapsed: false)
        searchItem.searchField.delegate = self
        searchItem.searchField.target = self
        searchItem.searchField.action = #selector(searchFieldDidChange(_:))
        items[Item.search] = searchItem
    }

    @discardableResult
    private func addButton(
        _ identifier: NSToolbarItem.Identifier,
        symbol: String,
        label: String,
        target: AnyObject?,
        action: Selector
    ) -> NSButton {
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: label) ?? NSImage()
        let button = NSButton(image: image, target: target, action: action)
        button.bezelStyle = .toolbar
        button.toolTip = label
        button.setAccessibilityLabel(label)
        button.setAccessibilityIdentifier(identifier.rawValue)
        let menuForm = NSMenuItem(title: label, action: action, keyEquivalent: "")
        menuForm.target = target
        addItem(identifier, view: button, label: label, menuForm: menuForm)
        controls.append(button)
        return button
    }

    private func addItem(_ identifier: NSToolbarItem.Identifier, view: NSView, label: String, menuForm: NSMenuItem) {
        let item = NSToolbarItem(itemIdentifier: identifier)
        item.view = view
        item.label = label
        item.toolTip = label
        item.menuFormRepresentation = menuForm
        items[identifier] = item
    }
}

/// Reports landing in a window, so the toolbar can focus it once after unlock.
final class MacToolbarSearchField: NSSearchField {
    var onMoveToWindow: ((NSTextField) -> Void)?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        onMoveToWindow?(self)
    }
}

/// The database's name in the toolbar, between flexible spaces, followed by
/// Read-Only in a read-only database (ReadOnly board). The status items pull
/// that centre off the detail column's, so the pair is drawn at the column's
/// centre instead (Main and SidebarHidden boards), past the small view's
/// bounds, which do not clip. A narrow column truncates the name first.
final class MacToolbarTitleView: NSView {
    static let readOnlyIdentifier = "toolbar.title.read-only"
    static let readOnlyTint = MacStatusPalette.warning
    private static let gap: CGFloat = 8
    private static let margin: CGFloat = 12

    let titleField = NSTextField(labelWithString: "")
    let readOnlyButton: NSButton
    weak var centerReference: NSView?

    init() {
        let label = String(localized: "Read-Only")
        readOnlyButton = NSButton(title: label, image: NSImage(systemSymbolName: "eyeglasses", accessibilityDescription: nil)
            ?? NSImage(), target: nil, action: nil)
        super.init(frame: NSRect(x: 0, y: 0, width: 40, height: 28))
        clipsToBounds = false
        titleField.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .semibold)
        titleField.textColor = .secondaryLabelColor
        titleField.alignment = .center
        titleField.lineBreakMode = .byTruncatingTail
        titleField.cell?.truncatesLastVisibleLine = true
        titleField.setAccessibilityIdentifier(MacWorkspaceToolbar.Item.title.rawValue)
        addSubview(titleField)
        readOnlyButton.isBordered = false
        readOnlyButton.imagePosition = .imageLeading
        readOnlyButton.imageHugsTitle = true
        readOnlyButton.font = .systemFont(ofSize: 12, weight: .semibold)
        readOnlyButton.contentTintColor = Self.readOnlyTint
        readOnlyButton.attributedTitle = NSAttributedString(string: label, attributes: [
            .foregroundColor: Self.readOnlyTint,
            .font: NSFont.systemFont(ofSize: 12, weight: .semibold),
        ])
        readOnlyButton.toolTip = String(localized: "Read-only database")
        readOnlyButton.setAccessibilityIdentifier(Self.readOnlyIdentifier)
        readOnlyButton.isHidden = true
        addSubview(readOnlyButton)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 40),
            heightAnchor.constraint(equalToConstant: 28),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// Moving with the toolbar's items moves the column's centre in this view.
    override func setFrameOrigin(_ newOrigin: NSPoint) {
        super.setFrameOrigin(newOrigin)
        needsLayout = true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let size = titleField.intrinsicContentSize
        let pill = readOnlyButton.isHidden ? .zero : readOnlyButton.intrinsicContentSize
        let pillWidth = readOnlyButton.isHidden ? 0 : ceil(pill.width) + Self.gap
        var midX = bounds.midX
        var available = CGFloat.greatestFiniteMagnitude
        if let reference = centerReference, reference.window != nil, reference.window === window {
            midX = convert(NSPoint(x: reference.bounds.midX, y: 0), from: reference).x
            available = reference.bounds.width - 2 * Self.margin
        }
        // In the toolbar the measured width clipped the last glyph; centred slack keeps it.
        let titleWidth = max(min(ceil(size.width) + 16, available - pillWidth), 0)
        let start = midX - (titleWidth + pillWidth) / 2
        titleField.frame = NSRect(x: start, y: (bounds.height - size.height) / 2, width: titleWidth, height: size.height)
        readOnlyButton.frame = NSRect(x: start + titleWidth + Self.gap - 8, y: (bounds.height - pill.height) / 2,
                                      width: ceil(pill.width), height: pill.height)
    }
}
