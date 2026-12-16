---
status: accepted
date: 2026-12-16
---

# ADR-0255: Each machine's render server runs in a slot with a container of its own, and its contexts' files, disk and memory are bounded

- Amends [ADR-0254](0254-app-sandbox-for-the-render-server.md) points 1, 2, 3, 5, 7, 8 and 9.

## Context

- ADR-0254 point 8 gives every machine's render server one container. A context there can leave entries in DXMT's
  shader cache, in the caches Metal keeps, and in the preferences, which another machine's contexts then read. A guest
  that reverts to a snapshot finds the entries its later state left. Nothing bounds what the container holds on disk.
- ADR-0254 point 7 counts a context's shared memory from what the context says it gave back. A context can say so and
  keep the memory mapped. The budget Venus tells a Vulkan program is the whole limit, so two programs that each keep to
  their budget can pass the limit together.
- Venus starts every pipeline cache empty, as KosmicKrisp would read whatever bytes a guest saved before.
- What macOS 27.0.1 does, measured on an M4 Pro on 2026-12-16 with programs signed ad hoc:
  - App Sandbox keys a container on the signing identifier of the program that starts sandboxed. Two programs with
    different identifiers have different containers and different Metal caches: a compute pipeline that took 145 ms
    and 117 ms the first time in each took 1.7 ms and 2.0 ms the second time in the same one.
  - A sandboxed program that `execv`s a program of its bundle signed with `app-sandbox` and `inherit` keeps its own
    container. The first start of an identifier takes 237 ms, later ones 2.8 ms.
  - A sandboxed program may write in its container's `Data`, which is its home, and in the account's
    `/var/folders/…/C/<identifier>`, `…/0/<identifier>` and `…/T/<identifier>`, which it may make. It may not write
    in `…/T`, `…/C` or `…/0` themselves, in `/private/tmp` or in `~/Library/Caches`. Another identifier's folders give
    `EPERM`. Only a program of the container's own identifier may remove its files. It may remove everything but two
    links of macOS's in `Library/Preferences`, and the container starts again without the rest.
  - Metal keeps its caches in `…/C/<identifier>/<bundle identifier>/com.apple.metal`. Its interface takes no key or
    check for them.
  - `RLIMIT_FSIZE` stops `write`, `pwrite` and `ftruncate` past it with `EFBIG` once `SIGXFSZ` is ignored. It doesn't
    stop `F_PREALLOCATE`.
  - KosmicKrisp offers 4096 memory allocations at most, `maxMemoryAllocationCount`. Venus keeps a descriptor open for
    each one it maps as shared memory. On a Mac with 24 GB, `kern.maxfilesperproc` is 92,160 and `kern.maxfiles`, the
    Mac's file table, 184,320, so two processes could fill it. A machine's server may have 32 contexts, or 64 for a
    Windows guest. The sandbox lets a process read `kern.maxfiles`.
  - `proc_pidfdinfo` marks a POSIX shared memory descriptor with `PROC_FP_SHARED` while another process has it, also in
    a message not yet received. `mach_vm_region_recurse` on a map of it counts a reference more for each other map.
- How long a context may keep the machine's 3D waiting, ADR-0254 point 6: the proxy waits 60 seconds for each reply,
  then ends the context's socket, and each later request fails at once. A context that compiled one large Metal compute
  pipeline on a Mac at load 20 took 37.9 s to answer. For up to 3.6 s at a time its process used no processor time and
  had no thread to run, while Metal's compiler service worked. Only its billed system time grew, by 30 to 87 ms each
  100 ms. Waits on the GPU show in no public interface.

## Decision

1. **Slots.** `RenderServer.app` holds 16 small programs, `slot-1` to `slot-16`, beside `virgl_render_server`. Each
   carries its own `Info.plist` in its `__TEXT,__info_plist` section, with the identifier
   `com.osmates.OSMates.RenderServer.<n>`, and claims `app-sandbox` alone (`Configs/RenderServer/Slot.entitlements`).
   It `execv`s `virgl_render_server`, which claims `app-sandbox` and `inherit` alone
   (`Configs/RenderServer/Server.entitlements`) and is also each context's program. So a server and its contexts run in
   the slot's container. `scripts/build/embed-render-server.sh` builds the slots from `Configs/RenderServer/Slot.c`.
   `osmatesd` and the worker read the entitlements of the server and all 16 slots, and `check_render_server` holds a
   release to them.
2. **A slot is one machine's.** `osmatesd` keeps a table in
   `~/Library/Application Support/OSMates/RenderServerSlots.json`: each slot's machine, its key, when it last ran, its
   server and whether its files are stale. A machine gets its own slot, else one no machine has, else the one that ran
   longest ago. A slot whose server still runs goes to no other machine. With all 16 running another machine's server,
   the machine has no Vulkan or Direct3D, and its log says so.
3. **Emptying.** `slot-<n> --empty` runs the server inside the slot's sandbox. It removes everything under the four
   folders the sandbox lets it write, without following links, and clears the preferences that cfprefsd keeps for it.
   It takes off the flags, modes and access lists a context put there, and moves a folder too deep for a path up before
   it removes it. Then it makes the home's `tmp` and `Library` folders again. It refuses unless the four folders are its
   own container's. `osmatesd` empties a slot before it starts a server there for another machine than the last, or when
   the slot is stale. A slot it can't empty within a minute runs nothing and is tried last from then on, and the machine
   gets the next one. When a machine is deleted or reverted to a snapshot, `osmatesd` empties its slot at once, or marks
   it stale while its server still runs. A deleted machine's slot is free again.
