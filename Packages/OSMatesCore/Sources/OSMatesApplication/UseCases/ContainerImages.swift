import Foundation
import OSMatesDomain

// A container image in its registry: what its reference names now, and its layers on disk (ADR-0303).
public struct ResolvedContainerImage: Hashable, Sendable {
    public var reference: RegistryReference
    // Of the arm64 manifest, which one tag of an index for several platforms leads to.
    public var digest: OCIDigest
    public var image: ContainerImage

    public init(reference: RegistryReference, digest: OCIDigest, image: ContainerImage) {
        self.reference = reference
        self.digest = digest
        self.image = image
    }
}

public struct ContainerImages: Sendable {
    private let registries: any ImageRegistries

    public init(registries: any ImageRegistries) {
        self.registries = registries
    }

    // A reference pinned by digest may name the index or the arm64 manifest itself.
    public func resolve(_ reference: RegistryReference, credential: RegistryCredential?) async throws
        -> ResolvedContainerImage
    {
        let registry = registries.repository(reference, credential: credential)
        var fetched = try await manifest(reference.manifestReference, of: reference, in: registry)
        if let pinned = reference.digest {
            try check(fetched, is: pinned, reference)
        }
        do {
            if Self.isIndex(fetched) {
                let digest = try ContainerImageIndex.decode(fetched.data).linuxARM64()
                fetched = try await manifest(digest.description, of: reference, in: registry)
                try check(fetched, is: digest, reference)
            }
            guard let manifest = try? OCIManifest.decode(fetched.data) else {
                throw ContainerImageError.malformed("its manifest can't be read")
            }
            let described = try ContainerImage.checkedConfig(of: manifest)
            let config = try await registry.blob(described.digest, size: described.size)
            guard OCIDigest.of(config) == described.digest else {
                throw ServiceError.imageTransfer(
                    .digestMismatch(reference: reference.description, digest: described.digest.description))
            }
            return ResolvedContainerImage(
                reference: reference, digest: fetched.digest,
                image: try ContainerImage(manifest: manifest, config: config)
            )
        } catch let error as ContainerImageError {
            throw ServiceError.imageTransfer(.notAContainerImage(reference: reference.description, error))
        }
    }

    // The layers into `folder`, each under the name the guest's list gives it.
    public func download(
        _ resolved: ResolvedContainerImage, credential: RegistryCredential?, into folder: URL,
        progress: @escaping @Sendable (_ received: UInt64, _ total: UInt64) -> Void
    ) async throws {
        let registry = registries.repository(resolved.reference, credential: credential)
        var layers: [String: OCIDescriptor] = [:]
        for layer in resolved.image.layers {
            layers[ContainerLayerList.file(of: layer)] = layer.stored
        }
        let total = layers.values.reduce(UInt64(0)) { $0 + $1.size }
        var before: UInt64 = 0
        for (name, layer) in layers.sorted(by: { $0.key < $1.key }) {
            try Task.checkCancellation()
            let start = before
            try await registry.download(layer, to: folder.appending(path: name)) { progress(start + $0, total) }
            before += layer.size
            progress(before, total)
        }
    }

    private func manifest(_ name: String, of reference: RegistryReference, in registry: any ImageRegistry) async throws
        -> FetchedManifest
    {
        try await registry.manifest(name, limit: ContainerImageFormat.largestManifest)
    }

    private func check(_ fetched: FetchedManifest, is digest: OCIDigest, _ reference: RegistryReference) throws {
        guard fetched.digest == digest else {
            throw ServiceError.imageTransfer(
                .digestMismatch(reference: reference.description, digest: digest.description))
        }
    }

    // By the type the registry answers with, else the one the document gives itself.
    private static func isIndex(_ fetched: FetchedManifest) -> Bool {
        struct Typed: Decodable { var mediaType: String? }
        let answered = fetched.mediaType?.split(separator: ";").first.map {
            $0.trimmingCharacters(in: .whitespaces).lowercased()
        }
        let own = (try? JSONDecoder().decode(Typed.self, from: fetched.data))?.mediaType
        let indexes = [OCIMediaType.imageIndex, OCIMediaType.dockerManifestList]
        return [answered, own].contains { $0.map(indexes.contains) == true }
    }
}
