import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesPresentation
import OSMatesTesting
import Testing

// ADR-0292: New Machine offers Apple's newest macOS and its other releases this Mac installs.
extension MachineCreatorModelTests {
    @Test func theNewestMacOSIsTheDefault() async throws {
        let model = try await makeModel()
        await model.load()
        try choose("macos", in: model)
        #expect(model.takesMacOSVersion && model.macOSVersion == nil && model.request?.macOSVersion == nil)
        #expect(model.restoreImage == model.latestRestoreImage)
        let versions = model.macOSReleases.map(\.version)
        #expect(versions.first == MacOSVersion(27), "27.0.1 is the newest here, and an item of its own")
        #expect(versions.contains(MacOSVersion(26, 6, 2)))
    }

    @Test func anOlderReleaseLeavesTheAccountToSetupAssistant() async throws {
        let model = try await makeModel()
        await model.load()
        try choose("macos", in: model)
        #expect(model.takesPassword)
        model.macOSVersion = MacOSVersion(26, 6, 2)
        #expect(!model.setsUpMacOS && model.hostSetsUpMacOS && !model.takesPassword)
        #expect(model.request?.macOSVersion == MacOSVersion(26, 6, 2) && model.restoreImage?.build == "25G83")
        #expect(!model.problems(for: .password).contains { $0.reason == .passwordRequired })
    }

    @Test func aMacThatCannotRunTheNewestStillInstallsAnOlderOne() async throws {
        let model = try await makeModel(host: .fakeOnTheFloor)
        await model.load()
        try choose("macos", in: model)
        #expect(model.macOSReleases.allSatisfy { $0.version.major == 26 })
        try await eventually { model.isEstimateCurrent }
        #expect(!model.canCreate && !model.macOS27NeedsMacOS)
        model.macOSVersion = MacOSVersion(26, 4)
        #expect(model.macOS27NeedsMacOS)
        try await eventually { model.canCreate }
    }

    @Test func anotherSystemForgetsTheVersion() async throws {
        let model = try await makeModel()
        try choose("macos", in: model)
        model.macOSVersion = MacOSVersion(26, 6, 2)
        try choose("macos-file", in: model)
        #expect(!model.takesMacOSVersion && model.macOSVersion == nil && model.request?.macOSVersion == nil)
    }
}
