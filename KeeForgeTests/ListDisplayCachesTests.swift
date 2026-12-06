import CryptoKit
import XCTest
@testable import KeeForge

@MainActor
final class ListDisplayCachesTests: XCTestCase {
    private static let sortDefaultsKeys = ["KeeForge.sortOrder", "KeeForge.sortAscending"]
    private var savedSortDefaults: [String: Any] = [:]

    override func setUp() async throws {
        try await super.setUp()
        savedSortDefaults = Self.sortDefaultsKeys.reduce(into: [:]) { saved, key in
            saved[key] = UserDefaults.standard.object(forKey: key)
        }
    }

    override func tearDown() async throws {
        for key in Self.sortDefaultsKeys {
            UserDefaults.standard.set(savedSortDefaults[key], forKey: key)
        }
        try await super.tearDown()
    }

    // MARK: - SortedOrderCache

    func testARepeatedListReusesItsOrderWithoutComparing() {
        var cache = SortedOrderCache()
        let generation = SortedOrderCache.Generation(contentRevision: 1, sortOrder: .title, ascending: true)
        let entries = [KPEntry(title: "Zebra"), KPEntry(title: "Apple"), KPEntry(title: "Mango")]
        var comparisons = 0
        let byTitle: (KPEntry, KPEntry) -> Bool = { comparisons += 1; return $0.title < $1.title }

        XCTAssertEqual(cache.sorted(entries, generation: generation, by: byTitle).map(\.title), ["Apple", "Mango", "Zebra"])
        let firstSort = comparisons
        XCTAssertGreaterThan(firstSort, 0)

        XCTAssertEqual(cache.sorted(entries, generation: generation, by: byTitle).map(\.title), ["Apple", "Mango", "Zebra"])
        XCTAssertEqual(comparisons, firstSort, "a hit must not sort again")
    }

    func testANewRevisionOrSortSortsAgain() {
        var cache = SortedOrderCache()
        let entries = [KPEntry(title: "B"), KPEntry(title: "A")]
        var comparisons = 0
        let byTitle: (KPEntry, KPEntry) -> Bool = { comparisons += 1; return $0.title < $1.title }
        let generations = [
            SortedOrderCache.Generation(contentRevision: 1, sortOrder: .title, ascending: true),
            SortedOrderCache.Generation(contentRevision: 2, sortOrder: .title, ascending: true),
            SortedOrderCache.Generation(contentRevision: 2, sortOrder: .title, ascending: false),
            SortedOrderCache.Generation(contentRevision: 2, sortOrder: .createdDate, ascending: false),
        ]
        for (index, generation) in generations.enumerated() {
            _ = cache.sorted(entries, generation: generation, by: byTitle)
            XCTAssertEqual(comparisons, index + 1, "generation \(index) must sort")
            XCTAssertEqual(cache.count, 1, "an old generation's orders are dropped")
        }
    }

    func testTheCacheStaysBounded() {
        var cache = SortedOrderCache()
        let generation = SortedOrderCache.Generation(contentRevision: 1, sortOrder: .title, ascending: true)
        for _ in 0..<(SortedOrderCache.capacity * 3) {
            _ = cache.sorted([KPEntry(title: "B"), KPEntry(title: "A")], generation: generation) { $0.title < $1.title }
            XCTAssertLessThanOrEqual(cache.count, SortedOrderCache.capacity)
        }
    }

    // MARK: - PasswordStrengthCache

    func testARatingIsReusedUntilTheRevisionChanges() {
        var cache = PasswordStrengthCache()
        let first = UUID(), second = UUID()
        var ratings = 0
        let rate: () -> PasswordStrengthEstimate.Level? = { ratings += 1; return .weak }
        let rateNothing: () -> PasswordStrengthEstimate.Level? = { ratings += 1; return nil }

        XCTAssertEqual(cache.level(for: first, contentRevision: 1, rate: rate), .weak)
        XCTAssertEqual(cache.level(for: first, contentRevision: 1, rate: rate), .weak)
        XCTAssertNil(cache.level(for: second, contentRevision: 1, rate: rateNothing))
        XCTAssertNil(cache.level(for: second, contentRevision: 1, rate: rateNothing), "a nil rating is remembered")
        XCTAssertEqual(ratings, 2, "a hit must not rate again")

        XCTAssertEqual(cache.level(for: first, contentRevision: 2, rate: rate), .weak)
        XCTAssertEqual(ratings, 3, "a new revision rates again")
        XCTAssertEqual(cache.count, 1, "an old revision's ratings are dropped")

        cache.removeAll()
        XCTAssertEqual(cache.count, 0)
    }

    // MARK: - DatabaseViewModel

