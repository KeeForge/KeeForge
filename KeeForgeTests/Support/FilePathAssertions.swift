import Foundation
import XCTest
@testable import KeeForge

/// Asserts two file URLs name the same file, comparing canonical paths.
///
/// A resolved bookmark reports `/private/var/...` while `FileManager`'s
/// temporary directory reports the `/var` symlink, so comparing `.path`
/// directly fails on an unsandboxed macOS build even though both URLs name one
/// file. (A sandboxed build hides this: its temporary directory lives inside
/// the app container, where no such symlink is involved.) `resolvingSymlinks`
/// spells both sides the same way, whether or not the file exists.
func XCTAssertEqualFilePaths(
    _ actual: URL?,
    _ expected: URL?,
    _ message: @autoclosure () -> String = "",
    file: StaticString = #filePath,
    line: UInt = #line
) {
    XCTAssertEqual(
        actual.map(resolvingSymlinks)?.path,
        expected.map(resolvingSymlinks)?.path,
        message(),
        file: file,
        line: line
    )
}
