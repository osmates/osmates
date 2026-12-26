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
    // The machine was deleted, as a temporary one is when it stops: what it wrote last stays to be read (ADR-0288).
    public private(set) var isGone = false

    @ObservationIgnored private var log: String?
    // What showed before the log was found empty: a deletion takes the log before the machine.
    @ObservationIgnored private var emptied: State?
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
            guard log != self.log else {
                emptied = nil
                return
            }
            let console = await Self.render(log)
            guard !Task.isCancelled else { return }
            self.log = log
            if console.isEmpty {
                if case .shows = state { emptied = state }
                state = .empty
            } else {
                emptied = nil
                state = .shows(console)
            }
        } catch ServiceError.noSuchMachine(let name) {
            guard !Task.isCancelled else { return }
            isGone = true
            if let emptied {
                state = emptied
            } else if case .shows = state {
                return
            } else {
                state = .failed(Explanation(ServiceError.noSuchMachine(name)))
            }
        } catch {
            guard !Task.isCancelled else { return }
            log = nil
            state = .failed(Explanation(error))
        }
    }

    public func follow(every interval: Duration = .seconds(1)) async {
        while !Task.isCancelled, !isGone {
            await refresh()
            try? await Task.sleep(for: interval)
        }
    }

    @concurrent private static func render(_ log: String) async -> ConsoleText {
        ConsoleText(log: log)
    }
}
