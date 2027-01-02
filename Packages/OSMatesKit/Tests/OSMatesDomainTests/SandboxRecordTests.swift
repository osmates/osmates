import Foundation
import OSMatesDomain
import Testing

// What a machine keeps of a program's request for a sandbox (ADR-0304).
@Suite struct SandboxRecordTests {
    static let record = SandboxRecord(
        labels: ["team": "web"], request: SandboxRequestKey(key: "k", digest: OCIDigest.of(Data("body".utf8))),
        environment: ["TOKEN": "s3cret", "LANG": "vi"], user: "app", stopsAfterIdle: 30)

    @Test func takesWhatItsLimitsAllow() throws {
        try Self.record.validate()
        try SandboxRecord(stopsAfterIdle: nil).validate()
        #expect(SandboxRecord().stopsAfterIdle == 15)
        let most = Dictionary(uniqueKeysWithValues: (0..<SandboxRecord.mostLabels).map { ("\($0)", "") })
        try SandboxRecord(labels: most).validate()

        #expect(throws: SandboxRecordError.labels) {
            try SandboxRecord(labels: most.merging(["more": ""]) { first, _ in first }).validate()
        }
        let long = String(repeating: "x", count: SandboxRecord.mostBytes)
        #expect(throws: SandboxRecordError.labels) { try SandboxRecord(labels: ["a": long]).validate() }
        #expect(throws: SandboxRecordError.environment) { try SandboxRecord(environment: ["A": long]).validate() }
        #expect(throws: GuestRequestError.invalidVariable("A=B")) {
            try SandboxRecord(environment: ["A=B": ""]).validate()
        }
        #expect(throws: GuestRequestError.emptyUser) { try SandboxRecord(user: "").validate() }
        for minutes in [0, 4, 1441] {
            #expect(throws: SandboxRecordError.idle) { try SandboxRecord(stopsAfterIdle: minutes).validate() }
        }
    }

    @Test func itsOwnSettingsGoOverTheImages() {
        let image = ContainerDefaults(environment: ["PATH=/usr/bin", "LANG=C"], user: "1000:1000", folder: "/app")

        let process = Self.record.applied(to: image).applied(to: GuestProcessRequest(["env"]))
        #expect(process.environment == ["PATH": "/usr/bin", "LANG": "vi", "TOKEN": "s3cret"])
        #expect(process.user == "app" && process.workingDirectory == "/app")

        let own = Self.record.applied(to: image).applied(to: GuestProcessRequest(["env"], environment: ["LANG": "en"]))
        #expect(own.environment["LANG"] == "en")
        #expect(SandboxRecord().applied(to: image) == image)
    }

    @Test func aMachineKeepsItAndItsDetailsNameNoVariable() throws {
        var machine = MachineImageLayoutTests.machine()
        machine.sandbox = Self.record
        let stored = try JSONDecoder().decode(MachineConfiguration.self, from: JSONEncoder().encode(machine))
        #expect(stored.sandbox == Self.record)

        let details = MachineDetails(machine)
        #expect(details.sandbox?.id == Self.record.id && details.sandbox?.user == "app")
        #expect(details.sandbox?.stopsAfterIdle == 30 && details.sandbox?.request == Self.record.request)
        let shown = String(decoding: try JSONEncoder().encode(details), as: UTF8.self)
        #expect(!shown.contains("s3cret") && !shown.contains("TOKEN"))
    }

    @Test func noImageCarriesIt() {
        var machine = MachineImageLayoutTests.machine()
        machine.sandbox = Self.record

        #expect(machine.forImage().sandbox == nil && machine.forCheckpoint().sandbox == nil)
        #expect(machine.receiving(machine.forCheckpoint()).sandbox == Self.record)
    }

    @Test func theTrailHasTheVariablesNamesOnly() throws {
        let detail = AuditDetail.clone(
            CloneRequest(
                source: nil, name: "py",
                sandbox: SandboxRequest(record: Self.record, cpuCount: 2, memorySize: 1 << 30)))
        let record = AuditRecord(
            seq: 1, time: "2027-01-02T07:03:12.345Z", type: .call, op: "x", detail: detail, prev: AuditLine.genesis)
        let line = String(decoding: try AuditLine.encode(record).line, as: UTF8.self)

        #expect(line.contains(#""environment":["LANG","TOKEN"]"#) && !line.contains("s3cret"), "\(line)")
        #expect(line.contains(Self.record.id.uuidString.lowercased()) && line.contains(#""cpuCount":2"#))
        #expect(!line.contains(#""web""#), "labels are counted")
    }
}
