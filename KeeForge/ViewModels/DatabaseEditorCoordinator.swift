import Foundation
import Observation

@MainActor @Observable
final class DatabaseEditorCoordinator {
    private enum Form {
        case entry(EntryEditViewModel)
        case group(GroupEditViewModel)
    }

    private enum SubmittedForm: Equatable {
        case entry(EntryDraftPayload)
        case group(GroupDraftPayload, UUID?)
    }

    private struct StagedCreation {
        let entryID: UUID
        var parentGroupID: UUID
        var payload: EntryDraftPayload
    }

    private let form: Form
    private let database: DatabaseViewModel
    private let editorID = UUID()
    private var isActive = false
    private var lifetime = UUID()
    private var activatedLockCycle = 0
    private var completionGate = EntryEditCompletionGate()
    private var stagedCreation: StagedCreation?
    /// The form as the last save applied it, so a conflict's held completion never closes newer input.
    /// It holds no more than the open form does and goes when the editor deactivates.
    private var submittedForm: SubmittedForm?
    private(set) var isSubmitting = false
    var errorMessage: String?
    /// A sheet or popover over the editor holds input the form does not have yet, so a lock,
    /// close or quit asks the editor even while the form itself is clean.
    var hasPresentedChild = false {
        didSet { synchronizeUnsavedChanges() }
    }

    init(entry: EntryEditViewModel, database: DatabaseViewModel) {
        form = .entry(entry)
        self.database = database
    }

    init(group: GroupEditViewModel, database: DatabaseViewModel) {
        form = .group(group)
        self.database = database
    }

    var isDirty: Bool {
        switch form {
        case .entry(let entry): entry.isDirty
        case .group(let group): group.isDirty
        }
    }

    var canSave: Bool {
        switch form {
        case .entry(let entry): entry.canSave
        case .group(let group): group.canSave
        }
    }

    var isSavingInProgress: Bool { isSubmitting || database.isSaving }

    var pendingLockRequest: DatabaseViewModel.PendingLockRequest? {
        guard isDirty || hasPresentedChild, let request = database.pendingLockRequest,
              request.reason == .openEditor else { return nil }
        return request
    }

    var conflictHasSettled: Bool {
        EntryEditCompletionGate.isSettled(
            hasSaveConflict: database.saveConflict != nil,
            isPresentingMergeResult: database.mergeSummaryMessage != nil || database.mergeFailure != nil,
            isDirty: database.isDirty
        )
    }

    func activate() {
        if activatedLockCycle != database.lockCycleID {
            // The entry a failed create staged went away with the locked session's draft.
            stagedCreation = nil
        }
        isActive = true
        activatedLockCycle = database.lockCycleID
        synchronizeUnsavedChanges()
    }

    func synchronizeUnsavedChanges() {
        guard isActive else { return }
        database.setEditorHasUnsavedChanges(isDirty || hasPresentedChild, editorID: editorID)
    }

    func deactivate() {
        isActive = false
        lifetime = UUID()
        completionGate = EntryEditCompletionGate()
        submittedForm = nil
        database.setEditorHasUnsavedChanges(false, editorID: editorID)
    }

    func discard(
        resuming request: DatabaseViewModel.PendingLockRequest? = nil,
        onComplete: (EntryEditCompletion) -> Void
    ) {
        guard isActive, isSavingInProgress == false else { return }
        deactivate()
        onComplete(.cancelled)
        if let request { database.resumeLockRequest(request) }
    }

    func continueEditingAfterLockRequest() async {
        await database.continueEditingAfterLockRequest()
    }

    func completeAfterConflictIfSettled(onComplete: (EntryEditCompletion) -> Void) {
        guard isActive, database.lockCycleID == activatedLockCycle, isSubmitting == false,
              let completion = completionGate.conflictSettled(conflictHasSettled) else { return }
        // Edited again after the conflicted save: the merge wrote the earlier fields, so the editor
        // stays open and dirty with the newer ones.
        guard submittedForm == currentForm else {
            synchronizeUnsavedChanges()
            return
        }
        onComplete(completion)
    }

