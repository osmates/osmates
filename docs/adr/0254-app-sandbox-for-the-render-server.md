---
status: accepted
date: 2026-12-16
---

# ADR-0254: The render server and its contexts' processes run in App Sandbox, from a bundle of their own, on shared memory the worker makes

- Amends [ADR-0166](0166-vulkan-through-venus-on-kosmickrisp.md) points 1, 2, 5 and 7,
  [ADR-0181](0181-enhanced-security-for-mac-programs.md) point 5, and
  [ADR-0193](0193-accelerated-gpu-on-the-engine.md)'s Windows amendment on where DXMT lies.

## Context

- `virgl_render_server` runs what a guest sends in C and C++: Venus' decoder and KosmicKrisp, and for a Windows guest
  the Direct3D renderer's decoder, DXMT and its DXIL converter on LLVM 15. Each context has a process of its own
  (ADR-0166), and Windows machines have 3D by default ([ADR-0193](0193-accelerated-gpu-on-the-engine.md)). ADR-0166
  left App Sandbox out, so a guest that took such a process over had the person's account: files and network.
- What macOS 27.0.1 does, measured on an M4 Pro on 2026-12-15 and 2026-12-16 with programs signed ad hoc:
  - A program with `com.apple.security.app-sandbox` starts from an unsandboxed one through `posix_spawn`, with the
    socket it inherits. It needs a bundle identifier, or it aborts as it starts. The Metal device, compiler and queue,
    the Khronos loader, KosmicKrisp and DXMT work in it.
  - It reads its own bundle, so the libraries and the driver's manifest have to lie inside it, and starts only programs
    of its own bundle and the system's. A server in the worker's `Contents/Helpers` can't open the worker's
    `Contents/Frameworks` in a folder such as `/private/tmp`.
  - A program it starts with exactly `app-sandbox` and `com.apple.security.inherit` runs in the same sandbox, the way
    Apple documents ([Enabling App Sandbox Inheritance](https://developer.apple.com/library/archive/documentation/Miscellaneous/Reference/EntitlementKeyReference/Chapters/EnablingAppSandbox.html)).
    Any `com.apple.security.hardened-process` key beside the two ends it as it starts.
  - The sandbox refuses `shm_open`, which virglrenderer makes shared memory with. POSIX shared memory handed over a
    socket maps on both sides and goes to the GPU. Once it has a size it can't shrink, where a file can, under the
    process that mapped it.
  - The sandbox lets a program signal the programs of its own sandbox and nothing else: not the worker, and not the
    server of another machine, which has the same identifier.
  - A program has the privacy grants of the one that started it. A context's process started from an app the person gave
    Accessibility answers `AXIsProcessTrusted`, `CGPreflightPostEventAccess` and `CGPreflightListenEventAccess` with 1,
    so it could type into other apps. Started from a job of launchd's it answers 0, also when the job's
    `AssociatedBundleIdentifiers` name that app. The worker asks for Accessibility, for the shortcuts macOS takes.
  - The sandbox starts system programs such as `/bin/sh` inside itself. `setrlimit(RLIMIT_NPROC, 0)` stops that, and
    the process can't raise the limit again.
  - `proc_pid_rusage` fails with `EPERM` in the sandboxed server for a context it started itself. The worker reads a
    context's footprint in 5 µs and can end it.
  - Shared memory counts in the footprint of each process whose code touched it, and hardly in that of one whose GPU
    work did: a GPU that filled 1 GB of it added 81 MB. No single call says how much of a footprint is shared memory.
  - A bundle identifier's first start takes 1.1 s, in which macOS makes the container. After it, a server has its first
    context's process running in 8 ms.
  - dyld looks a library's bare name up in the working folder before the rpath, and App Sandbox starts a program in its
    container's `Data`. A library that a context leaves there carries macOS's quarantine mark: in a build signed ad hoc
    it is not loaded, but Gatekeeper asks the person first, and the context that opens it stands still until then. One
    without the mark, put there from outside, is loaded. In a build signed with a team and the hardened runtime, one
    without the mark is neither loaded nor in the way. One with the mark was not tried there.
- App Sandbox's own profile, `/System/Library/Sandbox/Profiles/application.sb`, gives every app more than its
  container: it opens `~/Library/Keychains`, apart from the folder of the data protection keychain, for reading and
  writing, and lets the app talk to securityd, the window server, the pasteboard and LaunchServices.
- The sandbox bounds no memory, and a Mac that runs out of it stops answering. On the same Mac a program that only
  touches new pages takes 17 GB a second on one thread and 50 GB on eight, and a GPU that fills a new buffer 10 GB.
  A Direct3D 11 program that draws one triangle to a full HD target already holds 220 MiB.
- macOS 26 can panic when the GPU's memory passes Metal's `recommendedMaxWorkingSetSize`, and macOS 27 doesn't,
  according to Mesa (`KK_WORKAROUND_20` in `docs/drivers/kosmickrisp/workarounds.rst`). KosmicKrisp stays under it one
  process at a time. OSMates hasn't tried it.

## Decision

1. **The bundle.** `Contents/Helpers/RenderServer.app` in the worker holds the server and its contexts' program,
   `virgl_render_server` and `virgl_render_context`, two copies of virglrenderer's one program, in `MacOS`; the loader,
   KosmicKrisp and DXMT in `Frameworks`; and the driver's manifest in `Resources`. Its identifier is
   `com.osmates.OSMates.RenderServer`. `scripts/build/embed-render-server.sh` makes and signs it, for the worker's
   "Embed Render Server" build phase and for the GPU tests, so that the tests run what ships.
2. **The signatures.** The server claims `app-sandbox` alone and the contexts' program `app-sandbox` and `inherit`
   alone, from `Configs/RenderServer`, with the hardened runtime and library validation under the worker's identity. No
   other entitlement, and no exception to the sandbox. A build signed ad hoc goes without the hardened runtime, as
   library validation takes no library without a team.
3. **No way around it.** `osmatesd` reads both programs' entitlements before it starts the server, and so does the
   worker before it draws with one, as macOS starts a program without them unconfined. Without them, or when the server doesn't start, the machine gets no Vulkan or
   Direct3D, and the worker's log says why. There is no unconfined server to fall back to. `check_render_server` in
   `scripts/release/release.sh` holds a release to the exact entitlements.
4. **Shared memory.** The worker makes it. On macOS virglrenderer's proxy gives each context's process a second
   socket, and a thread of the proxy's answers it with shared memory of the size asked for, or refuses it past the
   limit of point 7. DXMT, which made its shared textures' memory itself, takes it from there too
   (`dxmt_set_shared_memory`). The proxy takes a blob or a context's fence memory from a context only as POSIX shared
   memory of at least the size it asked for.
5. **No programs, no locked pages.** A context's process sets `RLIMIT_NPROC` and `RLIMIT_MEMLOCK` to 0 before it reads
   the guest's first command, so it can't fork or spawn, nor lock a file's pages, which its footprint leaves out.
6. **A context's process is the guest's.** The worker expects any bytes, descriptors and silence from it:
   - A reply has exactly the length and the descriptors its request is due. Anything else ends that context's socket.
   - A context that stops reading or answering has 60 seconds, in which the machine's 3D waits, then its socket ends.
     A thread of its own serves its memory socket, so it holds up no other context's.
   - A closed socket retires the context's fences, so no other context waits on them.
   - The worker notes each context's process by its identifier and start time, and ends it with the machine also when
     it has left the server's process group.
7. **Memory.** A machine's contexts have one limit together, as a guest may have 64, for their footprints and their
   shared memory. It is there to stop a program that takes memory without end, and leaves the others room: what the
   guest's memory and 4 GiB for macOS leave of the Mac's or half of it, whichever is more, and at most nine tenths of
   Metal's `recommendedMaxWorkingSetSize`. That is 4 GiB on a Mac with 8, and 12 GiB on one with 24 beside a guest of 8.
   - The worker adds up the footprints at least four times a second, and more often the nearer the total is to the
     limit, so that the contexts can't pass it unseen even at 50 GB a second, and tells virglrenderer their sum.
   - The proxy refuses shared memory that would take the total past seven eighths of the limit. The guest's allocation
     fails and its context goes on.
   - Above the limit the worker ends the context with the largest footprint, which the guest sees as a lost device. Its
     log says what that context held, and what all of them held in footprints and in shared memory.
   - Each context gets the seven eighths in its first message, and Venus reports no heap and no budget larger than
     that. The Direct3D renderer has no way to tell a Windows guest a size.
8. **One container for all machines.** macOS keys a container on the bundle identifier, so every machine's server has
   `~/Library/Containers/com.osmates.OSMates.RenderServer`. A context can write there, so nothing in it says how another
   machine's context starts. The server opens the Vulkan loader and DXMT as `@rpath/<name>`, and the loader's manifest
   names KosmicKrisp by its path from the manifest's folder, so all three come from the bundle and dyld never looks in
   the working folder, which is the container. The loader and DXMT read their settings from the bundle, and DXMT writes
   no log file. What stays shared are DXMT's shader cache, the caches Metal keeps for the bundle identifier, and its
   preferences. A folder for each machine would separate nothing, as a process that was taken over writes to all of
   them.
9. **`osmatesd` starts the server.** The worker asks it for one as its machine starts with 3D, and gets the server's
   socket, process identifier and start time. `osmatesd` asks for no privacy grant the server could have from it, takes the
   program from its own bundle, and starts one only for the machine's current worker. The server belongs to the worker
   from then on: it ends with the last copy of the worker's socket, and the worker ends it and its contexts by process
   identifier when the machine stops, before a forced stop or SIGTERM waits for the renderer. Once the worker exited,
   `osmatesd` ends what is left of the server's process group. A server goes on while `osmatesd` restarts or is updated.
   `osmatesd` also starts one as it starts itself and lets it go, so that macOS makes the container before a machine
   needs it.

## Consequences

- A guest that takes a context's process over gets no network, no microphone or camera, no other process of the Mac's
  but those of its own machine's server, and none of the person's documents, other apps' files or machines' disks. It
  can start no program.
- App Sandbox doesn't keep these from it:
  - The files in `~/Library/Keychains`. It can copy or damage the login keychain, whose items the person's login password
    encrypts. The data protection keychain's folder stays closed. It can ask securityd for an item too, which goes by the
    [item's access list](https://developer.apple.com/documentation/security/access-control-lists).
  - Windows of its own on the person's screen, the pasteboard, and opening a URL or an app through LaunchServices.
  - The GPU's driver and Metal's compiler service.
  - Files every account may read and the person's fonts, sounds, colors and spelling, in the places the profile names.
  - The worker's side of its sockets, which point 6 holds.
- It can signal the server and the machine's other contexts, which ends that machine's Vulkan and Direct3D until it
  starts again. The machine goes on, and other machines' servers are out of its reach.
- It can leave entries in the caches point 8 shares, which another machine's contexts read. Those run in the same
  sandbox, so it gains no file or network access that way, but one machine's guest can reach another's 3D. Keys that a
  context can't write, or a container for each machine, are open.
- Point 7 holds a runaway program, not a context that has been taken over, whose word it takes for the shared memory it
  gave back. Nothing bounds a context's processor time or the GPU's.
- A guest, its contexts and macOS may together want more than the Mac has, as the contexts get half of its memory also
  beside a guest with the other half. macOS swaps then.
- Shared memory that a context's code touched counts twice, in its footprint and as shared memory. At worst, a program
  whose memory is all of that kind reaches the limit with half of it. The two sums in the log show such a case.
- The limit of point 7 doesn't know the Mac's other programs or a second machine, whose contexts have a limit of their
  own. A game that needs more ends, where it would have run slowly from swap.
- If the worker itself crashes, a context's process that left the group and ignores its sockets outlives it, in the
  sandbox.
- If `osmatesd` ends in the moment a worker asks it for the server, that run goes without Vulkan and Direct3D.
- From a context's creation to its Vulkan device takes as long as before: medians of 141 ms against 140 ms over 30 runs
  from the built app.
- The app carries the 3 MB program twice.
- Both programs go without Enhanced Security's runtime protections (ADR-0181's amendment).
- A container appears in `~/Library/Containers` when `osmatesd` first starts. Homebrew's `zap` removes it.

## Alternatives

- **One program for the server and the contexts.** With `app-sandbox` alone it starts copies of itself in the same
  sandbox, and could take Enhanced Security's keys. Apple documents only `inherit` for a program started so.
- **Shared memory under an application group's name.** The sandbox allows `shm_open` for names with the group's
  prefix. The group needs the team's identifier, so ad hoc builds and the tests would run another path than a release,
  and the worker couldn't bound what a context takes.
- **Unlinked files in the container.** The disk takes what the guest draws, 112 MB over 48 s for one buffer of 128 MB
  rewritten all along, and a context could shrink a file the worker has mapped.
- **The worker starting the server.** It did, and the server and its contexts had the worker's Accessibility grant. macOS
  has no public interface that starts a program without its parent's grants.
- **The worker starting each context's process.** virglrenderer's server does it already, and `inherit` needs a parent
  in the sandbox.
- **The render server watching its contexts' memory.** The sandbox refuses it the footprints.
- **Each context watching its own memory.** It may read its own footprint, but a guest that took the process over would
  turn that off.
- **The shader converter alone in a helper.** The decoders, DXMT and KosmicKrisp would stay with the person's account,
  and the converter's interface of pointers would need a wire format.
- **A custom sandbox profile.** Apple documents no public interface for one
  ([ADR-0002](0002-public-apis-only.md)).

## Amendments

- [ADR-0255](0255-render-server-slots-and-limits.md) amends points 1, 2, 3, 5, 7, 8 and 9 on 2026-12-16. The bundle
  holds 16 slots, each with an identifier and a container of its own, which start `virgl_render_server`; the server now
  claims `app-sandbox` and `inherit`, and is also its contexts' program. Each machine's server runs in a slot of its
  own, which `osmatesd` empties for another machine, a revert or a delete, and which may hold 4 GiB. Venus signs
  pipeline caches with the slot's key and gives programs back their own. A context has 8192
  descriptors at most and a machine's contexts a quarter of the Mac's, and none writes a file past 1 GiB. Shared memory counts while any other process
  still has it, the worker ends the context that holds the most counting it, and a Vulkan program's budget is its share
  of what is free. The 60 seconds of point 6 stay.
