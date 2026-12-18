import OSMatesApplication
import OSMatesDomain
import Synchronization

// osmatesd's library settings in memory, with every change a test made.
public final class FakeLibrarySettings: LibrarySettings, ImageCacheSettings {
    private let state: Mutex<(backsUp: Bool, changes: [Bool])>
    private let cache: Mutex<(record: ImageCacheRecord, writes: Int)>

    public init(backsUpMachines: Bool = false, imageCache: ImageCacheRecord = ImageCacheRecord()) {
        state = Mutex((backsUpMachines, []))
        cache = Mutex((imageCache, 0))
    }

    public var imageCache: ImageCacheRecord {
        cache.withLock { $0.record }
    }

    public var imageCacheWrites: Int {
        cache.withLock { $0.writes }
    }

    public func setImageCache(_ record: ImageCacheRecord) {
        cache.withLock {
            $0.record = record
            $0.writes += 1
        }
    }

    public var backsUpMachines: Bool {
        state.withLock { $0.backsUp }
    }

    private let offers = Mutex<(offer: RecoveryKeyOffer?, made: Set<RecoveryKeyOffer>)>((nil, []))

    public var recoveryKeyOffer: RecoveryKeyOffer? {
        offers.withLock { $0.offer }
    }

    public var madeRecoveryKeyOffers: Set<RecoveryKeyOffer> {
        offers.withLock { $0.made }
    }

    public func setRecoveryKeyOffer(_ offer: RecoveryKeyOffer?, made: Set<RecoveryKeyOffer>) {
        offers.withLock { $0 = (offer, made) }
    }

    private let storeOffer = Mutex<StoreRecoveryOffer?>(nil)

    public var storeRecoveryOffer: StoreRecoveryOffer? {
        storeOffer.withLock { $0 }
    }

    public func setStoreRecoveryOffer(_ offer: StoreRecoveryOffer?) {
        storeOffer.withLock { $0 = offer }
    }

    public var changes: [Bool] {
        state.withLock { $0.changes }
    }

    public func setBacksUpMachines(_ on: Bool) {
        state.withLock { state in
            state.backsUp = on
            state.changes.append(on)
        }
    }
}
