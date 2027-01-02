import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

@testable import OSMatesImages

@Suite(.timeLimit(.minutes(1))) struct ContainerImagesTests {
    static let name = "acme/python"
    let images = ContainerImages(
        registries: OCIRegistries(configuration: FakeOCIRegistry.configuration, backoff: .zero))

    // Pushes one image and gives its manifest's digest.
    @discardableResult
    static func push(_ layers: [Data], to fake: FakeOCIRegistry, tag: String) throws -> OCIDigest {
        let diffIDs = layers.indices.map { OCIDigest.of(Data("tar \($0)".utf8)).description }
        let config = try JSONSerialization.data(withJSONObject: [
            "architecture": "arm64", "os": "linux", "config": ["Env": ["LANG=C"]],
            "rootfs": ["type": "layers", "diff_ids": diffIDs],
        ])
        for blob in layers + [config] {
            fake.putBlob(blob, in: name)
        }
        let manifest = try OCIManifest(
            artifactType: nil,
            config: OCIDescriptor(
                mediaType: "application/vnd.oci.image.config.v1+json", digest: OCIDigest.of(config),
                size: UInt64(config.count)),
            layers: layers.map {
                OCIDescriptor(
                    mediaType: "application/vnd.oci.image.layer.v1.tar+gzip", digest: OCIDigest.of($0),
                    size: UInt64($0.count))
            }
        ).encoded()
        let digest = OCIDigest.of(manifest)
        for reference in [tag, digest.description] {
            fake.putManifest(manifest, mediaType: OCIMediaType.imageManifest, in: name, as: reference)
        }
        return digest
    }

    static func pushIndex(_ entries: [(architecture: String, digest: OCIDigest)], to fake: FakeOCIRegistry) throws
        -> OCIDigest
    {
        let index = try JSONSerialization.data(withJSONObject: [
            "schemaVersion": 2, "mediaType": OCIMediaType.imageIndex,
            "manifests": entries.map { entry in
                [
                    "mediaType": OCIMediaType.imageManifest, "digest": entry.digest.description, "size": 1,
                    "platform": ["os": "linux", "architecture": entry.architecture],
                ] as [String: Any]
            },
        ])
        let digest = OCIDigest.of(index)
        for reference in ["3.12", digest.description] {
            fake.putManifest(index, mediaType: OCIMediaType.imageIndex, in: name, as: reference)
        }
        return digest
    }

    @Test func aTagOfSeveralPlatformsGivesTheARM64Image() async throws {
        let fake = FakeOCIRegistry()
        let arm = try Self.push([Data("one".utf8), Data("two".utf8)], to: fake, tag: "arm")
        let index = try Self.pushIndex([("amd64", OCIDigest.of(Data())), ("arm64", arm)], to: fake)

        let byTag = try await images.resolve(fake.reference(Self.name, tag: "3.12"), credential: nil)
        #expect(byTag.digest == arm)
        #expect(byTag.image.layers.map(\.stored.size) == [3, 3])
        #expect(byTag.image.defaults.environment == ["LANG=C"])

        let pinned = fake.reference(Self.name, tag: nil).pinned(to: index)
        #expect(try await images.resolve(pinned, credential: nil).digest == arm)
    }

    @Test func anImageWithoutARM64SaysWhatItIsFor() async throws {
        let fake = FakeOCIRegistry()
        _ = try Self.pushIndex([("amd64", OCIDigest.of(Data()))], to: fake)
        let reference = fake.reference(Self.name, tag: "3.12")
        await #expect(
            throws: ServiceError.imageTransfer(
                .notAContainerImage(reference: reference.description, .noARM64(platforms: ["linux/amd64"])))
        ) {
            try await images.resolve(reference, credential: nil)
        }
    }

    @Test func downloadsEachLayerOnceUnderTheGuestsName() async throws {
        let fake = FakeOCIRegistry()
        let layers = [Data("one".utf8), Data("one".utf8), Data("three".utf8)]
        try Self.push(layers, to: fake, tag: "3.12")
        let resolved = try await images.resolve(fake.reference(Self.name, tag: "3.12"), credential: nil)
        let folder = FileManager.default.temporaryDirectory.appending(path: "osmates-layers-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        try await images.download(resolved, credential: nil, into: folder) { _, total in #expect(total == 8) }
        try await images.download(resolved, credential: nil, into: folder) { _, _ in }

        let names = Set(ContainerLayerList(resolved.image).entries.map(\.file))
        #expect(try Set(FileManager.default.contentsOfDirectory(atPath: folder.path)) == names)
        #expect(names.count == 2)
        #expect(
            fake.requests.filter { $0.method == "GET" && $0.path.hasSuffix(OCIDigest.of(layers[2]).description) }.count
                == 1)
    }
}
