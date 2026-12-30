import CryptoKit
import XCTest
@testable import ProjectTool

final class SigningIdentityTests: XCTestCase {
    func testUsesCertificateTeamAndUsableFingerprint() throws {
        let fingerprint = String(repeating: "A1", count: 20)
        let identities = "1) \(fingerprint) \"Apple Development: Test (PERSONALID)\""
        func choose(_ list: String, _ team: String) throws -> String {
            try signingIdentity(team: "TARGET", identities: list, certificates: "-----BEGIN CERTIFICATE-----\nfixture\n-----END CERTIFICATE-----") { _ in
                "sha1 Fingerprint=\(fingerprint)\nsubject=\n    OU = \(team)\n    CN = Test (TARGET)"
            }
        }
        XCTAssertEqual(try choose(identities, "TARGET"), fingerprint)
        XCTAssertThrowsError(try choose(identities, "OTHER"))
        XCTAssertThrowsError(try choose("0 valid identities found", "TARGET"))
        XCTAssertThrowsError(try choose(identities.replacingOccurrences(of: "A1", with: "B2"), "TARGET"))
    }

    func testSkipsNonUsableCertificatesBeforeInspecting() throws {
        let ignoredDER = Data([0x30]) + Data(repeating: 0x01, count: 63)
        let targetDER = Data([0x30]) + Data(repeating: 0x02, count: 63)
        let targetFP = Insecure.SHA1.hash(data: targetDER).map { String(format: "%02X", $0) }.joined()
        let pem = """
        -----BEGIN CERTIFICATE-----
        \(ignoredDER.base64EncodedString())
        -----END CERTIFICATE-----
        -----BEGIN CERTIFICATE-----
        \(targetDER.base64EncodedString())
        -----END CERTIFICATE-----
        """
        var inspected = 0
        let chosen = try signingIdentity(team: "TARGET", identities: "1) \(targetFP) \"Apple Development: Test (TARGET)\"", certificates: pem) { _ in
            inspected += 1
            return "sha1 Fingerprint=\(targetFP)\nsubject=\n    OU = TARGET\n"
        }
        XCTAssertEqual(chosen, targetFP)
        XCTAssertEqual(inspected, 1)
    }
}
