---
status: proposed
date: 2026-12-17
---

# ADR-0260: A Windows or Linux machine moves between a person's Macs, on one Mac at a time, through their own S3-compatible bucket, and a Windows machine's TPM state is sealed at rest and chosen at each clone

- Takes up the problem of #623, whose proposal moved snapshots through an OCI registry, and replaces that proposal's
  decision.
- Builds on [ADR-0029](0029-hypervisor-snapshots.md) and [ADR-0079](0079-snapshots-and-machine-settings.md) for
  snapshots, [ADR-0051](0051-firmware-trust-setup-and-tpm-state.md) for the TPM's state,
  [ADR-0064](0064-hypervisor-memory-and-suspend.md) for the VM Generation ID,
  [ADR-0186](0186-templates-through-oci-registries.md) for what a machine carries off the Mac,
  [ADR-0164](0164-free-pro-and-team-editions.md) for the editions and
  [ADR-0212](0212-account-sign-in-and-entitlements.md) for what leaves a Mac.

## Context

- **The problem.** A person uses one Windows 11 machine on two Macs, at the office and at home, on two networks. They
  set it up and signed in once, and want to go on with it on the other Mac (#623).
- **On one Mac a machine already keeps who it is.**
  - Its identifier is the system UUID Windows reads ([ADR-0039](0039-hypervisor-smbios.md)).
  - A snapshot holds the disks, the variable store, the TPM's state, the clock and the firmware (ADR-0029, ADR-0051).
  - Every machine on the engine, Linux too, has a VM Generation ID, which changes at a revert, a clone and a start on
    another volume (ADR-0064 point 13, [ADR-0187](0187-linux-on-the-engine.md) point 4).
  - The processor model is a setting, and the ID registers and caches follow the Mac
    ([ADR-0096](0096-machines-keep-their-processor-model.md) points 1 and 5).
  - A state saved on one Mac model is refused on another (ADR-0064).
- **A move is sound only while one copy lives.**
  - TCG's Virtualized Trusted Platform Architecture Specification 1.0 revision 0.26, 4.2.7.1: after a move "the source
    system permanently destroys the original vTPM instance and renders any backups to be unusable on this platform
    unless the vTPM instance is migrated back". Two copies would break "the single instance property required of a
    TPM's unique secrets".
  - Windows 11's license terms, 2.d(iv): "one instance of the software for use on one device, whether that device is
    physical or virtual".
  - Apple's `VZMacMachineIdentifier`: "Two VMs running concurrently shouldn't use the same identifier".
- **A lock needs a store that checks it.**
  - Kleppmann's fencing tokens: the scheme "requires the storage server to take an active role in checking tokens".
  - A lock that expires with time loses data when its holder sleeps. restic 0.15.0's changelog (#2715) describes the
    case its stricter locks guard against: a backup's host enters standby, another host runs `unlock` and `prune`,
    and `prune` removes the data the backup was adding.
- **Conditional requests.**
  - RFC 9110: `If-Match` (13.1.1) compares entity tags strongly, `If-None-Match: *` (13.1.2) writes only where nothing
    is, and a failed condition is 412 (15.5.13).
  - Amazon S3 documents both on PutObject: "the first write operation to finish succeeds"; a conflict answers 409,
    after which S3 says to fetch the ETag and retry; and `If-Match` on a key that doesn't exist, or that a delete
    removed meanwhile, answers 404. Cloudflare R2 evaluates them "at the moment the write commits"; a write that timed
    out "may still commit", and one key takes at most one write a second, beyond which it answers 429.
  - The Amazon S3 Developer Guide's "Error responses" gives `RequestTimeout`, a connection not read or written in
    time, as 400, and `RequestTimeTooSkewed`, a request time too far from the server's, as 403.
  - Providers differ. Third-party reports show Backblaze B2 answering 501 and DigitalOcean Spaces ignoring `If-Match`
    without an error. Google Cloud Storage's S3 endpoint takes the standard headers on reads only.
  - The OCI Distribution Spec has no conditional manifest `PUT`.
- **Addressing.** S3 takes the bucket in the path or in the host name, and has put off retiring the path ("Virtual
  hosting of general purpose buckets"); a wildcard certificate covers no bucket name with a dot. Tigris serves new
  buckets in the host name alone since 2025-02-19.
- **Other places for the pointer.**
  - CloudKit has `ifServerRecordUnchanged` and atomic zones. Its private database belongs to one Apple Account, its
    quota is the person's iCloud storage, its entitlement needs a profile, and CI can't reach it. Apple's DTS has not
    confirmed it from a LaunchAgent (forum threads 760808 and 703311).
  - A pointer on `api.osmates.com` would send the service when and where each machine moves, which ADR-0212 point 18
    rules out ("Nothing else about machines or guests").
- **The TPM's state lies plain at rest.**
  - ADR-0051 point 4 writes it with a header, a length and an unkeyed SHA-256, mode 0600. A suspension's and a memory
    snapshot's `machine.plist` hold the TPM's volatile state plain beside the saved memory (ADR-0064).
  - The file holds the TPM's secrets, and BitLocker seals to PCR 7 and 11, where PCR 7 holds what Secure Boot trusts
    byte for byte and not the firmware's code (ADR-0051). So that file, the disk and `nvram.bin` open on any Mac what
    the TPM keeps: BitLocker's key where BitLocker is on, and always Windows Hello's keys, passkeys and work or school
    keys ([ADR-0117](0117-imported-windows-machines-keep-system-uuid.md)).
  - New Windows machines keep device encryption off with `PreventDeviceEncryption`
    ([ADR-0024](0024-windows-machines.md) point 3). BitLocker is on only where a person turned it on or an imported
    machine had it.
  - TCG 4.3.2.3: "The vTPM state MUST be secured against unauthorized access, duplication, alteration and destruction
    when placed on persistent storage."
- **Earlier builds.**
  - An OSMates build decodes `config.json` with the keys it knows, drops the others at its next save, and leaves a
    newer version out of its library untouched ([ADR-0014](0014-machine-bundles.md) point 4,
    [ADR-0094](0094-snapshots-before-machine-version-changes.md) point 9).
  - `.volumes.json` records each other volume's library with its machines as full configurations
    ([ADR-0159](0159-machine-libraries-on-any-volume.md) point 2). `LibraryFolders.registry()` reads the whole file
    through the configuration's migration, which throws at a newer version, and on any error moves the file to
    `.volumes.json.unreadable` and starts with no other library: the same in `v0.7.0-beta.1` and on `main`.
  - A missing TPM state means a new TPM, and a state file of another version is refused as damaged, with "move `tpm`
    out of its bundle" as a way out (ADR-0051 point 5).
- **Clones and templates copy the TPM's state** ([ADR-0033](0033-clones-and-runs.md) point 1,
  [ADR-0161](0161-templates-for-new-machines.md) point 4, ADR-0186 point 2). Every machine made from one template has
  the same TPM seeds. Throwaway runs, CI slots ([ADR-0184](0184-ci-jobs-in-throwaway-clones.md)), GitLab jobs and
  trajectory batches make ephemeral clones with no one to ask.
- **What travels.** ADR-0186 sends 32 MiB ranges uncompressed. Proxmox Backup Server cuts an image into fixed 4 MiB
  chunks and, when it encrypts, digests each with a secret key mixed in. Nobody has measured how much a Windows
  desktop's disk changes in a day.
- **osmatesd has no profile.**
  - It is a bare executable at `Contents/Helpers/osmatesd`, run by the LaunchAgents of
    [ADR-0093](0093-daemon-updates-restore-running-machines.md) point 4 and
    [ADR-0123](0123-machine-start-at-login.md) point 3. It reads its build from the app three folders above its
    executable (ADR-0093 point 1), and finds the worker, `Resources`, `osmates` and the launcher template of
    [ADR-0249](0249-windows-apps-in-mac-windows.md) point 12 beside or above its executable.
  - Apple's TN3137, "On Mac keychain APIs and implementations": the data protection keychain is available only to a
    program in a user context, as a LaunchAgent is, and macOS takes the program's access groups from its code signing
    entitlements, which "must be authorized by a provisioning profile". Only an app-like bundle embeds a profile
    (Apple, "Signing a daemon with a restricted entitlement"), with its own bundle ID, App ID and profile.
  - Apple's DTS corrected its earlier answer that Secure Enclave access is data protection keychain access: CryptoKit's
    `SecureEnclave` types make a Secure Enclave key from a daemon, which "AFAICT this does actually work", with no
    official answer on support (forum threads 786171 and 804612). A key made
    `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly` is refused with `errSecInteractionNotAllowed` until a user has
    logged in since the restart (thread 804612), and never moves to another device. So
    [ADR-0199](0199-fido-security-key-on-the-engine.md)'s "a build signed without a profile has no Secure Enclave" is
    unproven for osmatesd either way.
  - A login keychain is a file of the home folder, and goes wherever a backup or Migration Assistant takes it.
- **Libraries.**
  - aws-sdk-swift 1.8.50's S3 client links aws-crt-swift, AWS's C runtime, and smithy-swift 0.277.0's runtime, and
    sends through URLSession on a Mac. It brings no SwiftNIO: only smithy-swift's `SmithySwiftNIO` does, which
    [ADR-0150](0150-local-mcp-over-authenticated-http.md) points 2 and 11 keep out of osmatesd.
  - AWS specifies Signature Version 4. For S3, "you do not normalize URI paths", and each path is encoded once. The
    Amazon S3 Developer Guide's "Signature Calculations for the Authorization Header: Transferring Payload in a Single
    Chunk" gives worked examples with their credentials, canonical requests, strings to sign and signatures.
    awslabs/aws-c-auth carries generic vectors in `tests/aws-signing-test-suite/v4`, 38 cases of a service named
    `service` with no `%` in a path; its runner encodes every path twice and most cases normalize it.
  - CryptoKit has HPKE (RFC 9180) with `P256_SHA256_AES_GCM_256`, and a Secure Enclave P-256 key agreement key is an
    HPKE recipient, from macOS 14. It has no `DeriveKeyPair`. Compression has LZ4 and no zstd.
  - draft-ietf-jose-hpke-encrypt-22, in the RFC Editor's queue, registers `HPKE-7-KE` for JWE: DHKEM(P-256,
    HKDF-SHA256), HKDF-SHA256 and AES-256-GCM.
  - None of it needs macOS 27 ([ADR-0221](0221-current-and-previous-macos.md)).
- **The product.**
  - Pro is bought once per person for three Macs (ADR-0212), and OSMates pays for no storage of people's machines.
  - Every feature's code is MIT, and a build from source may turn Pro's features on (ADR-0164 point 6,
    [ADR-0238](0238-free-for-every-use.md)).

## Decision

1. **A move, not a copy.**
   - A roaming machine is on one Mac at a time, its Mac. Only its Mac starts it, reverts it, or clones it.
   - Every other Mac of its store keeps it parked: its disks as the seed of the next move, no TPM state, and no start.
   - A copy that runs beside it is a clone (point 17), with a new identifier, MAC address, instance-id and VM
     generation.
   - Windows machines, and Linux machines on either engine. A macOS machine's iCloud identity belongs to its Mac
     ([ADR-0132](0132-macos-hardware-compatibility-and-icloud-identity.md)), and FreeBSD on the engine
     ([ADR-0207](0207-windows-server-and-freebsd-on-the-engine.md)) is not part of this decision.
