import CryptoKit
import OneTimeCodes
import XCTest
import KDBXXML
@testable import KeeForge

@MainActor
final class EntryEditViewModelTests: XCTestCase {
    private let sessionKey = SymmetricKey(size: .bits256)

    func testNativeListMoveOffsetsPreserveRelativeOrderAndRejectStaleIndices() {
        let form = EntryEditViewModel(createIn: UUID())
        form.customFields = ["A", "B", "C", "D"].map { .init(key: $0) }
        form.moveCustomFields(from: IndexSet([0, 2]), to: 4)
        XCTAssertEqual(form.customFields.map(\.key), ["B", "D", "A", "C"])
        form.moveCustomFields(from: IndexSet(integer: 8), to: 0)
        form.moveCustomFields(from: IndexSet(integer: 0), to: -1)
        XCTAssertEqual(form.customFields.map(\.key), ["B", "D", "A", "C"])
    }

    func testReorderTracksDirtyStateAndKeepsFieldIdentityProtectionAndRenames() throws {
        let entry = KPEntry(
            title: "Fields", customFields: ["Zeta": "secret", "Alpha": "plain"],
            customFieldOrder: ["Zeta", "Alpha"], protectedStringKeys: ["Zeta"]
        )
        let form = EntryEditViewModel(editing: entry, sessionKey: sessionKey)
        XCTAssertEqual(form.customFields.map(\.key), ["Zeta", "Alpha"])
        XCTAssertFalse(form.isDirty)
        let secret = try XCTUnwrap(form.customFields.first)
        form.moveCustomField(id: secret.id, offset: 1)
        XCTAssertTrue(form.isDirty)
        XCTAssertEqual(form.customFields.map(\.key), ["Alpha", "Zeta"])
        XCTAssertEqual(form.customFields.last, secret)
        form.moveCustomField(id: secret.id, offset: -1)
        XCTAssertFalse(form.isDirty)
        form.moveCustomField(id: secret.id, offset: -1)
        form.moveCustomField(id: UUID(), to: secret.id)
        XCTAssertFalse(form.isDirty)
        form.moveCustomField(id: secret.id, offset: 1)
        form.customFields[1].key = " Renamed "
        XCTAssertEqual(form.entryDraftPayload.customFieldOrder, ["Alpha", "Renamed"])
        XCTAssertEqual(form.entryDraftPayload.protectedCustomFieldKeys, ["Renamed"])
        XCTAssertEqual(entry.customFieldOrder, ["Zeta", "Alpha"], "Cancelling must leave the source untouched")
    }

    func testReorderKeepsHiddenFieldsAndURLsOutOfTheEditableSequence() {
        let entry = KPEntry(
            customFields: ["Zeta": "z", "Alpha": "a", "KP2A_URL_1": "https://example.com",
                           PasskeyCredential.credentialIDKey: "id"],
            customFieldOrder: ["Zeta", PasskeyCredential.credentialIDKey, "KP2A_URL_1", "Alpha"]
        )
        let form = EntryEditViewModel(editing: entry, sessionKey: sessionKey)
        XCTAssertEqual(form.customFields.map(\.key), ["Zeta", "Alpha"])
        XCTAssertEqual(form.entryDraftPayload.customFieldOrder, entry.customFieldOrder)
        form.moveCustomField(id: form.customFields[0].id, to: form.customFields[1].id)
        XCTAssertEqual(form.entryDraftPayload.customFieldOrder,
                       ["Alpha", PasskeyCredential.credentialIDKey, "KP2A_URL_1", "Zeta"])
        XCTAssertEqual(EntryEditViewModel.orderedCustomFieldsOutsideURLRows(of: entry).map(\.key), ["Zeta", "Alpha"])
    }

    func testEditingEntryPayloadPreservesReadOnlyPasskeyFields() throws {
        let entry = KPEntry(
            title: "Original",
            username: "alice",
            password: try EncryptedValue.encrypt("secret", using: sessionKey),
            url: "https://example.com",
            customFields: [
                "Environment": "Production",
                PasskeyCredential.credentialIDKey: "credential-id",
                PasskeyCredential.relyingPartyKey: "example.com",
                PasskeyCredential.usernameKey: "alice@example.com",
                PasskeyCredential.userHandleKey: "user-handle",
            ],
            passkeyPrivateKey: try EncryptedValue.encrypt("private-key", using: sessionKey)
        )

        let viewModel = EntryEditViewModel(editing: entry, sessionKey: sessionKey)
        viewModel.title = "Updated"

        let payload = viewModel.entryDraftPayload

        XCTAssertEqual(payload.title, "Updated")
        XCTAssertEqual(payload.customFields["Environment"], "Production")
        XCTAssertEqual(payload.customFields[PasskeyCredential.credentialIDKey], "credential-id")
        XCTAssertEqual(payload.customFields[PasskeyCredential.usernameKey], "alice@example.com")
        // The sealed private key never enters the draft payload; DatabaseDraft
        // inherits it from the original entry when applying the edit.
        XCTAssertNil(payload.customFields[PasskeyCredential.privateKeyPEMKey])
        XCTAssertNotNil(viewModel.passkeyCredential)
    }

    func testEditingEntryDecryptsExistingPasswordIntoFormState() throws {
        let entry = KPEntry(
            title: "Original",
            username: "alice",
            password: try EncryptedValue.encrypt("existing-secret", using: sessionKey)
        )

        let viewModel = EntryEditViewModel(editing: entry, sessionKey: sessionKey)

        XCTAssertEqual(viewModel.password, "existing-secret")
    }

    func testEntryDraftPayloadNormalizesTagsCustomFieldsAndTotp() {
        let viewModel = EntryEditViewModel(createIn: UUID())
        viewModel.pendingTagText = "personal,  finance\nshared "
        viewModel.customFields = [
            .init(key: "Support PIN", value: "1234"),
            .init(key: " ", value: "ignored"),
        ]
        viewModel.totpSecret = "JBSWY3DPEHPK3PXP"
        viewModel.totpPeriod = 45
        viewModel.totpDigits = 8
        viewModel.totpAlgorithm = .sha256

        let payload = viewModel.entryDraftPayload

        XCTAssertEqual(payload.tags, ["personal", "finance", "shared"])
        XCTAssertEqual(payload.customFields, ["Support PIN": "1234"])
        XCTAssertEqual(
            payload.totpConfig,
            .init(secret: "JBSWY3DPEHPK3PXP", period: 45, digits: 8, algorithm: .sha256)
        )
    }

    func testEntryDraftPayloadSplitsTagsOnEverySeparatorAndDedupesExactMatches() {
        let cases: [(text: String, expected: [String])] = [
            ("a;b", ["a", "b"]),
            ("a, b;c\nd", ["a", "b", "c", "d"]),
            (" ; ,, ", []),
            ("a,a", ["a"]),
            ("Work,work", ["Work", "work"]),
        ]

        for (text, expected) in cases {
            let viewModel = EntryEditViewModel(createIn: UUID())
            viewModel.pendingTagText = text

            XCTAssertEqual(
                viewModel.entryDraftPayload.tags,
                expected,
                "Unexpected normalization of tag text \(text.debugDescription)"
            )
        }
    }

    func testEditingEntrySeedsTagTextThatRoundTripsStoredTags() {
        // Case variants sit either side of the ", " join and interior spaces are
        // legal tag content; seeding then normalizing must lose neither.
        let entry = KPEntry(title: "Tagged", tags: ["Work", "work", "New York"], hasTagsElement: true)

        let viewModel = EntryEditViewModel(editing: entry, sessionKey: sessionKey)

        XCTAssertEqual(viewModel.tags, ["Work", "work", "New York"])
        XCTAssertEqual(viewModel.entryDraftPayload.tags, entry.tags)
        XCTAssertFalse(viewModel.isDirty, "Seeding the form is not a user edit")
    }

    // MARK: - Tag suggestions

    func testTagSuggestionsDropAppliedTagsAndRestoreThemWhenTheTagGoesAway() {
        let viewModel = EntryEditViewModel(createIn: UUID(), knownTags: ["finance", "personal", "work"])

        XCTAssertEqual(viewModel.tagSuggestions, ["finance", "personal", "work"])

        // Still being typed, not yet a pill: excluded all the same, or the
        // strip would offer a tag the entry is about to carry.
        viewModel.pendingTagText = "work"
        XCTAssertEqual(viewModel.tagSuggestions, ["finance", "personal"])

        viewModel.commitPendingTag()
        viewModel.pendingTagText = "personal"
        XCTAssertEqual(viewModel.tagSuggestions, ["finance"])

        viewModel.pendingTagText = ""
        XCTAssertEqual(
            viewModel.tagSuggestions,
            ["finance", "personal"],
            "Clearing the field drops only the half-typed token; the committed pill stays applied"
        )
        XCTAssertEqual(viewModel.tags, ["work"])

        viewModel.removeTag("work")
        XCTAssertEqual(
            viewModel.tagSuggestions,
            ["finance", "personal", "work"],
            "Removing the pill puts every suggestion back — exclusions are re-read, never cached"
        )
    }

    func testTagSuggestionsExcludeTagsInheritedFromAncestorGroups() {
        let viewModel = EntryEditViewModel(
            createIn: UUID(),
            knownTags: ["billable", "team", "work"],
            inheritedTags: ["team", "billable"]
        )

        XCTAssertEqual(
            viewModel.tagSuggestions,
            ["work"],
            "A tag the entry already gets from its groups would be a no-op suggestion"
        )
    }

    func testTagSuggestionsKeepCaseVariantsAndTappingInsertsTheExactCasing() {
        let viewModel = EntryEditViewModel(createIn: UUID(), knownTags: ["Work", "work"])
        viewModel.pendingTagText = "work"

        XCTAssertEqual(viewModel.tagSuggestions, ["Work"], "Exact-string identity keeps case variants apart")

        viewModel.appendTagSuggestion("Work")

        XCTAssertEqual(
            viewModel.tags,
            ["work", "Work"],
            "Tapping commits the half-typed token first, so the pills follow the order the user acted"
        )
        XCTAssertEqual(viewModel.entryDraftPayload.tags, ["work", "Work"])
        XCTAssertTrue(viewModel.tagSuggestions.isEmpty)
    }

    func testTappingSuggestionsProducesTheSamePayloadAsTypingThem() {
        let tapped = EntryEditViewModel(createIn: UUID(), knownTags: ["finance", "New York"])
        tapped.pendingTagText = "personal"
        tapped.appendTagSuggestion("finance")
        tapped.appendTagSuggestion("New York")

        let typed = EntryEditViewModel(createIn: UUID())
        typed.pendingTagText = "personal, finance, New York"

        XCTAssertEqual(tapped.entryDraftPayload.tags, typed.entryDraftPayload.tags)
        XCTAssertEqual(tapped.entryDraftPayload.tags, ["personal", "finance", "New York"])

        let fromEmptyField = EntryEditViewModel(createIn: UUID(), knownTags: ["finance"])
        fromEmptyField.appendTagSuggestion("finance")

        XCTAssertEqual(fromEmptyField.tags, ["finance"], "The first tag lands as the first pill")
        XCTAssertTrue(fromEmptyField.pendingTagText.isEmpty)
    }

    func testAppendingATagTheEntryAlreadyCarriesIsANoOp() {
        let viewModel = EntryEditViewModel(createIn: UUID(), knownTags: ["work"])
        viewModel.pendingTagText = " work , personal "

        viewModel.appendTagSuggestion("work")

        XCTAssertEqual(
            viewModel.tags,
            ["work", "personal"],
            "A duplicate tap adds no second pill; the pending token still commits"
        )
        XCTAssertEqual(viewModel.entryDraftPayload.tags, ["work", "personal"])
    }

    func testTagSuggestionsAreEmptyWithoutAPoolOrOnceEveryKnownTagIsApplied() {
        let noTagsInDatabase = EntryEditViewModel(createIn: UUID())
        XCTAssertTrue(noTagsInDatabase.tagSuggestions.isEmpty, "A database with no tags has nothing to offer")

        let everythingApplied = EntryEditViewModel(
            createIn: UUID(),
            knownTags: ["finance", "work"],
            inheritedTags: ["finance"]
        )
        everythingApplied.pendingTagText = "work"

        XCTAssertTrue(
            everythingApplied.tagSuggestions.isEmpty,
            "Typed and inherited tags together can empty the strip, which is when the view renders nothing"
        )
    }

