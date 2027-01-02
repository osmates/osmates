import Foundation
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Synchronization
import Testing

@testable import OSMatesApplication

// The template of a container image: a job downloads its layers, one boot without a network writes them to the disk,
// and every run and clone that names the image takes it (ADR-0303).
extension VirtualMachineSupervisorTests {
    static let python = "python:3.12-slim"

    func makeContainerSupervisor(_ registry: FakeContainerRegistry) -> VirtualMachineSupervisor {
        makeSupervisor(
            library: .fake(store: store, containerImages: ContainerImages(registries: registry)))
    }

    private func makePython(
        in supervisor: VirtualMachineSupervisor, credential: RegistryCredential? = nil, worker: Int32 = 9,
        launches: Int = 1
    ) async throws -> (MachineConfiguration, MachineAssignment) {
        let image = try RegistryReference(parsing: Self.python)
        let making = Task {
            try await supervisor.containerTemplate(
                of: image, credential: credential, making: JobID(), progress: { _ in })
        }
        let (id, assignment) = try await settingUpTemplate(supervisor, worker: worker, launches: launches)
        try await sealed(id, worker: worker, in: supervisor)
        return (try await making.value, assignment)
    }

    @Test func makesAnImagesTemplateInOneBootWithoutANetwork() async throws {
        let registry = try FakeContainerRegistry()
        let supervisor = makeContainerSupervisor(registry)

        let (template, assignment) = try await makePython(in: supervisor)

        guard case .container(let boot) = assignment.spec.boot else {
            Issue.record("It boots \(assignment.spec.boot).")
            return
        }
        #expect(boot.layers == store.stagingBundle(for: template.id).layers)
        #expect(assignment.spec.network == nil && assignment.spec.display == nil && !assignment.opensWindow)
        #expect(template.isTemplate && template.isContainer && template.name == "python-3-12-slim")
        #expect(!template.takesSecureBoot && template.takesRosetta)
        #expect(template.source?.location == "docker.io/library/python:3.12-slim")
        #expect(template.source?.digest == registry.digest.description)
        #expect(template.source?.container == registry.defaults)
        #expect(await store.layers[template.id]?.entries.count == registry.layers.count)
        #expect(registry.downloaded == registry.layers.count)
    }

    @Test func aLoginReachesTheRegistryAndNoRecord() async throws {
        let registry = try FakeContainerRegistry()
        let supervisor = makeContainerSupervisor(registry)
        let login = RegistryCredential(username: "dat", secret: "only-for-the-registry")

        let (template, assignment) = try await makePython(in: supervisor, credential: login)

        #expect(registry.credentials.allSatisfy { $0 == login } && !registry.credentials.isEmpty)
        for record in [try JSONEncoder().encode(template), try JSONEncoder().encode(assignment)] {
            #expect(!String(decoding: record, as: UTF8.self).contains(login.secret))
        }
    }

    @Test func anImageHasOneTemplateWhicheverWayItIsWritten() async throws {
        let registry = try FakeContainerRegistry()
        let supervisor = makeContainerSupervisor(registry)
        let (template, _) = try await makePython(in: supervisor)

        let again = try await supervisor.containerTemplate(
            of: try RegistryReference(parsing: "docker.io/library/python:3.12-slim"), making: JobID(),
            progress: { _ in })

        #expect(again == template && launcher.launched.count == 1)
        #expect(ContainerTemplate.newest(of: try RegistryReference(parsing: "python"), in: [template]) == nil)
    }