2. **The store.**
   - **`RoamingStore`**, an application port of seven operations:
     - `get(key)` returns the bytes and the ETag, or `missing`;
     - `head(key)` returns the ETag, or `missing`;
     - `create(key, bytes)` writes only where nothing is (`If-None-Match: *`), and returns `created` or `exists`;
     - `replace(key, bytes, ifMatch:)` returns the new ETag, `preconditionFailed`, or `missing`, S3's 404 for a key
       that doesn't exist or that a delete removed meanwhile;
     - `delete(key)`;
     - `list(prefix)`, for history (point 25), `roam status`, a move by name, the rollback check (point 6) and the
       requests to join;
     - `isPublic(key)`, the write probe's unsigned `GET` (point 4).
   - **Backends.** `S3RoamingStore` is the only one, so its tests run it against S3's wire: `FakeS3` in
     `OSMatesTesting` serves it in the test process and injects a lost answer, a 404 to `If-Match`, 409, 412, 429, 501,
     a write that timed out and committed, at once or later, a `DELETE` that lands after its timeout, an object put
     back, changed or deleted between two requests, and a store that ignores or refuses the conditional headers.
   - **Not a store:** a pointer on `api.osmates.com`, an OCI registry, iCloud Drive, CloudKit, and any store without
     conditional writes.
   - **Layout,** under the prefix the person picks, which takes letters, digits, `-`, `_`, `.` and `/`:
     - `store.json`: a random store ID and the format, created once;
     - `rosters/<n>.json`: roster `n`, created once (point 7);
     - `requests/<deviceID>.json`: a new Mac's request to join, created once;
     - `machines/<roamingID>/pointer.json`: created by `roam enable`, then replaced only with `If-Match` (point 6);
     - `machines/<roamingID>/keys/<epoch>.json`: the key protector of each key epoch, created once and then replaced
       only with `If-Match` (point 14);
     - `machines/<roamingID>/manifests/<digest>`, `files/<digest>` and `chunks/<chunkID>`: created once, never
       replaced.
   - A `roamingID` is random, never the machine's identifier.
3. **The S3 client.** OSMates' own, on URLSession, which takes the Mac's proxies and trust settings.
   - Signed `PUT`, `GET`, `HEAD`, `DELETE` and ListObjectsV2, and one unsigned `GET`, the write probe's step 10.
     Nothing else.
   - Signature Version 4 is written from AWS's specification with S3's rules: each path segment URI-encoded once and
     never normalized, and the body's SHA-256 in `x-amz-content-sha256`. No other checksum header is sent.
   - Its tests take the Amazon S3 Developer Guide's examples (GET Object, PUT Object of `test$file.text`, GET Bucket
     Lifecycle and GET Bucket), which check S3's encoding, and the vectors of
     `aws-c-auth/tests/aws-signing-test-suite/v4`, run with their normalizing and double encoding, which check the
     canonical headers, the query string and the string to sign.
   - **Addressing.** The bucket goes in the host name, or in the path for a store added with `--path-style`, which the
     guide names for each provider that needs it. A bucket name with a dot over HTTPS, and an endpoint that is an IP
     address, take `--path-style`: the client refuses the host name there.
   - HTTPS to every endpoint. Plain HTTP only to this Mac (`localhost`, `127.0.0.0/8`, `[::1]`), for the wire tests. A
     redirect is never followed, since the next host would get the request's signature.
   - **Attempts.** A failed connection, a 429 and a 5xx but 501 are sent again, signed again with the same body and
     condition, up to 4 attempts, 1, 2 and 4 seconds apart. So is a `PUT` answered 409, since the same condition
     settles it: a key that changed meanwhile answers 412. A 501 names a header the store doesn't implement, which no
     attempt changes. No other 4xx is sent again, the 400 `RequestTimeout` included.
   - After the last attempt the client can't tell a request that never left from one whose answer was lost. Point 6
     takes a conditional write's as unresolved.
   - Not aws-sdk-swift: its S3 client would link aws-crt-swift, AWS's C runtime, and smithy-swift's runtime into
     osmatesd for five requests.
4. **Providers.** The probe decides. The endpoint's host only labels the tier.
   - **Documented, taken once the probe passes:** Amazon S3 general purpose buckets in one Region, Cloudflare R2, Tigris
     single-region and multi-region buckets, Scaleway, OVHcloud and IDrive e2, each named by its endpoint's host. Each
     documents conditional writes on PutObject. MinIO AIStor documents them too, but runs at a host of the person's
     own, which names no provider, so it is labeled as probe only.
   - **Probe only:** any other endpoint that passes, such as Wasabi or a Hetzner bucket without versioning. The app and
     `roam store test` say the provider doesn't document conditional writes, so a passed probe is evidence and not a
     promise.
   - **Refused by endpoint, whatever the probe says:** Google Cloud Storage's S3 endpoint, DigitalOcean Spaces, an S3
     Multi-Region Access Point ARN and plain HTTP away from this Mac (`storeRefused`).
   - **Refused by the guide:** Tigris global and dual-region buckets, which are eventually consistent across regions,
     and two Macs on two replicas of one bucket. OSMates can't tell either from the Mac.
   - **The write probe,** under `probe/<uuid>/`, with the store's own bucket, prefix, addressing, credential and client:
     1. `create` of `a`: 200.
     2. `create` of `a` again: 412. A 200 means the header was ignored (`storeLacksConditionalWrites`); 400 or 501
        refuse too.
     3. `get` of `a`: the body, and the ETag `e1`.
     4. `replace` of `a` with a random ETag: 412.
     5. `replace` of `a` with `e1` and a new random body: 200, with an ETag other than `e1`.
     6. `replace` of `a` with `e1` again: 412.
     7. `get` of `a`: step 5's body.
     8. `replace` of `c`, which doesn't exist, with `e1`: 404 or 412. A 200 means a write where nothing was.
     9. Eight `create`s of `b` at once: exactly one 200. A 409 or a 429 on the last attempt counts as not created.
     10. An unsigned `GET` of `a`: refused, else `storeIsPublic`.
     11. Every probe object deleted.
   - It runs when a store is added, after each update of OSMates, when a conditional write answers a status the
     client doesn't expect, and with `roam store test`. A store that fails it is not used until it passes. OSMates
     never falls back to the last writer winning.
5. **Credentials.**
   - Each Mac has its own access key, typed on that Mac. `roam store add` reads the secret from standard input, or the
     terminal without echo.
   - The official app keeps it in the data protection keychain, in osmatesd's access group,
     `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`. A build without osmatesd's profile keeps it in the login
     keychain with osmatesd on the item's access list. Never synchronizable.
   - The guide gives each documented provider's steps. For S3: `s3:GetObject`, `s3:PutObject` and `s3:DeleteObject`
     on `<bucket>/<prefix>/*`, `s3:ListBucket` with an `s3:prefix` condition, and a bucket policy that refuses an
     object creation carrying neither `If-None-Match` nor `If-Match`: one `Deny` of `s3:PutObject` whose condition is
     `Null` true for both `s3:if-none-match` and `s3:if-match` and `s3:ObjectCreationOperation` true, as AWS's example
     that requires `s3:if-match` denies. Every object is created with the first header or replaced with the second.
     R2's tokens scope to a bucket, not a prefix, so the guide suggests a bucket for roaming alone. Versioning stays
     off, or a lifecycle rule removes noncurrent versions.
   - Removing a Mac starts at the provider: the app and the command line ask the person to delete that Mac's access
     key there first, since a Mac that can still write could put a roster in the way of every change (point 7).
6. **The pointer and its fencing.**
   - **The object:** a JWS (RFC 7515), `ES256`, in the Flattened JSON Serialization, signed by the Mac that wrote it.
     Its payload: `format`, the `roamingID`, `sequence` (an unsigned 64-bit number that only rises), `mac` (the device
     ID of the machine's Mac, or `null` once parked), `manifest` (a digest), `checkpointAt`, `writeID` (new for each
     write) and `forcedFrom` (the Mac and sequence a forced move, or the answer to a rollback, took the machine from).
     No Mac's name.
   - **What each Mac keeps.** osmatesd keeps, for each machine of its stores, outside any bundle and under its device
     ID: the newest pointer it read, or wrote and saw answered with a 200 or found carrying its `writeID`, as its
     sequence and its digest; the sequence of the newest manifest that an accepted pointer named or a move took; and
     the `writeID` of each write it sent that is unresolved.
   - **A signed object's digest** is the SHA-256 of what its signatures cover: the protected header and the payload as
     signed, `protected.payload`, or a roster's payload alone, since its signatures have each their own header. A
     store, or someone with its credential, can serialize a JWS again, with other whitespace, member order or an
     unprotected header, and an ECDSA signature has a second valid form; none of that changes the digest, so a pointer,
     a roster or a key protector serialized again is the object each Mac verified.
   - **A pointer is accepted** when its signer is a Mac of the newest roster this Mac verified and, when the pointer
     names a Mac, that Mac; or when a Mac that a roster removed signed it and that roster's `removed` records its
     sequence and manifest (point 7). Another is `objectUnverified`, and only a forced move replaces it (point 11).
   - **Each write** names in `If-Match` the ETag of the pointer this Mac last wrote, or last read and accepted, and is
     sent only when that pointer says what the write expects: for a checkpoint or a park, this Mac at the sequence this
     Mac last wrote; for a move here, parked; for a forced move, the Mac and sequence the person was shown. A newer
     pointer that says otherwise is `movedAway`, or a new read and the person's question again.
   - **Unresolved writes.** A write's `writeID` is kept from before its request leaves until a read settles it. A
     pointer that carries it is this Mac's write. One whose ETag is still the write's `If-Match` gets the same request
     again, with the same `If-Match` and body, since R2 may commit a write that timed out at once or later. Any other
     pointer means the write can't commit, since its condition fails. A Mac settles a machine's unresolved writes
     before it writes that pointer again.
   - **Its answers:**
     - 200: the write is this Mac's, and its ETag the one the next write names.
     - 412: a read settles the write, and a pointer that isn't this Mac's write says what changed.
     - 404: the pointer is gone, which only `roam disable` on the machine's Mac or someone with the store's credential
       does. On the machine's Mac it is `storeDamaged`: the machine goes on starting there, and `roam enable`, once the
       person confirms, creates the pointer again one above the highest sequence this Mac kept. Another Mac shows the
       machine as missing from the store, and its bundle stays parked. The one other Mac that creates it is the one
       whose own `roam enable` stopped before its pointer, which its record of the machine says: its bundle waits
       parked until `roam enable` runs again or `roam disable` ends it. A copy that a restore brought, whose record
       knows nothing of the machine, stays parked.
     - Anything else, the client's last 409 or 5xx, a timeout, no answer and an error before the request left included
       (point 3): the write stays unresolved. So does a refusal, a 403 among them, since an attempt before it whose
       answer was lost may have committed.
   - **`sequence` is the fencing token,** and the store checks it through the ETag at every write. Manifests, files
     and chunks are only created, so a Mac that lost the machine can leave orphans and never change what the pointer
     names.
   - **No TTL.** Nothing expires with time (point 12).
   - **Rollback.** Someone with the store's credential can put back an older pointer they saw.
     - A pointer below the newest one this Mac kept, or at its sequence with another digest, is `rollbackRefused`: a
       security event in the audit trail and an alert, never `movedAway`. So is a manifest that a pointer names below
       the newest manifest sequence kept; the older manifests that history and a chain read are not checked this way.
     - Before a move here, forced or not, the Mac lists `manifests/`, and one it accepts whose sequence is above the
       pointer's is `rollbackRefused` too: the pointer went back over a checkpoint. The exception is a manifest at the
       pointer's sequence + 1 signed by the Mac the pointer names: that Mac's checkpoint whose pointer write hasn't
       landed, which a forced move takes in place of the pointer's manifest. After `objectUnverified` a forced move
       skips this check and writes one above the highest sequence this Mac kept.
     - The machine's Mac answers a rolled-back pointer by writing its own again, one above the highest sequence it has
       seen, with `forcedFrom` naming the pointer it replaces. Its next checkpoint heads every object its manifest
       names and creates the missing ones again, since whoever put the pointer back may also have deleted them.
     - Only a Mac whose newest kept pointer is its own write and names it answers. A copy whose newest kept pointer is
       another Mac's is a fork (point 11), which answers nothing, even when the pointer put back is one it wrote: it
       refuses with `movedAway`.