    func testTappingASuggestionMakesTheFormDirty() {
        let entry = KPEntry(title: "Tagged", tags: ["work"], hasTagsElement: true)
        let viewModel = EntryEditViewModel(
            editing: entry,
            sessionKey: sessionKey,
            knownTags: ["finance", "work"]
        )
        XCTAssertFalse(viewModel.isDirty)

        viewModel.appendTagSuggestion("finance")

        XCTAssertTrue(viewModel.isDirty, "Suggestions mutate the applied tags, which is what dirty tracking watches")
        XCTAssertTrue(viewModel.canSave)
    }

    // MARK: - Committing and removing tags

    func testCommittingSplitsTheFieldOnEverySeparator() {
        let viewModel = EntryEditViewModel(createIn: UUID())

        // Typing never commits on its own. Rewriting a focused field's text
        // races the keystrokes still in flight and drops them, so the field is
        // left alone until the user pauses at Return.
        viewModel.pendingTagText = "alpha,beta;gam"
        XCTAssertTrue(viewModel.tags.isEmpty)

        viewModel.commitPendingTag()

        XCTAssertEqual(viewModel.tags, ["alpha", "beta", "gam"], "Return commits the whole field, separators and all")
        XCTAssertEqual(viewModel.pendingTagText, "")
    }

    func testCommittingBlankOrDuplicateTextAddsNoPill() {
        let viewModel = EntryEditViewModel(createIn: UUID())
        viewModel.pendingTagText = "work"
        viewModel.commitPendingTag()

        viewModel.pendingTagText = "   "
        viewModel.commitPendingTag()
        XCTAssertEqual(viewModel.tags, ["work"], "Whitespace is not a tag")

        viewModel.pendingTagText = "work"
        viewModel.commitPendingTag()
        XCTAssertEqual(viewModel.tags, ["work"], "Re-committing a tag the entry carries adds no second pill")
        XCTAssertEqual(viewModel.pendingTagText, "", "The duplicate still leaves the field, so the UI does not stick")
    }

    func testAnUncommittedTokenStillReachesThePayloadAndDirtyTracking() {
        let entry = KPEntry(title: "Tagged", tags: ["work"], hasTagsElement: true)
        let viewModel = EntryEditViewModel(editing: entry, sessionKey: sessionKey)
        XCTAssertFalse(viewModel.isDirty)

        // Saving straight from a half-typed field must not silently drop it.
        viewModel.pendingTagText = "finance"

        XCTAssertTrue(viewModel.isDirty)
        XCTAssertEqual(viewModel.entryDraftPayload.tags, ["work", "finance"])
    }

    func testRemovingAPillDropsItFromThePayloadAndIgnoresUnknownTags() {
        let entry = KPEntry(title: "Tagged", tags: ["work", "finance"], hasTagsElement: true)
        let viewModel = EntryEditViewModel(editing: entry, sessionKey: sessionKey)

        viewModel.removeTag("never-applied")
        XCTAssertEqual(viewModel.tags, ["work", "finance"], "Removing a tag the entry lacks changes nothing")
        XCTAssertFalse(viewModel.isDirty)

        viewModel.removeTag("work")

        XCTAssertEqual(viewModel.tags, ["finance"])
        XCTAssertEqual(viewModel.entryDraftPayload.tags, ["finance"])
        XCTAssertTrue(viewModel.isDirty)
    }

    func testRemovingEveryPillClearsTheEntrysTags() {
        let entry = KPEntry(title: "Tagged", tags: ["work"], hasTagsElement: true)
        let viewModel = EntryEditViewModel(editing: entry, sessionKey: sessionKey)

        viewModel.removeTag("work")

        XCTAssertTrue(viewModel.tags.isEmpty)
        XCTAssertEqual(viewModel.entryDraftPayload.tags, [], "An emptied tag list is a real edit, not a no-op")
        XCTAssertTrue(viewModel.isDirty)
    }

    // MARK: - canSave

    func testCanSaveTruthTableAcrossCreateAndEditModes() throws {
        let createViewModel = EntryEditViewModel(createIn: UUID())
        XCTAssertFalse(createViewModel.isDirty)
        XCTAssertFalse(createViewModel.canSave, "A fresh create-mode form has nothing to save yet")
        createViewModel.title = "New Entry"
        XCTAssertTrue(createViewModel.isDirty)
        XCTAssertTrue(createViewModel.canSave, "Any change to a create-mode form makes it saveable")
        createViewModel.title = ""
        XCTAssertFalse(createViewModel.isDirty)
        XCTAssertFalse(createViewModel.canSave, "Reverting back to the original snapshot makes it unsaveable again")

        let entry = KPEntry(
            title: "Original",
            username: "alice",
            password: try EncryptedValue.encrypt("secret", using: sessionKey)
        )
        let editViewModel = EntryEditViewModel(editing: entry, sessionKey: sessionKey)
        XCTAssertFalse(editViewModel.isDirty)
        XCTAssertFalse(editViewModel.canSave, "An unmodified edit-mode form has nothing to save")
        editViewModel.username = "bob"
        XCTAssertTrue(editViewModel.isDirty)
        XCTAssertTrue(editViewModel.canSave, "Any change to an edit-mode form makes it saveable")
    }

    func testStoredPasswordStartsConcealedAndRequiresAuthenticationToReveal() throws {
        let entry = KPEntry(
            title: "Existing",
            password: try EncryptedValue.encrypt("stored-secret", using: sessionKey)
        )

        let viewModel = EntryEditViewModel(editing: entry, sessionKey: sessionKey)

        XCTAssertFalse(viewModel.isPasswordInitiallyVisible)
        XCTAssertTrue(viewModel.requiresAuthenticationToRevealPassword)
    }

    func testNewPasswordStartsVisibleWithoutRevealAuthentication() {
        let viewModel = EntryEditViewModel(createIn: UUID())

        XCTAssertTrue(viewModel.isPasswordInitiallyVisible)
        XCTAssertFalse(viewModel.requiresAuthenticationToRevealPassword)
    }

    // MARK: - Additional URLs

    func testAddedURLIsSavedAsAnUnprotectedKP2AURLField() {
        let viewModel = EntryEditViewModel(createIn: UUID())
        viewModel.title = "Two Sites"
        viewModel.url = "https://first.example"

        viewModel.addAdditionalURL()
        viewModel.additionalURLs[0].value = "https://second.example"
        viewModel.addAdditionalURL()
        viewModel.additionalURLs[1].value = "https://third.example"

        XCTAssertTrue(viewModel.canSave)
        let payload = viewModel.entryDraftPayload
        XCTAssertEqual(payload.url, "https://first.example")
        XCTAssertEqual(
            payload.customFields,
            ["KP2A_URL_1": "https://second.example", "KP2A_URL_2": "https://third.example"]
        )
        XCTAssertEqual(payload.protectedCustomFieldKeys, [])
        XCTAssertTrue(viewModel.customFields.isEmpty, "A URL row is not also a custom-field row")
    }

    func testEditingEntrySeedsAdditionalURLsInDetailOrderAndKeepsThemOutOfCustomFields() {
        let entry = KPEntry(
            title: "Sites",
            url: "https://first.example",
            customFields: [
                "KP2A_URL_2": "https://third.example",
                "KP2A_URL_1": "https://second.example",
                "Region": "EU",
            ]
        )
        let viewModel = EntryEditViewModel(editing: entry, sessionKey: sessionKey)

        XCTAssertEqual(viewModel.additionalURLs.map(\.value), ["https://second.example", "https://third.example"])
        XCTAssertEqual(viewModel.customFields.map(\.key), ["Region"])
        XCTAssertEqual(EntryEditViewModel.customFieldsOutsideURLRows(of: entry), ["Region": "EU"])
        XCTAssertFalse(viewModel.isDirty)
        XCTAssertEqual(viewModel.entryDraftPayload.customFields, entry.customFields)
    }

    func testAnAdditionalURLLeftEmptyIsNotAnEditAndIsNotWritten() {
        let entry = KPEntry(title: "Sites", customFields: ["KP2A_URL_1": "https://second.example"])
        let viewModel = EntryEditViewModel(editing: entry, sessionKey: sessionKey)

        viewModel.addAdditionalURL()

        XCTAssertEqual(viewModel.additionalURLs.count, 2)
        XCTAssertFalse(viewModel.isDirty)
        XCTAssertFalse(viewModel.canSave)
        XCTAssertEqual(viewModel.entryDraftPayload.customFields, ["KP2A_URL_1": "https://second.example"])
    }

    func testEditingAnAdditionalURLKeepsItsFieldName() {
        let entry = KPEntry(
            title: "Sites",
            customFields: ["KP2A_URL_1": "https://second.example", "KP2A_URL_7": "https://eighth.example"]
        )
        let viewModel = EntryEditViewModel(editing: entry, sessionKey: sessionKey)

        viewModel.additionalURLs[1].value = "https://changed.example"

        XCTAssertTrue(viewModel.canSave)
        XCTAssertEqual(
            viewModel.entryDraftPayload.customFields,
            ["KP2A_URL_1": "https://second.example", "KP2A_URL_7": "https://changed.example"]
        )
    }

    func testAnUnnumberedAdditionalURLIsAURLRowAndKeepsItsFieldName() {
        let entry = KPEntry(title: "Sites", customFields: ["KP2A_URL": "https://second.example"])
        let viewModel = EntryEditViewModel(editing: entry, sessionKey: sessionKey)

        XCTAssertEqual(viewModel.additionalURLs.map(\.key), ["KP2A_URL"])
        XCTAssertTrue(viewModel.customFields.isEmpty)
        XCTAssertFalse(viewModel.isDirty)
        XCTAssertEqual(viewModel.entryDraftPayload.customFields, entry.customFields)

        viewModel.additionalURLs[0].value = "https://changed.example"
        viewModel.addAdditionalURL()
        viewModel.additionalURLs[1].value = "https://third.example"
        XCTAssertEqual(
            viewModel.entryDraftPayload.customFields,
            ["KP2A_URL": "https://changed.example", "KP2A_URL_1": "https://third.example"]
        )
    }

    func testRemovingOrClearingAnAdditionalURLDropsOnlyItsField() {
        let entry = KPEntry(
            title: "Sites",
            customFields: [
                "KP2A_URL_1": "https://second.example",
                "KP2A_URL_2": "https://third.example",
                "KP2A_URL_3": "https://fourth.example",
            ]
        )
        let viewModel = EntryEditViewModel(editing: entry, sessionKey: sessionKey)

        viewModel.removeAdditionalURL(id: viewModel.additionalURLs[0].id)
        XCTAssertTrue(viewModel.canSave)
        XCTAssertEqual(
            viewModel.entryDraftPayload.customFields,
            ["KP2A_URL_2": "https://third.example", "KP2A_URL_3": "https://fourth.example"]
        )

        viewModel.additionalURLs[0].value = ""
        XCTAssertEqual(viewModel.entryDraftPayload.customFields, ["KP2A_URL_3": "https://fourth.example"])

        viewModel.removeAdditionalURL(id: UUID())
        XCTAssertEqual(viewModel.additionalURLs.count, 2)
    }

    func testAddedURLTakesTheFirstFieldNameNothingElseUses() throws {
        let entry = KPEntry(
            title: "Sites",
            customFields: [
                "KP2A_URL_1": "https://second.example",
                "KP2A_URL_2": "",
                "KP2A_URL_3": "https://concealed.example",
            ],
            protectedStringKeys: ["KP2A_URL_3"]
        )
        let viewModel = EntryEditViewModel(editing: entry, sessionKey: sessionKey)

        // An empty field and a protected one are left to the Custom Fields
        // section: neither is dropped or revealed by opening the editor.
        XCTAssertEqual(viewModel.additionalURLs.map(\.key), ["KP2A_URL_1"])
        XCTAssertEqual(viewModel.customFields.map(\.key), ["KP2A_URL_2", "KP2A_URL_3"])
        XCTAssertEqual(viewModel.customFields.map(\.isProtected), [false, true])
        XCTAssertEqual(
            EntryEditViewModel.customFieldsOutsideURLRows(of: entry),
            ["KP2A_URL_2": "", "KP2A_URL_3": "https://concealed.example"]
        )

        viewModel.addAdditionalURL()
        XCTAssertEqual(viewModel.additionalURLs.last?.key, "KP2A_URL_4")

        // The protected name stays off limits once its field is removed:
        // the saved entry would still protect whatever is written under it.
        let concealed = try XCTUnwrap(viewModel.customFields.first { $0.key == "KP2A_URL_3" })
        viewModel.removeCustomField(id: concealed.id)
        viewModel.addAdditionalURL()
        XCTAssertEqual(viewModel.additionalURLs.last?.key, "KP2A_URL_5")

        viewModel.additionalURLs[1].value = "https://fifth.example"
        XCTAssertEqual(
            viewModel.entryDraftPayload.customFields,
            ["KP2A_URL_1": "https://second.example", "KP2A_URL_2": "", "KP2A_URL_4": "https://fifth.example"]
        )
    }

