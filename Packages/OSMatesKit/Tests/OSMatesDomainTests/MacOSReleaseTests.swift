import Foundation
import OSMatesDomain
import Testing

// ADR-0292: the releases of macOS OSMates offers, and what a request for one asks.
struct MacOSReleaseTests {
    let host = HostCapacity(
        processorCount: 10, memorySize: 32 << 30,
        virtualization: EngineLimits(cpuCounts: 1...10, memorySizes: (128 << 20)...(28 << 30)))

    func newest(_ version: String) -> RestoreImage {
        RestoreImage(
            url: URL(filePath: "/tmp/restore.ipsw"), build: "26A434", version: version, minimumCPUCount: 2,
            minimumMemorySize: 4 << 30)
    }

    func problems(
        _ version: MacOSVersion, template: MachineTemplate = .macOS, on macOS: HostMacOS? = nil,
        restoreImage: RestoreImage? = nil, change: (inout MachineRequest) -> Void = { _ in }
    ) -> [MachineRequestProblem.Reason] {
        var host = host
        if let macOS { host.macOS = macOS }
        var request = MachineRequest(template: template, name: "mac")
        request.macOSVersion = version
        change(&request)
        return request.problems(template: template, host: host, restoreImage: restoreImage).map(\.reason)
    }

    @Test func theListIsApplesOwnFilesNewestFirst() {
        let catalog = MacOSRelease.catalog
        #expect(catalog.map(\.version) == catalog.map(\.version).sorted(by: >))
        #expect(Set(catalog.map(\.version)).count == catalog.count && Set(catalog.map(\.build)).count == catalog.count)
        for release in catalog {
            #expect(release.url.scheme == "https" && release.url.host() == "updates.cdn-apple.com")
            #expect(
                release.url.lastPathComponent == "UniversalMac_\(release.version)_\(release.build)_Restore.ipsw")
        }
        #expect(Set(catalog.map(\.version.major)).count == 2, "the current macOS and the previous one (ADR-0221)")
    }

    @Test func offersWhatTheMacInstallsUpToApplesNewest() {
        let onFloor = MacOSRelease.offered(on: .floor, newest: nil)
        #expect(!onFloor.isEmpty && onFloor.allSatisfy { $0.version.major == 26 })
        let macOS27 = HostMacOS(MacOSVersion(27))
        #expect(MacOSRelease.offered(on: macOS27, newest: nil) == MacOSRelease.catalog)
        let limited = MacOSRelease.offered(on: macOS27, newest: newest("27.0.1"))
        #expect(limited.first?.version == MacOSVersion(27, 0, 1))
    }

    @Test func anOlderReleaseAsksNoPasswordAndTakesNoLocale() {
        #expect(problems(MacOSVersion(26, 6, 2)).isEmpty)
        #expect(problems(MacOSVersion(27, 0, 1)) == [.passwordRequired])
        #expect(
            problems(MacOSVersion(26, 6, 2)) { $0.locale = LocaleChoices(region: "GB") }.contains(.localeNeedsSetUp))
    }

    @Test func refusesAVersionItCannotInstall() {
        #expect(problems(MacOSVersion(15, 6)).contains(.macOSVersionNotOffered(MacOSVersion(15, 6))))
        #expect(
            problems(MacOSVersion(27, 0, 1), on: HostMacOS(MacOSVersion(26, 5))) == [.needsMacOS(.macOS27Guests)])
        #expect(
            problems(MacOSVersion(26, 6, 2)) { $0.installationFileName = "a.ipsw" }.contains(.macOSVersionWithFile))
        #expect(
            problems(MacOSVersion(26, 6, 2), template: MachineTemplate.named("debian-13")!)
                == [.macOSVersionNotForTemplate])
    }

    @Test func aCreationThatHoldsItsImageGoesOnAfterTheListDropsIt() {
        #expect(problems(MacOSVersion(25, 9), restoreImage: newest("26.6.2")).isEmpty)
    }

    // The form shows a problem beside the pop-up, not beside a file it doesn't ask.
    @Test func theXcodeTemplateRefusesAnOlderReleaseBesideTheVersion() throws {
        let xcode = try #require(MachineTemplate.named(MachineTemplate.macOSXcodeID))
        var request = MachineRequest(template: xcode, name: "xcode")
        request.macOSVersion = MacOSVersion(26, 6, 2)
        let problem = request.problems(template: xcode, host: host).first { $0.reason == .xcodeNeedsSetUp }
        #expect(problem?.field == .image)
    }

    @Test func theErrorNamesTheReleases() {
        let text = MachineRequestProblem(.image, .macOSVersionNotOffered(MacOSVersion(15, 6))).description
        #expect(text.hasPrefix("OSMates has no macOS 15.6. It has ") && text.contains("26.6.2"))
    }

    @Test func aRequestWithoutAVersionReadsAsTheNewest() throws {
        let request = MachineRequest(template: .macOS, name: "mac")
        let written = try JSONEncoder().encode(request)
        #expect(!String(decoding: written, as: UTF8.self).contains("macOSVersion"))
        #expect(try JSONDecoder().decode(MachineRequest.self, from: written).macOSVersion == nil)
    }
}
