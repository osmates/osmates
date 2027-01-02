import Foundation

// A container image as its registry gives it (ADR-0303), by the OCI Image Spec 1.1 and Docker's schema 2. A registry is
// untrusted, so what it names is checked whole before a layer is downloaded.
public enum ContainerImageFormat {
    public static let largestManifest = 4 << 20
    public static let largestConfig = 4 << 20
    // Docker's and containerd's overlay mounts take at most 127 layers, so no image that runs there has more.
    public static let mostLayers = 127
    // Of the layers as the registry stores them; the disk they go to is never as large.
    public static let largestImage: UInt64 = 1 << 40

    public static let configTypes: Set = [
        "application/vnd.oci.image.config.v1+json", "application/vnd.docker.container.image.v1+json",
    ]
    public static let layerTypes: Set = [
        "application/vnd.oci.image.layer.v1.tar", "application/vnd.oci.image.layer.v1.tar+gzip",
        "application/vnd.oci.image.layer.v1.tar+zstd", "application/vnd.docker.image.rootfs.diff.tar",
        "application/vnd.docker.image.rootfs.diff.tar.gzip", "application/vnd.docker.image.rootfs.diff.tar.zstd",
    ]
}

public enum ContainerImageError: Error, Codable, Hashable, Sendable {
    // The platforms it has, such as `linux/amd64`.
    case noARM64(platforms: [String])
    case malformed(String)

    var reason: String {
        switch self {
        case .noARM64(let platforms) where platforms.isEmpty: "it has no image for Linux on arm64"
        case .noARM64(let platforms): "it is for \(platforms.formatted(.list(type: .and))), not Linux on arm64"
        case .malformed(let reason): reason
        }
    }
}

// The platform of an index's entry (OCI Image Spec, image-index.md).
public struct OCIPlatform: Codable, Hashable, Sendable, CustomStringConvertible {
    public var architecture: String
    public var os: String
    public var variant: String?

    public init(architecture: String, os: String, variant: String? = nil) {
        self.architecture = architecture
        self.os = os
        self.variant = variant
    }

    public var description: String {
        [os, architecture, variant].compactMap(\.self).joined(separator: "/")
    }

    // Every arm64 image is for version 8 of the architecture unless it names a later one, which a Mac may not run.
    var isLinuxARM64: Bool {
        os == "linux" && architecture == "arm64" && (variant == nil || variant == "v8")
    }
}

// The index or manifest list a tag usually names.
public struct ContainerImageIndex: Decodable, Hashable, Sendable {
    public struct Entry: Decodable, Hashable, Sendable {
        public var mediaType: String
        public var digest: OCIDigest
        public var size: UInt64
        public var platform: OCIPlatform?
    }

    public var manifests: [Entry]

    public static func decode(_ data: Data) throws(ContainerImageError) -> ContainerImageIndex {
        do {
            return try JSONDecoder().decode(ContainerImageIndex.self, from: data)
        } catch {
            throw .malformed("its index can't be read")
        }
    }

    // The first that fits, as the specification asks of an index with several.
    public func linuxARM64() throws(ContainerImageError) -> OCIDigest {
        let manifests = manifests.filter {
            $0.mediaType == OCIMediaType.imageManifest || $0.mediaType == OCIMediaType.dockerManifest
        }
        if let entry = manifests.first(where: { $0.platform?.isLinuxARM64 == true }) {
            return entry.digest
        }
        // BuildKit files an image's attestations under `unknown/unknown`.
        let platforms = manifests.compactMap(\.platform).filter { $0.os != "unknown" }.map(\.description)
        throw .noARM64(platforms: platforms)
    }
}

// What a program run in the image gets when it names none of its own (OCI Image Spec, config.md).
public struct ContainerDefaults: Codable, Hashable, Sendable {
    // `NAME=value`, in the image's order.
    public var environment: [String]
    // `user`, `uid`, `user:group` or `uid:gid`; nil is root.
    public var user: String?
    // Nil is the root folder.
    public var folder: String?

    public init(environment: [String] = [], user: String? = nil, folder: String? = nil) {
        self.environment = environment
        self.user = user
        self.folder = folder
    }