7. **The roster and the Macs.**
   - **A roster** is a JWS, `ES256`, in the General JSON Serialization, so that a roster that names a new recovery
     recipient carries a second signature by it. Its payload:
     - the store ID, its number `n`, and roster `n - 1`'s digest (point 6);
     - the recovery recipient;
     - for each Mac its device ID, its key kind (`secureEnclave` or `software`), its HPKE and signing public keys, and
       the Mac that approved it;
     - `names`, a JWE in point 14's form whose recipients are the roster's Macs and its recovery recipient, which holds
       each Mac's name: the store holds no name in the clear, and nobody with the store's credential can relabel a Mac;
     - in a roster that removes a Mac, `removed`: that Mac's device ID and, for each machine of the store, the
       pointer's sequence and digest, the manifest's digest and the digest of each key protector the removed Mac
       signed.
   - **Each signed by the one before.** Roster 1 is signed by the store's recovery key (point 15). Roster `n` is
     signed by a Mac of roster `n - 1` or by its recovery key, and one that names a new recovery recipient by that new
     recovery key too. Each is created once, at `rosters/<n>.json`: of two changes at once, the second finds `exists`,
     reads the new roster and starts again from it.
   - **The envelopes.**
     - Every signature's `kid` is its key's RFC 7638 thumbprint. A device ID travels in a payload, never in a header.
     - A roster's protected headers are `alg` and `kid`. Its payload is `format`, `store`, `number`, `previous` (none
       in roster 1), `recovery` (`agreementKey` and `signingKey`, as JWKs), `macs` (each `device`, `keyKind`,
       `agreementKey`, `signingKey` and `approvedBy`, none for a Mac that the recovery key let in), `names` and
       `removed`. The plaintext of `names` is `store`, `number` and `names`, from device ID to name, so it opens only
       as its own roster's.
     - A request to join is a JWS in the Flattened JSON Serialization whose protected header carries its signing key as
       `jwk` beside its `kid`: it proves the request holds that key, and the fingerprints prove whose it is. Its
       payload is `format`, `store`, `device`, `keyKind`, `agreementKey`, `signingKey`, `roster` and `name`, a JWE whose
       plaintext is `store`, `device` and `name`.
     - `store.json` is `format` and `store`. Every object is at most 1 MiB, and a JSON object with a name twice is
       refused.
   - **Pinned at join, followed forward.** Each Mac keeps roster 1, whose digest is the store's fingerprint, and the
     newest roster it verified. It reads `rosters/<n + 1>.json` and on until one is missing, and takes each only when it
     names the digest of the roster before and a Mac or the recovery key of that roster signed it. A lower number than
     it holds is `rosterRollback` and a security event: the next change on a Mac of the roster creates the rosters it
     holds again, then makes its own.
   - **A roster that doesn't verify** is `rosterUnverified` and a security event. Only someone with the store's
     credential puts one there, and it would stand in the way of every change after it, so a Mac of the roster before
     deletes it and goes on with its own change. A roster whose `format` is above what this build reads, and which a
     Mac or the recovery key of the roster before signed, is `rosterTooNew`: a newer build on a Mac of the roster wrote
     it, so it stays and changes wait for an update. Its format is read before the rest of its payload, and one that no
     such key signed is `rosterUnverified`. A roster that verifies at a number this Mac already holds, with another
     digest, means a roster was deleted and replaced: that is `rosterReplaced`, an alert and a security event. Nothing
     after it is deleted, and this Mac changes nothing in the store until the person removes the store from it and
     joins again.
   - **Machines go on** under the chain this Mac verified while a roster after it doesn't verify or the newest one is
     gone: a checkpoint, a park or a move is signed for, and checked against, the rosters this Mac holds. A newer
     build's roster or a replaced one stops them, since this Mac can't tell which Macs it names.
   - **Joining.** A new Mac reads the rosters, creates `requests/<deviceID>.json` with its public keys and its name
     sealed with HPKE to the newest roster's Macs, and shows two fingerprints, each as 16 hexadecimal digits as
     [ADR-0151](0151-mac-pairing-and-remote-machine-control.md) shows a device's: its own, the SHA-256 of its public
     keys and its device ID, and the store's. Then either:
     - on a Mac of the roster, `roam devices approve <id>` shows the request's name, its fingerprint and the store's;
       the person confirms on each Mac that the other shows the same, and the approving Mac signs the next roster
       with the new Mac in it. The approve carries the fingerprint the person confirmed, and osmatesd reads the request
       again and approves it only while it shows that fingerprint: a request replaced since the person read it, other
       keys under the same device ID, is refused. An approve run again after its roster landed seals the key
       protectors again; or
     - on the new Mac, `roam join <store> --recovery-key` checks the chain from roster 1 and takes it only when its
       newest roster names the key's recipient: the roster that first named it carries the key's signature, which
       fixes every roster before it through their digests. It then signs the next roster with the recovery key. This
       suits two Macs that are never on at once.

     The new Mac pins roster 1 when it adds the store, and shows its fingerprint then. The person compares it with the
     fingerprint a Mac of the roster shows before approving; with the recovery key, the chain from that roster 1 must
     name the key's recipient. A forged store learns at most the name sealed in a request made from its forged
     roster, and a store added by mistake is removed and added again.
   - **Key protectors follow.** The approving Mac, or the new Mac with the recovery key, seals each key protector of
     every machine again for the new roster, the new Mac among its recipients, and signs it, with `If-Match`
     (point 14). The new Mac can then move here any checkpoint the store keeps, without waiting for the machine's Mac.
   - **Removing a Mac,** from another Mac of the roster or from itself, once the person deleted its access key at the
     provider (point 5):
     - The removing Mac reads and verifies each machine's pointer under the current roster, and creates the roster
       without the Mac, whose `removed` records it, the manifest digest it names and the key protectors that Mac
       signed. One create holds all of it, so no crash leaves half a removal. The manifest isn't read: it is named by
       the digest of its sealed bytes, which the verified pointer vouches for.
     - From that roster on, an object the removed Mac signed is accepted only as `removed` records it: that pointer,
       by its SHA-256, that manifest and the ones before it that it names, and those key
       protectors. A checkpoint it made before its removal still moves, and nothing it writes after counts.
     - A Mac parks its machines before it removes itself: osmatesd refuses the removal while a machine's pointer names
       this Mac or a write of it is unresolved, since once out of the roster it can't park them. The next checkpoint
       of every machine starts a new key epoch (point 15).
8. **Moving a machine here.** `roam move-here`, on a Mac of the roster, of a parked machine.
   1. **Prefetch,** read-only and at any time, also while another Mac has the machine: the chunks of the newest
      manifest that the Mac's index lacks.
      - The manifest is the one the pointer names. A chunk counts as held when the bundle's index names it at the same
        place. An index another Mac made, or of another epoch or chunk size, names no chunk of it, so nothing is
        prefetched for that bundle and step 5 hashes its disks. For a machine the library lacks, every chunk but a
        chunk of zeros is fetched.
      - The chunks stay sealed as the store keeps them, in osmatesd's caches, which Time Machine leaves out and the
        system may empty: `~/Library/Caches/OSMates/Roaming/<roamingID>/<chunkID>`. Each machine keeps one
        checkpoint's: a prefetch of a newer one deletes the rest. Step 5 opens each as it opens the store's, and reads a
        chunk that doesn't open from the store.
      - `roam prefetch <machine>` runs it as a job, and `roam move-here` runs it before step 2, so the pointer names
        this Mac only for what is left. In a move, a store that refuses the manifest or lacks a chunk stops the move
        before the pointer moves; a cache volume short of room leaves step 5 to read every chunk from the store, where
        `roam prefetch` refuses with `insufficientSpace`. A move that ends, `roam disable` and `roam store remove`
        delete the machine's chunks. `roam status` shows how much a machine has prefetched.
   2. **The pointer:** parked to this Mac, with `sequence + 1` (point 6), once the rollback check of `manifests/`
      passed and step 3 took the manifest it names, so that a checkpoint this Mac can't take never moves the pointer.
      A pointer that names another Mac stops the move with `onAnotherMac(mac:since:)` and offers a forced move
      (point 11).
   3. **The manifest** the pointer names, before step 2 and again before step 5: accepted (point 14), its signed
      payload naming this `roamingID`, the epoch and a sequence no lower than the Mac kept, its settings this
      machine's, and an `oldestReader` and libtpms profile this build reads (`manifestTooNew`). `oldestReader` is the
      first release of the manifest's format, which changes only with the format, never the build that sent it.
   4. **The bundle.**
      - A machine the library has keeps its bundle.
      - For one the library lacks, a new bundle with the manifest's identifier, MAC address, name, host name and
        settings, in the library of `--volume` or of the startup volume
        ([ADR-0159](0159-machine-libraries-on-any-volume.md)), under the name given when another machine has its
        name. An identifier a template, a creation or a machine being deleted holds is `machineIdentifierInUse`. A
        Keychain item left under the identifier is removed first, as ADR-0117 point 9 does.
      - Either way the bundle stays parked until step 8. A fork's bundle, which still names this Mac (point 11), is
        parked before step 2, so that nothing starts or checkpoints its old disks while the move is unfinished.
      - A Windows machine's has `sealedTPM` from here on, so a crash before its state arrives never gives it a new TPM
        (point 16).
   5. **The rest is received** into a staged snapshot, `snapshots/.<uuid>.creating`
      ([ADR-0013](0013-live-snapshots.md), [ADR-0124](0124-machine-listing-storage-accounting-and-backups.md)): each
      disk cloned from the seed with `clonefile`, each changed chunk checked and written in place, each chunk of zeros
      punched out, and the snapshot committed as any other, of origin `received`. A disk that ran since the checkpoint
      this Mac last sent or received, as a fork's did (point 11), or whose index another Mac made, as a copy's from a
      backup or Migration Assistant, is hashed first, as a sender's baseline is (point 18). A chunk or
      file the manifest names that the store lacks refuses the move with `storeDamaged`, which parks the pointer again;
      the Mac that made the checkpoint still has it, and once the machine is back there its next checkpoint heads every
      object its manifest names and creates the missing ones again, as after a rollback (point 6).
   6. **The received snapshot becomes its state** as a revert does. The save before a revert (ADR-0079 point 2) is
      skipped when the bundle is still the checkpoint this Mac last sent or received, and taken when it ran past it.
      The settings that travel come from the manifest; this Mac's own stay: its network, shares, credentials,
      forwards, workspace, owner, start at login, keep-awake, watchdog, disc, recording, camera and security key, which
      `forImage()` leaves out or turns to NAT. A new bundle's own settings start as `forImage()` leaves them.
   7. **A new VM Generation ID,** always, for a machine on the engine.
   8. **The local key protector,** sealed to this Mac, the roster's Macs and the store's recovery recipient
      (point 15), the TPM's state of every older epoch sealed again with the newest epoch's `tpmKey` (point 16), and
      last `roaming` naming this Mac.

   A move that stops after step 2 because the store is out of reach goes on as a job resumes. One that is cancelled
   or refused, a volume here that fills among them, parks the pointer again, with `sequence + 1`; after step 6 the
   bundle's TPM state and key protector go too, as at a park (point 10).
