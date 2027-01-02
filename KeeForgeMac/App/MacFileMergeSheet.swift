import AppKit
import SwiftUI

/// File ▸ Merge from File…: the shared form in a sheet whose default button opens the file, merges, then closes.
@MainActor
final class MacFileMergeSheet: NSObject {
    let model: FileMergeViewModel
    private let session: DatabaseViewModel
    private let panels: MacFilePanels
    private let presentation: MacWorkspacePresentation
    private let observation = MacObservation()
    private let cycle: Int
    private var ended = false
    private(set) lazy var shell = makeShell()

    init(session: DatabaseViewModel, presentation: MacWorkspacePresentation, panels: MacFilePanels = MacFilePanels()) {
        self.session = session
        self.presentation = presentation
        self.panels = panels
        cycle = session.lockCycleID
        model = FileMergeViewModel(session: session)
        super.init()
        observation.start(reading: { [weak self] in
            guard let self else { return }
            _ = model.activity
            _ = model.outcome
            _ = model.canUseKey
            _ = model.canMerge
            _ = canRun
        }, onChange: { [weak self] _ in self?.update() })
        update()
    }

    private func makeShell() -> MacFormSheetController {
        let host = NSHostingController(rootView: MacFileMergeContent(model: model,
            chooseFile: { [weak self] in self?.chooseFile() }, chooseKeyFile: { [weak self] in self?.chooseKeyFile() })
            .modifier(MacHostingAppearance()))
        host.sizingOptions = []
        let shell = MacFormSheetController(title: String(localized: "Merge from File"), content: host,
            size: NSSize(width: 560, height: 540), defaultTitle: String(localized: "Merge"))
        shell.window?.setAccessibilityIdentifier("file-merge.sheet")
        shell.cancelButton.setAccessibilityIdentifier("file-merge.cancel")
        shell.cancellationScope.register { [weak self] in self?.discard() }
        shell.defaultButton.target = self
        shell.defaultButton.action = #selector(confirm)
        return shell
    }

    private var isCurrent: Bool { !ended && session.state == .unlocked && session.lockCycleID == cycle }
    private var canRun: Bool {
        isCurrent && MacWorkspaceCommands(session: session, presentation: presentation).canRunFileMerge
    }

    private func update() {
        guard isCurrent else { discard(); return }
        let isFinished = model.outcome != nil
        shell.canConfirm = isFinished || (canRun && (model.canUseKey || model.canMerge))
        shell.setBusy(model.activity != nil,
                      label: model.activity == .merging ? String(localized: "Merging") : String(localized: "Reading File"))
        shell.cancelButton.isHidden = isFinished
        if isFinished {
            shell.defaultButton.title = String(localized: "Done")
            shell.defaultButton.setAccessibilityIdentifier("file-merge.done")
        } else if model.needsKey {
            shell.defaultButton.title = String(localized: "Open")
            shell.defaultButton.setAccessibilityIdentifier("file-merge.open")
        } else {
            shell.defaultButton.title = String(localized: "Merge")
            shell.defaultButton.setAccessibilityIdentifier("file-merge.merge")
        }
    }

    @objc func confirm() {
        guard isCurrent else { return }
        if model.outcome != nil { shell.end(); return }
        guard canRun else { return }
        Task { [model] in
            if model.needsKey { await model.openWithKey() } else { await model.merge() }
        }
    }

    func chooseFile() {
        pick({ await $0.locateDatabase() }, then: { await $0.loadFile(at: $1) })
    }

    func chooseKeyFile() {
        pick({ await $0.chooseKeyFile() }, then: { await $0.selectKeyFile(at: $1) })
    }

    private func pick(_ choose: @escaping @MainActor (MacFilePanels) async -> URL?,
                      then use: @escaping @MainActor (FileMergeViewModel, URL) async -> Void) {
        guard canRun else { return }
        panels.window = shell.window
        Task { [weak self] in
            guard let self, let url = await choose(panels), canRun else { return }
            await use(model, url)
        }
    }

    func discard() {
        guard !ended else { return }
        ended = true
        observation.cancel()
        panels.cancel()
        model.discard()
    }
}

private struct MacFileMergeContent: View {
    let model: FileMergeViewModel
    let chooseFile: () -> Void
    let chooseKeyFile: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            if let errorMessage = model.errorMessage { FileMergeErrorBanner(message: errorMessage) }
            FileMergeForm(model: model, chooseFile: chooseFile, chooseKeyFile: chooseKeyFile)
        }
    }
}
