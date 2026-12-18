# AWS Signature Version 4 test suite

`v4/` holds the 38 cases of awslabs/aws-c-auth's `tests/aws-signing-test-suite/v4`, unchanged, under the Apache
License 2.0 in `LICENSE`, with aws-c-auth's `NOTICE` (Copyright Amazon.com, Inc. or its affiliates). Each case keeps
`context.json`, `request.txt` and the four `header-*` files. The `query-*` files are for presigned URLs, which OSMates
doesn't make.

- Source: <https://github.com/awslabs/aws-c-auth/tree/24bae874ee6964b56f1ccc9aac6cae220f699907/tests/aws-signing-test-suite/v4>,
  release `v1.2.1`
- Archive: <https://github.com/awslabs/aws-c-auth/archive/24bae874ee6964b56f1ccc9aac6cae220f699907.tar.gz>
- SHA-256 of the archive: `4ce527d2d9154a5459a8c6fe8c0bd85a77f0bff01e03a755a1b009187917c7f5`

`SigningSuiteTests` signs each case's `request.txt` with `SignatureV4` as aws-c-auth's runner does, and compares the
canonical request, the string to sign, the signature and the Authorization with the case's `header-*` files:

- A case whose `context.json` sets `normalize` has its path normalized first. S3 never normalizes a path, so
  `S3Client` doesn't.
- The runner encodes every path twice, and `request.txt` holds each path unencoded, so a path is encoded once. No
  path holds a `%`, so S3's own examples in `SignatureV4Tests` are the ones that tell single encoding from double.
- A case that sets `omit_session_token` adds its token after signing, so it is signed without one. `S3Client` always
  signs a session's token.
- The suite's service is `service`, not `s3`.

To update, download the archive of aws-c-auth's newest release, copy the same files of each case, check that the tests
pass, and put the release, the commit and the digest here.