9. **Checkpoint,** a send while the Mac keeps the machine.
   - At each shutdown of the guest on the machine's Mac, while the setting "Checkpoint when the machine shuts down" is
     on, as it is by default: a stop with no reason after the machine ran. A forced turn-off, a crash, a suspend and
     a discarded suspension take none. Also with `roam checkpoint`, which of a running
     machine takes its disks as a clone of a running machine does (ADR-0033 point 2).
   - **Steps:**
     1. A snapshot of origin `checkpoint` (ADR-0079).
     2. The changed chunks (point 18).
     3. The chunks the store lacks, by `create`: chunks not in the last manifest and not yet sent in this job. `exists`
        is fine.
     4. The small files, then the manifest, under the current epoch: the newest whose key protector this Mac accepts,
        or a new one when point 15 starts it. A newer epoch found here starts the checkpoint again under it.
     5. The pointer: this Mac, the new manifest, `sequence + 1` (point 6).
     6. When step 3 began within two minutes of a pointer write of this Mac that carried `forcedFrom`, counted on
        `mach_continuous_time` from the 200 or the read that settled that write: a `head`, two minutes after it, of
        each object that step 3 or 4 found existing and the last manifest doesn't name, from a list kept with the
        job. One that is missing is created again from the checkpoint's snapshot. The
        history job of the Mac that lost the machine can delete such an object until 90 seconds after its last read of
        the pointer (point 25), which came before that write. osmatesd keeps the write's time in its record of the
        machine, so one that restarts within the two minutes counts the rest on the Mac's clock, and a clock that went
        back counts the whole two minutes again.
   - A `movedAway` at step 5 means a forced move took the machine (point 11).
   - The Mac stays awake until it ends. A checkpoint that stopped goes on later from what the store has, as a push
     does in ADR-0186. A checkpoint ends the machine's history job before step 3 (point 25).
10. **Park,** of a machine that is shut down, not suspended.
    - A last checkpoint, which starts no history job (point 25), then the pointer names no Mac.
    - On this Mac:
      - the TPM's state and the local key protector are deleted (TCG 4.2.7.1), then `roaming` names no Mac, so that a
        park that stops between goes on from the store's pointer;
      - the disks and the index stay as the seed;
      - the bundle is parked: osmatesd refuses with `parked` what ADR-0161 point 3 refuses a template, and its clone,
        export, rename, firmware update and `vm authorize`. Its listing, `vm info`, `vm move-to`, its snapshots'
        listing and deletion, and its deletion work;
      - its snapshots stay and are refused the same way. They serve again once the machine comes back to this Mac,
        as TCG allows ("unless the vTPM instance is migrated back"), with the keys of the epochs their TPM states
        were sealed in, which the store keeps until `roam disable` (point 25).
    - The refusal is osmatesd's rule, not cryptography: this Mac stays a recipient of the machine's key protector in
      the store.
    - **A copy is parked too.** A roaming machine's bundle is parked on every Mac but its Mac (point 12), whatever
      brought it there: Migration Assistant, a backup restored, or a disk. It comes back to the machine through
      `roam join` and `roam move-here`, which take its disks as the seed.
11. **A forced move,** when the machine's Mac is away.
    - `roam move-here --force`, and its own alert, which name the last checkpoint and its time, and say that what the
      other Mac did since is lost to this copy and that a copy running there goes on until that Mac reads the pointer.
    - It replaces the pointer with this Mac, `sequence + 1` and `forcedFrom`, then moves here, as point 8 does, the
      manifest the pointer named. When that pointer is `objectUnverified`, it takes instead the newest manifest this
      Mac accepts, by sequence, and the alert says that someone may have changed the pointer.
    - **The other Mac** finds out the next time it reads the pointer: at a start while online, before a checkpoint,
      and every 15 minutes while the machine runs and no request of its own is under way. It stops checkpointing, says
      so if the machine runs, and its copy becomes a fork that doesn't start under the roaming identity. Until then two
      copies run with one identity.
    - **A fork** can be discarded, made a machine of its own by a clone (point 17), or moved back with a forced move
      that loses what the other Mac did since its own.
    - The audit trail records each forced move as a security event.
12. **Starting offline.**
    - The machine's Mac is the one whose device ID its bundle's `roaming` names, and whose newest kept pointer for the
      machine names it (point 6). It starts the machine with or without a network, unless a write of a park, a move
      here or a forced move is unresolved. A Mac that doesn't have it never starts it.
    - The machine's Mac reads the pointer at a start when it can and no roaming request of its own is under way, and
      before each checkpoint. A read that fails leaves the start to the kept pointer. A pointer that names another Mac
      refuses the start with `movedAway`, and a parked one with `parked`.
    - A park, a move here and `roam disable` hold the machine while they run, so it doesn't start meanwhile.
    - A roster after this Mac's that doesn't verify, or a newest one gone, stops nothing here (point 7).
    - A start counts as running from before this gate until its run shows, and a revert and a disk growth from before
      they write `roaming/ran` until they end (point 18). A park or a move here reads the machine's state once it holds
      it, and refuses one that runs or starts.
    - Only a forced move takes the machine from its Mac.
13. **What travels, and in what form.**
    - **Disks** (`disk.img`, `disk-2.img` and on): fixed chunks, 4 MiB until measurement 2 decides between 1 MiB and
      4 MiB. A chunk of zeros, found by its content, is not sent.
    - **Small files,** each one object: `nvram.bin`, `clock`, the TPM's state as its version 2 files (point 16),
      `firmware.fd` for a machine on the engine, `machine-identifier.bin` for Linux on Virtualization.framework
      (point 19), and the settings as `MachineConfiguration.forImage()` gives them, with the identifier, the MAC
      address, the name and the host name.
    - **What stays this Mac's:** the settings `forImage()` leaves out or changes, the network among them;
      `config.json`'s `roaming`; `key-protector.json` and `roaming/`; `security-key.json`, which ADR-0199 point 8
      keeps out of every copy; `workspace/`, `discs/`, `copied-disc/`, `thumbnail.png` and `serial.log`. A passkey
      made on one Mac works when the machine runs there again.
    - **Never sent:** `suspended/` with its `memory.bin`, `machine.plist` and `state.vzvmsave`; the snapshots, with
      their `screen.png`; `ssh/`, `cidata.iso`, `user-data`, `agent.iso`, `worker.lock` and `after-update.json`; and the
      Keychain's items, the guest's password and a creation's product key. Each Mac has its own `ssh/` key, which the
      agent authorizes at each endpoint request ([ADR-0056](0056-ssh.md) points 2 and 3), and writes its own agent
      disc. A Linux machine's seed is written on each Mac with the same identifier as `instance-id`. A machine moved
      here has no password, so `vm sign-in` needs `osmates vm password` first, as a pulled template does.
    - **The manifest:** the `roamingID`, the epoch, the sequence, the digest of the manifest before, the chunk size,
      each disk's size and its chunk IDs in order as a binary list (as PBS's `.fidx`), each small file's logical name
      and the digest of its object, the oldest OSMates that reads it, the libtpms profile, the snapshot's hardware and
      the time it was made.
14. **Encryption and its containers.** Everything in the store is encrypted: chunks, small files and manifests.
    - **The machine key,** 256 random bits per key epoch. HKDF-SHA256 (RFC 5869) derives `tpmKey`, `chunkIDKey`,
      `chunkKey`, `fileKey` and `manifestKey` from it, each with its own `info` label.
    - **A chunk's ID** is HMAC-SHA256 of its plaintext with `chunkIDKey`. PBS keys its digests too, as SHA-256 of the
      data followed by a key; HMAC is the standard construction.
    - **Associated data** is a list of fields, each written after its length as a 32-bit big-endian number.
    - **A chunk's object** is a codec byte (`raw` or `lz4`), a nonce, the ciphertext and the tag of `AES.GCM` with
      `chunkKey`, whose associated data is the `roamingID`, the chunk ID and the codec. LZ4 comes from Apple's
      Compression framework, and a chunk that LZ4 doesn't shrink is `raw`.
    - **A small file's object** is sealed the same way with `fileKey`, its associated data the `roamingID`, the file's
      logical name and the codec. It is named by the SHA-256 of the object, its sealed bytes, so its name tells the
      provider nothing it could check a guess against. The signed manifest names each by that digest, so an older one
      can't stand in for it.
    - **A key protector,** `keys/<epoch>.json`, is a JWS, `ES256`, in the Flattened JSON Serialization, by a Mac of
      the roster or its recovery key, whose protected header carries the signing key as `jwk` beside its `kid`. Its
      payload holds `format`, the `roamingID`, the epoch, the roster it is sealed for, the roster its epoch began
      under, `signer`, the signing Mac's device ID or none for the recovery key, the recipients' `kid`s, and `jwe`:
      - a JWE in the General JSON Serialization (RFC 7516), its plaintext the machine key and its epoch, `enc`
        `A256GCM`, and for each recipient `alg` `HPKE-7-KE`, the recipient's key ID as `kid`, and `ek`, the HPKE
        encapsulated key, which draft-ietf-jose-hpke-encrypt-22 section 6 requires of each recipient;
      - HPKE seals only the content encryption key, with the draft's `Recipient_structure` as its `info`:
        `JOSE-HPKE rcpt`, a 0xFF byte, `A256GCM`, a 0xFF byte and no extra information. `A256GCM` seals the plaintext.
        The protected header names the `roamingID` and the epoch.

      A Mac opens or adopts a key protector only when it is sealed for a roster of this Mac's verified chain, its
      recipients are that roster's Macs and recovery recipient, and its signer is a Mac or the recovery key of the
      newest roster, or a removed Mac whose roster's `removed` records the key protector's digest (point 6). Another
      is `objectUnverified`, and a Mac that can make a valid one replaces it, with `If-Match`, reading it again after
      any answer but a 200. One sealed for a roster newer than this Mac holds stays, until this Mac has read that
      roster.
    - **A manifest** is a JWE in the Flattened JSON Serialization, since `dir` has one recipient: `alg` `dir`, `enc`
      `A256GCM`, with `manifestKey`. Its protected header holds the format, the `roamingID`, the epoch and the signing
      Mac's device ID. Its plaintext is a JWS, `ES256`, by the checkpointing Mac's signing key, over the manifest's
      fields, the `roamingID`, the epoch and the sequence among them: signed, then encrypted, as RFC 7519 section 11.2
      advises. It is named by the SHA-256 of its sealed bytes. A Mac accepts a manifest that a Mac of the newest roster
      signed, or whose digest an accepted pointer, an accepted manifest as the one before it, or a roster's `removed`
      names.
    - **CryptoKit's HPKE** with `P256_SHA256_AES_GCM_256` does the key encapsulation and the key schedule. RFC 9180's
      `DeriveKeyPair` for P-256 (section 7.1.3), which CryptoKit doesn't offer, is OSMates' own, tested with the
      vectors of RFC 9180 appendix A.3.