    func testACustomFieldNamedLikeAWrittenAdditionalURLBlocksSaving() {
        let entry = KPEntry(title: "Sites", customFields: ["KP2A_URL_1": "https://second.example"])
        let viewModel = EntryEditViewModel(editing: entry, sessionKey: sessionKey)
        viewModel.addCustomField()
        viewModel.customFields[0].key = "KP2A_URL_1"
        viewModel.customFields[0].value = "https://other.example"

        XCTAssertNotNil(viewModel.customFieldValidationMessage(for: viewModel.customFields[0]))
        XCTAssertFalse(viewModel.canSave, "Saving would write one of the two values over the other")

        viewModel.additionalURLs[0].value = ""
        XCTAssertNil(viewModel.customFieldValidationMessage(for: viewModel.customFields[0]))
        XCTAssertTrue(viewModel.canSave)
        XCTAssertEqual(viewModel.entryDraftPayload.customFields, ["KP2A_URL_1": "https://other.example"])
    }

    func testDuplicatingEntryCarriesItsAdditionalURLs() {
        let entry = KPEntry(
            title: "Sites",
            url: "https://first.example",
            customFields: ["KP2A_URL_1": "https://second.example"]
        )

        let viewModel = EntryEditViewModel(duplicating: entry, sessionKey: sessionKey, into: UUID())

        XCTAssertEqual(viewModel.additionalURLs.map(\.value), ["https://second.example"])
        XCTAssertTrue(viewModel.canSave)
        XCTAssertEqual(viewModel.entryDraftPayload.customFields, ["KP2A_URL_1": "https://second.example"])
    }

    // MARK: - Custom fields

    func testAddCustomFieldAppendsABlankFieldAndRemoveCustomFieldDeletesByID() {
        let viewModel = EntryEditViewModel(createIn: UUID())
        XCTAssertTrue(viewModel.customFields.isEmpty)

        viewModel.addCustomField()
        XCTAssertEqual(viewModel.customFields.count, 1)
        let firstAdded = try! XCTUnwrap(viewModel.customFields.first)
        XCTAssertEqual(firstAdded.key, "")
        XCTAssertEqual(firstAdded.value, "")

        viewModel.addCustomField()
        XCTAssertEqual(viewModel.customFields.count, 2)

        viewModel.removeCustomField(id: firstAdded.id)
        XCTAssertEqual(viewModel.customFields.count, 1)
        XCTAssertFalse(viewModel.customFields.contains(where: { $0.id == firstAdded.id }))
    }

    func testRemoveCustomFieldWithUnknownIDIsANoOp() {
        let viewModel = EntryEditViewModel(createIn: UUID())
        viewModel.addCustomField()
        XCTAssertEqual(viewModel.customFields.count, 1)

        viewModel.removeCustomField(id: UUID())

        XCTAssertEqual(viewModel.customFields.count, 1)
    }

    func testEditingEntrySeedsEachCustomFieldsProtectionAndItFollowsARename() throws {
        let entry = KPEntry(
            title: "Bank",
            customFields: ["PIN": "1234", "Branch": "Main Street"],
            protectedStringKeys: ["PIN"]
        )
        let viewModel = EntryEditViewModel(editing: entry, sessionKey: sessionKey)

        XCTAssertEqual(viewModel.customFields.map(\.key), ["Branch", "PIN"])
        XCTAssertEqual(viewModel.customFields.map(\.isProtected), [false, true])

        let pinIndex = try XCTUnwrap(viewModel.customFields.firstIndex { $0.key == "PIN" })
        viewModel.customFields[pinIndex].key = "Card PIN"

        XCTAssertEqual(viewModel.entryDraftPayload.customFields, ["Branch": "Main Street", "Card PIN": "1234"])
        XCTAssertEqual(viewModel.entryDraftPayload.protectedCustomFieldKeys, ["Card PIN"])
    }

    func testProtectionToggleTracksDirtyStateAndPreservesHiddenMetadata() throws {
        let key = PasskeyCredential.credentialIDKey
        let entry = KPEntry(title: "Entry", customFields: ["PIN": "1234", key: "credential"],
                            protectedStringKeys: [key])
        let form = EntryEditViewModel(editing: entry, sessionKey: sessionKey)
        XCTAssertFalse(form.isDirty)
        form.customFields[0].isProtected = true
        XCTAssertTrue(form.isDirty)
        XCTAssertTrue(form.canSave)
        XCTAssertEqual(form.entryDraftPayload.protectedCustomFieldKeys, ["PIN", key])
        form.customFields[0].key = "Card PIN"
        XCTAssertEqual(form.entryDraftPayload.protectedCustomFieldKeys, ["Card PIN", key])
        form.customFields[0].isProtected = false
        XCTAssertEqual(form.entryDraftPayload.protectedCustomFieldKeys, [key])
        form.customFields[0].key = "PIN"
        XCTAssertFalse(form.isDirty)
        XCTAssertFalse(form.canSave)
        XCTAssertEqual(entry.protectedStringKeys, [key], "Cancelling leaves the source untouched")
    }

    func testAddedCustomFieldIsUnprotectedAndSavable() {
        let viewModel = EntryEditViewModel(createIn: UUID())
        viewModel.addCustomField()
        viewModel.customFields[0].key = "Licence Key"
        viewModel.customFields[0].value = "ABCD-1234"

        XCTAssertTrue(viewModel.canSave)
        XCTAssertEqual(viewModel.entryDraftPayload.customFields, ["Licence Key": "ABCD-1234"])
        XCTAssertEqual(viewModel.entryDraftPayload.protectedCustomFieldKeys, [])
    }

    func testRemovingAProtectedFieldDropsItAndItsProtectionFromThePayload() {
        let entry = KPEntry(
            title: "Bank",
            customFields: ["PIN": "1234", "Branch": "Main Street"],
            protectedStringKeys: ["PIN"]
        )
        let viewModel = EntryEditViewModel(editing: entry, sessionKey: sessionKey)
        let pin = viewModel.customFields.first { $0.key == "PIN" }

        viewModel.removeCustomField(id: pin?.id ?? UUID())

        XCTAssertTrue(viewModel.canSave)
        XCTAssertEqual(viewModel.entryDraftPayload.customFields, ["Branch": "Main Street"])
        XCTAssertEqual(viewModel.entryDraftPayload.protectedCustomFieldKeys, [])
    }

    func testACompletelyBlankCustomFieldIsNotAnErrorAndIsNotWritten() {
        let viewModel = EntryEditViewModel(createIn: UUID())
        viewModel.title = "Entry"
        viewModel.addCustomField()

        XCTAssertNil(viewModel.customFieldValidationMessage(for: viewModel.customFields[0]))
        XCTAssertTrue(viewModel.canSave)
        XCTAssertEqual(viewModel.entryDraftPayload.customFields, [:])
    }

    func testACustomFieldValueWithoutANameBlocksSaving() {
        let viewModel = EntryEditViewModel(createIn: UUID())
        viewModel.title = "Entry"
        viewModel.addCustomField()
        viewModel.customFields[0].value = "orphaned value"

        XCTAssertNotNil(viewModel.customFieldValidationMessage(for: viewModel.customFields[0]))
        XCTAssertFalse(viewModel.canSave, "Saving would silently drop the value")

        viewModel.customFields[0].key = "Note"
        XCTAssertTrue(viewModel.canSave)
    }

    func testDuplicateCustomFieldNamesFlagEveryRowAndBlockSaving() {
        let entry = KPEntry(title: "Entry", customFields: ["Region": "EU"])
        let viewModel = EntryEditViewModel(editing: entry, sessionKey: sessionKey)
        viewModel.addCustomField()
        viewModel.customFields[1].key = " Region "
        viewModel.customFields[1].value = "US"

        XCTAssertNotNil(viewModel.customFieldValidationMessage(for: viewModel.customFields[0]))
        XCTAssertNotNil(viewModel.customFieldValidationMessage(for: viewModel.customFields[1]))
        XCTAssertFalse(viewModel.canSave)

        viewModel.customFields[1].key = "Backup Region"
        XCTAssertTrue(viewModel.customFields.allSatisfy { viewModel.customFieldValidationMessage(for: $0) == nil })
        XCTAssertTrue(viewModel.canSave)
    }

    func testCustomFieldNamesKeeForgeWritesItselfAreRefusedAndNeverReachThePayload() {
        let reservedKeys = [
            "Title", "UserName", "Password", "URL", "Notes", "otp",
            "TimeOtp-Secret-Base32", "TOTP Seed", "TOTP Settings",
            PasskeyCredential.credentialIDKey, PasskeyCredential.privateKeyPEMKey,
        ]
        for key in reservedKeys {
            let viewModel = EntryEditViewModel(createIn: UUID())
            viewModel.title = "Entry"
            viewModel.addCustomField()
            viewModel.customFields[0].key = key
            viewModel.customFields[0].value = "value"

            XCTAssertNotNil(viewModel.customFieldValidationMessage(for: viewModel.customFields[0]), key)
            XCTAssertFalse(viewModel.canSave, key)
            XCTAssertNil(viewModel.entryDraftPayload.customFields[key], key)
        }
    }

    func testANewFieldCannotTakeTheNameOfTheEntrysLegacyKeeOTPField() throws {
        // Shaped like a parsed entry: the parser strips the KeeOTP source
        // field out of customFields and keeps it on the TOTP config alone.
        let source = KeeOTPSource(fieldName: "OTP", rawQuery: "key=JBSWY3DPEHPK3PXP")
        let entry = KPEntry(
            title: "Legacy",
            totpConfig: TOTPConfig(
                secret: try EncryptedValue.encrypt("JBSWY3DPEHPK3PXP", using: sessionKey),
                keeOTPSource: source
            )
        )
        let viewModel = EntryEditViewModel(editing: entry, sessionKey: sessionKey)

        viewModel.addCustomField()
        viewModel.customFields[0].key = "OTP"
        viewModel.customFields[0].value = "overwritten"

        XCTAssertNotNil(viewModel.customFieldValidationMessage(for: viewModel.customFields[0]))
        XCTAssertFalse(viewModel.canSave)
        XCTAssertNil(viewModel.entryDraftPayload.customFields["OTP"])
        XCTAssertEqual(viewModel.entryDraftPayload.totpConfig?.keeOTPSource, source)
    }

    func testAnUntouchedAddedRowIsNotAnEditButTypingInOneIs() {
        let entry = KPEntry(title: "Entry", customFields: ["A": "1"])
        let viewModel = EntryEditViewModel(editing: entry, sessionKey: sessionKey)
        XCTAssertFalse(viewModel.isDirty)

        viewModel.addCustomField()

        // Otherwise Cancel would ask to discard nothing, and Save would append
        // a history version identical to the entry it replaces.
        XCTAssertFalse(viewModel.isDirty)
        XCTAssertFalse(viewModel.canSave)

        viewModel.customFields[1].key = "B"
        XCTAssertTrue(viewModel.isDirty)

        viewModel.customFields[1].key = ""
        XCTAssertFalse(viewModel.isDirty, "Emptying the row again puts the form back where it started")
    }

    func testARowNamedOnlyWithSpacesWritesNothingAndIsNotAnEdit() {
        let entry = KPEntry(title: "Entry", customFields: ["A": "1"])
        let viewModel = EntryEditViewModel(editing: entry, sessionKey: sessionKey)
        viewModel.addCustomField()
        viewModel.customFields[1].key = "  "

        XCTAssertEqual(viewModel.entryDraftPayload.customFields, ["A": "1"])
        XCTAssertFalse(viewModel.isDirty)
        XCTAssertFalse(viewModel.canSave)
    }

