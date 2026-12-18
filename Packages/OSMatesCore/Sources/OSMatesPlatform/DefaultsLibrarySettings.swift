import Foundation
import OSMatesApplication
import OSMatesDomain

// In osmatesd's own defaults, nil suite, or a test's suite: UserDefaults isn't Sendable, so it keeps the name
// (ADR-0124).
public struct DefaultsLibrarySettings: LibrarySettings {
    public static let backsUpMachinesKey = "BacksUpMachines"

    private let suite: String?

    public init(suite: String? = nil) {
        self.suite = suite
    }

    var defaults: UserDefaults? {
        guard let suite else { return .standard }
        return UserDefaults(suiteName: suite)
    }

    public var backsUpMachines: Bool {
        defaults?.bool(forKey: Self.backsUpMachinesKey) ?? false
    }

    public func setBacksUpMachines(_ on: Bool) {
        defaults?.set(on, forKey: Self.backsUpMachinesKey)
    }

    public static let recoveryKeyOfferKey = "RecoveryKeyOffer"
    public static let madeRecoveryKeyOffersKey = "MadeRecoveryKeyOffers"

    public var recoveryKeyOffer: RecoveryKeyOffer? {
        defaults?.string(forKey: Self.recoveryKeyOfferKey).flatMap(RecoveryKeyOffer.init(rawValue:))
    }

    public var madeRecoveryKeyOffers: Set<RecoveryKeyOffer> {
        Set((defaults?.stringArray(forKey: Self.madeRecoveryKeyOffersKey) ?? []).compactMap(RecoveryKeyOffer.init))
    }

    public func setRecoveryKeyOffer(_ offer: RecoveryKeyOffer?, made: Set<RecoveryKeyOffer>) {
        defaults?.set(offer?.rawValue, forKey: Self.recoveryKeyOfferKey)
        defaults?.set(made.map(\.rawValue).sorted(), forKey: Self.madeRecoveryKeyOffersKey)
    }

    public static let storeRecoveryOfferKey = "StoreRecoveryOffer"

    public var storeRecoveryOffer: StoreRecoveryOffer? {
        defaults?.data(forKey: Self.storeRecoveryOfferKey).flatMap {
            try? JSONDecoder().decode(StoreRecoveryOffer.self, from: $0)
        }
    }

    public func setStoreRecoveryOffer(_ offer: StoreRecoveryOffer?) {
        defaults?.set(offer.flatMap { try? JSONEncoder().encode($0) }, forKey: Self.storeRecoveryOfferKey)
    }
}

// The image cache's folder and a move of it that has not ended, as one JSON value: a record that cannot be read is the
// default folder (ADR-0068).
extension DefaultsLibrarySettings: ImageCacheSettings {
    public static let imageCacheKey = "ImageCache"

    public var imageCache: ImageCacheRecord {
        guard let data = defaults?.data(forKey: Self.imageCacheKey),
            let record = try? JSONDecoder().decode(ImageCacheRecord.self, from: data)
        else { return ImageCacheRecord() }
        return record
    }

    public func setImageCache(_ record: ImageCacheRecord) {
        guard let data = try? JSONEncoder().encode(record) else { return }
        defaults?.set(data, forKey: Self.imageCacheKey)
    }
}

// On until the person turns it off; the store keeps 7 checkpoints of each machine unless the defaults name another
// count (ADR-0260 points 9 and 25).
extension DefaultsLibrarySettings: RoamingSettings {
    public static let checkpointsAtShutdownKey = "CheckpointsAtShutdown"
    public static let keptCheckpointsKey = "KeptCheckpoints"

    public var checkpointsAtShutdown: Bool {
        defaults?.object(forKey: Self.checkpointsAtShutdownKey) as? Bool ?? true
    }

    public func setCheckpointsAtShutdown(_ on: Bool) {
        defaults?.set(on, forKey: Self.checkpointsAtShutdownKey)
    }

    public var keptCheckpoints: Int {
        let kept = defaults?.integer(forKey: Self.keptCheckpointsKey) ?? 0
        return kept > 0 ? kept : 7
    }
}