15. **Key custody.**
    - **Each Mac's device keys:** a P-256 key agreement key and a P-256 signing key, and its device ID, 16 random bytes
      made with them.
      - The official app makes them in the Secure Enclave with CryptoKit. Both keys' `dataRepresentation`s and the
        device ID are one generic password item of the data protection keychain, in osmatesd's own access group,
        `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`, as Apple's "Storing CryptoKit Keys in the Keychain" keeps
        one: service `com.osmates.OSMates.device-keys`, account the `HostIdentity` ID and ` keys`. Only a program whose
        profile allows that group reaches the item (TN3137), and only this Mac's Secure Enclave uses the keys.
      - The Mac's own recovery recipient is a second item beside it, account the ID and ` recovery`. Both are found by
        their attributes, read and changed by reference, and never deleted.
      - No file holds a `dataRepresentation`: ADR-0212 rejected that, since "any process of the same user could ask the
        enclave to open it".
      - A build without osmatesd's profile keeps software keys in the login keychain with osmatesd on the item's access
        list, as ADR-0151's device identity has its helper on its own. Its roster entry says `software`.
      - The keys are bound to the `HostIdentity` ID of the Mac that made them (ADR-0212 point 4). A Mac that finds keys
        made on another, as a login keychain brings software keys, makes its own and joins as a new Mac.
    - **Recipients of a machine's key protector:** this Mac; the roster's Macs, while it roams; the recovery recipient
      that covers it.
    - **The recovery key.**
      - 256 random bits, shown once to print or keep in a password manager, and kept on no Mac. It is shown as 56
        characters of RFC 4648 base32 in groups of four: the 256 bits and the first 24 bits of their SHA-256, which
        catch a mistyped character.
      - HKDF from it gives two seeds, and `DeriveKeyPair` makes a P-256 key of each: an HPKE recipient key and a
        signing key. Their public halves are the recovery recipient.
      - **A Mac's own** covers that Mac's machines that don't roam, and is optional. It is offered by Settings >
        General's Create Recovery Key…, at the first creation of a Windows machine, and at the first sealing of the
        Mac's existing machines (point 16), or at the app's next launch when that sealing ran with no app, from the
        login job, the command line or a CI slot. The person can skip each. osmatesd keeps the offer due and the
        occasions already offered in its defaults, and its status carries the offer to the app, which shows it in the
        library once no creator sheet is open. Making a key ends every offer.
      - **A store's** is required. `roam store add` of a new store asks for it, a new one or the Mac's own, typed since
        no Mac keeps it, and it signs roster 1. It covers the store's machines.
      - **A Mac with no key of its own** may use its store's for its machines that don't roam. When a newer roster
        names another recovery recipient, the Mac asks the person before it puts that one in its local key
        protectors: another Mac of the roster chose it.
        - The store's recipient this Mac uses is a third item beside the others, account the ID and ` store recovery`,
          with the store's name. It covers the Mac's machines that don't roam, a creation's included, as the Mac's own
          would, and the Mac's own replaces it once made.
        - The Mac takes a key the person gave it at once: one that makes a store, a `roam join --recovery-key`, or a
          `recovery-key create --store` on this Mac. One store's at a time: while it uses one, another store's key is
          never offered.
        - A key another Mac chose, a first one after an approved join or a newer roster's, waits as an offer in
          osmatesd's defaults, one at a time, with the store and the roster that names it. osmatesd's status carries
          it, `osmates status` shows it, and `recovery-key use --store <store>` takes the newest roster's key and seals
          the machines that don't roam to it. Making the Mac's own key, or removing the store, ends the offer.
      - **Making one.** The command line and the app make the key and show it before osmatesd keeps its recipient, so no
        key is kept that the person never saw, whatever fails after. osmatesd keeps it in the keychain first, a failure
        leaving the Mac as it was, then puts it in each local key protector this Mac opens, a creation's included, and
        names the machines whose key protector it can't open or write, which keep the recipient they had. After the
        keychain nothing fails the call. A roaming machine keeps its store's recovery recipient. An error after the key
        is shown, such as a lost reply, leaves the key on
        screen: the app's Try Again sends it again, and the command line says to keep it until another replaces it.
      - **Whether a Mac has one** osmatesd reads from the keychain once and then keeps, set when a key is made. While
        the keychain doesn't answer, status says unknown, which the command line takes as made, so a key is never
        replaced without `--replace`, and which the app shows as such.
      - **Replacing one.** `recovery-key create --replace` puts the new recipient in each local key protector this Mac
        opens, and names the machines whose key protector it can't open or write, which keep the recipient they had. A
        first start whose key protector lands while a key is made seals it again to the new recipient.
        `recovery-key create --store <store>` signs a roster that names the new recipient, as a Mac of the roster and
        with the new key, and puts the new recipient in every key protector of the store.
    - **Key epochs.**
      - A checkpoint starts a new epoch when a roster newer than the one the current epoch began under removed a Mac
        or named another recovery recipient: a new machine key, sealed to the newest roster in
        `keys/<epoch + 1>.json`, created once. Chunk IDs change with it, so that checkpoint sends each disk whole once
        and seals the TPM's state with the new key.
      - A local key protector keeps the key of every epoch a snapshot on this Mac uses, so a revert to an older
        snapshot opens.
      - A removed Mac, or a replaced recovery key, still opens the objects of the epochs it was a recipient of until
        history deletes them.
    - **The last resort** for a Windows machine whose BitLocker is on is its BitLocker recovery key, which Microsoft
      keeps in the Microsoft account.
16. **The TPM's state is sealed at rest, for every Windows machine, in every edition.**
    - Each machine with a TPM has a machine key and its key protector in its bundle, `key-protector.json`. A roaming
      machine's machine key is the one of point 14. A machine started from a spec file keeps it in its TPM folder,
      whatever that folder's name, so two spec files in one folder keep one each.
    - The first start writes the key protector only where the bundle has none, with an exclusive rename, so two starts
      at once keep one: the start that finds one there opens it.
    - **The local key protector** is point 14's JWS, its protected header naming the signer by `kid` and `jwk`. Its
      payload holds the format, 1, the machine's identifier, the recipients' `kid`s and `jwe`, whose plaintext is the
      machine key of each epoch. Its recipients are this Mac and the recovery recipient that covers it, and this Mac
      signs it. A Mac opens it only when it names the machine and its signer is this Mac or the recovery recipient
      this Mac keeps. `vm authorize --recovery-key` is the one exception: the Mac that signed it may be gone, so it
      takes any signer, and the recovery key and the check that the keys open the machine's state stand in for the
      signature. The roaming PR adds the roster's Macs as recipients in the same format.
    - **osmatesd is the key's custodian.** It opens the key protector before it launches the worker
      ([ADR-0005](0005-process-model.md)), and the worker asks for `tpmKey` over XPC with `tpmKey(worker:machine:)`, a
      message of its own: never in `MachineAssignment`, which the worker sends back at each rejoin
      ([ADR-0010](0010-workers-rejoin-a-restarted-daemon.md)). osmatesd answers only the machine's worker, on the XPC
      connection that checked in or rejoined as it: the pid the request names is the worker's word, and the XPC session
      gives no peer's pid to hold it to. That stops a confused worker, not a compromised one: a worker can check in as
      another machine and be handed its key, as it can already read that machine's bundle and run `osmates` as the
      person, until workers are sandboxed and authenticated ([ADR-0103](0103-fuzzing-parsers-of-untrusted-data.md)). It
      opens the key protector again for a worker that rejoined it. libvirt keeps a TPM's key in its secret store and
      hands it to swtpm through a descriptor the same way. The worker never touches the Secure Enclave for it.
    - **The file, version 2:** a header of `OSMTPM`, a zero byte, version 2 and the file's logical name, then the nonce,
      the ciphertext and the tag of `AES.GCM` with `tpmKey`. Its associated data is the header and the machine's
      identifier, each after its length as point 14 writes them. The logical name doesn't depend on the path, so a
      snapshot's copy opens too. It is written as ADR-0051 point 4 writes it: `<name>.new`, `F_FULLFSYNC`, a rename.
      `TPMStateFile.swift` and the `AssociatedData.swift` it seals with are inputs of the engine's revision (ADR-0093
      point 12).
    - **The volatile state** in a suspension's and a memory snapshot's `machine.plist` is sealed the same way, its
      logical name `volatile`. The saved memory stays plain: it is the guest's RAM, which holds BitLocker's key while
      the volume is unlocked.
    - **The checks** of ADR-0051 point 5 open it first: a file that doesn't open is refused as a damaged one is.
    - **A missing state.**
      - `config.json`'s `sealedTPM` is true once the machine's TPM state is sealed and never made anew, and false
        while it has a key protector and no state yet. Either is version 3. Each start sets it before any key protector
        is made: true where a state is, which is how the migration marks a plain state before it seals it, and false
        where none is. A creation whose installation wrote a state commits with true, and one with only a key
        protector with false. A `--tpm copy` clone has true when its source's state came with it and false otherwise.
        A bundle a move makes has true before its state arrives (point 8).
      - A machine with true whose state is missing is refused with `tpmStateMissing`, never given a new TPM, so a crash
        during a move, a park that didn't finish or a lost file never makes a second TPM. Its ways out are a revert to a
        snapshot and `vm authorize <machine> --new-tpm`. A `--tpm copy` clone of a source with true whose state is
        missing is refused the same way.
      - `vm authorize --new-tpm` sets false. `template make` and a clone's `--tpm replace` clear it, since neither
        leaves a key protector. A machine with false or without it gets a new TPM at a start with no state, as
        ADR-0051 point 5 gives one.
    - **A snapshot** holds the state sealed with its epoch's key.
    - **`config.json` version 3.**
      - A machine with `sealedTPM`, true or false, or `roaming` is version 3; other machines stay version 2. `roaming`
        holds the store, the `roamingID` and the device ID of the machine's Mac, or none while parked here. It names
        this Mac only once `roam enable` or a move here ends.
      - An earlier release refuses version 3 and leaves those machines out of its library, untouched (ADR-0014 point 4,
        ADR-0094 point 9), so it never starts a sealed machine with a new TPM, reads a sealed file as damaged, or starts
        a roaming machine another Mac has. The release's text says under Changed that the Windows machines it starts,
        and the machines that roam, don't open in earlier versions.
      - `.volumes.json` keeps each library's version 2 machines under `machines` and the others under `newerMachines`,
        which an earlier release doesn't decode and drops at its next save. So that release still reads the file and
        keeps every other volume's library, where one version 3 machine under `machines` would make it set the whole
        file aside. This build decodes each machine of `newerMachines` on its own and skips one it can't read, and a
        listing of the volume finds again what an earlier release dropped. A test decodes the file this build writes
        with the registry's types and migration as `v0.7.0-beta.1` has them.
    - **From version 2 to 3,** the migration: a version 2 machine is unsealed and doesn't roam. The first start of a
      Windows machine in a build with this decision writes version 3 with `sealedTPM`, then seals its plain state, the
      machine's and its snapshots', the volatile state included, and removes the plain files. A plain file found at a
      later start is sealed then. When osmatesd seals the Mac's first machine, the app offers the recovery key
      (point 15). Nothing writes a plain state again.
    - **A bundle on a Mac outside its key protector,** such as one restored from a backup or brought by Migration
      Assistant: `vm authorize <machine> --recovery-key` opens the key protector with the recovery key, checks that the
      keys open the machine's state, and seals it again to this Mac and to this Mac's recovery recipient, or the one
      that opened it while this Mac has none. The Mac it came from is no longer a recipient. Without a recovery key the
      start fails with `tpmKeyUnavailable`, whose way out is `vm authorize <machine> --new-tpm`: it seals new keys, and
      keeps the key protector it replaces as `key-protector.replaced.json`, the first one only. Until then the
      snapshots' states, sealed with the old keys, don't open. A recovery key found later opens the kept one: `vm
      authorize --recovery-key` then seals each state the old keys open again with the machine's keys, and removes the
      kept protector. A roaming machine's bundle is parked there instead, and `vm authorize` refuses it (point 10).
    - An import from another app still brings no TPM (ADR-0117).
    - A restore counter for reverts (TCG 4.6) is not part of this decision.
