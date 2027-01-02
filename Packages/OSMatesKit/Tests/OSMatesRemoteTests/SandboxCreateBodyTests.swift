import Foundation
import OSMatesApplication
import OSMatesDomain
import Testing

@testable import OSMatesRemote

// What a create may ask for: each member is kept or refused by name (ADR-0304).
struct SandboxCreateBodyTests {
    static func body(_ members: String = "", key: String? = nil) throws -> SandboxCreateBody {
        try SandboxCreateBody(
            Data(#"{"image":"python:3.12-slim"\#(members.isEmpty ? "" : "," + members)}"#.utf8), key: key)
    }

    static func refusal(_ members: String, key: String? = nil) -> SandboxAPIError? {
        do {
            _ = try body(members, key: key)
            return nil
        } catch {
            return SandboxAPIError(error)
        }
    }

    @Test func anImageAloneTakesTheDefaults() throws {
        let body = try Self.body()

        #expect(body.creation.image.description == "docker.io/library/python:3.12-slim")
        #expect(body.creation.name == nil && body.creation.egress == nil && body.creation.timeLimitHours == nil)
        #expect(body.creation.request.cpuCount == nil && body.creation.request.memorySize == nil)
        #expect(body.creation.request.record.stopsAfterIdle == SandboxRecord.idleMinutes)
        #expect(body.creation.request.record.request == nil)
        #expect(body.waitSeconds == SandboxCreateBody.defaultWait)
    }

    @Test func keepsWhatTheProgramAskedFor() throws {
        let record = try Self.body(
            """
            "name":"two","env":{"A":"1"},"labels":{"k":"v","name":"two"},"user":"node","wait_seconds":60,
            "cpu":1,"cores_max":1.5,"memory_mib":2048,"memory_max_mib":4096,"disk_mib":1024,"region_id":"local",
            "cpu_arch":"arm64","create_timeout_seconds":-1,
            "lifecycle_policy":{"idle_expiry_seconds":601,"on_idle_timeout":"stop","timeout_seconds":7200,
            "on_timeout":"delete","wake_on_request":false}
            """)

        let request = record.creation.request
        #expect(record.creation.name == "two" && record.waitSeconds == 60 && record.creation.timeLimitHours == 2)
        #expect(request.record.environment == ["A": "1"] && request.record.labels == ["k": "v", "name": "two"])
        #expect(request.record.user == "node" && request.record.stopsAfterIdle == 11)
        #expect(request.cpuCount == 3 && request.memorySize == 2 << 30)
    }

    @Test(arguments: [(#""cpu":0.3"#, 1), (#""cpu":2"#, 4), (#""cores_max":0.5"#, 1)])
    func aCoreIsTwoProcessors(members: String, count: Int) throws {
        #expect(try Self.body(members).creation.request.cpuCount == count)
    }

    @Test func neverStopsIdleWhenAsked() throws {
        let body = try Self.body(#""lifecycle_policy":{"idle_expiry_seconds":-1}"#)
        #expect(body.creation.request.record.stopsAfterIdle == nil)
    }

    // The SDK sends these whatever the program asked for.
    @Test(arguments: [
        #""persistent":false,"spot":false,"kvm":false"#, #""ports":[],"volumes":[],"secrets":[]"#,
        #""desktop":null,"network_policy":null,"lifecycle_policy":null,"user":null"#, #""network_policy":{}"#,
    ])
    func takesWhatAsksForNothing(members: String) throws {
        let body = try Self.body(members)
        #expect(body.creation.egress == nil)
    }

    @Test(arguments: [
        (#""persistent":true"#, "persistent"), (#""spot":true"#, "spot"), (#""kvm":true"#, "kvm"),
        (#""desktop":{}"#, "desktop"), (#""cpu_type":"m4""#, "cpu_type"),
        (#""ports":[{"port":80}]"#, "ports"), (#""volumes":[{"volume":"v","mount_path":"/v"}]"#, "volumes"),
        (#""secrets":["KEY"]"#, "secrets"), (#""identity":{}"#, "identity"), (#""gpu":1"#, "gpu"),
        (#""create_timeout_seconds":0"#, "create_timeout_seconds"), (#""cpu_arch":"x86_64""#, "x86_64"),
        (#""cpu":0"#, "cpu"), (#""cores_max":0.7"#, "cores_max"), (#""cpu":2,"cores_max":1"#, "cpu"),
        (#""cpu":true"#, "cpu"), (#""memory_mib":"1""#, "memory_mib"), (#""memory_max_mib":9"#, "memory_max_mib"),
        (#""disk_mib":65537"#, "disk_mib"), (#""disk_max_mib":1024"#, "disk_max_mib"),
        (#""wait_seconds":-1"#, "wait_seconds"), (#""env":{"A":1}"#, "env"), (#""env":{"A=B":"1"}"#, "A=B"),
        (#""name":"a/b""#, "name"), (#""user":"""#, "user"),
        (#""lifecycle_policy":{"on_idle_timeout":"pause"}"#, "lifecycle_policy.on_idle_timeout"),
        (#""lifecycle_policy":{"timeout_seconds":300}"#, "lifecycle_policy.timeout_seconds"),
        (#""lifecycle_policy":{"wake_on_request":true}"#, "lifecycle_policy.wake_on_request"),
        (#""lifecycle_policy":{"later":1}"#, "lifecycle_policy.later"),
        (#""network_policy":{"outbound_proxy":{"url":"http://a"}}"#, "network_policy.outbound_proxy"),
        (#""network_policy":{"allow_cidrs":["1.1.1.1"]}"#, "allow_cidrs"),
        (#""network_policy":{"allow_domains":["not a name"]}"#, "allow_domains"),
    ])
    func refusesByName(members: String, named: String) throws {
        let refusal = try #require(Self.refusal(members))
        #expect(refusal.status == 400 && refusal.message.contains(named), "\(refusal.message)")
    }

    // Rounded up to whole minutes.
    @Test(arguments: [(0, nil), (240, nil), (241, 5), (300, 5), (86_400, 1440), (86_401, nil)])
    func anIdleTimeIsWithinOSMatesOwn(seconds: Int, minutes: Int?) throws {
        let members = #""lifecycle_policy":{"idle_expiry_seconds":\#(seconds)}"#
        guard let minutes else {
            #expect(Self.refusal(members)?.code == "IDLE_OUT_OF_RANGE")
            return
        }
        #expect(try Self.body(members).creation.request.record.stopsAfterIdle == minutes)
    }

    @Test func aRegionElsewhereIsRefused() {
        #expect(Self.refusal(#""region_id":"us""#)?.code == "REGION_NOT_FOUND")
        #expect(Self.refusal(#""region_id":"earth""#) == nil)
    }

    @Test func anImageIsNeeded() throws {
        #expect(throws: SandboxAPIError.self) { try SandboxCreateBody(Data("{}".utf8), key: nil) }
        for image in ["", "Not An Image", "img_0123"] {
            let body = Data(#"{"image":"\#(image)"}"#.utf8)
            #expect(throws: SandboxAPIError.self) { try SandboxCreateBody(body, key: nil) }
        }
        #expect(throws: SandboxAPIError.self) { try SandboxCreateBody(Data("[]".utf8), key: nil) }
        let large = Data(repeating: 0x20, count: SandboxCreateBody.largest + 1)
        let refusal = #expect(throws: SandboxAPIError.self) { try SandboxCreateBody(large, key: nil) }
        #expect(refusal?.status == 413)
    }

    // MARK: - Its network

    @Test func anAgentSandboxReachesNothingOrPartOfItsOwn() throws {
        #expect(try Self.body(#""network_policy":{"block_all":true}"#).creation.egress == .blocked)
        #expect(try Self.body(#""network_policy":{"allow_domains":[]}"#).creation.egress == .blocked)
        let egress = try Self.body(#""network_policy":{"allow_domains":["github.com."]}"#).creation.egress
        #expect(egress == EgressPolicy(mode: .allowlist, rules: [try EgressRule("github.com")]))
    }

    @Test(arguments: [
        #""network_policy":{"block_all":false}"#, #""network_policy":{"allow_domains":["example.com"]}"#,
        #""network_policy":{"block_all":true,"allow_cidrs":["8.8.8.0/24"]}"#,
    ])
    func aProgramOpensNoNetwork(members: String) {
        let refusal = Self.refusal(members)
        #expect(refusal?.status == 403 && refusal?.code == "FEATURE_NOT_ENABLED", "\(String(describing: refusal))")
    }

    @Test func domainsGoWithBlockAll() {
        let refusal = Self.refusal(#""network_policy":{"block_all":false,"allow_domains":["github.com"]}"#)
        #expect(refusal?.code == "NETWORK_POLICY_DOMAINS_REQUIRE_BLOCK_ALL")
    }

    // MARK: - Its key

    @Test func theSameRequestHasOneDigest() throws {
        func digest(_ body: String) throws -> OCIDigest? {
            try SandboxCreateBody(Data(body.utf8), key: "k").creation.request.record.request?.digest
        }
        let first = try digest(#"{"image":"python","env":{"A":"1","B":"2"},"wait_seconds":60}"#)
        #expect(try first == digest(#"{ "env": {"B":"2","A":"1"}, "image": "python", "wait_seconds": 5 }"#))
        #expect(try first != digest(#"{"image":"python","env":{"A":"1"}}"#))
    }

    @Test func theKeyComesFromTheHeaderOrTheBody() throws {
        #expect(try Self.body(key: "a").creation.request.record.request?.key == "a")
        #expect(try Self.body(#""idempotency_key":"b""#).creation.request.record.request?.key == "b")
        #expect(Self.refusal(#""idempotency_key":"b""#, key: "a")?.status == 400)
        #expect(Self.refusal("", key: "")?.status == 400)
        #expect(Self.refusal("", key: String(repeating: "k", count: 257))?.status == 400)
    }
}
