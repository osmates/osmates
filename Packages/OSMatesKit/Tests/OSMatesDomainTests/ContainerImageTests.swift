import Foundation
import OSMatesDomain
import Testing

@Suite struct ContainerImageTests {
    static func digest(_ byte: UInt8) -> OCIDigest { OCIDigest.of(Data([byte])) }

    static func index(_ entries: [(platform: String, digest: OCIDigest)]) -> Data {
        let manifests = entries.map { entry in
            let parts = entry.platform.split(separator: "/")
            let variant = parts.count > 2 ? #","variant":"\#(parts[2])""# : ""
            return """
                {"mediaType":"\(OCIMediaType.imageManifest)","digest":"\(entry.digest)","size":7,
                 "platform":{"os":"\(parts[0])","architecture":"\(parts[1])"\(variant)}}
                """
        }
        return Data(#"{"schemaVersion":2,"manifests":[\#(manifests.joined(separator: ","))]}"#.utf8)
    }

    static func manifest(
        layers: Int = 2, type: String = "application/vnd.oci.image.layer.v1.tar+gzip", size: UInt64 = 10
    ) -> OCIManifest {
        OCIManifest(
            artifactType: nil,
            config: OCIDescriptor(
                mediaType: "application/vnd.oci.image.config.v1+json", digest: digest(0), size: 100),
            layers: (0..<layers).map { OCIDescriptor(mediaType: type, digest: digest(UInt8($0)), size: size) })
    }

    static func config(architecture: String = "arm64", layers: Int = 2, execution: String = "{}") -> Data {
        let diffIDs = (0..<layers).map { #""\#(digest(UInt8(100 + $0)))""# }.joined(separator: ",")
        return Data(
            """
            {"architecture":"\(architecture)","os":"linux","config":\(execution),
             "rootfs":{"type":"layers","diff_ids":[\(diffIDs)]}}
            """.utf8)
    }

    @Test(arguments: ["linux/arm64", "linux/arm64/v8"])
    func anIndexGivesItsLinuxImageForARM64(platform: String) throws {
        let data = Self.index([
            ("linux/amd64", Self.digest(1)), ("windows/arm64", Self.digest(2)), (platform, Self.digest(3)),
            ("unknown/unknown", Self.digest(4)),
        ])
        #expect(try ContainerImageIndex.decode(data).linuxARM64() == Self.digest(3))
    }

    @Test func anIndexWithoutARM64NamesWhatItHas() throws {
        let index = try ContainerImageIndex.decode(
            Self.index([
                ("linux/amd64", Self.digest(1)), ("linux/arm/v7", Self.digest(2)), ("linux/arm64/v9", Self.digest(3)),
                ("unknown/unknown", Self.digest(4)),
            ]))
        #expect(throws: ContainerImageError.noARM64(platforms: ["linux/amd64", "linux/arm/v7", "linux/arm64/v9"])) {
            try index.linuxARM64()
        }
    }

    @Test func theConfigGivesTheLayersTheirContentsAndTheProgramsTheirDefaults() throws {
        let image = try ContainerImage(
            manifest: Self.manifest(),
            config: Self.config(execution: #"{"Env":["PATH=/usr/bin","LANG=C"],"User":"app","WorkingDir":"/srv"}"#))
        #expect(image.layers.map(\.stored.digest) == [Self.digest(0), Self.digest(1)])
        #expect(image.layers.map(\.diffID) == [Self.digest(100), Self.digest(101)])
        #expect(image.storedSize == 20)
        #expect(
            image.defaults == ContainerDefaults(environment: ["PATH=/usr/bin", "LANG=C"], user: "app", folder: "/srv"))
    }

    @Test func emptyDefaultsAreNone() throws {
        let image = try ContainerImage(
            manifest: Self.manifest(), config: Self.config(execution: #"{"User":"","WorkingDir":"","Env":null}"#))
        #expect(image.defaults == ContainerDefaults())
    }

    @Test func anImageForAnotherProcessorIsRefused() {
        #expect(throws: ContainerImageError.noARM64(platforms: ["linux/amd64"])) {
            try ContainerImage(manifest: Self.manifest(), config: Self.config(architecture: "amd64"))
        }
    }

    @Test(arguments: [
        (manifest(layers: 1), config()),
        (manifest(layers: 0), config(layers: 0)),
        (manifest(layers: 128), config(layers: 128)),
        (manifest(type: "application/vnd.osmates.machine.chunk"), config()),
        (manifest(size: .max), config()),
        (manifest(layers: 1, size: 5_000_000_000_000_000_000), config(layers: 1)),
        (manifest(size: ContainerImageFormat.largestImage / 2 + 1), config()),
        (manifest(), Data("{}".utf8)),
    ])
    func aManifestThatDoesNotFitItsConfigIsRefused(manifest: OCIManifest, config: Data) {
        #expect {
            try ContainerImage(manifest: manifest, config: config)
        } throws: {
            guard case ContainerImageError.malformed = $0 else { return false }
            return true
        }
    }

    @Test func theConfigMustBeOneAndSmall() throws {
        var manifest = Self.manifest()
        #expect(try ContainerImage.checkedConfig(of: manifest) == manifest.config)
        manifest.config.size = UInt64(ContainerImageFormat.largestConfig) + 1
        #expect(throws: ContainerImageError.self) { try ContainerImage.checkedConfig(of: manifest) }
        manifest.config.size = 1
        manifest.config.mediaType = OCIMediaType.empty
        #expect(throws: ContainerImageError.self) { try ContainerImage.checkedConfig(of: manifest) }
    }

    @Test func theGuestReadsTheLayersLowestFirst() throws {
        let image = try ContainerImage(
            manifest: Self.manifest(), config: Self.config(execution: #"{"WorkingDir":"/srv"}"#))
        let text = String(decoding: try JSONEncoder.sorted().encode(ContainerLayerList(image)), as: UTF8.self)
        let entries = zip([0, 1], [100, 101]).map { stored, diff in
            #"{"diffId":"\#(Self.digest(UInt8(diff)))","file":"\#(Self.digest(UInt8(stored)).hex)"}"#
        }
        #expect(text == #"{"folder":"\/srv","layers":[\#(entries.joined(separator: ","))]}"#)
    }

    @Test func aProgramTakesTheImagesDefaultsWhereItsRequestNamesNone() {
        let image = ContainerDefaults(
            environment: ["PATH=/app/bin", "MODE=fast", "EMPTY=", "broken"], user: "1000:1000", folder: "/app")

        let plain = image.applied(to: GuestProcessRequest(["env"], environment: ["MODE": "slow"]))
        #expect(plain.environment == ["PATH": "/app/bin", "MODE": "slow", "EMPTY": ""])
        #expect(plain.user == "1000:1000" && plain.workingDirectory == "/app")

        let named = image.applied(to: GuestProcessRequest(["env"], workingDirectory: "/tmp", user: "root"))
        #expect(named.user == "root" && named.workingDirectory == "/tmp")
        #expect(image.applied(to: GuestProcessRequest(["env"], user: "root")).workingDirectory == nil)
        #expect(ContainerDefaults().applied(to: GuestProcessRequest(["env"])).workingDirectory == "/")
    }

    @Test func aTemplatesNameComesFromItsImage() throws {
        func name(_ text: String) throws -> String {
            ContainerTemplate.name(of: try RegistryReference(parsing: text), avoiding: MachineNameIndex([]))
        }
        #expect(try name("python:3.12-slim") == "python-3-12-slim")
        #expect(try name("ghcr.io/acme/tools_ci:v2") == "tools-ci-v2")
        #expect(
            ContainerTemplate.location(of: try RegistryReference(parsing: "python"))
                == "docker.io/library/python:latest")
    }
}
