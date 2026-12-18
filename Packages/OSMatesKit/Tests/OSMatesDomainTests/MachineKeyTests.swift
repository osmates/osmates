import CryptoKit
import Foundation
import Testing

@testable import OSMatesDomain

// The associated data of ADR-0260 point 14.
@Suite struct MachineKeyTests {
    @Test func associatedDataPutsEachFieldAfterItsLength() {
        #expect(
            AssociatedData.joined([Data("ab".utf8), Data(), Data([1])]).hexText == "000000026162000000000000000101")
    }
}
