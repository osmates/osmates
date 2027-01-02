import Foundation

// The template of a container image, which a run, a sandbox and a clone that name the image clone: the newest made from
// it on this Mac, and never a clone, which may hold what a person or a coding agent put there, nor a pulled machine,
// whose image is only what its registry says (ADR-0303).
public enum ContainerTemplate {
    public static func newest<Machine: ConfiguredMachine>(of image: RegistryReference, in machines: [Machine])
        -> Machine?
    {
        machines.filter {
            $0.templateSince != nil && $0.origin == nil && $0.pulledFrom == nil && $0.isContainer
                && $0.source?.location == location(of: image)
        }
        .max { ($0.templateSince ?? .distantPast, $0.name) < ($1.templateSince ?? .distantPast, $1.name) }
    }

    public static func isMaking(_ image: RegistryReference, _ creation: MachineCreation) -> Bool {
        creation.request.containerImage.map(location) == location(of: image)
    }

    // `python` and `python:latest` are one image.
    public static func location(of image: RegistryReference) -> String {
        (image.digest == nil ? image.tagged : image).description
    }

    // `python-3-12-slim` from `python:3.12-slim`, or numbered past the names machines and creations hold (ADR-0235).
    public static func name(of image: RegistryReference, avoiding taken: MachineNameIndex) -> String {
        let parts = [image.repository.split(separator: "/").last.map(String.init), image.tag]
        let text = parts.compactMap(\.self).joined(separator: "-")
        return HostName.numbered(HostName.base(from: text)) { taken.isTaken($0) }
    }
}