    private var currentForm: SubmittedForm {
        switch form {
        case .entry(let entry): .entry(entry.entryDraftPayload)
        case .group(let group): .group(group.makeDraftPayload(), group.parentGroupID)
        }
    }

    func save(
        resuming request: DatabaseViewModel.PendingLockRequest? = nil,
        onComplete: (EntryEditCompletion) -> Void
    ) async {
        guard isActive, database.lockCycleID == activatedLockCycle,
              canSave, isSavingInProgress == false else { return }
        errorMessage = nil
        do {
            switch form {
            case .entry(let entry):
                switch entry.mode {
                case .create(let parentGroupID):
                    try stageCreation(parentGroupID: parentGroupID, payload: entry.entryDraftPayload)
                case .edit(let entryID):
                    try database.applyEntryEdit(.updateEntry(entryID: entryID, draft: entry.entryDraftPayload))
                }
            case .group(let group):
                try database.updateGroup(groupID: group.groupID, draft: group.makeDraftPayload(), parentGroupID: group.parentGroupID)
            }
        } catch {
            errorMessage = error.localizedDescription
            return
        }

        // Once applied, unsaved changes belong to the database draft.
        submittedForm = currentForm
        database.setEditorHasUnsavedChanges(false, editorID: editorID)
        let completion: EntryEditCompletion
        if request == nil, let stagedCreation {
            completion = .created(stagedCreation.entryID)
        } else {
            completion = .saved
        }
        await persist(completion: completion, resuming: request, onComplete: onComplete)
    }

    func delete(sendToRecycleBin: Bool, onComplete: (EntryEditCompletion) -> Void) async {
        guard isActive, database.lockCycleID == activatedLockCycle, isSavingInProgress == false,
              case .entry(let entry) = form, case .edit(let entryID) = entry.mode else { return }
        do {
            try database.deleteEntry(entryID, sendToRecycleBin: sendToRecycleBin)
            await persist(completion: .deleted, onComplete: onComplete)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func stageCreation(parentGroupID: UUID, payload: EntryDraftPayload) throws {
        var payload = payload
        // A create form's empty attachment list must also remove previously staged files.
        payload.attachments = payload.attachments ?? []
        if var staged = stagedCreation, database.entry(withID: staged.entryID) != nil {
            if staged.parentGroupID != parentGroupID {
                try database.applyEntryEdit(.moveEntry(entryID: staged.entryID, destinationGroupID: parentGroupID))
                staged.parentGroupID = parentGroupID
                stagedCreation = staged
            }
            if staged.payload != payload {
                try database.applyEntryEdit(.updateEntry(entryID: staged.entryID, draft: payload))
                staged.payload = payload
                stagedCreation = staged
            }
        } else {
            let entryID = try database.createEntry(parentGroupID: parentGroupID, draft: payload)
            stagedCreation = StagedCreation(entryID: entryID, parentGroupID: parentGroupID, payload: payload)
        }
    }

    private func persist(
        completion: EntryEditCompletion,
        resuming request: DatabaseViewModel.PendingLockRequest? = nil,
        onComplete: (EntryEditCompletion) -> Void
    ) async {
        let submittedLifetime = lifetime
        let lockCycle = database.lockCycleID
        isSubmitting = true
        defer { isSubmitting = false }
        await database.saveHandlingError()
        // The lock this save was for follows a save still waiting for the database's upload.
        if request != nil { await database.waitForSaveIncludingUpload() }
        guard isActive, lifetime == submittedLifetime, database.lockCycleID == lockCycle else { return }

        if let request {
            finish(completion, onComplete: onComplete)
            database.resumeLockRequest(request)
        } else if let saveError = database.saveError {
            // The editor stays open: re-register it so a later lock submits its latest fields.
            synchronizeUnsavedChanges()
            errorMessage = saveError.localizedDescription
            database.clearSaveError()
        } else {
            if database.saveConflict != nil { synchronizeUnsavedChanges() }
            finish(completion, onComplete: onComplete)
        }
    }

    private func finish(_ completion: EntryEditCompletion, onComplete: (EntryEditCompletion) -> Void) {
        if let completion = completionGate.finish(completion, hasSaveConflict: database.saveConflict != nil) {
            onComplete(completion)
        }
    }
}