    func testProtectionFollowsTheFieldRatherThanAReusedName() throws {
        let entry = KPEntry(
            title: "Bank",
            customFields: ["PIN": "1234", "Branch": "Main Street"],
            protectedStringKeys: ["PIN"]
        )
        let viewModel = EntryEditViewModel(editing: entry, sessionKey: sessionKey)
        let pinIndex = try XCTUnwrap(viewModel.customFields.firstIndex { $0.key == "PIN" })
        viewModel.customFields[pinIndex].key = "Card PIN"
        viewModel.addCustomField()
        viewModel.customFields[2].key = "PIN"
        viewModel.customFields[2].value = "not a secret"
        viewModel.addCustomField()
        viewModel.customFields[3].key = "Region"

        XCTAssertEqual(
            viewModel.customFields.map(\.isProtected),
            [false, true, false, false],
            "Branch, Card PIN, the reused PIN, Region"
        )
        XCTAssertEqual(viewModel.entryDraftPayload.protectedCustomFieldKeys, ["Card PIN"])
    }

    func testANewEntryInheritsNoProtectionByName() {
        let viewModel = EntryEditViewModel(createIn: UUID())
        viewModel.addCustomField()
        viewModel.customFields[0].key = "PIN"

        XCTAssertFalse(viewModel.customFields[0].isProtected)
    }

    func testTheLockPromptSaysWhatBlocksSaving() {
        let entry = KPEntry(title: "Entry", customFields: ["Region": "EU"])
        let viewModel = EntryEditViewModel(editing: entry, sessionKey: sessionKey)
        let unsaved = String(localized: "Your entry changes haven't been saved to this database yet.")
        viewModel.customFields[0].value = "US"

        XCTAssertNil(viewModel.saveBlockedMessage)
        XCTAssertEqual(viewModel.saveBeforeLockMessage, unsaved)

        viewModel.addCustomField()
        viewModel.customFields[1].key = "Region"
        let reason = viewModel.customFieldValidationMessage(for: viewModel.customFields[1])

        XCTAssertNotNil(reason)
        XCTAssertEqual(viewModel.saveBlockedMessage, reason)
        XCTAssertFalse(viewModel.canSave)
        XCTAssertTrue(viewModel.saveBeforeLockMessage.hasPrefix(unsaved))
        XCTAssertTrue(viewModel.saveBeforeLockMessage.contains(reason ?? "-"))
    }

    func testTheLockPromptNamesAnUnsupportedTOTPDigitCount() throws {
        let entry = KPEntry(
            title: "Legacy",
            totpConfig: TOTPConfig(
                secret: try EncryptedValue.encrypt("JBSWY3DPEHPK3PXP", using: sessionKey),
                keeOTPSource: KeeOTPSource(fieldName: "OTP", rawQuery: "key=JBSWY3DPEHPK3PXP")
            )
        )
        let viewModel = EntryEditViewModel(editing: entry, sessionKey: sessionKey)
        viewModel.totpDigits = 7

        let reason = try XCTUnwrap(viewModel.unsupportedTOTPDigitsMessage)
        XCTAssertEqual(reason, String(localized: "This entry stores its code in the legacy KeeOTP format, which only supports 6- or 8-digit codes."))
        XCTAssertEqual(viewModel.saveBlockedMessage, reason)
        XCTAssertTrue(viewModel.saveBeforeLockMessage.contains(reason))
    }

    func testOrdinaryTOTPDigitValidationMatchesTheSupportedChoices() {
        let viewModel = EntryEditViewModel(createIn: UUID())
        viewModel.title = "Code"
        viewModel.totpSecret = "JBSWY3DPEHPK3PXP"

        XCTAssertEqual(viewModel.supportedTOTPDigits, [6, 7, 8])
        for digits in 1...9 {
            viewModel.totpDigits = digits
            if [6, 7, 8].contains(digits) {
                XCTAssertNil(viewModel.unsupportedTOTPDigitsMessage, "digits=\(digits)")
                XCTAssertTrue(viewModel.canSave, "digits=\(digits)")
            } else {
                XCTAssertEqual(
                    viewModel.unsupportedTOTPDigitsMessage,
                    String(localized: "KeeForge supports 6-, 7-, or 8-digit verification codes."),
                    "digits=\(digits)"
                )
                XCTAssertFalse(viewModel.canSave, "digits=\(digits)")
            }
        }
    }

    func testNineDigitSetupLinkExplainsTheSupportedCodesAndBlocksSaveUntilCorrected() throws {
        let viewModel = EntryEditViewModel(createIn: UUID())
        viewModel.title = "Code"

        XCTAssertNil(viewModel.applySetupLink(
            "otpauth://totp/Example:x?secret=JBSWY3DPEHPK3PXP&digits=9"
        ))

        let reason = try XCTUnwrap(viewModel.unsupportedTOTPDigitsMessage)
        XCTAssertEqual(reason, String(localized: "KeeForge supports 6-, 7-, or 8-digit verification codes."))
        XCTAssertEqual(viewModel.totpDigits, 9)
        XCTAssertEqual(viewModel.saveBlockedMessage, reason)
        XCTAssertTrue(viewModel.saveBeforeLockMessage.contains(reason))
        XCTAssertFalse(viewModel.canSave)
        XCTAssertNil(viewModel.totpPreview)

        viewModel.totpDigits = 8

        XCTAssertNil(viewModel.unsupportedTOTPDigitsMessage)
        XCTAssertTrue(viewModel.canSave)
        XCTAssertNotNil(viewModel.totpPreview)
        XCTAssertEqual(viewModel.entryDraftPayload.totpConfig?.digits, 8)
        XCTAssertNil(viewModel.entryDraftPayload.totpConfig?.otpauthURI)
    }

    func testSetupInputTakesALinkAndKeepsItForVerbatimStorage() {
        let viewModel = EntryEditViewModel(createIn: UUID())
        viewModel.title = "Code"
        let link = "otpauth://totp/Example:alice?secret=JBSWY3DPEHPK3PXP&digits=8&period=60&algorithm=SHA256"

        XCTAssertNil(viewModel.applySetupInput("  \(link)\n"))

        XCTAssertEqual(viewModel.totpSecret, "JBSWY3DPEHPK3PXP")
        XCTAssertEqual(viewModel.totpDigits, 8)
        XCTAssertEqual(viewModel.totpPeriod, 60)
        XCTAssertEqual(viewModel.totpAlgorithm, .sha256)
        XCTAssertNotNil(viewModel.totpPreview)
        XCTAssertEqual(viewModel.entryDraftPayload.totpConfig?.otpauthURI, link)
    }

    /// The Mac editor's Set Up Verification Code sheet goes through `applySetupInput`.
    func testSetupInputLinkFillsAnEmptyTitleAndUsernameButAKeyDoesNot() {
        let keyOnly = EntryEditViewModel(createIn: UUID())
        XCTAssertNil(keyOnly.applySetupInput("JBSWY3DPEHPK3PXP"))
        XCTAssertEqual(keyOnly.title, "")
        XCTAssertEqual(keyOnly.username, "")

        let viewModel = EntryEditViewModel(createIn: UUID())
        XCTAssertNil(viewModel.applySetupInput(" otpauth://totp/GitHub:alice?secret=JBSWY3DPEHPK3PXP&issuer=GitHub\n"))
        XCTAssertEqual(viewModel.title, "GitHub")
        XCTAssertEqual(viewModel.username, "alice")
    }

    func testSetupInputTakesTextWithoutASchemeAsAKeyInCanonicalForm() {
        let viewModel = EntryEditViewModel(createIn: UUID())
        viewModel.title = "Code"
        XCTAssertNil(viewModel.applySetupLink("otpauth://totp/Example:x?secret=GEZDGNBVGY3TQOJQ"))

        XCTAssertNil(viewModel.applySetupInput(" jbsw y3dp ehpk 3pxp "))

        XCTAssertEqual(viewModel.totpSecret, "JBSWY3DPEHPK3PXP")
        XCTAssertNotNil(viewModel.totpPreview)
        XCTAssertNil(viewModel.entryDraftPayload.totpConfig?.otpauthURI, "A key replaces the link entered before it")
        XCTAssertEqual(viewModel.entryDraftPayload.totpConfig?.secret, "JBSWY3DPEHPK3PXP")

        XCTAssertNil(viewModel.applySetupInput("JBSWY3DPEHPK3PXP===="))
        XCTAssertEqual(viewModel.totpSecret, "JBSWY3DPEHPK3PXP", "Padding is dropped")
    }

    func testAnInvalidSetupKeyIsKeptAsTypedSoThePreviewReportsIt() {
        let viewModel = EntryEditViewModel(createIn: UUID())
        viewModel.title = "Code"

        XCTAssertNil(viewModel.applySetupInput("not a key 1!"))

        XCTAssertEqual(viewModel.totpSecret, "notakey1!")
        XCTAssertTrue(viewModel.hasTOTPSecret)
        XCTAssertNil(viewModel.totpPreview, "The row asks for a valid secret key")
    }

    func testAnInvalidSetupLinkReturnsItsReasonAndLeavesTheFormAlone() {
        let viewModel = EntryEditViewModel(createIn: UUID())
        viewModel.title = "Code"
        XCTAssertNil(viewModel.applySetupInput("JBSWY3DPEHPK3PXP"))

        let cases: [(String, OTPAuthURIError, String)] = [
            ("https://example.com/setup", .notAnOTPAuthURI, "This isn't an otpauth:// setup link."),
            ("otpauth://hotp/Example:x?secret=GEZDGNBVGY3TQOJQ&counter=1", .unsupportedType,
             "This setup link uses an unsupported code type. Only time-based (TOTP) codes are supported."),
            ("otpauth://totp/Example:x?secret=1", .missingOrInvalidSecret, "This setup link doesn't contain a valid secret."),
            ("otpauth://totp/Example:x?secret=GEZDGNBVGY3TQOJQ&period=0", .invalidParameter,
             "This setup link contains an invalid parameter."),
        ]
        for (text, error, message) in cases {
            XCTAssertEqual(viewModel.applySetupInput(text), error, text)
            XCTAssertEqual(EntryEditViewModel.setupLinkMessage(for: error), String(localized: String.LocalizationValue(message)))
            XCTAssertEqual(viewModel.totpSecret, "JBSWY3DPEHPK3PXP", text)
            XCTAssertEqual(viewModel.totpPeriod, 30, text)
        }

        XCTAssertNil(viewModel.applySetupInput("   "), "Blank text changes nothing")
        XCTAssertEqual(viewModel.totpSecret, "JBSWY3DPEHPK3PXP")
    }

    func testASetupLinkWithAnUnsupportedDigitCountIsFlaggedOnAKeeOTPEntry() throws {
        let entry = KPEntry(
            title: "Legacy",
            totpConfig: TOTPConfig(
                secret: try EncryptedValue.encrypt("JBSWY3DPEHPK3PXP", using: sessionKey),
                keeOTPSource: KeeOTPSource(fieldName: "OTP", rawQuery: "key=JBSWY3DPEHPK3PXP")
            )
        )
        let viewModel = EntryEditViewModel(editing: entry, sessionKey: sessionKey)

        XCTAssertNil(viewModel.applySetupInput("otpauth://totp/Example:x?secret=GEZDGNBVGY3TQOJQ&digits=7"))

        XCTAssertEqual(viewModel.supportedTOTPDigits, [6, 8])
        XCTAssertEqual(viewModel.unsupportedTOTPDigitsMessage, String(localized: "This entry stores its code in the legacy KeeOTP format, which only supports 6- or 8-digit codes."))
        XCTAssertNil(viewModel.entryDraftPayload.totpConfig?.otpauthURI, "A KeeOTP entry keeps its legacy query")
        XCTAssertFalse(viewModel.canSave)
    }

    func testANewFieldCannotTakeANameTheParserReadsAsKeeOTP() {
        for key in ["OTP", "Otp"] {
            let viewModel = EntryEditViewModel(editing: KPEntry(title: "Codes"), sessionKey: sessionKey)
            viewModel.addCustomField()
            viewModel.customFields[0].key = key
            viewModel.customFields[0].value = "key=JBSWY3DPEHPK3PXP"

            XCTAssertNotNil(viewModel.customFieldValidationMessage(for: viewModel.customFields[0]), key)
            XCTAssertFalse(viewModel.canSave, key)
            XCTAssertNil(viewModel.entryDraftPayload.customFields[key], key)
        }
    }