17. **Clones and templates: Copy or Replace.**
    - **`template make`** refuses a roaming machine, and deletes the machine's TPM state and key protector, and its
      snapshots', and clears `sealedTPM`. This build's first start deletes them from each template made before it. A
      machine made from a template gets a new TPM at its first start, and so does a template turned back into a
      machine; a clone of a template or of a template's snapshot never copies a TPM. `template push` never sends
      `tpm/`, and `template pull` drops the `tpm/` of an image pushed before this decision.
    - **`vm clone` of a machine with a TPM** needs `--tpm copy` or `--tpm replace`, with no default, and
      `tpmChoiceRequired` says what each choice keeps. `vm_clone` takes `tpm` with the same two values, required for
      such a source. The app has no clone command: it makes machines from templates in its creator
      ([ADR-0176](0176-macos-clones-that-keep-the-machine-identifier.md)'s alternatives), and those get a new TPM.
      - **Copy:** the state is opened with the source's key and sealed with the clone's own new machine key and
        identifier, as every copy is, since the identifier is in the associated data. The clone sees every secret of
        its source's TPM, BitLocker's key and Hello's included.
      - **Replace:** a new TPM. BitLocker, where on, asks for its recovery key, and Hello, passkeys and work or school
        keys must be set up again, as ADR-0117 says for an import.
    - **Clones no one is asked about copy,** sealed again in the same way: a throwaway run's (`osmates run`, a run
      job, the test matrix, and a CI slot of ADR-0184), a GitLab job's, and a trajectory batch's. Each is ephemeral,
      runs its source's system for one job and goes at its end, and no person is there to answer. A new TPM would ask
      for BitLocker's recovery key where it is on and drop Hello, which the job didn't ask for.
    - The Windows suites' clones of a base ([ADR-0055](0055-windows-suite-on-a-base-install.md) point 2,
      [ADR-0118](0118-windows-overnight-soak-before-release.md) point 2), the benchmark's Windows runs and the SDKs'
      Windows samples pass `--tpm copy`. Both SDKs' `clone` take `tpm`.
    - A machine of `osmates code` and one of the creator come from a template and get a new TPM.
    - **A roaming machine** is cloned by its Mac alone, into a machine of this Mac that doesn't roam.
18. **Finding what changed.**
    - **The index,** `roaming/index.json`: the device, epoch, sequence, manifest, chunk size and chunk IDs of the last
      checkpoint this Mac sent or received. Each start, revert and disk growth of the machine writes `roaming/ran`
      first. It goes once the index of a checkpoint taken while the machine was stopped, or of a received one, is
      written, unless one of those came between. A checkpoint tells a stopped machine in the step that takes its
      snapshot and counts the runs noted, and a start, revert or growth under way counts as running (point 12). A
      bundle without it is still the checkpoint its index describes.
    - **The receiver** compares the new manifest's chunk IDs with the index of the last checkpoint this Mac sent or
      received, and reads no disk, as desync does with a seed's index.
    - **The sender's baseline** reads and hashes every disk of the checkpoint's snapshot, skipping holes with
      `SEEK_DATA`, finds chunks of zeros by content, as ADR-0186 point 1 leaves out ranges of zeros, and compares with
      the index before.
    - **The engine's dirty bitmap,** an optimisation for machines on OSMates' engine:
      - One bitmap per disk in `roaming/`, which the worker writes: a bit per chunk since the last checkpoint, with a
        clean flag written at a clean stop. The engine sees every write and deallocation
        ([ADR-0075](0075-disks-give-freed-blocks-back.md)); a deallocation marks its chunk.
      - It is void after an unclean stop, a worker's crash, a disk growth
        ([ADR-0088](0088-growing-machine-disks-and-guest-volumes.md)), a revert, a clone or a change of its format,
        as QEMU marks a persistent bitmap `inconsistent`. A void bitmap means a baseline.
      - The chunks it marks are hashed again; one that became all zeros takes the zero ID.
      - It is checked against digests: during the beta, every Nth checkpoint also runs the baseline and compares, and a
        chunk the bitmap missed is a bug that holds the release.
    - **Linux on Virtualization.framework** always takes the baseline, since the framework reports no writes.
    - **Progress** is estimated in bytes from `ATTR_CMNEXT_PRIVATESIZE`.
19. **Linux.**
    - **On Virtualization.framework:** `machine-identifier.bin` (`VZGenericMachineIdentifier`) travels from the bundle.
    - **On the engine** (ADR-0187): `firmware.fd` and `nvram.bin` travel, and each move gives it a new VM Generation ID
      (point 8), which Linux's `vmgenid` reads.
    - The `instance-id` is the identifier ([ADR-0015](0015-linux-machines-from-cloud-images.md)) and stays, so
      cloud-init doesn't treat the first boot on the other Mac as a first boot, and the SSH host keys stay.
    - `/etc/machine-id` and the DHCP DUID are on the disk and go with it.
    - A Linux machine has no `tpm/`.
20. **Edition and code.**
    - Roaming is `EditionFeature.machineRoaming`, "Moving machines between Macs", code `machine_roaming`, in Pro,
      through `editions.require` on each Mac:
      - `roam enable`, a move here, a forced move, adding a store, joining and approving a Mac are `add`: each brings
        roaming to another machine or Mac.
      - A checkpoint and a store's new recovery key are `keep`, and `machineRoaming` keeps what is set
        (`keepsWhatIsSet`), as `proxyCredentials` does: a Mac whose Pro lapsed still checkpoints the machines it has,
        so none is stranded on it.
      - Testing a store and listing its Macs need no edition.
      - A park, `roam disable`, removing a Mac and removing a store are `remove`, so a lapsed Mac can always hand a
        machine back or leave.
    - `docs/reference/edition-features.json` lists the code, and the service's Pro price list names it before a
      release carries it, as `release.sh`'s pricing check requires.
    - The TPM's sealing, the recovery key, `vm authorize` and the clone's choice are in every edition, a build from
      source included.
    - Its code is MIT, here. The gate is the client's: a patched build roams, as ADR-0164 point 6 allows.
21. **osmatesd's bundle and profile.**
    - **The wrapper:** `Contents/Helpers/osmatesd.app`, its program `Contents/MacOS/osmatesd`, its bundle ID
      `com.osmates.OSMates.Daemon`, the signing identifier osmatesd has today, so the requirement each XPC peer makes
      of it stays.
    - **The App ID** `com.osmates.OSMates.Daemon` has the Virtualization and Enhanced Security capabilities, as Xcode
      refuses a profile without the entitlements of each that osmatesd claims, and its Developer ID profile is
      `OSMates Daemon Developer ID`. osmatesd claims `keychain-access-groups` with its own group alone, and no iCloud
      entitlement. TN3137 says a provisioning profile must authorize the group. The group needs no capability: every
      profile of an explicit App ID allows `D7HJ5TFYCU.*`, which covers it (TN3125).
    - **Its paths:**
      - The BundleProgram of `com.osmates.OSMates.Daemon` and `com.osmates.OSMates.Login` becomes
        `Contents/Helpers/osmatesd.app/Contents/MacOS/osmatesd` (ADR-0093 point 4, ADR-0123 point 3), and its rpath
        `@executable_path/../../../../Frameworks` as the worker's
        ([ADR-0220](0220-shared-framework-and-arm64e-helpers.md) point 3).
      - osmatesd reads its build from the app six folders above its executable, three above its bundle, as the worker
        does (ADR-0093 point 1), and finds the worker, `Resources`, `osmates` and ADR-0249's launcher template from the
        app's `Contents`.
      - `update-bootstrap.json`, `release.sh`'s checks of the LaunchAgents, rpaths and editions, and the diagnostics'
        log predicate follow the new path. The audit trail's `verify` takes heads logged under either path, since those
        logged before the move name the old one ([ADR-0098](0098-persistent-audit-trail-with-hash-chains.md) point 9).
      - An update from `v0.7.0-beta.1` is measured (measurement 10).
    - **The earlier path keeps a launcher.** launchd keeps the program of the build that registered a job, and starts it
      only if it meets a launch constraint made from that program's signature: identifier `com.osmates.OSMates.Daemon`,
      team D7HJ5TFYCU and Developer ID, as `launchctl print` shows for a job of `v0.7.0-beta.1`. After an update from a
      build before the move, its agent and login job name `Contents/Helpers/osmatesd` until the app registers them
      again, which it does at its first check with nothing running (ADR-0093 point 8). A request to a job whose program
      does not start waits with no answer, and the app's request for osmatesd's identity has no deadline. So every
      release has, at `Contents/Helpers/osmatesd`:
      - `OSMatesDaemonLauncher`, a C program that finds its own file with `proc_pidpath`, never from the working
        directory or the environment, and `execv`s `osmatesd.app/Contents/MacOS/osmatesd` beside it with the same
        arguments and environment. The process launchd started becomes osmatesd, with the job's Mach services, and
        osmatesd's program meets the same constraint. Without that program it says which path is missing on standard
        error and exits 72, `EX_OSFILE`.
      - It is signed as osmatesd, with identifier `com.osmates.OSMates.Daemon`, the hardened runtime and arm64e alone,
        and claims Enhanced Security's entitlements and nothing else: no profile goes with a program outside a bundle,
        and macOS refuses one that claims the group without it.
      - It has no Info.plist. The export gives `com.osmates.OSMates.Daemon`'s profile to every program whose Info.plist
        names that bundle ID, and refuses one outside a bundle. Its target passes the identifier to codesign with
        `--identifier`, as
        [Creating distribution-signed code for macOS](https://developer.apple.com/documentation/xcode/creating-distribution-signed-code-for-the-mac)
        signs code outside a bundle, and the export keeps a program's identifier.
      - Not a symbolic link: macOS finds the profile that authorizes osmatesd's group from the bundle its program runs
        in, and a launch through a link leaves which bundle that is to the path launchd used. The `execv` runs the
        program by its path inside the bundle.
      - `release.sh` stops unless it is there, signed as osmatesd, arm64e alone, loading the system's libraries alone and
        claiming Enhanced Security's entitlements alone.
      - Through it, this build's osmatesd answers the app, which moves osmatesd's agent, the login job and Remote's
        helper to this build's definitions at the first check with nothing running, and records this build in
        `RegisteredDaemonBuild`. launchd then runs the program in the bundle.
      - **When it goes.** ADR-0093's bootstrap has to be in every release Sparkle updates from (its consequences), and
        Sparkle offers the newest release to every earlier one: the appcast sets no minimum version (ADR-0216 point 11),
        and every release stays downloadable (ADR-0094 point 8). The launcher is part of that bootstrap, so every
        release keeps it. It goes only with a later decision, in an ADR of its own, that stops releases before the move
        from updating to the release without it.
    - **Releases:** every release `make release` builds embeds the profile, on either channel. Before building, it stops
      unless exactly one installed profile has that name and it is a Developer ID profile of team D7HJ5TFYCU for that
      App ID, not expired, allowing Enhanced Security's entitlements, `com.apple.security.virtualization` and the
      access group, with the certificate of the keychain's Developer ID Application identity. After the export it stops
      unless osmatesd embeds it and claims the group. No bundle other than the app, the worker and osmatesd carries a
      profile. The release job installs it from the secret `DAEMON_PROVISIONING_PROFILE`
      ([ADR-0230](0230-releases-built-and-hosted-on-github.md) point 3), beside the two profiles of
      [ADR-0083](0083-notarized-releases-and-sparkle-updates.md) point 8.
    - **Debug builds and builds from source** carry no entitlement that needs a profile, as macOS refuses to launch them
      otherwise, and keep software keys (point 15).
    - **The Secure Enclave.** Measurement 10 records whether osmatesd makes and uses a Secure Enclave key from its
      LaunchAgent, with its profile and without one. Where the DPoP key of ADR-0212's amendment of 2026-11-30 lives is
      not changed here.
    - **osmatesd's login keychain items** (the account's refresh token and DPoP key) name its old path in their access
      lists. Measurement 10 says whether the new path reads them. One that doesn't read signs the Mac out here alone, as
      ADR-0212 already has it.
    - Moving those items to the data protection keychain, which ADR-0212 set aside for lack of a profile, is left to its
      own decision.
