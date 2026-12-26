import Darwin
import OSMatesDomain

public enum HostClocks {
    // No change of the Mac's date moves either clock.
    public static func uptime() -> HostUptime {
        HostUptime(
            awake: .nanoseconds(Int64(clock_gettime_nsec_np(CLOCK_UPTIME_RAW))),
            total: .nanoseconds(Int64(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW))))
    }
}