    func testAnOTPFieldTheEntryAlreadyHasStaysEditable() {
        let entry = KPEntry(title: "Codes", customFields: ["OTP": "backup codes: 1111 2222"])
        let viewModel = EntryEditViewModel(editing: entry, sessionKey: sessionKey)
        viewModel.customFields[0].value = "backup codes: 3333 4444"

        XCTAssertNil(viewModel.customFieldValidationMessage(for: viewModel.customFields[0]))
        XCTAssertTrue(viewModel.canSave)
        XCTAssertEqual(viewModel.entryDraftPayload.customFields["OTP"], "backup codes: 3333 4444")
    }

    // MARK: - customFieldAccessibilityIdentifier

    func testCustomFieldAccessibilityIdentifierNormalizesKeyOrFallsBackToIndex() {
        let viewModel = EntryEditViewModel(createIn: UUID())
        let namedField = EntryEditViewModel.CustomField(key: " Support PIN/Code ", value: "1234")
        let blankField = EntryEditViewModel.CustomField(key: "   ", value: "ignored")

        XCTAssertEqual(
            viewModel.customFieldAccessibilityIdentifier(for: namedField, fallbackIndex: 3),
            "entry-edit.custom-field.row.support-pin-code",
            "The key is trimmed, lowercased, and has spaces/slashes normalized to hyphens"
        )
        XCTAssertEqual(
            viewModel.customFieldAccessibilityIdentifier(for: blankField, fallbackIndex: 3),
            "entry-edit.custom-field.row.3",
            "A whitespace-only key falls back to the positional index"
        )
    }

    // MARK: - TOTP secret canonicalization (Base32.encode / Base32.canonicalSecret)
    //
    // The helpers live on TOTPGenerator, but the KeeOTP revert-vs-rewrite
    // policy is this view model's, so it is exercised through
    // `entryDraftPayload`'s TOTP normalization, using entries that carry a
    // legacy `keeOTPSource` and TOTPGenerator's public base32Decode as an
    // independent ground truth for the round trip.

    func testTOTPSecretUpdateWithValidBase32AndKeeOTPSourceRewritesTheLegacyQueryCanonically() throws {
        let keeOTPSource = KeeOTPSource(fieldName: "otp", rawQuery: "key=GEZDGNBVGY3TQOJQ&step=30&size=6")
        let entry = KPEntry(
            title: "Legacy TOTP",
            totpConfig: TOTPConfig(
                secret: try EncryptedValue.encrypt("GEZDGNBVGY3TQOJQ", using: sessionKey),
                keeOTPSource: keeOTPSource,
                period: 30,
                digits: 6,
                algorithm: .sha1
            )
        )
        let viewModel = EntryEditViewModel(editing: entry, sessionKey: sessionKey)
        // Lowercase, RFC 4648-valid input; Base32.canonicalSecret uppercases it
        // before round-tripping through Base32.decode/encode.
        viewModel.totpSecret = "jbswy3dpehpk3pxp"

        let payload = viewModel.entryDraftPayload

        // The plain `secret` field preserves exactly what the user typed...
        XCTAssertEqual(payload.totpConfig?.secret, "jbswy3dpehpk3pxp")
        // ...while the rewritten legacy otp query embeds the canonical
        // uppercase form. Both decode to the same bytes via the public
        // decoder either way, since Base32.decode is
        // case-insensitive, so this asymmetry is cosmetic, not functional.
        let rewrittenQuery = try XCTUnwrap(payload.totpConfig?.keeOTPSource?.rawQuery)
        XCTAssertTrue(rewrittenQuery.contains("key=JBSWY3DPEHPK3PXP"))
        XCTAssertEqual(
            Base32.decode("jbswy3dpehpk3pxp"),
            Base32.decode("JBSWY3DPEHPK3PXP"),
            "Sanity check: the two secret representations must decode identically"
        )
    }

    func testTOTPSecretUpdateWithInvalidCharactersAndKeeOTPSourceRevertsEntirelyToTheOriginalSnapshot() throws {
        let keeOTPSource = KeeOTPSource(fieldName: "otp", rawQuery: "key=GEZDGNBVGY3TQOJQ&step=30&size=6")
        let entry = KPEntry(
            title: "Legacy TOTP",
            totpConfig: TOTPConfig(
                secret: try EncryptedValue.encrypt("GEZDGNBVGY3TQOJQ", using: sessionKey),
                keeOTPSource: keeOTPSource,
                period: 30,
                digits: 6,
                algorithm: .sha1
            )
        )
        let viewModel = EntryEditViewModel(editing: entry, sessionKey: sessionKey)
        // '1' is not a valid base32 character (only 2-7 and A-Z), so
        // Base32.canonicalSecret must reject this outright.
        viewModel.totpSecret = "1NVALID1"
        // Also attempt a settings change alongside the bad secret; the revert
        // branch must discard both, not just the secret.
        viewModel.totpPeriod = 60

        let payload = viewModel.entryDraftPayload

        XCTAssertEqual(payload.totpConfig?.secret, "GEZDGNBVGY3TQOJQ")
        XCTAssertEqual(payload.totpConfig?.period, 30)
        XCTAssertEqual(payload.totpConfig?.keeOTPSource, keeOTPSource)
    }

    func testTOTPSecretUpdateWithRFC4648PaddingAndKeeOTPSourceIsRejectedAsNonCanonical() throws {
        let keeOTPSource = KeeOTPSource(fieldName: "otp", rawQuery: "key=GEZDGNBVGY3TQOJQ&step=30&size=6")
        let entry = KPEntry(
            title: "Legacy TOTP",
            totpConfig: TOTPConfig(
                secret: try EncryptedValue.encrypt("GEZDGNBVGY3TQOJQ", using: sessionKey),
                keeOTPSource: keeOTPSource,
                period: 30,
                digits: 6,
                algorithm: .sha1
            )
        )
        let viewModel = EntryEditViewModel(editing: entry, sessionKey: sessionKey)
        // "MFRGG===" is a textbook RFC 4648 padded encoding, and differs from
        // the original secret so this counts as a real change. TOTPGenerator's
        // decoder tolerates '=' (it just skips it), but Base32.canonicalSecret
        // requires every character to be in the unpadded A-Z/2-7 alphabet, so
        // this must fail the character-range check and trigger the same
        // whole-snapshot revert as any other invalid secret.
        viewModel.totpSecret = "MFRGG==="

        let payload = viewModel.entryDraftPayload

        XCTAssertEqual(payload.totpConfig?.secret, "GEZDGNBVGY3TQOJQ")
        XCTAssertEqual(payload.totpConfig?.keeOTPSource, keeOTPSource)
    }

    func testTOTPDigitsOutsideKeeOTPWhitelistRevertsEntirelyToTheOriginalSnapshot() throws {
        let keeOTPSource = KeeOTPSource(fieldName: "otp", rawQuery: "key=GEZDGNBVGY3TQOJQ&step=30&size=6")
        let entry = KPEntry(
            title: "Legacy TOTP",
            totpConfig: TOTPConfig(
                secret: try EncryptedValue.encrypt("GEZDGNBVGY3TQOJQ", using: sessionKey),
                keeOTPSource: keeOTPSource,
                period: 30,
                digits: 6,
                algorithm: .sha1
            )
        )
        let viewModel = EntryEditViewModel(editing: entry, sessionKey: sessionKey)
        // The KeeOTP parser only accepts size ∈ {6, 8}; writing size=7 would
        // make the config unreadable on reload, so the whole edit reverts —
        // timing changes included — exactly like a non-canonical secret.
        viewModel.totpDigits = 7
        viewModel.totpPeriod = 60

        let payload = viewModel.entryDraftPayload

        XCTAssertEqual(
            payload.totpConfig,
            EntryDraftPayload.TOTPConfiguration(
                secret: "GEZDGNBVGY3TQOJQ",
                keeOTPSource: keeOTPSource,
                period: 30,
                digits: 6,
                algorithm: .sha1
            )
        )
    }

    // MARK: - otpauth:// enrollment

    func testApplyOTPAuthURISetsFieldsAndPayloadCarriesURIVerbatim() throws {
        let raw = "otpauth://totp/Example:alice@example.com?secret=mfrgg%3D%3D%3D&issuer=Example&period=45&digits=8&algorithm=SHA256"
        let uri = try OTPAuthURI(string: raw)
        let viewModel = EntryEditViewModel(createIn: UUID())

        viewModel.applyOTPAuthURI(uri)

        XCTAssertEqual(viewModel.totpSecret, "MFRGG")
        XCTAssertEqual(viewModel.totpPeriod, 45)
        XCTAssertEqual(viewModel.totpDigits, 8)
        XCTAssertEqual(viewModel.totpAlgorithm, .sha256)
        XCTAssertTrue(viewModel.isDirty)

        let payload = viewModel.entryDraftPayload
        XCTAssertEqual(payload.totpConfig?.otpauthURI, raw)
        XCTAssertEqual(payload.totpConfig?.secret, "MFRGG")
        XCTAssertEqual(payload.totpConfig?.period, 45)
        XCTAssertEqual(payload.totpConfig?.digits, 8)
        XCTAssertEqual(payload.totpConfig?.algorithm, .sha256)
        XCTAssertNil(payload.totpConfig?.keeOTPSource)
    }

    func testApplyOTPAuthURIFillsEmptyTitleAndUsernameFromIssuerAndAccount() throws {
        let viewModel = EntryEditViewModel(createIn: UUID())

        viewModel.applyOTPAuthURI(try OTPAuthURI(
            string: "otpauth://totp/GitHub:alice?secret=JBSWY3DPEHPK3PXP&issuer=GitHub"
        ))

        XCTAssertEqual(viewModel.title, "GitHub")
        XCTAssertEqual(viewModel.username, "alice")
    }

    func testApplyOTPAuthURIUsesAccountNameAsTitleWithoutIssuer() throws {
        let viewModel = EntryEditViewModel(createIn: UUID())

        viewModel.applyOTPAuthURI(try OTPAuthURI(string: "otpauth://totp/alice@example.com?secret=JBSWY3DPEHPK3PXP"))

        XCTAssertEqual(viewModel.title, "alice@example.com")
        XCTAssertEqual(viewModel.username, "alice@example.com")
    }

    func testApplyOTPAuthURIKeepsTitleAndUsernameTheUserTyped() throws {
        let viewModel = EntryEditViewModel(createIn: UUID())
        viewModel.title = "Work GitHub"
        viewModel.username = "alice.work"

        viewModel.applyOTPAuthURI(try OTPAuthURI(
            string: "otpauth://totp/GitHub:alice?secret=JBSWY3DPEHPK3PXP&issuer=GitHub"
        ))

        XCTAssertEqual(viewModel.title, "Work GitHub")
        XCTAssertEqual(viewModel.username, "alice.work")
    }

    func testApplyOTPAuthURIFillsOnlyTheEmptyFieldOfAnExistingEntry() throws {
        let entry = KPEntry(title: "Bank")
        let viewModel = EntryEditViewModel(editing: entry, sessionKey: sessionKey)

        viewModel.applyOTPAuthURI(try OTPAuthURI(
            string: "otpauth://totp/Example:alice?secret=JBSWY3DPEHPK3PXP&issuer=Example"
        ))

        XCTAssertEqual(viewModel.title, "Bank")
        XCTAssertEqual(viewModel.username, "alice")
    }

    func testApplyOTPAuthURIDropsFieldReferencesTheLinkSupplies() throws {
        let viewModel = EntryEditViewModel(createIn: UUID())

        viewModel.applyOTPAuthURI(try OTPAuthURI(
            string: "otpauth://totp/Bank:%7BREF:U@T:Bank%7D?secret=JBSWY3DPEHPK3PXP&issuer=%7BREF:P@T:Bank%7D"
        ))

        XCTAssertEqual(viewModel.title, "")
        XCTAssertEqual(viewModel.username, "")
    }

    func testApplyOTPAuthURIKeepsTheAccountNameWhenOnlyTheIssuerHasAFieldReference() throws {
        let viewModel = EntryEditViewModel(createIn: UUID())

        viewModel.applyOTPAuthURI(try OTPAuthURI(
            string: "otpauth://totp/alice?secret=JBSWY3DPEHPK3PXP&issuer=%7BREF:P@T:Bank%7D"
        ))

        XCTAssertEqual(viewModel.title, "alice")
        XCTAssertEqual(viewModel.username, "alice")
    }

