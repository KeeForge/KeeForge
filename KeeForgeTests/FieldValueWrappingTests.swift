import SwiftUI
import XCTest
@testable import KeeForge

/// Line-break hyphens in a displayed value read as part of the password.
@MainActor
final class FieldValueWrappingTests: XCTestCase {
    private static let password = "vK7pQmTzRwLxNbHsYdGcWqPzMnBv"
    private static let words = "correcthorsebatterystaplemanagement"

    func testPasswordWrapsWithoutAHyphen() throws {
        for value in [Self.password, Self.words] {
            try assertNoAddedGlyphs(in: PasswordDisplayText(value), showing: value)
        }
    }

    func testHyphenInThePasswordStays() throws {
        let value = "international-documentation-understanding"
        try assertNoAddedGlyphs(in: PasswordDisplayText(value), showing: value)
    }

    #if os(iOS)
    func testPlainFieldValuesWrapWithoutAHyphen() throws {
        try assertNoAddedGlyphs(in: FieldRow(label: "", value: Self.words), showing: Self.words)
        let url = "https://example.com/internationaldocumentationunderstanding"
        try assertNoAddedGlyphs(in: URLFieldRow(url: url, label: ""), showing: url)
    }
    #endif

    /// Where a line breaks depends on the width and the system language, so every width in a range is laid out.
    private func assertNoAddedGlyphs(
        in view: some View, showing value: String, file: StaticString = #filePath, line: UInt = #line
    ) throws {
        var wrapped = false
        for width in stride(from: CGFloat(200), through: 340, by: 10) {
            let layout = try XCTUnwrap(
                Self.layouts(of: view, width: width).max { Self.glyphCount($0) < Self.glyphCount($1) },
                file: file, line: line)
            wrapped = wrapped || layout.count > 1
            XCTAssertEqual(Self.glyphCount(layout), value.count, "width \(width)", file: file, line: line)
        }
        XCTAssertTrue(wrapped, "The value never wrapped", file: file, line: line)
    }

    private static func glyphCount(_ layout: Text.Layout) -> Int {
        layout.reduce(0) { $0 + $1.reduce(0) { $0 + $1.count } }
    }

    private static func layouts(of view: some View, width: CGFloat) -> [Text.Layout] {
        let box = LayoutBox()
        let root = view
            .fixedSize(horizontal: false, vertical: true)
            .frame(width: width, height: 400)
            .onPreferenceChange(Text.LayoutKey.self) { value in
                MainActor.assumeIsolated { box.layouts = value.map(\.layout) }
            }
        #if os(iOS)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: width, height: 400))
        window.rootViewController = UIHostingController(rootView: root)
        window.isHidden = false
        window.layoutIfNeeded()
        window.isHidden = true
        #else
        let host = NSHostingView(rootView: root)
        host.frame = CGRect(x: 0, y: 0, width: width, height: 400)
        host.layoutSubtreeIfNeeded()
        #endif
        return box.layouts
    }

    private final class LayoutBox {
        var layouts: [Text.Layout] = []
    }
}
