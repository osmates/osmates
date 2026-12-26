import Foundation
import OSMatesDomain

// View > Float on Top, which a machine's windows keep across its starts, in the worker's defaults (ADR-0288).
public struct FloatOnTopPreference: Sendable {
    private let key: String
    // nil is the process's own defaults, as `UserDefaults.standard`.
    private let suite: String?

    public init(machine: VirtualMachineID, suite: String? = nil) {
        key = "OSMates machine \(machine) floats on top"
        self.suite = suite
    }

    public var isOn: Bool {
        get { UserDefaults(suiteName: suite)?.bool(forKey: key) ?? false }
        nonmutating set {
            if newValue {
                UserDefaults(suiteName: suite)?.set(true, forKey: key)
            } else {
                UserDefaults(suiteName: suite)?.removeObject(forKey: key)
            }
        }
    }
}
