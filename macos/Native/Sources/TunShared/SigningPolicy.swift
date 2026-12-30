import Foundation
import Security

public struct SigningPolicy {
    public let team: String

    public init() throws {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecCodeCheckValidity(code, [], nil) == errSecSuccess else {
            throw HelperFailure("signing_identity_missing")
        }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else {
            throw HelperFailure("signing_identity_missing")
        }
        var information: CFDictionary?
        guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &information) == errSecSuccess,
              let info = information as? [String: Any],
              let team = info[kSecCodeInfoTeamIdentifier as String] as? String,
              team.range(of: "^[A-Z0-9]{10}$", options: .regularExpression) != nil else {
            throw HelperFailure("apple_team_signature_required")
        }
        self.team = team
    }

    public func requirement(identifiers: [String]) -> String {
        let valid = identifiers.filter { $0.range(of: "^[A-Za-z0-9._-]+$", options: .regularExpression) != nil }
        precondition(!valid.isEmpty, "At least one valid bundle identifier is required")
        let ids = valid.map { "identifier \"\($0)\"" }.joined(separator: " or ")
        return "anchor apple generic and certificate leaf[subject.OU] = \"\(team)\" and (\(ids))"
            + " and !entitlement[\"com.apple.security.get-task-allow\"]"
            + " and !entitlement[\"com.apple.security.cs.disable-library-validation\"]"
            + " and !entitlement[\"com.apple.security.cs.allow-dyld-environment-variables\"]"
    }
}