22. **The command line.** Names are provisional and land with the first pull request. Each is a job with progress,
    cancel, resume and `--json` where it takes time.
    - **Stores:**
      - `osmates roam store add <name> --endpoint <url> --region <region> --bucket <bucket> [--prefix <prefix>]
        [--path-style] --access-key-id <id> [--recovery-key]`, which makes the store when the prefix holds none, with
        a new recovery key it shows first or the one `--recovery-key` reads (point 15), and joins a store that is
        there with it;
      - `roam store test <name>` and `roam store remove <name>`.
    - **Machines:**
      - `roam enable <machine> <store>`: the first checkpoint, with this Mac as the machine's Mac, or the pointer made
        again after `storeDamaged` (point 6);
      - `roam checkpoint <machine>`, `roam park <machine>`, `roam prefetch <roamingID|name>` (point 8 step 1), and
        `roam move-here <roamingID|name> [<name>] [--volume <volume>] [--force]`;
      - `roam status [<machine>] [--json]`: this Mac's roaming machines, and the machines of its stores it can open;
      - `roam disable <machine>`: the machine leaves the store and stays here as a machine that doesn't roam;
      - `roam checkpoint-at-shutdown on|off`.
    - **Macs:** `roam devices [--store <store>] [--json]`, with the store's fingerprint,
      `roam devices approve <id> [--store <store>] [--fingerprint <digits>]`, which asks unless given the fingerprint
      the person read on the asking Mac, `roam devices remove <id> [--store <store>] [--yes]`,
      which first asks that the Mac's access key be deleted at the provider, and `roam join <store> [--recovery-key]`.
      `--store` names the store when the Mac has more than one.
    - **Every edition:** `osmates recovery-key create [--replace] [--store <store>]`, which needs `--replace` when the
      Mac has a recovery key of its own or osmatesd can't tell, and always with `--store`, since a store has one,
      `osmates recovery-key use --store <store>`, which seals a Mac's machines that don't roam to its store's key
      (point 15), `osmates vm authorize <machine> --recovery-key|--new-tpm`, which refuses a roaming machine, and
      `osmates vm clone <machine> <name> --tpm copy|replace`.
    - A recovery key is read from standard input, or the terminal without echo, never from an argument.
    - The trail records the store's name, the `roamingID`, the sequence and the manifest's digest, never a secret.
23. **The app.** In the second pull request.
    - **The library:** "On this Mac", "On <Mac> since <time>" or "Parked" beside a roaming machine. Start is disabled on
      a Mac that doesn't have it, and its help names the Mac that does.
    - **The Machine menu:** Checkpoint Now and Park…. **The File menu:** Move Machine Here….
    - **The forced move's alert** names the last checkpoint, its time and the fork it makes. **The rollback's alert**
      says that someone with the store's credential put back an older pointer, and what this Mac did about it.
    - **Settings > Roaming:** the stores, their tiers and fingerprints, the approved Macs with their fingerprints, the
      requests to join with their names, and "Checkpoint when the machine shuts down". **Settings > General:** the
      recovery key, in every edition: Create Recovery Key…, or Replace Recovery Key… once the Mac has one.
    - **The Snapshots view** shows the origins `checkpoint` and `received`.
24. **Agents.**
    - `vm_list`, `vm_info` and `vm_snapshots` give a roaming machine's `roaming`, read-only, and `roamingStatus`: the
      store, where the machine is, the Mac that has it with its name and the sequence, as this Mac last read the
      pointer, never a read of the store of their own. `control`'s holder stays the agents' lease.
    - `vm_clone` takes `tpm` (point 17).
    - Every roaming request, the recovery key, its offer and `vm authorize` are the person's: their `DaemonRequest`'s
      `allowedCallers` leave out an agent's session, which gets `personOnly`, and no paired Mac's session sends them.
      No tool is added.
25. **History.**
    - The store keeps the newest 7 checkpoints of each machine as recovery points, a setting.
    - Only the machine's Mac deletes, in a history job that it starts after a checkpoint that succeeded and that keeps
      the Mac awake as a checkpoint does. A checkpoint or a park ends a running one, which doesn't resume, and waits
      until its last `DELETE` has an answer or timed out, so no deletion lands after the park's pointer or beside the
      checkpoint's `create`s. A park's checkpoint starts none.
      1. It follows each manifest's digest of the one before from the pointer, without listing, to the 7 it keeps.
      2. It lists `manifests/`, `files/` and `chunks/`.
      3. It deletes, in batches of at most 100, each manifest, file and chunk that no kept manifest names. Key
         protectors stay until `roam disable`: a parked copy's snapshots hold TPM states sealed in the epochs they were
         taken in (point 10).
      4. Before each batch it reads the pointer, and goes on only when the pointer is this Mac's last write and names
         this Mac.
      5. A batch sends its `DELETE`s, a second attempt included, within 60 seconds of `mach_continuous_time` after that
         read's request left, each with a 30-second timeout. Past them it stops, and the next batch reads the pointer
         again.
    - A closed lid sleeps whatever the job asks, and `mach_continuous_time` counts the sleep, so a Mac that wakes after
      a forced move took the machine sends no `DELETE` on a read from before it. What it sent before lands within 90
      seconds of that read, which point 9's step 6 waits out.
    - No provider lifecycle rule deletes: the provider can't tell which objects a manifest names.
26. **Errors** ([ADR-0104](0104-shared-errors-and-recovery-actions.md)): `ServiceError.roaming(RoamingProblem)`.
    - **The store:** `unknownStore`, a name this Mac has no store by, `storeLacksConditionalWrites`, `storeIsPublic`,
      `storeRefused(code)`, `storeUnavailable` and `storeDamaged`.
      - A refusal and an endpoint or bucket the client won't use are `storeRefused`, with the provider's error code.
        For `RequestTimeTooSkewed` it says that this Mac's clock is off.
      - A failed connection, and a 429 or 5xx at the last attempt, are `storeUnavailable`.
    - **The machine's Mac:** `onAnotherMac(mac:since:)`, `movedAway`, `parked`, `writeUnresolved`, `rollbackRefused`
      and `manifestTooNew`.
    - **Macs and keys:** `deviceNotApproved`, `rosterRollback`, `rosterUnverified`, `rosterReplaced`, `rosterTooNew`,
      `objectUnverified`, `notARecipient` and `recoveryKeyInvalid`.
    - **Kept:** `ServiceError.machineIdentifierInUse` for an identifier the library holds (point 8).
    - In every edition, outside `roaming`: `tpmKeyUnavailable`, `tpmStateMissing`, `tpmChoiceRequired` for a clone
      of a machine with a TPM that names neither choice, and `recoveryKeyRefused` for a recovery key that opens neither
      the machine's key protector nor its state. `tpmChoiceRequired` asks an agent to call `vm_clone` again with the
      same arguments and `tpm`, never a call of its own that would drop them, and the command line's `--force` for a
      fragmented disk keeps the `--tpm` given.
27. **Measurements.** This decision is accepted once main implements it and these results are recorded here.
    1. **Providers:** the write probe, its race included, on Amazon S3, R2, Tigris, Scaleway, OVHcloud, IDrive e2,
       Wasabi, Hetzner, Storj, Backblaze B2, DigitalOcean Spaces, Google Cloud Storage's S3 endpoint and MinIO AIStor.
       Also whether and when an R2 write or `DELETE` that timed out took effect, and how OVHcloud takes a quoted ETag.
       Free tiers first; a paid provider waits for the maintainer's approval. Sets the tiers and the guide.
    2. **Daily change by chunk size:** a Windows 11 machine in daily use, at least 3 weeks with a Patch Tuesday and an
       Optimize Drives run. Each working day: a snapshot, every disk hashed at 64 KiB, 1 MiB, 4 MiB and 32 MiB, the
       chunks that differ from the day before counted, and their bytes after LZ4. With System Restore's state, Fast
       Startup's and `hiberfil.sys`'s size. Sets the chunk size and what storage costs the person.
    3. **Activation across chip generations:** two Macs of different chip generations, a digital license linked to a
       Microsoft account, 10 moves, each with the activation state and whether the Activation troubleshooter was needed.
       Whether Windows roams, and what the guide says, is decided from it.
    4. **BitLocker, where on:** turned on, with msinfo32's PCR7 Configuration "Bound". 10 moves, one between two builds
       of OSMates with different firmware, and one `vm authorize` with the recovery key on a third Mac. Each recovery
       prompt recorded.
    5. **Hello and the Microsoft account:** the PIN and sign-in after each move, after a forced move, after a revert,
       and after `vm clone --tpm copy` and `--tpm replace`.
    6. **Entra:** a registered and a joined guest on a test tenant. The PRT, single sign-on and Intune's check-in after
       a move and after a forced move. Says whether the guide covers joined machines or OSMates refuses to roam them.
    7. **The bitmap:** point 18's comparison through the beta.
    8. **Time:** hashing and moving a 64 GiB disk in many extents.
    9. **libtpms across builds:** a checkpoint from a newer build moved to an older one is refused with
       `manifestTooNew`.
    10. **osmatesd's wrapper,** on macOS 26.4 and 27, from the LaunchAgent with no app running: a Secure Enclave key
        made and used with the profile and without one; a data protection keychain item in osmatesd's group; which
        accessibility reads with the screen locked, at login after a restart with FileVault on and with automatic
        login, and for the start at login of ADR-0123; whether the login keychain items osmatesd reads, written by
        `v0.7.0-beta.1`'s, read from the new path, through the launcher and after the agents move: the account's
        refresh token and DPoP key, machines' guest passwords and Windows product keys (`KeychainSecretStore`), and the
        credential proxy's authority key (`KeychainAuthority`). An update from `v0.7.0-beta.1` through the launcher:
        with nothing running; with a machine running and the command line's request during the drain; with the app
        quit during the finish; with a restart before the app opens; and with the start at login of ADR-0123. Then the
        way back to it of ADR-0094 point 8.
    11. **The sealed TPM state:** a version 1 machine converted, started and stopped 100 times; a backup restored on
        another Mac with and without the recovery key; a switch between the official app and a build from source.

    Contributors with two Macs are welcome to run measurements 3 to 6.