    func testEditingPeriodAfterApplyDropsOTPAuthURIButKeepsEditedValues() throws {
        let uri = try OTPAuthURI(string: "otpauth://totp/Example:x?secret=JBSWY3DPEHPK3PXP&period=30")
        let viewModel = EntryEditViewModel(createIn: UUID())
        viewModel.applyOTPAuthURI(uri)
        viewModel.totpPeriod = 60

        let payload = viewModel.entryDraftPayload

        XCTAssertNil(payload.totpConfig?.otpauthURI)
        XCTAssertEqual(payload.totpConfig?.secret, "JBSWY3DPEHPK3PXP")
        XCTAssertEqual(payload.totpConfig?.period, 60)
    }

    func testEditingSecretAfterApplyDropsOTPAuthURIButKeepsEditedSecret() throws {
        let uri = try OTPAuthURI(string: "otpauth://totp/Example:x?secret=JBSWY3DPEHPK3PXP")
        let viewModel = EntryEditViewModel(createIn: UUID())
        viewModel.applyOTPAuthURI(uri)
        viewModel.totpSecret = "GEZDGNBVGY3TQOJQ"

        let payload = viewModel.entryDraftPayload

        XCTAssertNil(payload.totpConfig?.otpauthURI)
        XCTAssertEqual(payload.totpConfig?.secret, "GEZDGNBVGY3TQOJQ")
    }

    func testApplyOTPAuthURIOnKeeOTPEntryRewritesTheQueryAndOmitsTheURI() throws {
        let keeOTPSource = KeeOTPSource(fieldName: "otp", rawQuery: "key=GEZDGNBVGY3TQOJQ&step=30&size=6")
        let entry = KPEntry(
            title: "Legacy TOTP",
            totpConfig: TOTPConfig(
                secret: try EncryptedValue.encrypt("GEZDGNBVGY3TQOJQ", using: sessionKey),
                keeOTPSource: keeOTPSource,
                period: 30,
                digits: 6,
                algorithm: .sha1
            )
        )
        let viewModel = EntryEditViewModel(editing: entry, sessionKey: sessionKey)
        let uri = try OTPAuthURI(string: "otpauth://totp/Example:x?secret=JBSWY3DPEHPK3PXP&period=45")

        viewModel.applyOTPAuthURI(uri)

        let payload = viewModel.entryDraftPayload
        XCTAssertNil(payload.totpConfig?.otpauthURI)
        let rewrittenQuery = try XCTUnwrap(payload.totpConfig?.keeOTPSource?.rawQuery)
        XCTAssertTrue(rewrittenQuery.contains("key=JBSWY3DPEHPK3PXP"))
        XCTAssertTrue(rewrittenQuery.contains("step=45"))
    }

    func testRemoveTOTPYieldsNilConfigAndResetsTheForm() throws {
        let uri = try OTPAuthURI(string: "otpauth://totp/Example:x?secret=JBSWY3DPEHPK3PXP&period=45&digits=8&algorithm=SHA256")
        let viewModel = EntryEditViewModel(createIn: UUID())
        viewModel.applyOTPAuthURI(uri)

        viewModel.removeTOTP()

        XCTAssertNil(viewModel.entryDraftPayload.totpConfig)
        XCTAssertEqual(viewModel.totpSecret, "")
        XCTAssertEqual(viewModel.totpPeriod, 30)
        XCTAssertEqual(viewModel.totpDigits, 6)
        XCTAssertEqual(viewModel.totpAlgorithm, .sha1)
    }

    func testManualSecretEntryProducesPayloadWithoutOTPAuthURI() throws {
        let viewModel = EntryEditViewModel(createIn: UUID())
        viewModel.totpSecret = "JBSWY3DPEHPK3PXP"

        let config = try XCTUnwrap(viewModel.entryDraftPayload.totpConfig)
        XCTAssertEqual(config.secret, "JBSWY3DPEHPK3PXP")
        XCTAssertNil(config.otpauthURI)
    }

    func testApplySetupLinkAppliesParsedConfigurationAndFillsEmptyMetadata() {
        let viewModel = EntryEditViewModel(createIn: UUID())

        let error = viewModel.applySetupLink(
            "otpauth://totp/GitHub:alice?secret=JBSWY3DPEHPK3PXP&issuer=GitHub&period=45&digits=8&algorithm=SHA256"
        )

        XCTAssertNil(error)
        XCTAssertEqual(viewModel.title, "GitHub")
        XCTAssertEqual(viewModel.username, "alice")
        XCTAssertEqual(viewModel.totpSecret, "JBSWY3DPEHPK3PXP")
        XCTAssertEqual(viewModel.totpPeriod, 45)
        XCTAssertEqual(viewModel.totpDigits, 8)
        XCTAssertEqual(viewModel.totpAlgorithm, .sha256)
    }

    func testApplySetupLinkRejectsUnsupportedAndInvalidLinksWithoutMutatingForm() {
        let cases: [(link: String, initialSecret: String, initialPeriod: Int, expectedError: OTPAuthURIError, expectDirty: Bool)] = [
            ("otpauth://hotp/Example:x?secret=JBSWY3DPEHPK3PXP", "", 30, .unsupportedType, false),
            ("https://example.com/not-otpauth", "JBSWY3DPEHPK3PXP", 45, .notAnOTPAuthURI, true),
        ]

        for testCase in cases {
            let viewModel = EntryEditViewModel(createIn: UUID())
            viewModel.totpSecret = testCase.initialSecret
            viewModel.totpPeriod = testCase.initialPeriod

            let error = viewModel.applySetupLink(testCase.link)

            XCTAssertEqual(error, testCase.expectedError)
            XCTAssertEqual(viewModel.totpSecret, testCase.initialSecret)
            XCTAssertEqual(viewModel.totpPeriod, testCase.initialPeriod)
            XCTAssertEqual(viewModel.isDirty, testCase.expectDirty)
        }
    }

    // MARK: - Code preview before saving

    /// RFC 6238 Appendix B's SHA-1 seed, "12345678901234567890", in Base32.
    private static let rfc6238SHA1Seed = "GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ"
    private static let rfc6238Time59 = Date(timeIntervalSince1970: 59)

    func testTOTPPreviewShowsTheCodeForAJustAppliedSetupLinkBeforeSaving() throws {
        let viewModel = EntryEditViewModel(createIn: UUID())
        XCTAssertNil(viewModel.totpPreview)

        XCTAssertNil(viewModel.applySetupLink(
            "otpauth://totp/Example:alice?secret=\(Self.rfc6238SHA1Seed)&digits=8&period=30"
        ))

        let preview = try XCTUnwrap(viewModel.totpPreview)
        XCTAssertEqual(preview.code(at: Self.rfc6238Time59), "94287082")
        XCTAssertEqual(preview.secondsRemaining(at: Self.rfc6238Time59), 1)
        XCTAssertEqual(preview.period, 30)
    }

    func testTOTPPreviewFollowsDigitsAlgorithmAndPeriodEdits() throws {
        let viewModel = EntryEditViewModel(createIn: UUID())
        viewModel.totpSecret = Self.rfc6238SHA1Seed

        XCTAssertEqual(try XCTUnwrap(viewModel.totpPreview).code(at: Self.rfc6238Time59), "287082")

        viewModel.totpDigits = 8
        XCTAssertEqual(try XCTUnwrap(viewModel.totpPreview).code(at: Self.rfc6238Time59), "94287082")

        // Same counter (1) as T=59 at a 30-second period, so the RFC value holds.
        viewModel.totpPeriod = 60
        XCTAssertEqual(try XCTUnwrap(viewModel.totpPreview).code(at: Date(timeIntervalSince1970: 119)), "94287082")
        XCTAssertEqual(try XCTUnwrap(viewModel.totpPreview).secondsRemaining(at: Date(timeIntervalSince1970: 119)), 1)

        viewModel.totpPeriod = 30
        viewModel.totpAlgorithm = .sha256
        XCTAssertNotEqual(try XCTUnwrap(viewModel.totpPreview).code(at: Self.rfc6238Time59), "94287082")
    }

    func testTOTPPreviewIsUnavailableUntilTheSecretDecodes() {
        let viewModel = EntryEditViewModel(createIn: UUID())

        viewModel.totpSecret = "   "
        XCTAssertNil(viewModel.totpPreview, "A blank secret saves no TOTP at all")

        viewModel.totpSecret = "1NVALID1"
        XCTAssertNil(viewModel.totpPreview, "'1' is outside the Base32 alphabet")

        viewModel.totpSecret = "J"
        XCTAssertNil(viewModel.totpPreview, "Five bits do not make a single key byte")

        viewModel.totpSecret = "jbsw y3dp ehpk 3pxp"
        XCTAssertNotNil(viewModel.totpPreview, "Lowercase and spacing decode like the saved entry does")

        viewModel.removeTOTP()
        XCTAssertNil(viewModel.totpPreview)
    }

    func testTOTPPreviewMatchesTheCodeOfTheSavedEntry() throws {
        let entry = KPEntry(title: "Bank")
        let groupID = UUID()
        let root = KPGroup(id: groupID, name: "Root", entries: [entry])
        let viewModel = EntryEditViewModel(editing: entry, sessionKey: sessionKey)
        viewModel.applyOTPAuthURI(try OTPAuthURI(
            string: "otpauth://totp/Bank:alice?secret=JBSWY3DPEHPK3PXP&digits=7&period=45&algorithm=SHA512"
        ))
        let preview = try XCTUnwrap(viewModel.totpPreview)

        let saved = try DatabaseDraft(rootGroup: root, meta: KPMeta(), sessionKey: sessionKey)
            .apply(.updateEntry(entryID: entry.id, draft: viewModel.entryDraftPayload))
        let savedConfig = try XCTUnwrap(saved.rootGroup.entries.first?.totpConfig)

        for seconds in [0.0, 59, 1_111_111_109, 1_234_567_890] {
            let date = Date(timeIntervalSince1970: seconds)
            XCTAssertEqual(
                preview.code(at: date),
                TOTPGenerator.generateCode(config: savedConfig, sessionKey: sessionKey, date: date)
            )
        }
    }

    func testTOTPPreviewUsesThePredecodedSecretOfAnUnchangedNonBase32Entry() throws {
        let secretBytes = Data("12345678901234567890".utf8)
        let entry = KPEntry(
            title: "Hex TOTP",
            totpConfig: TOTPConfig(
                secret: try EncryptedValue.encrypt("3132333435363738393031323334353637383930", using: sessionKey),
                decodedSecret: try EncryptedValue.encrypt(secretBytes, using: sessionKey),
                period: 30,
                digits: 8,
                algorithm: .sha1
            )
        )
        let viewModel = EntryEditViewModel(editing: entry, sessionKey: sessionKey)

        XCTAssertEqual(try XCTUnwrap(viewModel.totpPreview).code(at: Self.rfc6238Time59), "94287082")
    }

    func testTOTPPreviewOfAKeeOTPEntryShowsTheCodeSaveKeepsWhenItRevertsAnEdit() throws {
        let entry = KPEntry(
            title: "Legacy TOTP",
            totpConfig: TOTPConfig(
                secret: try EncryptedValue.encrypt(Self.rfc6238SHA1Seed, using: sessionKey),
                keeOTPSource: KeeOTPSource(fieldName: "otp", rawQuery: "key=\(Self.rfc6238SHA1Seed)&size=8"),
                period: 30,
                digits: 8,
                algorithm: .sha1
            )
        )
        let viewModel = EntryEditViewModel(editing: entry, sessionKey: sessionKey)
        // Padding is not canonical for a KeeOTP query, so Save keeps the
        // original secret, and the preview has to say so.
        viewModel.totpSecret = "JBSWY3DPEHPK3PXP===="

        XCTAssertEqual(viewModel.entryDraftPayload.totpConfig?.secret, Self.rfc6238SHA1Seed)
        XCTAssertEqual(try XCTUnwrap(viewModel.totpPreview).code(at: Self.rfc6238Time59), "94287082")
    }

    func testTOTPPreviewIsHiddenWhileTheDigitCountBlocksTheSave() throws {
        let entry = KPEntry(
            title: "Legacy TOTP",
            totpConfig: TOTPConfig(
                secret: try EncryptedValue.encrypt(Self.rfc6238SHA1Seed, using: sessionKey),
                keeOTPSource: KeeOTPSource(fieldName: "otp", rawQuery: "key=\(Self.rfc6238SHA1Seed)&size=6"),
                period: 30,
                digits: 6,
                algorithm: .sha1
            )
        )
        let viewModel = EntryEditViewModel(editing: entry, sessionKey: sessionKey)
        XCTAssertNotNil(viewModel.totpPreview)

        viewModel.totpDigits = 7

        XCTAssertNotNil(viewModel.unsupportedTOTPDigitsMessage)
        XCTAssertNil(viewModel.totpPreview)
    }