4. **Disk.** A slot may hold 4 GiB, where each file, folder and link counts for 16 KiB at least. Folders a context made
   unreadable count as over the limit. A server over it at start empties the slot first. While it runs, a thread looks
   at the volume's free space every 250 ms and measures the folders when it fell by 256 MiB or 30 seconds passed. Over
   the limit, the server ends its contexts, which the guest sees as lost devices, and empties the slot. A context's
   process may write no file past 1 GiB (`RLIMIT_FSIZE`), and such a write fails without ending it.
5. **Pipeline caches.** Each slot has a key of 32 random bytes, made anew whenever the slot is emptied. `osmatesd`
   passes it to the server in `VKR_PIPELINE_CACHE_KEY`, and Venus reads and removes it as a context starts. Venus
   appends an HMAC-SHA256 of the driver's data to what `vkGetPipelineCacheData` returns, and gives a program's saved
   cache to the driver only when the signature matches. A cache from another machine, from before a revert, or changed
   by the guest starts empty. Without a key, as in the tests' default, Venus starts every cache empty as before.
6. **Open files.** A context's process may have 8192 descriptors, twice KosmicKrisp's allocations, and can't raise
   that. A machine's contexts may have a quarter of the Mac's together, `kern.maxfiles`, which is 46,080 on a Mac with
   24 GB. Where the worker reads their footprints, at least four times a second, it also counts the descriptors each has
   open, and past the quarter it ends the context with the most.
7. **Shared memory a context still holds.** The proxy keeps counting a shared memory object while any other process
   has a descriptor of it or maps it, whatever the context said. A context's word that it gave one back only makes the
   proxy look sooner. An ended context's objects count until no one has them. One context may hold half of the objects
   the proxy allows, which is a quarter of the worker's descriptors and at most 16384.
8. **Which context ends.** The worker counts each running context's footprint and the shared memory it still holds.
   Above the limit it ends the context with the most of the two together. Shared memory that ended contexts left with
   others may take the total an eighth past the limit before a running context ends for it.
9. **The budget.** The proxy splits what the limit leaves free, after every footprint and all shared memory, evenly
   among the contexts that asked for their budget. Venus reports a heap's budget as what the program already has plus
   its share, and never more than the limit or the driver's own.
10. **60 seconds stay.** A deadline short enough to matter would end programs that compile large shaders on a busy Mac,
    as their processes look idle while Metal's compiler service works. Processor time is no sign of life either, as a
    context that was taken over can spin.

## Consequences

- One machine's contexts read no cache entry another machine's left, and none from a state the machine reverted away
  from. A machine's Vulkan programs get their pipeline caches back across starts.
- The first 3D start of a machine in a slot waits for macOS to make the container once, and its shaders compile cold.
- More than 16 machines that use Vulkan or Direct3D share slots in turn. A machine that comes back to a slot another
  had starts with empty caches.
- Up to 16 containers of up to 4 GiB each can lie in `~/Library/Containers`. Homebrew's `zap` removes them.
  0.7.0's shared container, `com.osmates.OSMates.RenderServer`, stays until the app is removed.
- A context can fill the disk past the limit between two measures, as fast as it writes, for a quarter of a second or
  256 MiB. `~/Library/Keychains`, which App Sandbox lets it write (ADR-0254), is outside the limit.
- A machine's contexts can pass the quarter of the Mac's descriptors between two readings, for a quarter of a second.
  On an M4 Pro one thread opens about 100,000 files a second, and each context stops at 8192.
- A context that has been taken over knows its slot's key, and can sign caches for its own machine until the slot is
  emptied.
- A program that keeps more than its budget is ended only when the machine's total passes the limit, as before.
- A shared memory object counts until its last holder lets it go, so a guest's program that frees memory sees the limit
  free a moment later.
- A hung context can still hold its machine's 3D for 60 seconds, and each new context the guest makes can do it again.
  Other machines don't wait.
- The app carries 16 programs of 50 KB each more.

## Alternatives

- **One container, with each machine's caches in a folder of its own.** A context that was taken over writes to every
  folder of the container.
- **One container, with signed cache entries.** Metal's caches take no key, and DXMT's would need a format of its own.
- **Copies of `virgl_render_server`, one for each slot.** Each copy is 3 MB. A small program that runs the one server
  costs 50 KB.
- **A slot for every machine there is.** Identifiers are fixed when the app is signed.
- **`osmatesd` removing a slot's files.** macOS lets only the container's own program remove them.
- **A shorter deadline from processor time or a heartbeat.** The measured compile shows none, and a hostile context
  would fake one.
- **A share of the quarter set aside for each context as it starts.** macOS can't raise a running process's limit, so a
  share has to be the most it will ever need. With 8192 for each, the seventh context got 256. A Windows desktop has
  more than ten contexts before its first game, and an Unreal game that got 256 was refused shared memory and lost its
  device.
- **Budgets from each context's own footprint.** The driver's usage already says what a program holds; what the others
  hold is the part a program can't see.
