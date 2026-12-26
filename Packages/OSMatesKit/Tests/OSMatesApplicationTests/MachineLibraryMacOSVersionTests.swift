import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// ADR-0292: osmatesd downloads the release of macOS chosen, and Virtualization decides on it once it is here.
@Suite(.timeLimit(.minutes(1))) struct MachineLibraryMacOSVersionTests {
    let store = FakeMachineStore()
    let images = FakeImageProvider()
    let restoreImages = FakeRestoreImageCatalog()
    let library: MachineLibrary
    let release = MacOSRelease.of(MacOSVersion(26, 6, 2))!

    init() {
        library = .fake(
            store: store, images: images, restoreImages: restoreImages, secrets: FakeSecretStore(), host: .fake)
    }

    func request(_ version: MacOSVersion) -> MachineRequest {
        var request = MachineRequest(
            name: "mac", image: RestoreImage.catalogID, cpuCount: 4, memorySize: 8 << 30, diskSize: 64 << 30)
        request.macOSVersion = version
        return request
    }

    func loads(_ build: String) {
        var image = release.restoreImage
        image.build = build
        image.minimumCPUCount = 2
        image.minimumMemorySize = 4 << 30
        restoreImages.setFile(image)
    }

    @Test func downloadsTheReleaseAndKeepsItsOwnMinimums() async throws {
        loads(release.build)
        let creation = try await library.beginCreation(request(release.version), file: nil)
        let (staged, machine, _) = try await library.stageMacOS(creation) { _ in }

        #expect(await images.requests == ["macos-\(release.build)"])
        #expect(machine.source?.version == "26.6.2" && machine.source?.build == release.build)
        #expect(machine.requirements?.memorySize == 4 << 30)
        #expect(staged.restoreImage?.url == release.url)
        #expect(staged.macOSLocale == nil)
        #expect(try await library.setUpSpec(for: staged, machine: machine) == nil, "Setup Assistant asks")
    }

    @Test func refusesAFileThatHoldsAnotherBuild() async throws {
        loads("25G1")
        let creation = try await library.beginCreation(request(release.version), file: nil)
        await #expect(
            throws: ServiceError.imageUnavailable(
                "\(release.url.lastPathComponent) holds build 25G1, not \(release.build).")
        ) {
            _ = try await library.stageMacOS(creation) { _ in }
        }
    }

    @Test func saysWhatVirtualizationRefuses() async throws {
        restoreImages.refuseFiles(as: .needsHostUpdate)
        let creation = try await library.beginCreation(request(release.version), file: nil)
        await #expect(
            throws: ServiceError.restoreImageRefused(
                creation: "mac", file: release.url.lastPathComponent, .needsHostUpdate)
        ) {
            _ = try await library.stageMacOS(creation) { _ in }
        }
    }

    // Apple's newest for this Mac is 27.0.1 in the fakes.
    @Test func refusesAReleaseNewerThanApplesNewestBeforeItsDownload() async throws {
        let newer = try #require(MacOSRelease.catalog.first)
        var request = request(newer.version)
        request.password = "secret"
        let creation = try await library.beginCreation(request, file: nil)
        await #expect(
            throws: ServiceError.restoreImageRefused(
                creation: "mac", file: newer.url.lastPathComponent, .needsHostUpdate)
        ) {
            _ = try await library.stageMacOS(creation) { _ in }
        }
        #expect(await images.requests.isEmpty)
    }

    @Test func goesOnWithoutApplesAnswer() async throws {
        restoreImages.refuseLatest("offline")
        loads(release.build)
        let creation = try await library.beginCreation(request(release.version), file: nil)
        _ = try await library.stageMacOS(creation) { _ in }
        #expect(await images.requests == ["macos-\(release.build)"])
    }

    @Test func anIPSWHandedToGoOnReplacesTheVersion() async throws {
        var creation = try await library.beginCreation(request(release.version), file: nil)
        let file = try FakeHandedFiles.make(Data("IPSW".utf8), named: "a.ipsw")
        creation = try await library.receiveInstallationFile(file, for: creation) { _ in }
        #expect(creation.request.macOSVersion == nil && creation.request.installationFileName == "a.ipsw")
    }

    @Test func estimatesTheChosenRelease() async throws {
        await images.setSize(20 << 30, of: release.url)
        let estimate = try await library.estimate(
            template: "macos", diskSize: 64 << 30, file: nil, macOSVersion: release.version)
        #expect(estimate.download == 20 << 30)
        #expect(await images.sizeRequests == [release.url])
    }
}
