import Foundation

// An official release of macOS a new machine installs in place of the newest, from the restore image Apple hosts. Apple
// lists the address of its newest alone, so OSMates ships those of the current and the previous macOS (ADR-0292).
public struct MacOSRelease: Hashable, Sendable {
    public var version: MacOSVersion
    public var build: String
    public var url: URL

    // Newest first. scripts/check/macos-releases.py checks each line against Apple's file.
    public static let catalog: [MacOSRelease] = [
        apple(MacOSVersion(27, 3, 1), "26C91", "2026FallFCS/b4fd2908-58c9-4027-b19b-0a631089ba22"),
        apple(MacOSVersion(27, 3), "26C62", "2026FallFCS/4686dae0-e307-41d0-91de-505318423d84"),
        apple(MacOSVersion(27, 2, 1), "26B131", "2026FallFCS/c202a724-db7e-4d56-917b-110aa0226507"),
        apple(MacOSVersion(27, 2), "26B123", "2026FallFCS/c9671975-52db-4fb5-9af2-00217169ba8d"),
        apple(MacOSVersion(27, 0, 1), "26A434", "2026FallFCS/59241290-5d51-4ca8-9df4-31624b9a4eac"),
        apple(MacOSVersion(27, 0), "26A428", "2026FallFCS/afcfc88e-bbe6-44bf-a5da-07c56eebc06c"),
        apple(
            MacOSVersion(26, 6, 2), "25G83", "2026SummerFCS/fullrestores/140-75212/A2A24B94-1FC1-45A3-93F7-C51B02AF1F4D"
        ),
        apple(
            MacOSVersion(26, 6, 1), "25G76", "2026SummerFCS/fullrestores/140-83079/25315EF6-AEAB-4588-9774-A3723774C47F"
        ),
        apple(
            MacOSVersion(26, 6), "25G72", "2026SummerFCS/fullrestores/140-65618/10445B26-DE2C-43EC-9149-0A831602E74B"),
        apple(
            MacOSVersion(26, 5, 2), "25F84", "2026SpringFCS/fullrestores/140-24263/B95838F0-6815-4F0B-A039-156526C081AD"
        ),
        apple(
            MacOSVersion(26, 5, 1), "25F80", "2026SpringFCS/fullrestores/122-88870/E47EBB85-45F2-4E3C-B9E7-6FF7868C2FBA"
        ),
        apple(
            MacOSVersion(26, 5), "25F71", "2026SpringFCS/fullrestores/122-58869/DFB1CEEF-5619-4591-9924-E20DB2C8FED0"),
        apple(
            MacOSVersion(26, 4, 1), "25E253",
            "2026WinterFCS/fullrestores/122-28781/DCB2FF13-06CB-44C2-BCA2-DFCAF3521D46"),
        apple(
            MacOSVersion(26, 4), "25E246", "2026WinterFCS/fullrestores/122-00766/062A6121-2ABE-45D7-BCB1-72B666B6D2C2"),
        apple(
            MacOSVersion(26, 3, 2), "25D2140",
            "2026WinterFCS/fullrestores/047-94879/40A2B65E-4E49-4EAA-8BEC-62A305007488"),
        apple(
            MacOSVersion(26, 3, 1), "25D2128",
            "2026WinterFCS/fullrestores/047-88313/2E098049-1731-4415-A206-546D09301973"),
        apple(
            MacOSVersion(26, 3), "25D125", "2026WinterFCS/fullrestores/047-60229/6D5DBEA5-75A0-4BEF-ACC9-5ACF9B8DF6B7"),
        apple(MacOSVersion(26, 2), "25C56", "2025FallFCS/fullrestores/093-37399/E144C918-CF99-4BBC-B1D0-3E739B9A3F2D"),
        apple(MacOSVersion(26, 1), "25B78", "2025FallFCS/fullrestores/089-04148/791B6F00-A30B-4EB0-B2E3-257167F7715B"),
        apple(
            MacOSVersion(26, 0, 1), "25A362", "2025FallFCS/fullrestores/093-50898/60AE7E97-3E60-441B-9B34-E603C694C5C1"),
        apple(MacOSVersion(26, 0), "25A354", "2025FallFCS/fullrestores/093-37622/CE01FAB2-7F26-48EE-AEE4-5E57A7F6D8BB"),
    ]

    private static func apple(_ version: MacOSVersion, _ build: String, _ folder: String) -> MacOSRelease {
        let address = "https://updates.cdn-apple.com/\(folder)/UniversalMac_\(version)_\(build)_Restore.ipsw"
        guard let url = URL(string: address) else { preconditionFailure("\(address) is not a URL") }
        return MacOSRelease(version: version, build: build, url: url)
    }

    public static func of(_ version: MacOSVersion) -> MacOSRelease? {
        catalog.first { $0.version == version }
    }

    // Those this Mac installs: `newest` is Apple's newest for it, once Apple has answered.
    public static func offered(on host: HostMacOS, newest: RestoreImage?) -> [MacOSRelease] {
        catalog.filter { $0.problem(on: host, newest: newest) == nil }
    }

    public func problem(on host: HostMacOS, newest: RestoreImage?) -> RestoreImageProblem? {
        if let problem = restoreImage.problem(on: host) { return problem }
        guard let limit = newest.flatMap({ MacOSVersion($0.version) }), version > limit else { return nil }
        return .needsHostUpdate
    }

    // Virtualization reads the image's own minimums from the file; until then the template's stand.
    public var restoreImage: RestoreImage {
        RestoreImage(url: url, build: build, version: version.description, minimumCPUCount: 1, minimumMemorySize: 0)
    }
}