    // MARK: - Duplicating an entry

    func testDuplicatingEntryCopiesTheEditableFieldsAndMarksTheTitleAsACopy() throws {
        let entry = KPEntry(
            title: "Bank",
            username: "alice",
            password: try EncryptedValue.encrypt("secret", using: sessionKey),
            url: "https://example.com",
            notes: "recovery codes in the safe",
            tags: ["work"],
            hasTagsElement: true,
            customFields: ["Environment": "Production"],
            totpConfig: TOTPConfig(
                secret: try EncryptedValue.encrypt("JBSWY3DPEHPK3PXP", using: sessionKey),
                period: 45,
                digits: 8,
                algorithm: .sha256
            )
        )
        let parentGroupID = UUID()

        let viewModel = EntryEditViewModel(
            duplicating: entry,
            sessionKey: sessionKey,
            into: parentGroupID
        )

        XCTAssertEqual(viewModel.mode, .create(parentGroupID: parentGroupID))
        // Asserted by shape rather than by string: the suffix is localized.
        XCTAssertTrue(viewModel.title.hasPrefix("Bank"))
        XCTAssertNotEqual(viewModel.title, "Bank")

        let payload = viewModel.entryDraftPayload
        XCTAssertEqual(payload.username, "alice")
        XCTAssertEqual(payload.password, "secret")
        XCTAssertEqual(payload.url, "https://example.com")
        XCTAssertEqual(payload.notes, "recovery codes in the safe")
        XCTAssertEqual(payload.tags, ["work"])
        XCTAssertEqual(payload.customFields["Environment"], "Production")
        XCTAssertEqual(payload.totpConfig?.secret, "JBSWY3DPEHPK3PXP")
        XCTAssertEqual(payload.totpConfig?.period, 45)
        XCTAssertEqual(payload.totpConfig?.digits, 8)
        XCTAssertEqual(payload.totpConfig?.algorithm, .sha256)
    }

    func testDuplicatingEntryCopiesASecretStoredInAnotherEncodingAsBase32() throws {
        // A copy is written with a Base32 secret, so a secret the original
        // keeps as hexadecimal has to be converted, not copied as text.
        let entry = KPEntry(
            title: "Bank",
            totpConfig: TOTPConfig(
                secret: try EncryptedValue.encrypt("3132333435363738393031323334353637383930", using: sessionKey),
                decodedSecret: try EncryptedValue.encrypt(Data("12345678901234567890".utf8), using: sessionKey)
            )
        )

        let viewModel = EntryEditViewModel(duplicating: entry, sessionKey: sessionKey, into: UUID())

        XCTAssertEqual(viewModel.entryDraftPayload.totpConfig?.secret, "GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ")
        XCTAssertNil(viewModel.entryDraftPayload.totpConfig?.decodedSecret)
    }

    func testDuplicatingEntryLeavesOutASecretThatDoesNotDecode() throws {
        let entry = KPEntry(
            title: "Bank",
            totpConfig: TOTPConfig(
                secret: try EncryptedValue.encrypt("313", using: sessionKey),
                decodedSecret: .empty
            )
        )

        let viewModel = EntryEditViewModel(duplicating: entry, sessionKey: sessionKey, into: UUID())

        XCTAssertNil(viewModel.entryDraftPayload.totpConfig)
    }

    func testDuplicatingEntryKeepsProtectedCustomFieldsProtected() {
        let entry = KPEntry(
            title: "Bank",
            customFields: ["Recovery Code": "12345", "Environment": "Production"],
            protectedStringKeys: ["Recovery Code"]
        )

        let viewModel = EntryEditViewModel(
            duplicating: entry,
            sessionKey: sessionKey,
            into: UUID()
        )

        // The copy is a new entry, so nothing downstream can inherit the
        // original's protection flags — the form has to ask for them.
        XCTAssertEqual(viewModel.entryDraftPayload.protectedCustomFieldKeys, ["Recovery Code"])
    }

    func testEditingAnEntryMasksItsProtectedStandardFieldsBehindTheRevealGate() {
        let entry = KPEntry(
            title: "Bank", username: "alice", url: "https://bank.example", notes: "PIN 1234",
            protectedStringKeys: ["UserName", "Notes"]
        )

        let viewModel = EntryEditViewModel(editing: entry, sessionKey: sessionKey)

        XCTAssertTrue(viewModel.isProtected(.username))
        XCTAssertFalse(viewModel.isProtected(.url))
        XCTAssertTrue(viewModel.isProtected(.notes))
        XCTAssertTrue(viewModel.requiresAuthenticationToRevealPassword)
        XCTAssertEqual(viewModel.value(of: .notes), "PIN 1234")
    }

    func testDuplicatingEntryKeepsProtectedStandardFieldsProtected() throws {
        let entry = KPEntry(
            title: "Bank", username: "alice", url: "https://bank.example", notes: "PIN 1234",
            protectedStringKeys: ["UserName", "URL", "Notes"]
        )
        let parentGroupID = UUID()

        let viewModel = EntryEditViewModel(duplicating: entry, sessionKey: sessionKey, into: parentGroupID)

        XCTAssertEqual(viewModel.protectedStandardFields, [.username, .url, .notes])
        XCTAssertTrue(viewModel.requiresAuthenticationToRevealPassword, "the copy's protected fields open masked and gated")
        let draft = DatabaseDraft(rootGroup: KPGroup(id: parentGroupID, name: "Root"), meta: KPMeta(), sessionKey: sessionKey)
        let saved = try draft.apply(.createEntry(parentGroupID: parentGroupID, draft: viewModel.entryDraftPayload))
        let copy = try XCTUnwrap(saved.rootGroup.entries.first)
        XCTAssertTrue(copy.isProtected(.username))
        XCTAssertTrue(copy.isProtected(.url))
        XCTAssertTrue(copy.isProtected(.notes))
    }

    func testDuplicatingEntryWithAnEmptyTitleLeavesItEmpty() {
        let viewModel = EntryEditViewModel(
            duplicating: KPEntry(username: "alice"),
            sessionKey: sessionKey,
            into: UUID()
        )

        XCTAssertEqual(viewModel.title, "")
    }

    func testDuplicatingEntryLeavesThePasskeyAndUnknownXMLWithTheOriginal() throws {
        let entry = KPEntry(
            title: "Passkey",
            customFields: [
                "Environment": "Production",
                PasskeyCredential.credentialIDKey: "credential-id",
                PasskeyCredential.relyingPartyKey: "example.com",
                PasskeyCredential.usernameKey: "alice@example.com",
                PasskeyCredential.userHandleKey: "user-handle",
            ],
            passkeyPrivateKey: try EncryptedValue.encrypt("private-key", using: sessionKey),
            unknownXML: OpaqueXMLNodes(nodes: [.init(insertionIndex: 0, xml: "<Custom/>")])
        )

        let viewModel = EntryEditViewModel(
            duplicating: entry,
            sessionKey: sessionKey,
            into: UUID()
        )

        XCTAssertNil(viewModel.passkeyCredential)
        XCTAssertEqual(viewModel.unknownXMLNodeCount, 0)

        let payload = viewModel.entryDraftPayload
        XCTAssertEqual(payload.customFields["Environment"], "Production")
        for key in PasskeyCredential.allFieldKeys {
            XCTAssertNil(payload.customFields[key])
        }
    }

    func testDuplicateIsSavableUntouchedAndKeepsTheCopiedPasswordProtected() throws {
        let entry = KPEntry(
            title: "Bank",
            password: try EncryptedValue.encrypt("secret", using: sessionKey)
        )

        let viewModel = EntryEditViewModel(
            duplicating: entry,
            sessionKey: sessionKey,
            into: UUID()
        )

        XCTAssertTrue(viewModel.isDirty)
        XCTAssertTrue(viewModel.canSave)
        XCTAssertFalse(viewModel.isPasswordInitiallyVisible)
        XCTAssertTrue(viewModel.requiresAuthenticationToRevealPassword)
    }

    // MARK: - The create form's destination group

    func testSetCreateDestinationRetargetsTheFormAndRefreshesInheritedTagSuggestions() {
        let origin = UUID()
        let destination = UUID()
        let viewModel = EntryEditViewModel(
            createIn: origin,
            knownTags: ["home", "work"],
            inheritedTags: ["work"]
        )

        XCTAssertEqual(viewModel.createDestinationGroupID, origin)
        XCTAssertEqual(viewModel.tagSuggestions, ["home"])

        viewModel.setCreateDestination(to: destination, inheritedTags: ["home"])

        XCTAssertEqual(viewModel.createDestinationGroupID, destination)
        XCTAssertEqual(viewModel.mode, .create(parentGroupID: destination))
        XCTAssertEqual(viewModel.tagSuggestions, ["work"])
    }

    func testSetCreateDestinationIsIgnoredWhileEditingAnEntry() {
        let entry = KPEntry(title: "Bank")
        let viewModel = EntryEditViewModel(editing: entry, sessionKey: sessionKey)

        viewModel.setCreateDestination(to: UUID(), inheritedTags: [])

        XCTAssertNil(viewModel.createDestinationGroupID)
        XCTAssertEqual(viewModel.mode, .edit(entryID: entry.id))
    }

    // MARK: - Attachments

    func testEditingSeedsAttachmentsAndLeavesThemOutOfAnUntouchedPayload() {
        let entry = KPEntry(title: "Files", attachments: [KPAttachment(name: "scan.pdf", ref: 0)])
        let viewModel = EntryEditViewModel(editing: entry, sessionKey: sessionKey)

        XCTAssertEqual(viewModel.attachments.map(\.name), ["scan.pdf"])
        XCTAssertFalse(viewModel.isDirty)
        viewModel.title = "Renamed"
        XCTAssertNil(viewModel.entryDraftPayload.attachments)
    }

    func testAddingAttachmentDirtiesTheFormAndAppendsItToThePayload() {
        let entry = KPEntry(title: "Files", attachments: [KPAttachment(name: "scan.pdf", ref: 3)])
        let viewModel = EntryEditViewModel(editing: entry, sessionKey: sessionKey)

        viewModel.addAttachment(named: "photo.jpg", data: Data("jpg".utf8))

        XCTAssertTrue(viewModel.isDirty)
        XCTAssertTrue(viewModel.canSave)
        XCTAssertEqual(viewModel.entryDraftPayload.attachments, [
            .existing(name: "scan.pdf", ref: 3),
            .new(name: "photo.jpg", data: Data("jpg".utf8)),
        ])
    }

    func testRemovingAttachmentLeavesItOutOfThePayload() throws {
        let entry = KPEntry(title: "Files", attachments: [
            KPAttachment(name: "scan.pdf", ref: 0),
            KPAttachment(name: "notes.txt", ref: 1),
        ])
        let viewModel = EntryEditViewModel(editing: entry, sessionKey: sessionKey)

        viewModel.removeAttachment(id: try XCTUnwrap(viewModel.attachments.first).id)

        XCTAssertTrue(viewModel.isDirty)
        XCTAssertEqual(viewModel.entryDraftPayload.attachments, [.existing(name: "notes.txt", ref: 1)])
    }

    func testRemovingTheOnlyAddedAttachmentMakesTheFormCleanAgain() throws {
        let entry = KPEntry(title: "Files", attachments: [KPAttachment(name: "scan.pdf", ref: 0)])
        let viewModel = EntryEditViewModel(editing: entry, sessionKey: sessionKey)

        viewModel.addAttachment(named: "extra.bin", data: Data([0x01]))
        viewModel.removeAttachment(id: try XCTUnwrap(viewModel.attachments.last).id)

        XCTAssertFalse(viewModel.isDirty)
        XCTAssertNil(viewModel.entryDraftPayload.attachments)
    }

    func testAddingAttachmentUnderATakenNameNumbersIt() {
        let entry = KPEntry(title: "Files", attachments: [
            KPAttachment(name: "scan.pdf", ref: 0),
            KPAttachment(name: "scan (2).pdf", ref: 1),
            KPAttachment(name: "README", ref: 2),
        ])
        let viewModel = EntryEditViewModel(editing: entry, sessionKey: sessionKey)

        viewModel.addAttachment(named: "scan.pdf", data: Data("a".utf8))
        viewModel.addAttachment(named: "README", data: Data("b".utf8))
        viewModel.addAttachment(named: "scan.pdf", data: Data("c".utf8))

        XCTAssertEqual(
            viewModel.attachments.map(\.name),
            ["scan.pdf", "scan (2).pdf", "README", "scan (3).pdf", "README (2)", "scan (4).pdf"]
        )
    }

