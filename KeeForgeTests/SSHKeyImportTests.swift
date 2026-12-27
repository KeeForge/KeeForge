import CryptoKit
import XCTest
@testable import KeeForge

final class SSHKeyImportTests: XCTestCase {
    private typealias Keys = SSHKeyImportTestKeys

    func testEachSupportedKeyBecomesAnOpenSSHFileWithTheSamePublicKey() throws {
        for fixture in Keys.all {
            let key = try ImportedSSHKey(pkcs8: fixture.pkcs8, comment: "laptop@example.test")

            XCTAssertEqual(key.publicKeyBlob, fixture.publicKeyData, fixture.fileName)
            XCTAssertEqual(key.fileName, fixture.fileName)
            XCTAssertEqual(OpenSSHKeyFile.publicKeyBlob(of: key.privateKeyFile), fixture.publicKeyData,
                           "the file's own public key is the one ssh-keygen derives")
            let text = try XCTUnwrap(String(data: key.privateKeyFile, encoding: .utf8))
            XCTAssertTrue(text.hasPrefix("-----BEGIN OPENSSH PRIVATE KEY-----\n"))
            XCTAssertTrue(text.hasSuffix("-----END OPENSSH PRIVATE KEY-----\n"))
            XCTAssertTrue(text.split(separator: "\n").allSatisfy { $0.count <= 70 })
        }
    }

    func testTheFileIsUnencryptedWithMatchingCheckIntegersAndPadding() throws {
        let key = try ImportedSSHKey(pkcs8: Keys.ed25519.pkcs8, comment: "")
        var reader = SSHWireReader(try OpenSSHKeyFile.decodeArmor(key.privateKeyFile))

        XCTAssertEqual(try reader.readBytes(OpenSSHKeyFile.magic.count), OpenSSHKeyFile.magic)
        XCTAssertEqual(try reader.readString(), Data("none".utf8))
        XCTAssertEqual(try reader.readString(), Data("none".utf8))
        XCTAssertEqual(try reader.readString(), Data())
        XCTAssertEqual(try reader.readUInt32(), 1)
        XCTAssertEqual(try reader.readString(), Keys.ed25519.publicKeyData)
        let section = try reader.readString()
        XCTAssertTrue(reader.isAtEnd)
        XCTAssertEqual(section.count % 8, 0)
        var privateSection = SSHWireReader(section)
        XCTAssertEqual(try privateSection.readUInt32(), try privateSection.readUInt32())
    }

    func testAPublicKeyIsReadFromAFileSSHKeygenWrote() {
        XCTAssertEqual(OpenSSHKeyFile.publicKeyBlob(of: Data(Keys.ed25519OpenSSHFile.utf8)), Keys.ed25519.publicKeyData)
        XCTAssertNil(OpenSSHKeyFile.publicKeyBlob(of: Data("-----BEGIN RSA PRIVATE KEY-----\nAAAA\n".utf8)))
        XCTAssertNil(OpenSSHKeyFile.publicKeyBlob(of: Data("not a key".utf8)))
        XCTAssertNil(OpenSSHKeyFile.publicKeyBlob(of: Data(repeating: 0x41, count: OpenSSHKeyFile.maximumFileLength + 1)))
    }

    func testKeysTheAgentCannotSignWithAreUnsupported() {
        var x25519 = Keys.ed25519.pkcs8
        // 1.3.101.110, X25519: a key-agreement key with Ed25519's layout.
        x25519[11] = 0x6E
        XCTAssertThrowsError(try ImportedSSHKey(pkcs8: x25519, comment: "")) {
            XCTAssertEqual($0 as? ImportedSSHKey.Failure, .unsupportedKeyType)
        }

        var otherCurve = Keys.p256.pkcs8
        // 1.2.840.10045.3.1.9, a curve the agent has no key type for.
        otherCurve[26] = 0x09
        XCTAssertThrowsError(try ImportedSSHKey(pkcs8: otherCurve, comment: "")) {
            XCTAssertEqual($0 as? ImportedSSHKey.Failure, .unsupportedKeyType)
        }
    }

    func testMalformedKeysFailSafely() throws {
        var inputs: [(String, Data)] = [
            ("empty", Data()),
            ("truncated", Keys.rsa2048.pkcs8.prefix(200)),
            ("trailing bytes", Keys.ed25519.pkcs8 + Data([0])),
            ("oversized", Data(repeating: 0x30, count: ImportedSSHKey.maximumPKCS8Length + 1)),
            ("an OpenSSH file instead of PKCS #8", Data(Keys.ed25519OpenSSHFile.utf8)),
            ("a length past the end", Data([0x30, 0x84, 0xFF, 0xFF, 0xFF, 0xFF])),
        ]

        var shortSeed = Keys.ed25519.pkcs8
        shortSeed[1] -= 1
        shortSeed[13] -= 1
        shortSeed[15] -= 1
        shortSeed.removeLast()
        inputs.append(("a 31-byte Ed25519 seed", shortSeed))

        // The P-256 key embeds its public point; a different point is no working key.
        var wrongPoint = Keys.p256.pkcs8
        wrongPoint[wrongPoint.count - 1] ^= 0x01
        inputs.append(("a public point that is not the key's", wrongPoint))

        // A changed byte in the RSA private exponent no longer signs for the public key.
        var wrongExponent = Keys.rsa2048.pkcs8
        wrongExponent[400] ^= 0x01
        inputs.append(("an RSA exponent that does not match the modulus", wrongExponent))

        for (name, input) in inputs {
            XCTAssertThrowsError(try ImportedSSHKey(pkcs8: input, comment: ""), name) {
                XCTAssertEqual($0 as? ImportedSSHKey.Failure, .malformed, name)
            }
        }
        XCTAssertThrowsError(try ImportedSSHKey(pkcs8: Keys.ed25519.pkcs8,
                                                comment: String(repeating: "c", count: ImportedSSHKey.maximumCommentLength + 1)))
    }

    #if os(macOS)
    func testTheMacAgentReadsAndSignsWithEveryImportedKey() throws {
        let message = Data("session identifier".utf8)
        for fixture in Keys.all {
            let imported = try ImportedSSHKey(pkcs8: fixture.pkcs8, comment: "laptop@example.test")

            let key = try SSHAgentKey(privateKeyFile: imported.privateKeyFile)

            XCTAssertEqual(key.publicKeyBlob, fixture.publicKeyData, fixture.fileName)
            XCTAssertEqual(key.comment, "laptop@example.test")
            XCTAssertEqual(key.fingerprint, imported.fingerprint)
            let flags = fixture.fileName == "id_rsa" ? SSHAgentKey.rsaSHA256Flag : 0
            XCTAssertNoThrow(try key.signature(for: message, flags: flags), fixture.fileName)
        }

        let key = try SSHAgentKey(privateKeyFile: try ImportedSSHKey(pkcs8: Keys.ed25519.pkcs8, comment: "").privateKeyFile)
        var signature = SSHWireReader(try key.signature(for: message, flags: 0))
        XCTAssertEqual(try signature.readString(), Data("ssh-ed25519".utf8))
        let publicKey = try Curve25519.Signing.PublicKey(rawRepresentation: Keys.ed25519.publicKeyData.suffix(32))
        XCTAssertTrue(publicKey.isValidSignature(try signature.readString(), for: message))
    }
    #endif
}
