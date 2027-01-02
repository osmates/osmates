import Foundation

// The kernel of container machines and the initramfs that holds the guest agent, in the app's resources (ADR-0303).
public struct ContainerBootFiles: Hashable, Sendable {
    public var kernel: URL
    public var initialRamdisk: URL

    public init(folder: URL) {
        kernel = folder.appending(path: "Image")
        initialRamdisk = folder.appending(path: "initramfs.gz")
    }
}
