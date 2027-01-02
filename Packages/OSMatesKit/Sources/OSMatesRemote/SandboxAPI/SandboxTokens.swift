import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// The tokens the SDK reaches one sandbox's programs and files with. They live in memory alone: after the helper starts
// again the SDK gets a 401 and asks for another.
final class SandboxTokens: Sendable {
    struct Access: Hashable, Sendable {
        // The token of the person's that asked for it, whose session its requests run in: revoked, it ends them too.
        var owner: RemoteTokenDigest
        var sandbox: UUID
        var expiresAt: Date
    }

    static let prefix = "osb_"
    static let lifetime: TimeInterval = 60 * 60
    static let most = 4096

    private let now: @Sendable () -> Date
    private let held = Mutex<[RemoteTokenDigest: Access]>([:])

    init(now: @escaping @Sendable () -> Date) {
        self.now = now
    }

    var count: Int { held.withLock { $0.count } }

    func make(
        for sandbox: UUID, owner: RemoteTokenDigest, lasting lifetime: TimeInterval = SandboxTokens.lifetime
    ) -> (secret: RemoteTokenSecret, expiresAt: Date) {
        let secret = RemoteTokenSecret.make(prefix: Self.prefix)
        let at = now()
        // Whole seconds, as the answer says it.
        let expiresAt = Date(timeIntervalSince1970: (at.timeIntervalSince1970 + lifetime).rounded(.down))
        held.withLock { held in
            held = held.filter { $0.value.expiresAt > at }
            if held.count >= Self.most, let oldest = held.min(by: { $0.value.expiresAt < $1.value.expiresAt })?.key {
                held[oldest] = nil
            }
            held[secret.digest] = Access(owner: owner, sandbox: sandbox, expiresAt: expiresAt)
        }
        return (secret, expiresAt)
    }

    // Found by its digest, so how long that takes tells nothing of a secret.
    func access(_ secret: RemoteTokenSecret) -> Access? {
        let digest = secret.digest
        return held.withLock { held in
            guard let access = held[digest] else { return nil }
            guard access.expiresAt > now() else {
                held[digest] = nil
                return nil
            }
            return access
        }
    }

    func forget(_ sandbox: UUID, of owner: RemoteTokenDigest) {
        held.withLock { $0 = $0.filter { $0.value.sandbox != sandbox || $0.value.owner != owner } }
    }

    static func bearer(_ head: HTTPHead, prefix: String) -> RemoteTokenSecret? {
        let values = head.values("Authorization")
        guard values.count == 1, let value = values.first else { return nil }
        let parts = value.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
        guard parts.count == 2, parts[0].caseInsensitiveCompare("Bearer") == .orderedSame else { return nil }
        return RemoteTokenSecret(parts[1].trimmingCharacters(in: .whitespaces), prefix: prefix)
    }
}