    func testNewEntryCarriesAddedAttachmentsAndDuplicatesStartWithout() throws {
        let form = EntryEditViewModel(createIn: UUID())
        XCTAssertNil(form.entryDraftPayload.attachments)

        form.addAttachment(named: "key.asc", data: Data("key".utf8))

        XCTAssertTrue(form.isDirty)
        XCTAssertEqual(form.entryDraftPayload.attachments, [.new(name: "key.asc", data: Data("key".utf8))])

        let source = KPEntry(
            title: "Source",
            password: try EncryptedValue.encrypt("pw", using: sessionKey),
            attachments: [KPAttachment(name: "scan.pdf", ref: 0)]
        )
        let duplicate = EntryEditViewModel(duplicating: source, sessionKey: sessionKey, into: UUID())
        XCTAssertTrue(duplicate.attachments.isEmpty)
        XCTAssertNil(duplicate.entryDraftPayload.attachments)
    }

    // MARK: - Expiration

    private let expiryDate = Date(timeIntervalSince1970: 1_939_278_600)

    func testEditingAnExpiringEntrySeedsItsExpiryWithoutDirtyingTheForm() {
        let viewModel = EntryEditViewModel(
            editing: KPEntry(title: "Bank", expires: true, expiryTime: expiryDate),
            sessionKey: sessionKey
        )

        XCTAssertTrue(viewModel.expires)
        XCTAssertEqual(viewModel.expiryDate, expiryDate)
        XCTAssertFalse(viewModel.isDirty)
        XCTAssertEqual(viewModel.entryDraftPayload.expiry, .at(expiryDate))
    }

    /// KeePassXC stores a date on every entry and only `Expires` says whether
    /// it counts, so a disabled date must not seed the picker; the picker
    /// starts at today's midnight instead, as in KeePass 2.x.
    func testEditingAnEntryWithADisabledDateStartsAtTodaysMidnight() {
        let staleDate = Date(timeIntervalSince1970: 1_000)
        let midnightBefore = Calendar.current.startOfDay(for: .now)
        let viewModel = EntryEditViewModel(
            editing: KPEntry(title: "Bank", expires: false, expiryTime: staleDate),
            sessionKey: sessionKey
        )
        let midnightAfter = Calendar.current.startOfDay(for: .now)

        XCTAssertFalse(viewModel.expires)
        XCTAssertTrue([midnightBefore, midnightAfter].contains(viewModel.expiryDate), "\(viewModel.expiryDate)")
        XCTAssertFalse(viewModel.isDirty)
        XCTAssertEqual(viewModel.entryDraftPayload.expiry, .never)

        viewModel.expires = true

        XCTAssertTrue(viewModel.isDirty)
        XCTAssertTrue(viewModel.isExpiryDateInPast, "Saved unchanged, the entry is expired")
        XCTAssertEqual(viewModel.entryDraftPayload.expiry, .at(viewModel.expiryDate))
    }

    func testNewEntryExpiryStartsAtTodaysMidnight() {
        let midnightBefore = Calendar.current.startOfDay(for: .now)
        let viewModel = EntryEditViewModel(createIn: UUID())
        let midnightAfter = Calendar.current.startOfDay(for: .now)
        XCTAssertEqual(viewModel.entryDraftPayload.expiry, .never)

        viewModel.expires = true

        XCTAssertTrue([midnightBefore, midnightAfter].contains(viewModel.expiryDate), "\(viewModel.expiryDate)")
        XCTAssertTrue(viewModel.isExpiryDateInPast)
        XCTAssertEqual(viewModel.entryDraftPayload.expiry, .at(viewModel.expiryDate))
    }

    func testTurningExpiryOffAndBackOnReturnsToTheSavedState() {
        let viewModel = EntryEditViewModel(
            editing: KPEntry(title: "Bank", expires: true, expiryTime: expiryDate),
            sessionKey: sessionKey
        )

        viewModel.expires = false

        XCTAssertTrue(viewModel.isDirty)
        XCTAssertTrue(viewModel.canSave)
        XCTAssertEqual(viewModel.entryDraftPayload.expiry, .never)

        viewModel.expires = true

        XCTAssertEqual(viewModel.expiryDate, expiryDate, "the picked date survives the switch being off")
        XCTAssertFalse(viewModel.isDirty)
    }

    func testMovingTheExpiryDateIsAnEdit() {
        let viewModel = EntryEditViewModel(
            editing: KPEntry(title: "Bank", expires: true, expiryTime: expiryDate),
            sessionKey: sessionKey
        )
        let later = expiryDate.addingTimeInterval(86_400)

        viewModel.expiryDate = later

        XCTAssertTrue(viewModel.isDirty)
        XCTAssertEqual(viewModel.entryDraftPayload.expiry, .at(later))
    }

    func testExpiryPresetTurnsExpiryOnCalendarMonthsFromNow() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let viewModel = EntryEditViewModel(createIn: UUID())
        XCTAssertFalse(viewModel.expires)
        XCTAssertEqual(viewModel.entryDraftPayload.expiry, .never)

        viewModel.applyExpiryPreset(months: 3, from: now)

        let expected = try XCTUnwrap(Calendar.current.date(byAdding: .month, value: 3, to: now))
        XCTAssertTrue(viewModel.expires)
        XCTAssertEqual(viewModel.expiryDate, expected)
        XCTAssertTrue(viewModel.isDirty)
        XCTAssertEqual(viewModel.entryDraftPayload.expiry, .at(expected))
    }

    func testIsExpiryDateInPastOnlyWhileExpiryIsOn() {
        let viewModel = EntryEditViewModel(
            editing: KPEntry(title: "Bank", expires: true, expiryTime: Date(timeIntervalSince1970: 1_000)),
            sessionKey: sessionKey
        )

        XCTAssertTrue(viewModel.isExpiryDateInPast)

        viewModel.expires = false

        XCTAssertFalse(viewModel.isExpiryDateInPast)
    }

    /// The copy is a new entry and starts out not expiring; the form shows
    /// that before it is saved.
    func testDuplicatingAnExpiringEntryDoesNotCarryTheExpiry() {
        let viewModel = EntryEditViewModel(
            duplicating: KPEntry(title: "Bank", expires: true, expiryTime: expiryDate),
            sessionKey: sessionKey,
            into: UUID()
        )

        XCTAssertFalse(viewModel.expires)
        XCTAssertEqual(viewModel.entryDraftPayload.expiry, .never)
    }

    // MARK: - Templates

    func testATemplateAddsItsFieldsWithProtectionAndOnlyABlankNewEntryOffersOne() throws {
        let form = EntryEditViewModel(createIn: UUID(), offersTemplates: true)
        XCTAssertEqual(form.template, .login)

        form.applyTemplate(.creditCard)

        XCTAssertEqual(form.template, .creditCard)
        XCTAssertEqual(form.customFields.map(\.key), ["CardNumber", "CardHolderName", "Expiry", "CVV", "PIN"])
        XCTAssertEqual(form.customFields.filter(\.isProtected).map(\.key), ["CardNumber", "CVV", "PIN"])
        XCTAssertEqual(form.customFields.filter(\.opensNumericKeyboard).map(\.key), ["CardNumber"])
        XCTAssertNil(form.saveBlockedMessage)

        let plain = EntryEditViewModel(createIn: UUID())
        plain.applyTemplate(.creditCard)
        let duplicate = EntryEditViewModel(duplicating: KPEntry(title: "Card"), sessionKey: sessionKey, into: UUID())
        duplicate.applyTemplate(.creditCard)
        let edited = EntryEditViewModel(editing: KPEntry(title: "Card"), sessionKey: sessionKey)
        edited.applyTemplate(.creditCard)
        for form in [plain, duplicate, edited] {
            XCTAssertFalse(form.offersTemplates)
            XCTAssertEqual(form.template, .login)
            XCTAssertTrue(form.customFields.isEmpty)
        }
    }

    func testUnfilledTemplateFieldsAreNotAnEditAndAreNotWritten() throws {
        let form = EntryEditViewModel(createIn: UUID(), offersTemplates: true)
        form.applyTemplate(.bankAccount)

        XCTAssertFalse(form.isDirty)
        XCTAssertFalse(form.canSave)
        XCTAssertTrue(form.entryDraftPayload.customFields.isEmpty)

        form.title = "Checking"
        let iban = try XCTUnwrap(form.customFields.firstIndex { $0.key == "IBAN" })
        form.customFields[iban].value = "DE00 0000 0000 0000 0000 00"
        let bank = try XCTUnwrap(form.customFields.firstIndex { $0.key == "BankName" })
        form.customFields[bank].value = "Example Bank"

        let payload = form.entryDraftPayload
        XCTAssertTrue(form.canSave)
        XCTAssertEqual(payload.customFields, ["BankName": "Example Bank", "IBAN": "DE00 0000 0000 0000 0000 00"])
        XCTAssertEqual(payload.customFieldOrder, ["BankName", "IBAN"])
        XCTAssertEqual(payload.protectedCustomFieldKeys, ["IBAN"])

        form.customFields[iban].value = ""
        XCTAssertEqual(form.entryDraftPayload.customFields, ["BankName": "Example Bank"])
        XCTAssertEqual(form.entryDraftPayload.protectedCustomFieldKeys, [])
    }

    func testSwitchingTemplatesKeepsWhatTheUserFilledOrRenamed() throws {
        let form = EntryEditViewModel(createIn: UUID(), offersTemplates: true)
        form.applyTemplate(.creditCard)
        let holder = try XCTUnwrap(form.customFields.firstIndex { $0.key == "CardHolderName" })
        form.customFields[holder].value = "Jane Example"
        let expiry = try XCTUnwrap(form.customFields.firstIndex { $0.key == "Expiry" })
        form.customFields[expiry].key = "Valid Thru"
        form.addCustomField()

        form.applyTemplate(.identityDocument)

        XCTAssertEqual(
            form.customFields.map(\.key),
            ["CardHolderName", "Valid Thru", "", "Name", "DocumentNumber", "IssuingAuthority", "IssueDate", "Expiry"]
        )
        XCTAssertEqual(form.customFields.first?.value, "Jane Example")

        form.applyTemplate(.login)

        XCTAssertEqual(form.customFields.map(\.key), ["CardHolderName", "Valid Thru", ""])
        XCTAssertEqual(form.entryDraftPayload.customFields, ["CardHolderName": "Jane Example", "Valid Thru": ""])
    }

    func testATemplateDoesNotAddAFieldWhoseNameIsAlreadyInUse() {
        let form = EntryEditViewModel(createIn: UUID(), offersTemplates: true)
        form.customFields = [.init(key: " PIN ", value: "0000")]

        form.applyTemplate(.creditCard)

        XCTAssertEqual(form.customFields.map(\.key), [" PIN ", "CardNumber", "CardHolderName", "Expiry", "CVV"])
        XCTAssertNil(form.saveBlockedMessage)
        XCTAssertEqual(form.entryDraftPayload.customFields, ["PIN": "0000"])
        XCTAssertEqual(form.entryDraftPayload.protectedCustomFieldKeys, [])
    }

    func testTemplatesWithoutLoginFieldsHideThemUnlessOneHoldsAValue() {
        let form = EntryEditViewModel(createIn: UUID(), offersTemplates: true)
        XCTAssertTrue(form.showsLoginFields)

        for template in [EntryTemplate.secureNote, .creditCard, .bankAccount, .identityDocument] {
            form.applyTemplate(template)
            XCTAssertFalse(form.showsLoginFields, "\(template)")
        }

        form.username = "jane"
        XCTAssertTrue(form.showsLoginFields)
        form.username = ""
        form.addAdditionalURL()
        XCTAssertFalse(form.showsLoginFields, "An empty website row writes nothing")
        form.additionalURLs[0].value = "https://example.com"
        XCTAssertTrue(form.showsLoginFields)
        form.additionalURLs[0].value = ""
        form.totpSecret = "JBSWY3DPEHPK3PXP"
        XCTAssertTrue(form.showsLoginFields)
        form.totpSecret = ""
        form.applyTemplate(.login)
        XCTAssertTrue(form.showsLoginFields)
    }
}