    // A program as the image runs it, where its request names nothing of its own. A request's user keeps that account's
    // folder, which the image's may not be open to.
    public func applied(to request: GuestProcessRequest) -> GuestProcessRequest {
        var request = request
        let image = environment.compactMap { variable -> (String, String)? in
            guard let equals = variable.firstIndex(of: "="), equals != variable.startIndex else { return nil }
            return (String(variable[..<equals]), String(variable[variable.index(after: equals)...]))
        }
        request.environment = Dictionary(image) { _, last in last }.merging(request.environment) { _, own in own }
        if request.user == nil {
            request.workingDirectory = request.workingDirectory ?? folder ?? "/"
            request.user = user
        }
        return request
    }
}

public struct ContainerImage: Hashable, Sendable {
    public struct Layer: Hashable, Sendable {
        // The bytes the registry stores, and the digest of the tar they hold.
        public var stored: OCIDescriptor
        public var diffID: OCIDigest

        public init(stored: OCIDescriptor, diffID: OCIDigest) {
            self.stored = stored
            self.diffID = diffID
        }
    }

    public var layers: [Layer]
    public var defaults: ContainerDefaults

    public var storedSize: UInt64 {
        layers.reduce(0) { $0 + $1.stored.size }
    }

    // Before the config is fetched: that it is one, and of a size worth reading.
    public static func checkedConfig(of manifest: OCIManifest) throws(ContainerImageError) -> OCIDescriptor {
        guard ContainerImageFormat.configTypes.contains(manifest.config.mediaType) else {
            throw .malformed("it holds \(manifest.config.mediaType), not a container image")
        }
        guard manifest.config.size <= ContainerImageFormat.largestConfig else {
            throw .malformed("its config is too large")
        }
        return manifest.config
    }

    public init(manifest: OCIManifest, config data: Data) throws(ContainerImageError) {
        let config: Config
        do {
            config = try JSONDecoder().decode(Config.self, from: data)
        } catch {
            throw .malformed("its config can't be read")
        }
        let platform = OCIPlatform(architecture: config.architecture, os: config.os, variant: config.variant)
        guard platform.isLinuxARM64 else { throw .noARM64(platforms: [platform.description]) }
        let diffIDs = config.rootfs.diffIDs
        guard !diffIDs.isEmpty, diffIDs.count == manifest.layers.count else {
            throw .malformed("its config names \(diffIDs.count) layers and its manifest \(manifest.layers.count)")
        }
        guard diffIDs.count <= ContainerImageFormat.mostLayers else {
            throw .malformed("it has more than \(ContainerImageFormat.mostLayers) layers")
        }
        var size: UInt64 = 0
        for layer in manifest.layers {
            guard ContainerImageFormat.layerTypes.contains(layer.mediaType) else {
                throw .malformed("it has a layer of type \(layer.mediaType)")
            }
            guard layer.size <= ContainerImageFormat.largestImage - size else {
                throw .malformed("its layers are too large")
            }
            size += layer.size
        }
        layers = zip(manifest.layers, diffIDs).map { Layer(stored: $0, diffID: $1) }
        defaults = ContainerDefaults(
            environment: config.config?.environment ?? [], user: config.config?.user.flatMap { $0.isEmpty ? nil : $0 },
            folder: config.config?.folder.flatMap { $0.isEmpty ? nil : $0 })
    }

    private struct Config: Decodable {
        struct Execution: Decodable {
            var environment: [String]?
            var user: String?
            var folder: String?

            enum CodingKeys: String, CodingKey {
                case environment = "Env"
                case user = "User"
                case folder = "WorkingDir"
            }
        }

        struct RootFS: Decodable {
            var diffIDs: [OCIDigest]

            enum CodingKeys: String, CodingKey {
                case diffIDs = "diff_ids"
            }
        }

        var architecture: String
        var os: String
        var variant: String?
        var config: Execution?
        var rootfs: RootFS
    }
}

// What the machine that unpacks the layers reads beside them, lowest first; `osmates-agent/src/layers.rs` has the
// other end.
public struct ContainerLayerList: Encodable, Hashable, Sendable {
    public static let fileName = "layers.json"

    enum CodingKeys: String, CodingKey {
        case entries = "layers"
        case folder
    }

    public struct Entry: Encodable, Hashable, Sendable {
        public var file: String
        public var diffId: OCIDigest
    }

    public var entries: [Entry]
    // Where the image's programs start, which its layers need not have.
    public var folder: String?

    // Two layers may be the same bytes, which are stored once.
    public init(_ image: ContainerImage) {
        entries = image.layers.map { Entry(file: Self.file(of: $0), diffId: $0.diffID) }
        folder = image.defaults.folder
    }

    public static func file(of layer: ContainerImage.Layer) -> String {
        layer.stored.digest.hex
    }
}
