import Foundation
import CryptoKit

/// Generates Apple Music API developer tokens: an ES256 JWT signed with a MusicKit `.p8` key.
public struct DeveloperTokenGenerator {
    private let key: P256.Signing.PrivateKey
    public let keyID: String
    public let teamID: String

    /// - Parameter privateKeyPEM: contents of the `AuthKey_XXXX.p8` file (PKCS#8 PEM).
    public init(privateKeyPEM: String, keyID: String, teamID: String) throws {
        key = try P256.Signing.PrivateKey(pemRepresentation: privateKeyPEM)
        self.keyID = keyID
        self.teamID = teamID
    }

    static func b64url(_ d: Data) -> String {
        d.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    /// Apple allows up to 6 months; a short lifetime limits the damage of a leaked token.
    public func token(now: Date = Date(), lifetime: TimeInterval = 12 * 3600) throws -> (token: String, expires: Date) {
        let exp = now.addingTimeInterval(lifetime)
        let header: [String: Any] = ["alg": "ES256", "kid": keyID, "typ": "JWT"]
        let claims: [String: Any] = ["iss": teamID, "iat": Int(now.timeIntervalSince1970), "exp": Int(exp.timeIntervalSince1970)]
        let h = Self.b64url(try JSONSerialization.data(withJSONObject: header, options: [.sortedKeys]))
        let c = Self.b64url(try JSONSerialization.data(withJSONObject: claims, options: [.sortedKeys]))
        let signingInput = "\(h).\(c)"
        let sig = try key.signature(for: Data(signingInput.utf8))   // raw r||s, as JWS ES256 requires
        return ("\(signingInput).\(Self.b64url(sig.rawRepresentation))", exp)
    }
}
