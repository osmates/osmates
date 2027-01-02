import Foundation
import OSMatesTesting
import Testing

// ADR-0103, ADR-0174, ADR-0194, ADR-0263, ADR-0265, ADR-0279, ADR-0304.
enum RemoteFuzzTargets {
    static let all: [FuzzTarget] = [
        TailnetHTTPFuzz.target, CloudHTTPFuzz.target, RemoteAPIFuzz.target, ScreenMessagesFuzz.target,
        RelayMessagesFuzz.target, SandboxHTTPFuzz.target,
    ]
    static let names = all.map(\.name)

    static func named(_ name: String) -> FuzzTarget {
        guard let target = all.first(where: { $0.name == name }) else { fatalError("no fuzz target named \(name)") }
        return target
    }
}

// Each target in a child of its own, at most OSMATES_FUZZ_JOBS at once; `make test` runs it after the unit tests.
@Suite struct RemoteFuzzTests {
    @Test(
        .timeLimit(.minutes(FuzzCampaign.timeLimitMinutes(of: RemoteFuzzTargets.names))),
        arguments: RemoteFuzzTargets.names)
    func survives(_ name: String) async throws {
        guard let campaign = try FuzzCampaign.make(for: RemoteFuzzTargets.named(name)) else { return }
        let survived = await FuzzCampaign.slots.run {
            await #expect(processExitsWith: .success) { [campaign = campaign as FuzzCampaign] in
                FuzzRunner.run(RemoteFuzzTargets.named(campaign.target), campaign)
            } != nil
        }
        guard survived else {
            let finding = try FuzzRunner.finding(of: campaign)
            Attachment.record(finding.input, named: "\(name)-\(finding.kind.rawValue).bin")
            Attachment.record(finding.standardError, named: "\(name)-stderr.txt")
            Issue.record(Comment(rawValue: finding.issue))
            return
        }
        if campaign.seconds != nil {
            for line in FuzzRunner.summary(of: campaign) { print(line) }
        }
        FuzzRunner.removeWork(of: campaign)
    }

    @Test(.enabled(if: FuzzCampaign.replay != nil)) func replays() throws {
        guard let (name, file) = FuzzCampaign.replay, RemoteFuzzTargets.names.contains(name) else { return }
        try FuzzRunner.replay(RemoteFuzzTargets.named(name), file: file)
    }

    @Test(.enabled(if: FuzzCampaign.writesSeeds)) func writesSeeds() throws {
        for target in RemoteFuzzTargets.all {
            try FuzzCorpus.write(target.seeds, of: target.name)
        }
    }

    @Test func everyTargetHasACorpus() throws {
        for name in RemoteFuzzTargets.names {
            #expect(try !FuzzCorpus.inputs(of: name).isEmpty, "\(name)")
        }
    }

    @Test(.timeLimit(.minutes(1))) func sandboxSeedsAreTaken() async {
        for seed in SandboxHTTPFuzz.seeds {
            #expect(await SandboxHTTPFuzz.run(seed.bytes) == !seed.label.hasPrefix("cut"), "\(seed.label)")
        }
    }

    // A signed-in seed reaches osmatesd as its passkey and a Continue asks the Mac, so the target's checks of a session
    // run.
    @Test(.timeLimit(.minutes(1))) func tailnetSeedsReachWhatTheyAimAt() async throws {
        func run(_ label: String) async throws -> TailnetHTTPFuzz.Reached {
            let seed = try #require(TailnetHTTPFuzz.seeds.first { $0.label == label })
            return try #require(try await TailnetHTTPFuzz.run(seed.bytes))
        }
        // Reading is not recorded, so it begins no request.
        for label in ["machines", "questions"] { #expect(try await run(label).calls.count == 1, "\(label)") }
        for (label, operation) in [
            ("answer", "answerQuestion"), ("force-stop", "forceStopMachine"), ("view", "openView"),
        ] { #expect(try await run(label).requests.map(\.operation) == [operation], "\(label)") }
        for label in ["machines-forged-cookie", "cross-site", "rebound-host", "pairing", "registration", "sign-in"] {
            #expect(try await run(label).requests.isEmpty, "\(label)")
        }
        #expect(try await run("subscribe").helper.subscriptions.count == 1)
        #expect(try await run("authorization").status == 201)
        #expect(try await run("authorization-continue").clients.calls.consents.map(\.profile) == [.full])
        for label in ["authorization", "authorization-continue-no-session", "authorization-cancel"] {
            #expect(try await run(label).clients.calls.consents.isEmpty, "\(label)")
        }
    }

    // A seed with the grant's access token opens its session; one without opens none, and the token endpoint is asked.
    @Test(.timeLimit(.minutes(1))) func cloudSeedsReachWhatTheyAimAt() async throws {
        func seed(_ label: String) throws -> [UInt8] {
            try #require(CloudHTTPFuzz.seeds.first { $0.label == label }).bytes
        }
        let session = try #require(await CloudHTTPFuzz.run(try seed("mcp-token")))
        #expect(session.opener.opened.count == 1 && session.status == 200)
        let refused = try #require(await CloudHTTPFuzz.run(try seed("mcp-no-token")))
        #expect(refused.opener.opened.isEmpty && refused.status == 401)
        let token = try #require(await CloudHTTPFuzz.run(try seed("token")))
        #expect(token.clients.calls.tokens.count == 1 && token.status == 400)
        let registered = try #require(await CloudHTTPFuzz.run(try seed("register")))
        #expect(registered.clients.calls.registrations.count == 1 && registered.status == 201)
    }

    // A seed that is a whole request gets the answer it is there for.
    @Test(.timeLimit(.minutes(1))) func remoteAPISeedsReachWhatTheyAimAt() async throws {
        let statuses = [
            "hello": [200], "hello-paired": [200], "two-requests": [200, 401], "mac-unknown": [401], "mac": [409],
            "pairing": [400], "pairing-whole": [409], "confirmation": [409], "pairing-wrong": [400], "chunked": [409],
            "upload": [409], "query-without-value": [400], "no-route": [404], "mcp": [202],
            "mcp-without-its-program": [400], "mcp-of-a-token": [400], "mcp-from-a-phone": [404], "questions": [409],
            "answer": [409], "answer-as-json": [400],
            "long-header": [431], "garbage": [400], "half-a-body": [],
        ]
        #expect(Set(RemoteAPIFuzz.seeds.map(\.label)) == Set(statuses.keys))
        for seed in RemoteAPIFuzz.seeds {
            #expect(try await RemoteAPIFuzz.run(seed.bytes) == statuses[seed.label], "\(seed.label)")
        }
    }

    @Test func relaySeedsAreTaken() {
        for seed in RelayMessagesFuzz.seeds { #expect(RelayMessagesFuzz.reads(seed.bytes), "\(seed.label)") }
    }

    @Test func screenSeedsAreTheVectors() throws {
        #expect(ScreenMessagesFuzz.seeds.count > 60)
        let corpus = try FuzzCorpus.inputs(of: "screen-messages").filter { $0.name.hasPrefix("seed-") }
        #expect(
            Dictionary(uniqueKeysWithValues: corpus.map { ($0.name, $0.bytes) })
                == Dictionary(uniqueKeysWithValues: ScreenMessagesFuzz.seeds.map { ("seed-\($0.label)", $0.bytes) }))
    }

    @Test func everyCorpusHasATarget() throws {
        #expect(FuzzCorpus.suites["RemoteFuzzTests"] == RemoteFuzzTargets.names)
        #expect(try FuzzCorpus.orphans() == [])
    }
}
