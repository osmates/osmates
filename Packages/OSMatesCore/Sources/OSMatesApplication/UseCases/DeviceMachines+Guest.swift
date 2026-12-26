import Foundation
import OSMatesDomain

// What a device does inside a running machine through its guest agent: files, the clipboard and the SSH host keys
// (ADR-0276).
extension DeviceMachines {
    // MARK: - Files

    // Whose home it is, asked for each time, since another account can sign in between two calls.
    func home(_ place: DeviceFileCall.Place, for action: ServedAction.Kind) async throws
        -> (machine: FoundMachine, home: HomePlace)
    {
        guard HomePlace.isPath(place.path) else {
            throw ServedProblem.wrong([.init("/path", "This path is too long or can’t be read.")])
        }
        let machine = try await find(place.machine)
        await service.personUses(machine.id)
        try machine.check(action)
        let session = try await saying { try await service.sessionState(of: machine.id) }
        // A server without a screen has nobody at one, and its files are its own account's.
        let account = session.isGraphical ? nil : machine.listed.configuration?.account.user
        guard let user = session.user ?? account, !user.isEmpty else {
            throw ServedProblem(.guestNotSignedIn, "Nobody is signed in to “\(machine.name)”.", machine: machine.id)
        }
        return (machine, HomePlace(user: user, folder: place.folder, path: place.path))
    }

    func ask(_ request: HomeFileRequest, of machine: FoundMachine) async throws -> HomeFileReply {
        let reply = try await saying { try await service.guest(.homeFiles(request), in: machine.id) }
        guard case .homeFiles(let answer) = reply else {
            throw ServedProblem(.internalError, "“\(machine.name)” gave an answer that doesn’t fit.")
        }
        if case .refused(let refusal) = answer { throw Self.problem(refusal, in: machine) }
        return answer
    }

    private static func problem(_ refusal: HomeFileRefusal, in machine: FoundMachine) -> ServedProblem {
        let (code, title): (ServedProblem.Code, String) =
            switch refusal {
            case .notSignedIn: (.guestNotSignedIn, "Nobody is signed in to “\(machine.name)”.")
            case .noSuchFile: (.noSuchFile, "This isn’t there any more.")
            case .outsideHome: (.outsideHome, "This leads out of the person’s own folder.")
            case .noSpace: (.insufficientSpace, "“\(machine.name)” has too little space left.")
            case .denied: (.guestRefused, "The account signed in to “\(machine.name)” may not do this.")
            case .badName: (.invalidRequest, "“\(machine.name)” takes no file with this name.")
            case .changed: (.guestRefused, "The file changed in the middle.")
            }
        return ServedProblem(
            code, title, fields: refusal == .badName ? [.init("/name", title)] : [], machine: machine.id)
    }

    func files(_ place: DeviceFileCall.Place, limit: Int, cursor: String?) async throws -> MachineAnswer {
        let mark = try cursor.map { cursor in
            guard let mark = HomeFilePage.Mark(cursor: cursor) else {
                throw ServedProblem.wrong([.init("/cursor", "This page isn’t known.")])
            }
            return mark
        }
        let (machine, home) = try await home(place, for: .getFiles)
        let limit = min(max(limit, 1), HomeFileRequest.maximumPage)
        guard case .page(let page) = try await ask(.list(home, limit: limit, after: mark), of: machine) else {
            throw ServedProblem(.internalError, "“\(machine.name)” gave an answer that doesn’t fit.")
        }
        return .files(page.items, next: page.hasMore ? page.items.last.map { HomeFilePage.Mark($0).cursor } : nil)
    }

    // MARK: - Clipboard

    func readClipboard(_ id: String) async throws -> String {
        let machine = try await find(id)
        try machine.check(.readClipboard)
        let clipboard = ServiceGuestClipboard(service: service, machine: machine.id, name: machine.name)
        let empty = ServedProblem(
            .clipboardEmpty, "“\(machine.name)” has no text on its clipboard.", machine: machine.id)
        // Once more for one that changes in the middle.
        for isLast in [false, true] {
            do {
                let state = try await clipboard.state()
                guard state.text != nil, state.withholding == nil else { throw empty }
                guard let text = try await clipboard.read(.text, of: state).text, !text.isEmpty else { throw empty }
                return text
            } catch ServiceError.clipboardChanged where !isLast {
                continue
            }
        }
        throw empty
    }

    func writeClipboard(_ id: String, text: String) async throws {
        guard text.utf8.count <= ClipboardLimits.maximumText else {
            throw ServedProblem(.tooLarge, "The clipboard takes 16 MB of text.")
        }
        let machine = try await find(id)
        try machine.check(.writeClipboard)
        _ = try await ServiceGuestClipboard(service: service, machine: machine.id, name: machine.name)
            .set(ClipboardContent(text: text), origin: .host, concealed: false)
    }

    // MARK: - SSH

    func terminalMachine(_ id: String) async throws -> (machine: FoundMachine, user: String) {
        let machine = try await find(id)
        try machine.check(.openTerminal)
        var user = machine.listed.configuration?.account.user ?? ""
        // An imported machine's account isn't known here until someone signs in.
        if user.isEmpty { user = try await saying { try await service.sessionState(of: machine.id).user } ?? "" }
        guard !user.isEmpty else {
            throw ServedProblem(
                .sshOff, "This Mac doesn’t know an account of “\(machine.name)” to sign in with.",
                machine: machine.id)
        }
        return (machine, user)
    }

    func openTerminal(
        in machine: FoundMachine, as user: String, key: SSHPublicKey, comment: String
    ) async throws -> (stream: FileHandle, hostKeys: [SSHPublicKey], hostName: String) {
        let opening = try await saying {
            try await service.openDeviceTerminal(in: machine.id, key: key, comment: comment, as: user)
        }
        switch opening {
        case .open(let stream, let keys, let name): return (stream, keys, name)
        case .hostKeysChanged(let keys):
            throw ServedProblem(
                .hostKeyChanged, "“\(machine.name)” shows other SSH keys than before.", machine: machine.id,
                fingerprints: keys.map(\.fingerprint))
        }
    }

    func acceptHostKeys(_ id: String, _ fingerprints: [String]) async throws {
        let machine = try await find(id)
        try machine.check(.acceptHostKeys)
        guard try await service.acceptHostKeys(Set(fingerprints), of: machine.id) else {
            throw ServedProblem(
                .changedSinceShown, "“\(machine.name)” shows other SSH keys again. Look at them first.",
                machine: machine.id)
        }
    }
}

extension HomeFilePage.Mark {
    var cursor: String { Base64URL.encode(Data(((isFolder ? "d" : "f") + name).utf8)) }

    init?(cursor: String) {
        guard cursor.utf8.count <= 2048, let data = Base64URL.decode(cursor),
            let text = String(validating: data, as: UTF8.self), let kind = text.first, "df".contains(kind),
            text.utf8.count <= HomeFile.maximumName + 1, text.count > 1
        else { return nil }
        self.init(isFolder: kind == "d", name: String(text.dropFirst()))
    }
}
