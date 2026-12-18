import CryptoKit
import Foundation

// This Mac's own keys (ADR-0260 point 15): a P-256 key agreement key and a P-256 signing key, in the Secure Enclave or,
// in a build without osmatesd's profile, in software, and its device ID, 16 random bytes made with them.
public struct DeviceKeys: Sendable {
    public enum Kind: String, Codable, Hashable, Sendable, CaseIterable {
        case secureEnclave, software
    }

    public static let deviceIDSize = 16

    public let deviceID: Data
    public let kind: Kind
    public let agreementKey: any JOSEAgreementKey
    public let signingKey: any JOSESigningKey

    public init(deviceID: Data, kind: Kind, agreementKey: any JOSEAgreementKey, signingKey: any JOSESigningKey) {
        self.deviceID = deviceID
        self.kind = kind
        self.agreementKey = agreementKey
        self.signingKey = signingKey
    }

    public static func makeDeviceID() -> Data {
        SymmetricKey(size: .bits128).withUnsafeBytes { Data($0) }
    }

    public var recipient: KeyProtector.Recipient { KeyProtector.Recipient(agreementKey.publicKey) }
    public var signerKID: String { JWK(signingKey.publicKey).thumbprint }
}
