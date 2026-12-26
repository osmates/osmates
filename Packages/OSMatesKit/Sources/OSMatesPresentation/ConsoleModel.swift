import Foundation
import OSMatesApplication
import OSMatesDomain
import Observation

// The end of a machine's console log, read again each second while its window shows (ADR-0288).
@MainActor
@Observable
public final class ConsoleModel {
    public enum State: Equatable, Sendable {
        case reading
        case empty
        case shows(ConsoleText)
        case failed(Explanation)
    }

    public private(set) var state = State.reading

    @ObservationIgnored private var log: String?
    @ObservationIgnored private let read: @MainActor () async throws -> String

    public init(read: @escaping @MainActor () async throws -> String) {
        self.read = read
    }

    public convenience init(machine: VirtualMachineID, service: any VirtualMachineService) {
        self.init { try await service.log(.console, of: machine.description, limit: ConsoleText.readLimit) }
    }

    public func refresh() async {
        do {
            let log = try await read()
            guard log != self.log else { return }
            let console = await Self.render(log)
            guard !Task.isCancelled else { return }
            self.log = log
            state = console.isEmpty ? .empty : .shows(console)
        } catch {
            guard !Task.isCancelled else { return }
            log = nil
            state = .failed(Explanation(error))
        }
    }

    public func follow(every interval: Duration = .seconds(1)) async {
        while !Task.isCancelled {
            await refresh()
            try? await Task.sleep(for: interval)
        }
    }

    @concurrent private static func render(_ log: String) async -> ConsoleText {
        ConsoleText(log: log)
    }
}
