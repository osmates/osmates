import Foundation
import OSMatesDomain
import Testing

// The file types a guest's list gives its apps, which the launchers claim (ADR-0283).
struct GuestFileTypeTests {
    static let apps = ["Word", "Notepad", "Paint", "Photos"].map {
        GuestApp(id: $0, name: $0, icon: String(repeating: "a", count: 64))
    }

    static func list(_ types: [GuestFileType]?) -> GuestAppList {
        GuestAppList(digest: String(repeating: "b", count: 64), apps: apps, types: types)
    }

    @Test func theFirstAppOfATypeLeads() throws {
        let list = Self.list([GuestFileType(name: "txt", apps: [1, 0]), GuestFileType(name: "docx", apps: [0])])
        try list.validate()
        #expect(
            list.claims == [
                "Word": [LauncherFileType(name: "docx", leads: true), LauncherFileType(name: "txt", leads: false)],
                "Notepad": [LauncherFileType(name: "txt", leads: true)],
            ])
        #expect(Self.list(nil).claims == nil, "still being read")
        #expect(Self.list([]).claims == [:])
        #expect(
            try JSONDecoder().decode(GuestFileType.self, from: Data(#"{"extension":"txt","apps":[1]}"#.utf8))
                == GuestFileType(name: "txt", apps: [1]))
    }

    @Test(arguments: [
        [GuestFileType(name: "TXT", apps: [0])], [GuestFileType(name: ".txt", apps: [0])],
        [GuestFileType(name: "", apps: [0])], [GuestFileType(name: "a/b", apps: [0])],
        [GuestFileType(name: String(repeating: "a", count: 17), apps: [0])], [GuestFileType(name: "txt", apps: [])],
        [GuestFileType(name: "txt", apps: [4])], [GuestFileType(name: "txt", apps: [-1])],
        [GuestFileType(name: "txt", apps: [0, 0])], [GuestFileType(name: "txt", apps: [0, 1, 2, 3])],
        [GuestFileType(name: "txt", apps: [0]), GuestFileType(name: "txt", apps: [1])],
        (0...GuestAppList.maximumTypes).map { GuestFileType(name: "t\($0)", apps: [0]) },
    ])
    func refusesTypesNoAgentOfOursSends(_ types: [GuestFileType]) {
        #expect(throws: GuestAppListError.self) { try Self.list(types).validate() }
    }
}