28. **Earlier decisions.** This decision changes these, each in a dated line of its own Amendments section:
    - ADR-0014 points 1, 2 and 4 and its consequence on moving a bundle: `key-protector.json`, `roaming/` with its
      bitmaps, which the worker writes, `config.json` version 3 with `sealedTPM` and `roaming`, and a roaming
      machine's copy parked on another Mac.
    - ADR-0033 point 1: a clone of a machine with a TPM copies its state sealed again or gets a new one, as asked or as
      point 17 names.
    - [ADR-0036](0036-mcp-surface.md): `vm_clone`'s `tpm`, and `roaming` in `vm_list`, `vm_info` and `vm_snapshots`.
    - ADR-0051 points 4 and 5 and its consequence on reverts and moves: the sealed file, a missing state refused,
      BitLocker through a move measured and not promised, and a move to a Mac outside the key protector.
    - ADR-0055 point 2 and ADR-0118 point 2: the suites' clones pass `--tpm copy`.
    - ADR-0064 point 13: every machine on the engine gets a new generation at each move here.
    - ADR-0079 points 1, 2 and 3: the origins `checkpoint` and `received`, and the save before a move's revert.
    - ADR-0083 point 8: the release job installs three profiles.
    - ADR-0093 points 1, 4 and 8: the build six folders above osmatesd's executable, its BundleProgram, and the
      launcher at the earlier one that an update from a build before the move runs until the app registers again.
    - ADR-0098 points 2 and 9: roaming's events and its security events, and `verify` on either path.
    - [ADR-0114](0114-windows-driver-updates-and-display-recovery.md) point 14: a clone's TPM, and a move to another
      Mac.
    - ADR-0123 point 3: the login job's BundleProgram, and the launcher an earlier build's login job runs.
    - ADR-0159 point 2: `.volumes.json` keeps version 3 machines apart.
    - ADR-0161 points 2, 4 and 5: a template has no TPM state and is never made of a roaming machine, and a machine
      made from one, or one turned back, gets a new TPM.
    - ADR-0164 points 2, 9 and 12, and ADR-0238 point 3: `machineRoaming` and its gates.
    - ADR-0186 point 2 and its consequence on a Windows image's TPM state.
    - ADR-0187 point 4: a Linux machine on the engine gets a new generation at each move here.
    - [ADR-0191](0191-usb-devices-of-the-mac-in-virtualization-machines.md)'s consequence on the release's checks, and
      ADR-0212's context and amendment of 2026-11-29: osmatesd has a profile.
    - ADR-0220 point 3: osmatesd's rpath.
    - ADR-0230 point 3: the secret `DAEMON_PROVISIONING_PROFILE`.

    It follows ADR-0094 point 9 without changing it.

## Consequences

- When a Mac parks the machine before another moves it here, one copy runs, and the disks, the variable store and the
  TPM's state move as one, as TCG, Windows' license terms and Apple's rule on identifiers ask.
- A forced move breaks that until the other Mac reads the pointer: two copies run with one identity, and the one left
  behind is a fork. The alert says so.
- A person who forgets to park forces the move from the other Mac and gets the checkpoint of the guest's last shutdown.
  The other Mac's copy is a fork only when it ran the machine after that checkpoint.
- Without the store, the machine's Mac runs on and the other Mac waits.
- OSMates runs no server for roaming, pays nothing for it, and learns nothing of machines: ADR-0212 point 18 stands.
- The person makes a bucket, an access key per Mac and a store's recovery key, which they type when they set up the
  store, and pays the provider. At list prices R2 costs about 1.30 to 2 USD a month for 80 to 120 GB.
- The provider sees object names, sizes and times, random IDs, the Macs' public keys and the request files. Contents,
  machine names and Mac names are encrypted. Chunk IDs are keyed digests, which tell the provider nothing it could check
  a guess against.
- A stolen store credential, a removed Mac's or the provider's own access can delete or withhold objects, and put back
  an older one it saw. It can't read or forge one: each roster, key protector, pointer and manifest is signed by a Mac
  of a roster that chains to the one each Mac pinned at join, and what a removed Mac signed counts only as the roster
  that removed it records.
- A Mac refuses a pointer or manifest older than one it has seen. A Mac that hasn't seen the newer pointer can be led
  to move the machine here while it runs on its Mac, and two copies run until that Mac reads the pointer. It refuses
  the older pointer and takes the machine back, unless the other Mac wrote again first, when it sees a move away.
  Either way one copy becomes a fork, as after a forced move.
- A removed Mac's keys, and a replaced recovery key, still open what was sealed before.
- Pro is checked on the Mac alone.
- Every Windows machine's TPM state is sealed, in Free too, and the machine depends on this Mac's keys. It needs the
  recovery key, or a new TPM, after:
  - a restore from a backup or Migration Assistant on another Mac;
  - a new or erased Mac;
  - a login keychain reset, for a build with software keys;
  - a switch between the official app and a build from source or a Debug build, which have other keys.

  A new TPM means BitLocker's recovery key where BitLocker is on, and a new Hello PIN, passkeys and work or school keys
  in every case. The app offers the recovery key at the first sealing, or at its next launch after it, and at the first
  Windows machine; a person who skips both has no other way back to that TPM.
- A roaming machine's bundle that a backup or Migration Assistant brings to another Mac is parked there, and comes back
  through joining the store and moving the machine, with its disks as the seed.
- An earlier release doesn't open a sealed or roaming machine; the release notes say so under Changed. ADR-0094's way
  back doesn't reach a Windows machine a newer build sealed. That release keeps every volume's library, and drops those
  machines from its record of a volume when it saves it, so a newer build that runs after it doesn't list them for a
  volume that isn't attached until it sees the volume again.
- Plain TPM states made before this decision, in Time Machine and in copies, still unseal what the TPM sealed until the
  guest clears its TPM or changes those keys. Saved memory stays plain. The guide says both.
- Machines made from a template get a new TPM, and so do pulls of a template and a template turned back into a
  machine. Images pushed before this decision still hold their template's TPM state in their registry.
- Every Windows clone the person makes asks Copy or Replace, so a script that runs `vm clone` on such a machine needs
  `--tpm`. Clones for jobs copy without asking.
- A checkpoint reads every disk until the bitmap holds. Linux on Virtualization.framework always does.
- How many bytes a day costs is unknown until measurement 2.
- Activation, Hello, BitLocker where on and Entra are not promised. Microsoft's support article for Windows 11 on
  Apple silicon Macs authorizes another product on M1 to M3 only.
- osmatesd moves once. The bootstrap of ADR-0093 changes once, and the account may need a new sign-in if its old items
  don't read. Every release carries the launcher at the earlier path until a decision ends updates from releases
  before the move.
- Removing a Mac, or replacing a store's recovery key, sends every disk whole at each machine's next checkpoint.
- A Mac outside a roaming machine's roster has to join before it can move it here.

## Alternatives

- **A pointer on `api.osmates.com`:** the bucket's conditional writes already fence. It adds the service and Cloudflare
  to every move, breaks ADR-0212 point 18, needs an epoch against a restore that sets sequences back, and builds from
  source can't use it. It earns its place only for stores without conditional writes, or a server-side check of Pro.
- **Pointer and chunks on OSMates' own R2:** a recurring cost against a Pro sold once, and OSMates would keep people's
  encrypted disks.
- **CloudKit as the first store:** one Apple Account on both Macs, the person's iCloud quota, no build from source, no
  CI, and not proven from a LaunchAgent. Once roaming ships, a spike may add it as a second backend for two Macs on one
  Apple Account.
- **The pointer in CloudKit and chunks in S3:** two stores, for an atomic commit that create-only manifests named by
  digest don't need.
- **An OCI registry:** no conditional `PUT`. A manifest of 4 MiB chunks reaches the spec's 4 MiB limit. Registries stay
  the way for templates.
- **iCloud Drive:** no conditional write, no control of uploads, and evicted files.
- **A lock that expires:** a laptop asleep in a bag loses it, the case restic 0.15.0's changelog describes.
- **The machine key in iCloud Keychain:** every device of the Apple Account gets it, and two Macs on two Apple Accounts
  can't share it.
- **A passphrase alone:** guessable, and CryptoKit has no password KDF.
- **The store's credential in iCloud Keychain, or one per person:** it reaches every device, removing a Mac revokes
  nothing, and two Apple Accounts can't share it.
- **The key protector in each manifest's header:** a newly approved Mac would wait for the next checkpoint. A key
  protector per epoch, replaced with `If-Match`, lets the approver add it at once.
- **One `roster.json` replaced with `If-Match`:** a Mac several changes behind couldn't check each change against the
  roster before it.
- **Unsigned key protectors, rosters or pointers:** HPKE's base mode lets anyone with the public keys write a key
  protector, and the store's credential would be enough to hand a Mac a forged key, roster or fork.
- **Signing again at a removal what the removed Mac signed:** a write per object, each racing that Mac and each a step
  a crash can cut, where the roster that removes it records them in one create.
- **Accepting only what the newest roster's Macs signed:** a removal would strand the checkpoint the removed Mac made
  last, and each roster change would void the older epochs' key protectors.
- **Mac names in the roster's clear text:** the provider would learn which Macs a person has.
- **One fingerprint over both the request and the store:** someone who controls the store could search both inputs
  for a collision in half the digits.
- **Approval through ADR-0151's pairing:** both Macs online on one network, and osmates-remoted in the path. Two
  fingerprints compared by the person, or the recovery key, cover both cases with the store alone.
- **A short code exchanged through the store:** both Macs online at once, and another protocol.
- **A key transparency log:** for directories of strangers, not three Macs of one person.
- **A copied bundle that keeps "this Mac has the machine":** Migration Assistant and backups carry the bundle, and the
  copy would start offline beside the machine. The device ID it names, with device keys bound to their Mac, tells
  the copy apart.
- **COSE_Encrypt with HPKE, age, or a format of OSMates' own on RFC 9180:** COSE's HPKE profile is further from an RFC,
  age is no IETF standard, and an own format has no other reader. JWE is JSON, like the rest.
- **Encrypting only the TPM's state, `nvram.bin` and the manifest:** BitLocker is off on new machines, so the disk would
  go out plain. Keyed chunk IDs keep deduplication.
- **The keys in the app, called by osmatesd over XPC:** checkpoints happen at a guest's shutdown, when the app may not
  run.
- **A recovery key required at the first Windows machine:** a step for everyone, while the person who never changes Mac
  needs none.
- **`config.json` version 3 for every machine:** an earlier release would lose the Linux and macOS machines this
  decision doesn't change.
- **A version 2 copy of each version 3 machine in `.volumes.json`:** an earlier release would list a machine it can't
  open, and this build would have to tell the copy from the machine.
- **A new TPM for every clone, or a copy for every clone:** each is wrong for half the clones. The person knows whether
  BitLocker and Hello should follow.
- **A new Linux machine identifier on each Mac:** the same machine keeps its identifier, and the pointer keeps one copy
  at a time but for a forced move.
- **Keeping the VM Generation ID on a clean move:** a new one is cheap, and Microsoft's paper asks for one after an
  import or copy.
- **Automatic park at each shutdown:** the machine's Mac couldn't start it the next morning offline.
- **An age before history deletes an object, as Kopia's `PackDeleteMinAge`:** Kopia's clients write beside each
  other. Here only the machine's Mac writes a checkpoint's objects, never beside its own history job, and point 25's
  bound with point 9's step 6 covers the Mac that just lost the machine.
- **32 MiB uncompressed ranges:** outside common practice, and unmeasured for a Windows desktop.
- **zstd:** a dependency for little gain, since zeros are most of what compresses.
- **Content-defined chunking:** a block device doesn't shift its contents.
- **An ASIF overlay per checkpoint:** ADR-0053 turned overlays down.
- **`F_LOG2PHYS_EXT` to find changed extents:** its meaning isn't documented.
- **aws-sdk-swift:** aws-crt-swift's C runtime and smithy-swift in osmatesd, for five requests.
- **A symbolic link at osmatesd's earlier path:** a program whose entitlement needs a profile has to run from inside
  its bundle, and launchd would start it by the link's path.
- **Registering the agents again when osmatesd doesn't answer:** a request to a job whose program does not start never
  answers, so the app would need deadlines around each request of the update, and the command line, the login job and
  Remote's helper would still reach no osmatesd until the app runs.
- **The TPM's sealing and the clone's choice in ADRs of their own:** the maintainer chose one decision, since the same
  key protector serves the TPM at rest, backups and roaming.
- **Azure Blob or Google Cloud Storage's own API:** a second protocol, for later if someone asks.
