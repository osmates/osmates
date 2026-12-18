import CryptoKit
import Foundation
import OSMatesDomain
import Testing

@testable import OSMatesImages

// Signature Version 4 as S3 takes it (ADR-0260 point 3).
@Suite(.timeLimit(.minutes(1))) struct SignatureV4Tests {
    struct Example: Sendable, CustomTestStringConvertible {
        var testDescription: String
        var method = "GET"
        var key: String?
        var query: [(name: String, value: String)] = []
        var headers: [(name: String, value: String)]
        var canonicalRequest: String
        var stringToSign: String
        var signature: String
        var authorization: String
    }

    // The Amazon S3 Developer Guide's "Signature Calculations for the Authorization Header: Transferring Payload in a
    // Single Chunk", examples GET Object, PUT Object, GET Bucket Lifecycle and Get Bucket (List Objects): requests to
    // examplebucket, virtual-hosted, in us-east-1 on 24 May 2013 at 00:00:00 UTC.
    static let examples = [
        Example(
            testDescription: "GET Object", key: "test.txt",
            headers: [("Range", "bytes=0-9"), ("x-amz-content-sha256", SignatureV4.emptyPayloadHash)],
            canonicalRequest: """
                GET
                /test.txt

                host:examplebucket.s3.amazonaws.com
                range:bytes=0-9
                x-amz-content-sha256:e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855
                x-amz-date:20130524T000000Z

                host;range;x-amz-content-sha256;x-amz-date
                e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855
                """,
            stringToSign: """
                AWS4-HMAC-SHA256
                20130524T000000Z
                20130524/us-east-1/s3/aws4_request
                7344ae5b7ee6c3e7e6b0fe0640412a37625d1fbfff95c48bbb2dc43964946972
                """,
            signature: "f0e8bdb87c964420e857bd35b5d6ed310bd44f0170aba48dd91039c6036bdb41",
            authorization:
                "AWS4-HMAC-SHA256 Credential=AKIAIOSFODNN7EXAMPLE/20130524/us-east-1/s3/aws4_request,"
                + "SignedHeaders=host;range;x-amz-content-sha256;x-amz-date,"
                + "Signature=f0e8bdb87c964420e857bd35b5d6ed310bd44f0170aba48dd91039c6036bdb41"),
        // `$` is encoded once, as `%24`: double encoding would sign `%2524`.
        Example(
            testDescription: "PUT Object", method: "PUT", key: "test$file.text",
            headers: [
                ("Date", "Fri, 24 May 2013 00:00:00 GMT"), ("x-amz-storage-class", "REDUCED_REDUNDANCY"),
                ("x-amz-content-sha256", "44ce7dd67c959e0d3524ffac1771dfbba87d2b6b4b4e99e42034a8b803f8b072"),
            ],
            canonicalRequest: """
                PUT
                /test%24file.text

                date:Fri, 24 May 2013 00:00:00 GMT
                host:examplebucket.s3.amazonaws.com
                x-amz-content-sha256:44ce7dd67c959e0d3524ffac1771dfbba87d2b6b4b4e99e42034a8b803f8b072
                x-amz-date:20130524T000000Z
                x-amz-storage-class:REDUCED_REDUNDANCY

                date;host;x-amz-content-sha256;x-amz-date;x-amz-storage-class
                44ce7dd67c959e0d3524ffac1771dfbba87d2b6b4b4e99e42034a8b803f8b072
                """,
            stringToSign: """
                AWS4-HMAC-SHA256
                20130524T000000Z
                20130524/us-east-1/s3/aws4_request
                9e0e90d9c76de8fa5b200d8c849cd5b8dc7a3be3951ddb7f6a76b4158342019d
                """,
            signature: "98ad721746da40c64f1a55b78f14c238d841ea1380cd77a1b5971af0ece108bd",
            authorization:
                "AWS4-HMAC-SHA256 Credential=AKIAIOSFODNN7EXAMPLE/20130524/us-east-1/s3/aws4_request,"
                + "SignedHeaders=date;host;x-amz-content-sha256;x-amz-date;x-amz-storage-class,"
                + "Signature=98ad721746da40c64f1a55b78f14c238d841ea1380cd77a1b5971af0ece108bd"),
        Example(
            testDescription: "GET Bucket Lifecycle", query: [("lifecycle", "")],
            headers: [("x-amz-content-sha256", SignatureV4.emptyPayloadHash)],
            canonicalRequest: """
                GET
                /
                lifecycle=
                host:examplebucket.s3.amazonaws.com
                x-amz-content-sha256:e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855
                x-amz-date:20130524T000000Z

                host;x-amz-content-sha256;x-amz-date
                e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855
                """,
            stringToSign: """
                AWS4-HMAC-SHA256
                20130524T000000Z
                20130524/us-east-1/s3/aws4_request
                9766c798316ff2757b517bc739a67f6213b4ab36dd5da2f94eaebf79c77395ca
                """,
            signature: "fea454ca298b7da1c68078a5d1bdbfbbe0d65c699e0f91ac7a200a0136783543",
            authorization:
                "AWS4-HMAC-SHA256 Credential=AKIAIOSFODNN7EXAMPLE/20130524/us-east-1/s3/aws4_request,"
                + "SignedHeaders=host;x-amz-content-sha256;x-amz-date,"
                + "Signature=fea454ca298b7da1c68078a5d1bdbfbbe0d65c699e0f91ac7a200a0136783543"),
        Example(
            testDescription: "Get Bucket (List Objects)", query: [("max-keys", "2"), ("prefix", "J")],
            headers: [("x-amz-content-sha256", SignatureV4.emptyPayloadHash)],
            canonicalRequest: """
                GET
                /
                max-keys=2&prefix=J
                host:examplebucket.s3.amazonaws.com
                x-amz-content-sha256:e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855
                x-amz-date:20130524T000000Z

                host;x-amz-content-sha256;x-amz-date
                e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855
                """,
            stringToSign: """
                AWS4-HMAC-SHA256
                20130524T000000Z
                20130524/us-east-1/s3/aws4_request
                df57d21db20da04d7fa30298dd4488ba3a2b47ca3a489c74750e0f1e7df1b9b7
                """,
            signature: "34b48302e7b5fa45bde8084f4b7868a86f0a534bc59db6670ed5711ef69dc6f7",
            authorization:
                "AWS4-HMAC-SHA256 Credential=AKIAIOSFODNN7EXAMPLE/20130524/us-east-1/s3/aws4_request,"
                + "SignedHeaders=host;x-amz-content-sha256;x-amz-date,"
                + "Signature=34b48302e7b5fa45bde8084f4b7868a86f0a534bc59db6670ed5711ef69dc6f7"),
    ]

    @Test(arguments: examples) func signsS3sExamples(_ example: Example) throws {
        let bucket = S3Bucket(
            endpoint: try #require(URL(string: "https://s3.amazonaws.com")), region: "us-east-1", name: "examplebucket",
            addressing: .virtualHosted)
        try bucket.check()
        let target = try bucket.target(for: example.key, query: example.query)
        let signer = SignatureV4(
            credential: S3Credential(
                accessKeyID: "AKIAIOSFODNN7EXAMPLE", secret: "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY"),
            region: "us-east-1", service: "s3")
        let signed = signer.sign(
            example.method, path: target.path, query: example.query, headers: [("Host", target.host)] + example.headers,
            payloadHash: example.headers.first { $0.name == "x-amz-content-sha256" }?.value ?? "",
            at: Date(timeIntervalSince1970: 1_369_353_600))

        #expect(signed.canonicalRequest == example.canonicalRequest)
        #expect(signed.stringToSign == example.stringToSign)
        #expect(signed.signature == example.signature)
        // S3's examples write no space after the commas; AWS's SDKs and aws-c-auth write one, and S3 takes both.
        #expect(signed.authorization.replacingOccurrences(of: ", ", with: ",") == example.authorization)
        #expect(signed.headers == ["x-amz-date": "20130524T000000Z"])
    }

    @Test func thePutExamplesBodyHashesToItsHeader() {
        #expect(
            SHA256.hash(data: Data("Welcome to Amazon S3.".utf8)).hexText
                == "44ce7dd67c959e0d3524ffac1771dfbba87d2b6b4b4e99e42034a8b803f8b072")
    }

    @Test func encodesEachByteOnce() {
        #expect(SignatureV4.encoded("a b/c%d~e", keepingSlashes: true) == "a%20b/c%25d~e")
        #expect(SignatureV4.encoded("a b/c%d~e") == "a%20b%2Fc%25d~e")
        #expect(SignatureV4.encoded("ሴ+=*!'()") == "%E1%88%B4%2B%3D%2A%21%27%28%29")
        #expect(SignatureV4.encoded("-._~AZaz09") == "-._~AZaz09")
    }

    @Test func sortsTheQueryByEncodedNameThenValue() {
        let query = [("prefix", "a/b"), ("list-type", "2"), ("continuation-token", "x+y="), ("a", "2"), ("a", "1")]
        #expect(
            SignatureV4.canonicalQuery(query)
                == "a=1&a=2&continuation-token=x%2By%3D&list-type=2&prefix=a%2Fb")
    }

    // The session's token is a header S3 signs.
    @Test func signsASessionsToken() {
        let signer = SignatureV4(
            credential: S3Credential(accessKeyID: "AKIDEXAMPLE", secret: "secret", sessionToken: "token/1+2="),
            region: "auto", service: "s3")
        let signed = signer.sign(
            "GET", path: "/", query: [], headers: [("Host", "bucket.example.com")],
            payloadHash: SignatureV4.emptyPayloadHash, at: Date(timeIntervalSince1970: 0))
        #expect(signed.headers == ["x-amz-date": "19700101T000000Z", "x-amz-security-token": "token/1+2="])
        #expect(signed.canonicalRequest.contains("\nx-amz-security-token:token/1+2=\n"))
        #expect(signed.authorization.contains("SignedHeaders=host;x-amz-date;x-amz-security-token,"))
    }
}
