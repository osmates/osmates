---
status: accepted
date: 2027-01-02
---

# ADR-0304: A sandbox SDK's programs run against this Mac, over Local's listener

- Builds on [ADR-0303](0303-machines-from-container-images.md) for container machines,
  [ADR-0150](0150-local-mcp-over-authenticated-http.md) for Local and its tokens,
  [ADR-0077](0077-agent-permissions-approvals-and-leases.md) for questions and grants,
  [ADR-0082](0082-workspaces-and-shares-on-virtualization.md) for the agent sandbox preset and
  [ADR-0086](0086-worker-enforces-network-egress-policy.md) for the network filter.

## Context

- Agent frameworks and the scripts around them make sandboxes through an SDK of a cloud service. Such a program names an
  image, runs commands, copies files and deletes the sandbox. Since ADR-0303 a machine on this Mac can do each of these.
- Our SDKs ([ADR-0182](0182-outside-programs-drive-the-command-line.md)) need the program rewritten, and a framework
  that is built on one service's SDK can't be.
- The Daytona SDKs, Apache-2.0, take their API's address from `DAYTONA_V2_API_URL` and their key from `DAYTONA_API_KEY`.
  Release 2.24.0 for Python needs 7 routes of the service's API and 12 of the one inside a sandbox for these tasks. It
  falls back to polling when the service has no stream of events.
- That SDK ignores `DAYTONA_API_URL`, the 0.x releases' variable, and then goes to its makers' cloud with the key.
- `osmates-remoted` already has a loopback listener, off until the person turns it on, with tokens the person makes and
  a check of Host and Origin. Its requests were read whole, up to 16 MiB, within 30 seconds.

## Decision

1. **Where.** The API is at `http://127.0.0.1:7330/sandboxes/v2`, on Local's listener beside `/mcp`. `LocalEndpoint`
   sends each request to its half after one check of Host and Origin for both. There is no port, process or switch of
   its own.
2. **Who.** The SDK's key is an `osm_` token. Its requests run in the agent session its 2026-07-28 MCP requests have,
   and count as its activity. The profile, grants, questions, network limits and the trail hold as for any agent, in
   `osmatesd`. The HTTP code decides none of them.
3. **Two layers.** `Sandboxes`, in Application, makes, finds and deletes sandboxes and runs their programs over a
   session's `RemoteSessionLink`. It knows no HTTP and no vendor. `OSMatesRemote/SandboxAPI` turns the Daytona SDK's
   routes, JSON, states and error codes into its calls. Another SDK's protocol would be another adapter. The JSON types
   are our own Swift.
4. **What a sandbox is.** A temporary clone of the image's template with the agent sandbox preset. The machine's
   configuration keeps a `SandboxRecord`: its id, labels, environment, user, idle time, and the request's key and
   digest. It never leaves with an image of the machine, clients see it without the environment, and the trail has the
   variables' names only.
5. **Whose it is.** A token sees the sandboxes it made: machines whose creator it is and that have a record. Any other
   id is 404, whatever it names. They belong to the token and not to a connection, so a program finds them again later.
6. **The question.** A create is answered with `queued` while the person is asked, and no machine is made before the
   yes. A no, a question nobody answers, a creation that fails and one that isn't running within
   `create_timeout_seconds`, the person's answer included, are `failed` with the reason, readable for 15 minutes, and
   leave no machine. Deleting a queued sandbox ends its creation. The same `Idempotency-Key` with the same body finds
   the same sandbox, and with another body it is 409. When that sandbox's machine is off, because the helper ended
   before its start, it is deleted and the request makes another.
7. **How long it lasts.** A sandbox turns itself off after 15 idle minutes, or after `idle_expiry_seconds` from 5
   minutes to a day, and `-1` is never. One that stops is gone. `timeout_seconds` is whole hours up to 720, the time
   limit an agent's machine can have.
8. **Nothing is dropped in silence.** A field of a create or a process that OSMates doesn't know or can't honour is 400
   with its name: `persistent`, pausing, ports, volumes, secrets, a desktop, a terminal, open standard input. A route
   it doesn't serve is 501. Every disk has 64 GiB, and a larger one is refused.
9. **Network.** Without a policy, a sandbox gets the preset's list. `block_all`, `allow_domains` and `allow_cidrs` can
   only shorten it. A wider one is 403.
10. **Programs.** A process is an `execute` job of `osmatesd`, and its id is the job's. A command string runs with
    `/bin/sh -c`. Standard output and error stay apart, and a log's cursor is how far the reader is in each. `logs`
    with `follow=true` is server-sent events that go on from `Last-Event-ID`. A signal ends the program.
11. **Files.** They go through the guest agent's file and folder requests, in parts of 512 KiB, and belong to the
    sandbox's user. An atomic upload is a temporary file beside the target and a move. An upload is read from the socket
    as the guest takes it, so it has no size limit but the disk's. The limits of 16 MiB and 30 seconds stay for every
    other request, and each part of an upload has the 30 seconds. No route opens a file of the Mac.
12. **The sandbox's own token.** Programs and files take an `osb_` token for one sandbox, which a create returns, for an
    hour. The helper keeps its digest in memory with the digest of the person's token, in whose session it runs, so a
    revoked token ends it too. After the helper starts again it is unknown, and the SDK asks for another at the 401.
13. **One version.** A release is checked against one pinned version of the SDK, now Python 2.24.0, and the docs name
    it. `make test-sandbox-sdk` runs a program written with it against the listener on loopback, with a fake guest, in
    CI too. The program ends before it connects anywhere else. The 0.x API is not served.
14. **The name.** The docs and the code name Daytona where they describe the variables and the protocol, and no feature
    has it in its name. OSMates isn't affiliated with Daytona Platforms, Inc.

## Consequences

- A program written for the SDK runs on this Mac with two variables changed, and its sandboxes have the filter and the
  trail of every agent sandbox.
- The person must turn Local on and make a token, and the first sandbox waits for their yes. A job that runs unattended
  needs the yes before.
- The program must set `DAYTONA_V2_API_URL`. Without it the SDK sends the OSMates token to its makers' cloud, and the
  docs say so.
- A creation under way lives in the helper's memory: when the helper ends before the machine is made, the program's next
  request gets 404.
- The protocol is its makers' and can change with any release of theirs. A new version needs a new pin and a run of the
  check.

## Alternatives

- **Our own HTTP API.** Every program and framework would need code for it. The command line and MCP already serve
  programs written for OSMates.
- **A server of its own, as a program beside OSMates.** It would be a second listener with its own tokens, and a second
  place that could miss the person's questions.
- **Our own SDKs under the same names.** A program would still change its imports, and we would copy their API in each
  language instead of once.
- **The 0.x API as well.** It builds images from Dockerfile lines and has another protocol inside the sandbox.
- **Persistent sandboxes.** They would stay as stopped machines that nobody on the Mac made, and the SDK's pausing would
  need a suspended machine for each. A temporary one leaves nothing behind.
- **Sandbox tokens that `osmatesd` keeps.** They would outlast the helper, for one request less after its restart.