    func testAnEditReordersACachedListAndLockClearsTheCaches() async throws {
        let vm = try DatabaseViewModel(databaseReference: TestDatabaseSupport.makeReference(for: fixtureURL()))
        await vm.unlock(password: "testpassword123")
        defer { vm.lockRequest(force: true) }
        vm.sortOrder = .title
        vm.sortAscending = true
        func groups(in group: KPGroup) -> [KPGroup] { [group] + group.groups.flatMap(groups(in:)) }
        let root = try XCTUnwrap(vm.visibleRootGroup)
        let group = try XCTUnwrap(groups(in: root).first { $0.entries.count >= 2 })
        let before = vm.sortedEntries(group.entries)
        XCTAssertEqual(vm.sortedEntries(group.entries).map(\.id), before.map(\.id))
        XCTAssertGreaterThan(vm.cachedSortOrderCount, 0)

        let first = try XCTUnwrap(before.first)
        let form = EntryEditViewModel(editing: first, sessionKey: try XCTUnwrap(vm.sessionKey))
        form.title = "zzzz last"
        try vm.applyEntryEdit(.updateEntry(entryID: first.id, draft: form.entryDraftPayload))

        let refreshed = try XCTUnwrap(vm.group(withID: group.id))
        let after = vm.sortedEntries(refreshed.entries)
        XCTAssertEqual(after.last?.id, first.id, "the edit bumps the revision, so the list sorts again")
        XCTAssertEqual(after.last?.title, "zzzz last", "rows carry the caller's current values")

        let iconUUID = UUID()
        _ = vm.customIconImages.image(for: iconUUID, data: Data([1])) { _ in NSObject() }
        XCTAssertEqual(vm.customIconImages.count, 1)

        vm.lockRequest(force: true)
        XCTAssertEqual(vm.cachedSortOrderCount, 0)
        XCTAssertEqual(vm.customIconImages.count, 0)
    }

    func testARedrawReusesTheRowRatingsUntilAnEditAndLockClearsThem() async throws {
        let key = SymmetricKey(size: .bits256)
        let weak = KPEntry(title: "Weak", password: try EncryptedValue.encrypt("hunter2", using: key))
        let other = KPEntry(title: "Other", password: try EncryptedValue.encrypt("t7#Qv!9zL2@xW4&mR8pK", using: key))
        let session = try await TestDatabaseSupport.makeUnlockedSession(
            root: KPGroup(name: "Root", entries: [weak, other]), key: key, bundle: Bundle(for: Self.self)
        )
        defer { session.lock() }
        session.showsPasswordStrengthInLists = true

        for _ in 0..<3 {
            XCTAssertEqual(session.listPasswordStrength(for: weak), .veryWeak)
            _ = session.listPasswordStrength(for: other)
        }
        XCTAssertEqual(session.listPasswordStrengthRatingCount, 2, "a redraw without changes decrypts nothing again")
        XCTAssertEqual(session.cachedPasswordStrengthCount, 2)

        let form = EntryEditViewModel(editing: weak, sessionKey: key)
        form.password = "t7#Qv!9zL2@xW4&mR8pK-longer"
        try session.applyEntryEdit(.updateEntry(entryID: weak.id, draft: form.entryDraftPayload))
        let edited = try XCTUnwrap(session.entry(withID: weak.id))
        XCTAssertEqual(session.listPasswordStrength(for: edited),
                       PasswordStrengthEstimator.estimate("t7#Qv!9zL2@xW4&mR8pK-longer")?.level)
        XCTAssertEqual(session.listPasswordStrengthRatingCount, 3, "an edit bumps the revision, so the row is rated again")

        session.lock()
        XCTAssertEqual(session.cachedPasswordStrengthCount, 0, "nothing survives a lock")
    }

    // MARK: - CustomIconDecodeCache

    func testACustomIconDecodesOncePerImageData() {
        let cache = CustomIconDecodeCache()
        let uuid = UUID()
        var decodes = 0
        let decode: (Data) -> NSObject? = { data in
            decodes += 1
            return data.first == 0 ? nil : NSObject()
        }

        let image = cache.image(for: uuid, data: Data([1]), decode: decode)
        XCTAssertNotNil(image)
        XCTAssertTrue(cache.image(for: uuid, data: Data([1]), decode: decode) === image)
        XCTAssertEqual(decodes, 1)

        let replaced = cache.image(for: uuid, data: Data([2]), decode: decode)
        XCTAssertEqual(decodes, 2, "new data under the same UUID (a merge) decodes again")
        XCTAssertFalse(replaced === image)

        XCTAssertNil(cache.image(for: uuid, data: Data([0]), decode: decode))
        XCTAssertNil(cache.image(for: uuid, data: Data([0]), decode: decode))
        XCTAssertEqual(decodes, 3, "data that does not decode is remembered as such")

        cache.removeAll()
        XCTAssertEqual(cache.count, 0)
    }

    private func fixtureURL() throws -> URL {
        try TestDatabaseSupport.fixtureURL(named: "test", bundle: Bundle(for: ListDisplayCachesTests.self))
    }
}