    @Test func aCloneOfAnImageIsOfItsTemplateOrRefused() async throws {
        let image = try RegistryReference(parsing: Self.python)
        let supervisor = makeContainerSupervisor(try FakeContainerRegistry())
        await #expect(throws: ServiceError.noContainerTemplate("docker.io/library/python:3.12-slim")) {
            try await supervisor.cloneMachine(CloneRequest(source: nil, name: "py", containerImage: image))
        }
        await #expect(throws: ServiceError.sourceAndContainerImage) {
            try await supervisor.cloneMachine(CloneRequest(source: "dev", name: "py", containerImage: image))
        }
        let (template, _) = try await makePython(in: supervisor)

        let sandbox = try await supervisor.clone(
            CloneRequest(source: nil, name: "py", preset: .agentSandbox, containerImage: image))

        #expect(sandbox.origin?.machine == template.id && sandbox.isContainer && !sandbox.isTemplate)
        #expect(sandbox.source?.container == template.source?.container)
        #expect(ContainerTemplate.newest(of: image, in: [sandbox]) == nil, "a clone is never the image's template")
        var pulled = template
        pulled.pulledFrom = PulledImage(
            reference: "ghcr.io/other/python:3.12-slim", digest: "sha256:" + String(repeating: "b", count: 64),
            pulledAt: .now)
        #expect(ContainerTemplate.newest(of: image, in: [pulled]) == nil, "nor is one a registry says is the image's")
    }

    // Its disk holds the image's files and no boot loader, and no cloud-init reads a seed in it.
    @Test func aCloneOfAnImageStartsOnTheKernelAndNeedsNoSeed() async throws {
        let supervisor = makeContainerSupervisor(try FakeContainerRegistry())
        _ = try await makePython(in: supervisor)
        let clone = try await supervisor.clone(
            CloneRequest(source: nil, name: "py", containerImage: try RegistryReference(parsing: Self.python)))
        await store.setDiskUsage(DiskUsage(size: 64 << 30, allocated: 1 << 28), of: clone.id)
        await store.setRootDiskHoldsLoader(false, of: clone.id)

        _ = try await supervisor.change(.rename(name: nil, hostName: "web"), of: "py")
        _ = try await supervisor.startMachine(named: "web")
        let assignment = try await supervisor.checkIn(clone.id, worker: 10, control: control)

        #expect(assignment.spec.boot == .container(ContainerBoot(hostName: "web")) && !assignment.startsFromDisc)
        #expect(await store.seeds[clone.id] == nil)
        #expect(await store.configurations[clone.id]?.guestHostName == nil)
    }

    @Test func anImageForAnotherProcessorMakesNothing() async throws {
        let supervisor = makeContainerSupervisor(try FakeContainerRegistry(architecture: "amd64"))
        let image = try RegistryReference(parsing: Self.python)

        await #expect(throws: ServiceError.self) {
            try await supervisor.containerTemplate(of: image, making: JobID(), progress: { _ in })
        }

        #expect(launcher.launched.isEmpty)
        #expect(await store.configurations.isEmpty)
        #expect(try await supervisor.library.creations().isEmpty, "no interrupted creation")
    }

    @Test func aDownloadThatStoppedGoesOnWithItsLayers() async throws {
        let registry = try FakeContainerRegistry()
        registry.fails.withLock { $0 = true }
        let supervisor = makeContainerSupervisor(registry)
        let image = try RegistryReference(parsing: Self.python)
        await #expect(throws: (any Error).self) {
            try await supervisor.containerTemplate(of: image, making: JobID(), progress: { _ in })
        }
        let stopped = try #require(try await supervisor.library.creations().first)
        registry.fails.withLock { $0 = false }

        let (template, _) = try await makePython(in: supervisor)

        #expect(template.id == stopped.id)
    }
}

// One image of two layers, for every name.
final class FakeContainerRegistry: ImageRegistries, ImageRegistry {
    let layers = [Data("base".utf8), Data("python".utf8)]
    let defaults = ContainerDefaults(environment: ["PATH=/usr/local/bin:/usr/bin"], user: "1000:1000", folder: "/app")
    let digest: OCIDigest
    private let config: Data
    private let manifest: Data
    private let downloads = Mutex(0)
    private let asked = Mutex<[RegistryCredential?]>([])
    let fails = Mutex(false)

    var downloaded: Int { downloads.withLock { $0 } }
    var credentials: [RegistryCredential?] { asked.withLock { $0 } }

    init(architecture: String = "arm64") throws {
        config = try JSONSerialization.data(withJSONObject: [
            "architecture": architecture, "os": "linux",
            "config": ["Env": ["PATH=/usr/local/bin:/usr/bin"], "User": "1000:1000", "WorkingDir": "/app"],
            "rootfs": [
                "type": "layers", "diff_ids": layers.map { OCIDigest.of($0 + Data("tar".utf8)).description },
            ],
        ])
        manifest = try OCIManifest(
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
        digest = OCIDigest.of(manifest)
    }

    func repository(_ reference: RegistryReference, credential: RegistryCredential?) -> any ImageRegistry {
        asked.withLock { $0.append(credential) }
        return self
    }

    func manifest(_ reference: String, limit: Int) async throws -> FetchedManifest {
        FetchedManifest(data: manifest, mediaType: OCIMediaType.imageManifest)
    }

    func blob(_ digest: OCIDigest, size: UInt64) async throws -> Data { config }

    func download(_ blob: OCIDescriptor, to file: URL, progress: @escaping @Sendable (UInt64) -> Void) async throws {
        if fails.withLock({ $0 }) { throw URLError(.networkConnectionLost) }
        downloads.withLock { $0 += 1 }
        progress(blob.size)
    }

    func hasBlob(_ digest: OCIDigest) async throws -> Bool { false }
    func upload(_ data: Data, digest: OCIDigest) async throws {}
    func putManifest(_ data: Data, mediaType: String, tag: String) async throws {}
    func tags(limit: Int) async throws -> [String] { [] }
    func referrers(of digest: OCIDigest, artifactType: String) async throws -> [OCIDescriptor] { [] }
}
