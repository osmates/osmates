---
status: accepted
date: 2026-11-12
---

# ADR-0193: A machine with 3D acceleration on the engine has the virgl GPU in its display's PCI slot, with its host-visible region behind a 64-bit BAR above RAM

## Context

- The engine's display is a 2D virtio GPU, `VirtioGPU`, with its own copies of resources, beside the ramfb
  ([ADR-0030](0030-virtio-gpu.md), [ADR-0188](0188-several-displays-on-the-engine.md)). A Linux guest on the engine
  draws with llvmpipe on its processors.
- `OSMatesGPU` holds a virtio GPU with virgl that knows no engine: `VirglDevice` and `VirglGPU` over a `GPURenderer`,
  with 2D, EDID, the capability sets the renderer fills, contexts, 3D resources, fences on the device's timeline and
  on each context's rings, blobs, context init and blob alignment, and maps into a `GPUSharedMemory`
  ([ADR-0157](0157-accelerated-linux-graphics.md), [ADR-0166](0166-vulkan-through-venus-on-kosmickrisp.md)). On
  Virtualization.framework `GPUTransport` hands it the queues of a `VZCustomVirtioDevice`. The worker makes the
  renderer, vrend on ANGLE with Venus in virglrenderer's render server.
- Venus and blobs need a host-visible region, shared memory region 1, of 4 GiB of the guest's addresses
  (`GPULimits.hostVisibleSize`). Over PCI a shared memory region is a `VIRTIO_PCI_CAP_SHARED_MEMORY_CFG` capability
  (`virtio_pci_cap64`, VIRTIO 1.4, 4.1.4.7) that names a BAR, an offset and a length. Linux maps the region from the
  BAR and requests it as memory of the device.
- The engine's only PCI memory window is 32-bit, 752 MiB from `0x1000_0000`, in the device tree's `ranges` and the
  DSDT's `_CRS` ([ADR-0020](0020-hypervisor-devices.md)). QEMU's virt machine has a second, 64-bit window above RAM.
  EDK2's `FdtPciHostBridgeLib` takes a 64-bit range of space code `0x0300_0000`; with the prefetchable bit it reads
  another type. It then combines prefetchable memory with the rest and puts every 64-bit BAR above 4 GiB.
- Hypervisor.framework maps host memory into the guest with `hv_vm_map` and takes it out with `hv_vm_unmap`, page
  aligned on both sides: 16 KiB on the Mac, or 4 KiB in a VM made with `hv_vm_config_set_ipa_granule` at 4 KiB, which
  macOS 26 added. An access the guest makes where nothing is mapped exits to the engine.
  This Mac's guest addresses are 36 bits by default and 40 at most (`HypervisorLimits`).
- A virtio driver's features are known at its `DRIVER_OK`, long after the VM and its page size exist. Linux's
  `virtio_gpu` takes `BLOB_ALIGNMENT` from 7.2 (ADR-0166): Omarchy's Linux 7.3 has it, Debian 13's 6.12 and Ubuntu
  26.04's 7.0 do not, and neither does the signed Windows 3D driver package.
- virglrenderer keeps its contexts and resources without any serialization (ADR-0157 point 6). A driver learns that
  its device lost them only from `VIRTIO_CONFIG_S_NEEDS_RESET` (VIRTIO 1.4, 2.1.2). Linux's `virtio_gpu` has no
  handler for it, and Mesa's virgl and Venus drivers keep their GL and Vulkan objects in the guest's processes, which a
  compositor does not make again. A WDDM driver recovers from a lost GPU as from a timeout: dxgkrnl resets the adapter
  through `DxgkDdiResetFromTimeout` and `DxgkDdiRestartFromTimeout`, and Direct3D tells each program its device was
  removed.
- A Linux guest's Venus driver presents through Mesa's software path into a buffer the compositor draws with virgl
  ([ADR-0166](0166-vulkan-through-venus-on-kosmickrisp.md) point 6), so its scanouts are vrend's resources. Linux's
  `virtio_gpu` sends `SET_SCANOUT_BLOB` for a framebuffer of a blob, and a Windows Venus driver scans out the memory
  its Venus context allocated: as a blob scanout, or with `VIRGL_CCMD_RESOURCE_COPY_REGION` into a vrend resource.
  That copy needs vrend to import another context's memory, which it does only as a dma-buf through GBM, and macOS has
  neither (ADR-0166). QEMU checks a blob scanout's layout against the blob's size and shows the picture from the blob.
- Windows loads a test-signed kernel driver only with Secure Boot off and test signing on. EDK2 turns Secure Boot off
  without dropping its keys through `SecureBootEnable` of `gEfiSecureBootEnableDisableGuid`, which its Secure Boot
  Configuration form writes and which it reads at each start while a platform key is enrolled. Secure Boot's state is
  measured into PCR 7, which BitLocker seals to ([ADR-0051](0051-firmware-trust-setup-and-tpm-state.md)). OSMates
  writes `nvram.bin` only when it makes a machine ([ADR-0172](0172-firmware-updates-between-bitlocker-suspend-and-resume.md)
  point 1).

## Decision

1. **The device.** A run whose spec has 3D acceleration on, with a display that is not the basic one, gets
   `AcceleratedVirtioGPU` in the display's PCI slot in place of `VirtioGPU`: `1af4:1050`, subsystem `1af4:1101`,
   class 03:80:00, BAR 0 of 64 MiB as the 2D GPU's, a control and a cursor queue of 256, the features `VIRGL`,
   `EDID`, `RESOURCE_BLOB`, `CONTEXT_INIT` and `BLOB_ALIGNMENT` with the VM's page of point 7 in `blob_alignment`,
   4096 or 16384 with the region of point 5 and 16384 without it, a scanout for each of the machine's displays, and
   the capability sets the renderer fills: `VENUS` only with the region of point 5, and Direct3D's, capability set 7,
   only with that region and for a Windows guest (the amendment of 2026-11-14).
   The machine reads the setting from its spec, `hasAcceleratedGraphics`, so the engine capability table decides
   which machines may have it ([ADR-0187](0187-linux-on-the-engine.md)): a Linux machine with a display on the
   engine has it, as on Virtualization.framework, and Machine Settings, `vm set --3d`, `vm create --3d` and `vm info`
   follow from the table. A Windows machine with a display has it too, on by default (the amendment of 2026-12-07).
   The machine knows its GPU as `MachineGPU`: a size for a scanout, the state of that change, the guest's pointer,
   quiesce, resume and stop.
2. **The renderer.** The worker's composition root hands `HypervisorEngine` the closure that makes the renderer,
   the same `VirglRenderer` and render server as on Virtualization.framework, and the machine starts it on the GPU's
   thread before it creates the VM. No closure, a renderer that does not start, or a display no EDID describes
   leaves the run on the 2D GPU, with the reason in the worker's log. A restore always builds the 2D GPU: no run with
   this device saves its memory (point 8), so saved memory is a 2D run's. With the region of point 5 and a render
   server that started, the renderer runs Venus: the device offers `VENUS` and makes a Venus context for a driver that
   took `RESOURCE_BLOB` and `CONTEXT_INIT`, and `BLOB_ALIGNMENT` too where the region's pages are the Mac's 16 KiB, as
   on Virtualization.framework (ADR-0166). Where they are 4 KiB (point 7), a driver without `BLOB_ALIGNMENT`, which
   places and sizes blobs on its own 4 KiB pages, keeps to them: there Debian 13's Linux 6.12 gets a Venus context as
   Linux 7.2 does. A fence on a context's ring is that context's: the renderer's polling reads the ring from the render
   server's shared memory, and the reply goes back to its chain through the device's queue, as every reply does.
3. **The transport.** A doorbell schedules the work on the device's queue, which takes the chains with `deviceLock`
   held. A request of fewer bytes than a header or more than `GPULimits.requestBytes` is refused with
   `ERR_UNSPEC` without a fence; any other is copied out of guest memory once and goes to `VirglGPU.receive`, which
   both engines' transports call: it decodes the copy, maps backing entries straight from `GuestRAM`, inside RAM or
   not at all, and runs or refuses the request. Each reply comes back from the renderer's thread through the
   device's queue, which writes as much as the chain has room for and returns it unless the driver reset the device
   or the machine stopped since the chain was taken. The renderer's thread never waits for `deviceLock`, which a
   reset holds while the renderer lets go of the guest's memory.
   - A fence on the device's timeline is vrend's, which covers vrend's work alone and which the renderer's thread
     finds done at a poll, each millisecond while a fence waits. Only a request after vrend had work gets a fence of
     its own; a later one waits for that fence, or is answered at once when it is done. A request gives vrend no work
     when it names a context of the render server, or a blob such a context made, or asks for the displays, an EDID,
     a capability set's size, a scanout, a flush or the cursor; any other counts as work. The Windows 3D driver waits
     for each of its blob requests in turn, a millisecond or more each when every one had a fence of its own.
4. **Displays.** A Linux display's EDID gives its size at the display's scale, as on Virtualization.framework
   (ADR-0157), and the 120 Hz extension of the engine's EDID ([ADR-0189](0189-120-hz-on-the-engine.md)); another
   system's has no size. A new size of a scanout reaches the renderer before the display event the driver reads it
   after, and is acknowledged once the driver read the event after it, `GET_DISPLAY_INFO` answered with every size the
   renderer took before it, and the driver cleared the event, the last two in either order, by the rule and the
   `DisplayChanges` both GPUs share ([ADR-0044](0044-display-follows-the-window.md)).
   With several displays (ADR-0188), `GET_DISPLAY_INFO` places the scanouts side by side from scanout 0; `GET_EDID`,
   `SET_SCANOUT` and the cursor name their scanout and refuse one past the count; a flush reaches each scanout that
   shows the resource where the flushed rectangle meets it; each scanout's changes reach its display, and only the
   first display's sizes are the machine's. These rules are `VirglDevice`'s, so a Virtualization.framework machine,
   which has one scanout, keeps them too.
5. **The host-visible region.** When the high window of point 6 fits the guest's addresses, the device has BAR 2,
   64-bit and prefetchable, of `GPULimits.hostVisibleSize`, and a `VIRTIO_PCI_CAP_SHARED_MEMORY_CFG` capability with
   shmid 1, offset 0 and that length, before `VIRTIO_PCI_CAP_PCI_CFG`. Without it the device has neither, and offers
   no `VENUS`.
6. **The high PCI window.** A run with this device has a second PCI memory window of 8 GiB, twice the region, after
   RAM and aligned to its size, so above 4 GiB. The device tree's `ranges` gives it with space code `0x0300_0000`,
   identity mapped, and the root bridge's `_CRS` with a QWord memory descriptor. The engine's memory bus routes it as
   the 32-bit window, and the guest's address size grows to hold it. A Mac whose largest address size does not
   reach its end runs the device without the region, and says so in the worker's log. A run without this device has
   no such window and keeps the layout it had.
7. **Mapping.** A blob's host memory reaches the guest with `hv_vm_map`, read and write, at BAR 2's address plus
   the blob's offset, only while BAR 2 decodes whole inside the high window at a boundary of the VM's page; memory
   decoding off, or a BAR outside the window, maps nothing. When the guest moves BAR 2, the engine unmaps each blob at
   the old address and maps it at the new one; a conventional reset leaves the BAR unassigned and the region empty.
   The region refuses on its own what is not whole pages of the VM's in offset, length and host memory, what lies past
   its end, what overlaps a mapping, and an unmap of anything but a whole mapping. Before it, `VirglDevice` refuses a
   map off the region's pages, over another blob or past the region with `ERR_INVALID_PARAMETER`, one over the
   mapped-bytes limit with `ERR_OUT_OF_MEMORY`, and host memory the renderer gives off the Mac's pages with
   `ERR_UNSPEC`; the renderer lets a blob's memory go only after `hv_vm_unmap` took it out of the guest (ADR-0157).
   Hypervisor.framework refuses an unmap only of a VM that is gone, as Virtualization.framework's region does, so a
   refused unmap leaves the guest nothing to see either.
   - Kept mappings. The render server gives a destroyed Direct3D blob's memory, zeroed, to its context's next blob of
     that size (the fork's `77429ed0`), and the Windows 3D driver puts that blob where the destroyed one was. So the
     unmap of a Direct3D context's blob whose memory the worker mapped from shared memory itself leaves the mapping
     where the guest saw it, the memory kept, four at most, the oldest unmapped past that; the unmap is answered at
     once. A map at the same offset and length of a blob on the same memory object takes the kept mapping as it is,
     with no `hv_vm_map`, and the guest's stage 2 entries for it are already there. Any other map that meets a kept
     mapping, a map of its memory at another offset, or one that would pass the mapped-bytes limit with the kept ones
     first unmaps them and waits for the host, so the guest never sees two memories at one offset or one memory at
     two. A reset, a stop or the end of the last Direct3D context unmaps them, and no mapping is kept without such a
     context; their memory goes only after that, as any blob's.
   - The VM's page is Hypervisor.framework's IPA granule, fixed when the VM is made, before any driver runs. A 3D
     driver that takes no `BLOB_ALIGNMENT`, Linux's before 7.2 or the Windows 3D driver package, places and sizes
     blobs on its own 4 KiB pages, which a stage 2 of 16 KiB pages cannot map. A machine whose GPU has the region has
     its VM made with `hv_vm_config_set_ipa_granule` at 4 KiB when it is a Windows machine, or a Linux machine whose
     configuration records `fourKiBPages`; the region, `blob_alignment` and the device's checks then keep to 4 KiB.
     Every other machine keeps the framework's default, the Mac's 16 KiB, and a driver with `BLOB_ALIGNMENT` keeps to
     either. The worker's log names the page at each start.
   - The record. At `DRIVER_OK` the device knows the features the driver took. A driver that took `RESOURCE_BLOB` and
     `CONTEXT_INIT` where the device offers `VENUS` can have Venus contexts, and the device tells the worker whether it
     took `BLOB_ALIGNMENT`; the firmware's driver takes neither, and a device without the region offers no `VENUS`.
     For a Linux guest, when that answer differs from the pages the run has, the worker tells osmatesd, once in the run
     and again only if a later driver of the run answers otherwise. osmatesd writes `fourKiBPages` into `config.json`,
     or takes it out, in the machine's settings turn, and records the event `gpuPages`; the next start takes it. A
     missing key is the Mac's 16 KiB, as before, so `config.json` keeps its version. A creation's boot records into
     the staged machine: Debian 13 Desktop's set-up boot runs the desktop's own kernel, so the desktop has 4 KiB pages
     from its first start, while Omarchy, on Linux 7.3, keeps the Mac's. A clone and an image keep the record, as they
     keep the guest's disk. A spec file's machine records nothing, and its file may name `fourKiBPages`.
   - What the person sees. For the rest of the run that found a driver without `BLOB_ALIGNMENT`, the machine's window
     says "Vulkan Off Until Restart" in its subtitle, as it says "Network Off Until Restart"; `vm events` and
     `vm_events` have the event. `vm info` and `vm_info` name the pages of an engine machine with 3D: while a run has
     other pages than its next start takes, the run's and what the next start changes, from the spec osmatesd keeps
     for the run (`MachineInfo.fourKiBPagesThisRun`). Their 3D line says OpenGL ES 3.0 and Vulkan, and for that run
     OpenGL ES 3.0, with Vulkan once OSMates starts the machine again. A restart from inside the guest keeps the VM and
     its pages; OSMates' Restart, or a stop and a start, takes the new ones.
   - When the record is wrong, one run pays for it. A kernel that changes, by an upgrade to 7.2, an older kernel from
     the boot menu or a revert to a snapshot made with another one, runs once on the pages its predecessor needed. On
     16 KiB pages a driver without `BLOB_ALIGNMENT` gets no Venus context in that run, so a Vulkan program's
     `vkCreateInstance` fails with `ERROR_OUT_OF_HOST_MEMORY` once Mesa's Venus driver is installed, and OpenGL through
     vrend is unchanged; on 4 KiB pages a driver with it runs Venus at the cost below for that run. Either run corrects
     the record for the next.
   - At 4 KiB, `hv_vm_map` takes offsets and lengths of 4 KiB pages, and host memory that starts on one, also 4 KiB
     into a page of the Mac's; the guest reads the host's words at each such page. Measured on an M4 Pro with macOS 27,
     a vCPU with its stage 1 in 4 KiB pages: the first store to each 4 KiB page of fresh memory takes 1.1 to 1.2 µs
     where 16 KiB pages take 0.3 to 0.45 µs, and the second 0.35 to 0.43 µs where they take 0.12 to 0.14.
   - In a clone of a Debian 13 desktop with 4 vCPUs and 4 GiB on the same Mac, medians of 4 to 10 runs at 16 and at
     4 KiB: start to the agent 7.1 and 7.5 s; a first touch of 2 GiB 226 and 615 ms, about 0.19 s more a GiB; `xz -6`
     on one thread 12.5 and 12.8 s; random lookups in a Python dict of 3 M entries 1,059 and 1,120 ms. Random 8-byte
     loads take the same over 8 MiB, and over 16, 32, 128 MiB and 1 GiB 1.5 and 1.9, 2.2 and 4.7, 3.5 and 4.2, 4.1 and
     4.7 ns. On an Omarchy clone glmark2 and vkcube kept their rates, 474 and 445 against 437 and 446, and 478 against
     488 frames a second.
8. **Saved state.** A run with this device saves no memory: suspend and snapshots with memory are refused with
   ADR-0157's words, "3D acceleration is on, and the GPU's state is not saved; turn 3D acceleration off to save its
   memory", and the device's capture throws them too. The machine runs on, and automatic snapshots take its disks
   alone. A reset on restore is no answer for Linux: neither its kernel driver nor Mesa's drivers come back from
   `NEEDS_RESET`, so the desktop would lose every window it draws. Windows will need that reset on restore: the device
   saves its transport and scanouts' sizes, comes back without the renderer's objects and sets `NEEDS_RESET`, and the
   3D driver reports a lost device, which dxgkrnl recovers from as from a timeout. That waits for the driver and its
   own decision, and a run of a 2D GPU keeps saving its memory as before.
9. **Fuzzing.** `virtio-gpu-3d` drives the device as a driver does, its transport, BAR 2 and the display event, over
   a fake renderer and a recorded address space ([ADR-0103](0103-fuzzing-parsers-of-untrusted-data.md)); the threat
   model names the device and the mapping.
10. **Scanouts of blobs.** `SET_SCANOUT_BLOB` shows a blob in a linear layout of one plane, B8G8R8A8, B8G8R8X8,
    R8G8B8A8, R8G8B8X8 or R10G10B10A2, on either engine; a Windows 3D driver scans out R10G10B10A2 for a 10-bit mode.
    Resource 0 turns the scanout off. A blob that is not one, another format, a rectangle outside the framebuffer or of
    a side past 4096 pixels, rows shorter than the framebuffer's width, or a last shown byte past the blob's size get
    `ERR_INVALID_PARAMETER`. Host memory the worker reads only as the shared memory object the renderer exports,
    read-only, never vrend's own map or another kind of descriptor (ADR-0166 point 5), is shown where it lies: the
    renderer maps the object read-only into a Metal buffer and makes a texture of the shown rectangle over it, where
    the rectangle's first byte and its rows fall on Metal's linear alignment, so a set or a flush copies nothing and a
    present reads what the guest drew last. The buffer unmaps the memory once no present reads it. Any other blob, guest
    memory or host memory off that alignment, the device copies, row by row: guest memory from its backing, host
    memory from that object; memory it cannot read gets `ERR_UNSPEC`, and a flush whose rectangle meets the scanout
    copies it again. Either is a texture of the scanout, of 8-bit channels or, for R10G10B10A2, of all 10 bits, which
    the renderer draws as it draws a resource, with the cursor. The scanout reports the format, B8G8R8A8 or
    R10G10B10A2, which the window's layer follows ([ADR-0206](0206-retina-and-hdr-displays-for-windows.md)). The
    texture goes when the scanout shows something else or nothing, when its blob goes, and at a reset. A Venus
    driver's copy into a vrend resource with `VIRGL_CCMD_RESOURCE_COPY_REGION` finds no texture of the Venus blob on
    macOS, so such a driver scans the blob out instead.
11. **A Debug build's Secure Boot switch.** In a Debug build, `vm set --no-secure-boot` on a shut-down clone of a
    Windows machine, or of its snapshot, that is not a template, writes `SecureBootEnable` 0 into the clone's
    `nvram.bin` and records `secureBoot` false; `--secure-boot` writes 1. Every key stays, and a suspended clone is
    refused, as its memory holds the firmware's state. Any other Windows machine refuses it as before, and a Release
    build compiles none of it: the switch lies inside `#if DEBUG`, Release configurations define no `DEBUG`, and a
    test reads both. The app never offers it. The person suspends BitLocker in the guest first, as PCR 7 changes.
    Such a clone runs a test-signed 3D driver its developer installs, so while its Secure Boot is off its runs leave
    the GPU's drivers to the developer: the spec carries `ownGraphicsDriver`, also inside `#if DEBUG`, and the boot's
    3D driver step of the Windows amendment installs nothing, removes nothing and leaves `TdrDebugMode` as it is,
    and says so in the worker's log. The same runs share images between the guest's virgl and Venus contexts in
    shared memory, as a 3D driver whose Direct3D driver renders through Venus needs on a host without dma-buf:
    `HypervisorEngine`'s renderer closure takes `sharesImages`, true for such a run alone, and the renderer then
    starts virglrenderer with `VIRGL_RENDERER_SHM_IMAGES`, a flag of OSMates' fork. Every other run, the signed
    package's, a Linux guest's and any Release build's, starts it without the flag: Venus and vrend's own textures
    stay as before, and vrend types a blob of shared memory only as a view of it, the third item below, which tests on
    the real renderer and render server check.
    - vrend puts a texture with the shared bind, 2D, of one level, layer and sample, in a format that a linear Metal
      texture takes (B8G8R8A8, B8G8R8X8, R8G8B8A8, R8G8B8X8, their sRGB forms, R10G10B10A2, R16G16B16A16 unorm or
      float), in shared memory of its own, rows 256 bytes apart, and draws it through an EGL image of a linear Metal
      texture over that memory. A copy, a blit, a transfer and the display all reach the memory itself. Any other
      texture keeps vrend's own storage.
    - Such a texture exports as shared memory, which the proxy hands the render server when the guest attaches the
      resource to a Venus context, and `GET_PIPE_RESOURCE_LAYOUT` answers its one plane: the linear modifier, offset
      0, its rows' stride and their size. Any other texture's answer has no plane. Without the flag the command is
      refused, as it always was on macOS.
    - `PIPE_RESOURCE_SET_TYPE` gives a blob of shared memory, a Venus blob or a Direct3D context's shared texture, a
      texture over its memory, in every run. Where the plane's offset and stride are multiples of Metal's linear
      alignment for its format, the texture is an EGL image of a linear Metal texture over a mapping of the blob's own
      memory, so copies, blits, sampling and draws all reach the memory and nothing is copied; the blob's export and
      layout stay the blob's, and the query answers no plane for it. The signed package presents a windowed Direct3D
      9 device and a blt-model DXGI swap chain by copying from the Direct3D renderer's shared texture in its kernel
      driver's VIRGL context, which types the texture first, so this is what shows such windows. A plane Metal cannot
      take gets, with the flag alone, the texture the Windows amendment's Venus memory in vrend describes, which
      follows the memory around copies and blits; without the flag it is refused, which ends the context, as it always
      was on macOS.
    - Venus offers the guest `VK_EXT_external_memory_dma_buf`, whose handle type means memory shared through a
      virtio-gpu resource, here shared memory the Mac's Vulkan driver imports as host memory: vkr gives that driver
      host allocations where the guest names dma-buf, in its queries and in image, buffer and memory creation, and
      enables neither that extension nor `VK_KHR_external_memory_fd` on the driver's device. It also passes the
      driver's `VK_EXT_image_drm_format_modifier`, whose one modifier is linear. KosmicKrisp has that extension in
      every build; without the flag vkr leaves it out of the guest's list, and the guest gets neither extension, as
      before.

## Consequences

- A Linux guest on the engine whose machine has 3D acceleration draws OpenGL through vrend and, with Mesa's Venus
  driver, Vulkan through Venus, with its stock drivers and whatever its kernel: Debian 13's Linux 6.12 too, from the
  start after its machine first saw that driver, which for Debian 13 Desktop is its creation's set-up boot. On
  Virtualization.framework Vulkan still needs Linux 7.2 and Mesa 26.2.4.
- Only a machine whose driver lacks `BLOB_ALIGNMENT` pays point 7's cost of 4 KiB pages: a desktop starts about 0.4 s
  later, work on the guest's processors takes a few percent longer, random access over a few tens of MiB up to twice
  as long, and drawing is unchanged. Linux 7.2 and later keep the Mac's pages and their speed.
- A Linux machine made before its driver was seen, as one made before this rule, installed by hand from an ISO or
  imported, has no Vulkan through Venus in its first start where its kernel lacks `BLOB_ALIGNMENT`, and has it from
  the next; that run's window says so.
- A guest controls one bit of its machine's configuration through the features its driver takes, which changes only
  the pages of its own next start.
- Debian 13's Mesa 25.0.7 offers no swapchain on its Venus device here, where Omarchy's Mesa 26.3.1 does, so a Vulkan
  program with a window there takes lavapipe; Vulkan without a window runs on the Mac's GPU.
- In a run with the device, the firmware puts every 64-bit BAR in the high window, so the guest finds the other
  devices at other addresses than in a 2D run of the same machine. A guest reads its BARs at each boot, and memory
  saved by a run without the device restores without the window.
- A guest reads and writes the Mac's memory that a blob maps, the pages of that blob alone, while it is mapped.
- The worker reads a guest's command streams in vrend on the engine as it does on Virtualization.framework, with the
  same bounds, and starts the render server for such a machine.
- A Linux machine with 3D has no suspend and no snapshot with memory until the person turns 3D acceleration off. A
  Windows machine saves its memory with its GPU stopped by its agent
  ([ADR-0248](0248-windows-3d-saves-memory-with-the-gpu-stopped.md)).
- A scanout of host memory in place costs nothing on the renderer's thread at a flip or a flush; the GPU reads it at
  each present. One of guest memory, or of host memory off Metal's alignment, costs a copy of its rectangle at each
  flush on the renderer's thread, up to 64 MiB, and the upload of it; a scanout of a vrend resource costs nothing more.
  The Windows 3D driver flips among three host blobs, setting each as the scanout and flushing it whole at every
  present. Copied, at 5120 by 2724 on a Mac mini M4 Pro on 2026-12-12, that held the renderer's thread for two copies
  of 6.8 ms (median) each frame, and every request of the guest's other programs waited behind them: Notepad's paint
  of its 3840 by 1934 window, about 20 requests, waited 41 ms of its 83 (ADR-0249). Shown in place, it waited 5 ms of
  56, nearly all behind the Dock tile's picture, which read the whole scanout once a second in 49 to 97 ms; the tile
  now has the renderer draw the scanout at most twice its size before reading it.
- The Windows 3D driver maps a staging texture of Notepad's text box, 3816 by 1710 pixels, twice in each paint, each
  a new texture through a new 32 MiB pool blob that replaces the last. Measured with a guest program that does the
  same 20 times (`d3dmap.exe`, 2026-12-12, Mac mini M4 Pro): each map met fresh memory three times, DXMT's Metal
  buffer for the GPU's copy and the render server's read, the render server's blob for its copy, and the guest's
  stage 2 for its first touch of the 26 MB, 7.4 ms; and the blob requests around it waited for a vrend fence each,
  about 1.3 ms. A map and first touch took 23 to 29 ms (median), against 4 to 5 ms for a texture kept. With point
  3's fences, point 7's kept mappings, the render server's reused memory and DXMT's reused staging buffers they take
  7 to 10 ms, the first touch 0.1 ms. Notepad's paint at 3840 by 1934 took 45 to 51 ms (median) and takes 21 ms,
  against 14 ms on the 2D display, and at 2600 by 1600 31 to 33 ms and 14 ms (ADR-0249).
- A test-signed driver loads in a Debug build's clone, never in a Release build's machine. Every build installs the
  Microsoft-signed Windows 3D driver package on a Windows machine's accelerated GPU (the amendment of 2026-12-07),
  but on a Debug build's clone with Secure Boot off, which keeps its developer's driver.
- Only that clone's renderer shares images in shared memory (point 11): the signed package, Linux guests and every
  Release build see Venus as before, and vrend's shareable textures keep its own storage. Its guest's Vulkan and
  Direct3D share a surface with no copy; a texture that the shared bind puts in shared memory is linear, so it renders
  and samples without the GPU's own tiling, and its memory is whole 16 KiB pages of the Mac's. Every run types a blob
  of shared memory whose plane Metal takes in place as a view of it (point 11).
- The machine's windows show the scanouts through the presenter both engines share.

## Alternatives

- **The region in the 32-bit window.** 752 MiB holds no 4 GiB BAR, and a smaller region leaves Venus' mappings no
  room.
- **QEMU's fixed window at 512 GiB.** It needs 40-bit guest addresses for every such machine; after RAM it fits the
  36 bits this Mac gives by default for up to 55 GiB of RAM.
- **A window for every machine.** EDK2 would move every 64-bit BAR of every machine, Windows' saved memory with them.
- **Exits for the region's accesses.** Each access of the guest's Vulkan memory would stop a vCPU.
- **4 KiB pages for every machine whose GPU has the region.** The rule of 2026-12-07's first change: no state, and
  Venus on Debian 13 from its first start, but every Linux 7.2 or later desktop, which gains nothing from them, paid
  point 7's cost at each start and in its work.
- **The kernel's version, from the agent or the image's metadata.** It tells only of the last run or of the image as
  made, and a version is not the feature: `BLOB_ALIGNMENT` is the fact that counts, which the device sees at the
  driver's start.
- **A field in the template for images known to need it.** Debian 13 Desktop's set-up boot runs its kernel, so the
  record holds before the desktop's first start without a field that would go stale when the image's kernel moves.
- **Waiting for a refused Venus context.** It would spare a guest that never runs Vulkan the cost, but the record and
  the window's line would come whenever a program first asks, often in a later run, so the person would wait one
  restart more.
- **A setting.** It would ask the person about pages, which only the guest's driver decides.
- **The 2D GPU with the features switched on.** It keeps its own resources and saved state for Windows' 2D driver;
  the renderer holds a virgl GPU's, which nothing saves.
- **A reset on restore for Linux.** Neither the kernel's driver nor Mesa's come back from it; the guest's desktop
  would stop drawing where a refusal keeps it running.
- **A host copy for Venus output.** `VIRGL_CCMD_RESOURCE_COPY_REGION` from a Venus blob needs the guest to give the
  blob a format first, which a Linux guest's driver does only for a dma-buf it imports, and costs a copy into vrend's
  texture beside the scanout's own.
- **A blob drawn straight from shared memory into the drawable.** A Metal buffer over the mapping saves the copy, but
  the cursor and the scale are drawn by ANGLE, and guest memory blobs lie in pieces; the copy keeps one path.
- **Secure Boot off through the firmware's setup form.** The engine's window would have to reach EDK2's form before
  Windows starts, by hand, at each new clone; the switch writes the same variable.
- **A firmware without Secure Boot for the clone.** It changes `firmware.fd`, which a firmware update and its
  snapshots track, and drops every key with it.

## Amendments

- Point 10 is amended by [ADR-0206](0206-retina-and-hdr-displays-for-windows.md) (2026-11-13): a blob scanout's
  rectangle goes up to 8192 pixels a side and 16,777,216 pixels, still 64 MiB at most, so the copy holds a Windows
  display of a 5K screen's 5120 x 2880; one past either bound gets `ERR_INVALID_PARAMETER`, where a side past 4096 did.
- Point 2's renderer is amended on 2026-11-14: the render server runs KosmicKrisp from OSMates' fork of Mesa
  ([ADR-0183](0183-third-party-changes-in-forks.md)), upstream's `main` after 26.3.0, which brings geometry shaders,
  plus Willie Abrams' transform feedback of Mesa's merge request !44928. The driver now has what DXVK requires of a
  device for Direct3D 11 and 9 but `fillModeNonSolid`: `geometryShader`, and `VK_EXT_transform_feedback` with
  `transformFeedback` and `geometryStreams`, beside the rest it had, which would give Direct3D 11 feature level 11_1.
  `fillModeNonSolid` covers points and lines alike. Metal draws a triangle's edges as lines but has no fill mode for
  points, so the feature stays off until the driver emulates points, and DXVK refuses the device until then. A Linux
  guest sees the new features through Venus.
- Windows on the accelerated GPU (2026-11-14 for a Debug build's clones; from 2026-12-07 every Windows machine, in
  every build). The driver is a Microsoft-signed Windows 3D driver package, which installs with Secure Boot on and
  test signing off, takes no `BLOB_ALIGNMENT`, and runs Vulkan through Venus and Direct3D through capability set 7.
  OSMates carries it as its release's zip, unchanged, and installs it on the accelerated GPU at each boot that needs it.
  The test-signed driver of OSMates' fork of kvm-guest-drivers-windows
  ([ADR-0183](0183-third-party-changes-in-forks.md)) stays a Debug clone's, with point 11's Secure Boot switch.
  - The setting: the engine capability table gives Windows on the engine `acceleratedGraphics`, so Machine Settings'
    Display pane, `vm set --3d` and `--no-3d`, `vm create --3d` and `--no-3d`, `vm_create`'s `acceleratedGraphics`,
    `vm info` and `vm_info` follow from it ([ADR-0187](0187-linux-on-the-engine.md)). A Windows machine has it unless
    the person turns it off: `config.json` records only the choice that differs from the system's default, so a
    Windows machine writes `false` when it is turned off and nothing when it is on, and every machine made before has
    it from its next cold start. A Linux machine still writes `true` alone. `vm info`'s JSON gives a Windows machine's
    `acceleratedGraphics` as true or false. A machine without a display has none. A running machine refuses the change
    as every hardware change, and a suspended one as its memory holds the GPU it ran with. The off switch is for
    troubleshooting: the Display pane's footer says to turn it off if Windows shows a black or frozen screen.
  - `vm set`, `vm info` and `vm_info` say "3D acceleration: on, Direct3D 9 to 12 and Vulkan on the Mac's GPU; a
    suspend or a snapshot with memory restarts the GPU, and most open apps quit, as Windows' own apps draw with it
    too." (ADR-0248).
    `DeveloperAcceleratedGraphics`, its Debug-only switch and its check in `release.sh` are gone.
  - The device is point 1's, with the PCI revision of [ADR-0057](0057-device-ids.md)'s amendment of 2026-11-14, so
    Windows binds viogpu3d to it and keeps viogpudo on the 2D GPU. Its BARs: Windows assigns them within the root
    bridge's `_CRS`, which names the high window with a QWord memory descriptor as QEMU's virt machine does, and only
    the high window holds BAR 2's 4 GiB, so the region maps under point 7 whether Windows keeps EDK2's placement or
    makes its own. BAR 0 is 64 MiB of memory, as a VGA device's framebuffer BAR, and the virtio structures and the
    MSI-X table have BAR 4, a 64-bit BAR of 32 KiB of their own, where the capabilities point; BAR 2 stays the
    region. The signed package takes BAR 0 for that framebuffer: when it stops, it hands BAR 0's start to Windows'
    basic display, which writes a 1024 x 768 frame there, partly with store pairs, which carry no instruction
    syndrome. On registers at BAR 0's start that stopped the machine with "does not handle" at BAR 0's address, during
    a `pnputil /restart-device` and during a stop of the driver while Vulkan programs ran. Another Windows 3D kernel
    driver maps only BARs of 32 KiB or less, as QEMU's device keeps its structures in a small BAR, and finds them
    through the capabilities there. The memory is anonymous host memory, committed only as the guest touches it,
    mapped where BAR 0 decodes inside the high window and moved with it under point 7's rules, with point 7's scratch
    page at BAR 0's last place while it does not decode; BAR 0 outside the window reads zero and drops writes, and the
    GPU's stop line counts the scratch pages BAR 0 took. A Linux guest keeps the structures at BAR 0's start and has
    no BAR 4.
  - Only with Direct3D: a Windows guest gets the accelerated GPU only when it offers capability set 7, which needs the
    region of point 5 and a render server whose bundle carries DXMT. Without it the signed package's desktop has no
    Direct3D device: DWM crashes every few seconds and Windows stops the GPU about two minutes after the boot. So a run
    whose window does not fit this Mac's guest addresses, or whose renderer fills no set 7, keeps the 2D GPU and
    viogpudo, with the reason in the worker's log, as a run on a Mac whose Metal skews the guest's surfaces does
    (the amendment of 2026-11-15).
  - Displays: the EDID gives the Windows physical size of ADR-0206 point 2, and the sizes Windows' rule takes, up to
    8184 a side and 16,777,216 pixels. The engine checked what a guest's scanout shows, and read an accelerated
    scanout, against the engine's rule for Linux, 4088 x 4095. Both now take `DisplaySpec.engineLargest`, every
    system's displays on the engine, and the runner still holds a size to the machine's own rule, so a Windows 5K
    display is reported and read on either GPU. A new size reaches the driver as ADR-0044 point 2 has it, with the
    configuration vector under MSI-X, and with ISR bit 1 and INTx once the driver has read the ISR status since its
    last reset: the signed package's driver asks for line-based interrupts, reads the ISR status on each, and reads
    the size on bit 1. A driver that has read none, as the firmware's, which polls, gets the size at the next start.
  - Saved state follows [ADR-0248](0248-windows-3d-saves-memory-with-the-gpu-stopped.md), not point 8: the agent
    stops the GPU in Windows before a save of memory and starts it again after, the device saves only what its
    renderer does not hold, and a restore builds the GPU the save had, so memory saved on the 2D GPU, before 3D,
    restores on it.
    Automatic snapshots take the disks alone.
  - Memory: with the region, the VM has 4 KiB pages (point 7), whichever driver the guest has.
  - Limits: `GPULimits.windows`, the standard limits with 64 contexts in the render server in place of 32 and 256
    contexts in place of 64. Every Windows process that draws has a context in the render server: in a guest run with
    the signed package and DXMT, the shell alone held about 20, and Paint, Settings and the test programs took the
    render server to 30, each context's process with 7 to 40 MiB on the Mac. A Windows 3D driver makes a VIRGL
    context beside each and one for each GDI device's copies to the screen, so the 64 processes the render server runs
    take 128 contexts before any other. The GPU's stop logs the most contexts, contexts in the render server, resource
    bytes and mapped bytes the guest held at once, how many requests it refused and how many contexts it refused
    memory, on either system. The first refusal for memory of each context is logged as an error when it happens, as
    the Windows driver drops what a refused blob was for and the app draws wrong.
  - Direct3D: a Windows guest's device offers capability set 7 after `VENUS` when the renderer fills it, which it does
    where the worker's bundle carries DXMT, `Contents/Frameworks/libdxmt-native.dylib`, and the render server started; a
    Linux guest's device never offers it. The set is the Direct3D renderer of OSMates' virglrenderer fork, which the
    signed package's user-mode driver talks to: it fills the set with wire format 2, which that driver checks exactly
    and refuses any other, and with DXMT's capabilities. A context of it needs what a Venus context needs (point 2)
    and counts with them against the render server's 64; its process decodes the guest's Direct3D calls and replays
    them on DXMT, Direct3D on Metal, which it opens by name from the server's rpath. Fences of a
    context's rings 0 to 31 retire as its commands reach them; those of rings 32 to 63 wait for the Windows event the
    guest's commands arm on that ring and reach the context's process on a socket of their own, so they never queue
    behind the commands that arm them. The worker's polling retires both, as it retires Venus' (point 2). `make dxmt`
    builds DXMT from OSMates' fork with the LLVM 15 libraries it links, and every build embeds it in the worker's
    `Contents/Frameworks`, signed as the libraries beside it are, since the render server's library validation refuses
    any other.
  - Direct3D 12 (2026-12-09; every build from 2026-12-13): the package's user-mode driver has Direct3D 12 and asks
    the set for it, and Windows' D3D9On12 runs Direct3D 9, 8 and 7 and DirectDraw on it, so programs of every
    Direct3D version draw on the Mac's GPU. OSMates' fork of DXMT builds Direct3D 12, which upstream hasn't released,
    into every build's `libdxmt-native.dylib`, with directx-native's heap import, which maps a window of a guest's
    shared memory as a heap for its upload and readback buffers. It reports feature level 11_1, shader model 6.2 with
    wave operations of 32 lanes and without 16-bit ones (the amendments of 2026-12-15), and resource binding tier 2,
    and takes DXIL as well as DXBC. Whenever the render server runs Direct3D
    contexts, the renderer starts virglrenderer with `VIRGL_RENDERER_D3D12`, a flag of OSMates' fork, and names the
    bundled DXMT for the set. The worker reads
    `D3D12CreateDevice` from the library's export trie without loading DXMT: where it is, the set has the Direct3D 12
    and DXIL bits, 0xF7 where DXMT's Direct3D 11 alone gives 0xB6, and the context's process binds DXMT's Direct3D 12
    entry points, its heap import and `D3D11On12CreateDevice`, which DXMT answers with `E_NOTIMPL`. A library without
    it leaves both bits out and the context's process binds none of them, so a guest that calls one anyway gets a
    failure, and programs that need Direct3D 12 or 9 fail to start or fall back as on a PC without them. The fork's
    `NPT_CAPSET_D3D12` and `NPT_CAPSET_CAPS`, which state the set's answers outright, are read only by a build with
    `-Dcapset-overrides=true`, which `make virgl` never makes, so the worker's environment can't add the bits. The
    worker's log says the run's Direct3D contexts may use Direct3D 12, or names the library that lacks it. The
    package has no OpenGL driver, and OSMates leaves Microsoft's Compatibility Pack, whose GLOn12 would run OpenGL on
    Direct3D 12, to the person ([ADR-0251](0251-windows-compatibility-pack-left-to-the-person.md)). A Debug build's
    `DeveloperDirect3D12` default, which named the machines that got Direct3D 12 before every build had it, is gone
    with its checks in `release.sh` and `DebugOnlySwitchTests`.
  - The package: `ThirdParty/viogpu3d` pins its release's zip by SHA-256, and `scripts/build/build-guest-agent.sh`
    downloads it into the app's `WindowsDrivers/viogpu3d`; `WindowsGraphicsDriver.current` names the zip, where it
    keeps the INF and the INF's DriverVer version, by which Windows shows the package on a device. Windows checks each
    file against the package's catalog, signed by Microsoft for an attested submission, so OSMates changes none of
    them, and Device Manager names the device and the provider as the INF does. Help > Acknowledgments carries its
    notices.
  - Each boot: at the agent's first hand-out after a guest start or restart, after the driver set's pass
    ([ADR-0114](0114-windows-driver-updates-and-display-recovery.md) points 4 to 7) and before the agent serves, the
    worker of a Windows run with a virtio GPU asks the agent for the drivers of the device instances, present or not,
    that have `PCI\VEN_1AF4&DEV_1050` among their IDs (`device/drivers`), and decides from the GPU the engine gave the
    run (`RunningMachine.virtioGPU`) and what Windows reports (`WindowsGraphicsDriver.step`):
    - On the accelerated GPU without the package, the worker writes the zip to
      `C:\Program Files\OSMates\Drivers\viogpu3d`, reads its SHA-256 back, unpacks it with Windows' own `tar.exe`,
      and has the agent install the INF on the present devices of the accelerated GPU's hardware ID,
      `PCI\VEN_1AF4&DEV_1050&SUBSYS_11011AF4&REV_02` (`device/install`, `UpdateDriverForPlugAndPlayDevices` with
      `INSTALLFLAG_FORCE`), so no other present instance takes it and a newer viogpudo cannot keep it out. The device
      restarts on the package at the firmware's 1024 x 768, and the window's size reaches it once the agent serves;
      in guest runs the install took 2 to 6 seconds, and Direct3D worked without a restart of Windows. Windows' basic
      display, which takes the framebuffer while the device restarts, stays started until Windows restarts, with a
      monitor but no part of the desktop, and `dxdiag` lists it as a second display device until then. Older
      versions of the package the device had go out of the driver store, and the staged files go.
    - On the accelerated GPU with the package, nothing is installed.
    - In both cases the worker deletes `GraphicsDrivers\TdrDebugMode`, which the package writes as 1, "ignore any
      timeout", for every adapter. Without it Windows resets a GPU that stops answering, its default: in a guest run
      whose render server was held for 4 s, the program got `DXGI_ERROR_DEVICE_REMOVED` and the desktop came back;
      held for 10 s, a second timeout during the recovery ended in bug check 0x116 and Windows restarted, as the
      package's kernel driver tells the host nothing of a reset. With the value, a held render server froze the
      program until it went on, and nothing restarted. A stuck host should cost a restart of Windows rather than a
      desktop that never comes back. The package's `Scheduler\EnablePreemption` 0 stays, as no run showed a reason to
      change it. A reinstall by Windows writes the value again, and the next boot deletes it again.
    - On the 2D GPU, every published INF of a package version OSMates shipped that drives either GPU's instance goes,
      with `pnputil /delete-driver <inf> /uninstall`, which also takes the package's two values away. The package
      matches both GPUs through `PCI\VEN_1AF4&DEV_1050` and outranks viogpudo by its date, and Windows gives it to the
      2D GPU's instance as that instance starts: a new one, as in a machine made with 3D on that starts with 3D off,
      and one that had viogpudo, as Windows marks an absent instance for the better driver. In guest runs the instance
      started on the package, failed with code 43 and showed the firmware's 1024 x 768 framebuffer for about 4
      seconds, until the removal put viogpudo back, before the agent served. While Windows still restarts the
      instance on viogpudo it refuses the delete as in use (`ERROR_INF_IN_USE_BY_DEVICES`), so the worker tries
      again every second, 10 times at most; the second try went through in each run. With the package out of the
      store, the next start on the 2D GPU kept viogpudo from the boot's start. An absent instance keeps its driver's
      INF name after the package left the store, and Windows gives that name to the next package it publishes, so
      the worker deletes an INF only while `C:\Windows\INF\<inf>`, which Windows publishes unchanged, has the
      SHA-256 of the INF of a package OSMates shipped.
    - Nothing happens without a virtio GPU, as on the basic display, or in an installation's runs, whose first normal
      start does it.

    The changes run as the driver set's do: as LocalSystem through the agent, every Microsoft tool by its full path,
    within the pass's 15 minutes; meanwhile the agent is `installingDrivers`, guest requests wait, display reports
    are held and the window's subtitle says Installing Windows Drivers. Nothing restarts Windows; when Windows asks
    for a restart, the log says so. A failure leaves the machine on viogpudo, which draws on the accelerated GPU too,
    with Direct3D on Windows' basic render driver, and the worker's log says why. No snapshot comes before: the change
    is the accelerated GPU's driver alone, and the way back is turning 3D off, whose next start removes the package
    and runs the 2D GPU on viogpudo. An agent of another build is updated before the hand-out
    ([ADR-0040](0040-guest-agent-updates-itself.md)) or refused, and a machine without the agent never gets the step:
    either way it starts with the accelerated GPU on viogpudo, as above, and nothing breaks.
  - A test-signed Windows 3D driver, OSMates' own or another under test, runs in a Debug build's clone whose Secure
    Boot point 11's switch turned off, and that clone's boot step leaves the GPU's drivers alone: the signed package
    neither goes over the developer's driver nor out of the store, and `TdrDebugMode` stays as that driver wrote it.
    Its renderer keeps the images that driver shares in shared memory, linear, which Venus imports (point 11).
    With Secure Boot on again the next boot installs the signed package over any other version on the accelerated GPU
    with `INSTALLFLAG_FORCE`, as on every machine. A driver that matches the accelerated GPU's revision alone leaves
    the 2D GPU's instance on viogpudo, and a start with 3D off leaves it in the store, as it is no package OSMates
    shipped.
  - Venus memory in vrend: another Windows 3D kernel driver presents by copying between Venus' blobs and vrend's
    resources in a VIRGL context of its own, with `RESOURCE_COPY_REGION`, after `PIPE_RESOURCE_SET_TYPE` gives a blob
    a format, a size and one plane's stride and offset. Venus' memory here is shared memory, not dma-buf, which vrend
    took alone, so the context failed there. In a run with point 11's shared images, OSMates' fork of virglrenderer
    gives such a blob a texture of that format whose one linear plane lies inside the blob: a modifier other than
    linear or none, more than one plane, a compressed or depth format, a stride shorter than a row or a plane past the
    blob's end is refused. Before a copy or a blit reads the texture, the box it reads comes from the blob's memory,
    and after one writes it the box goes back, each through a buffer of vrend's own, so the guest's writes meanwhile
    change nothing vrend already read. The blob keeps its own map and scanout, which never go through the texture.
    Each copy moves the rectangle through the Mac's processor too, where a host with dma-buf shares the memory with
    the texture. A shader that samples the texture reads what the last copy left, not the blob, so only a run with the
    shared images copies: a Linux guest's OpenGL driver types the Venus memory it imports with the command too. A
    plane Metal takes in place needs no copy in any run (point 11).
- Point 2's renderer is amended again on 2026-11-14: the fork draws polygon modes too, so KosmicKrisp has
  `fillModeNonSolid` and meets every device requirement of DXVK for Direct3D 11 and 9. Lines are Metal's lines fill
  mode; points are drawn by a geometry shader, the application's or a passthrough one, as the vertices of each triangle
  left after culling and clipping, with the polygon's facing, flat values and depth bias, while transform feedback
  still captures the triangles.
- Point 2's renderer is amended a third time on 2026-11-14, for Direct3D 12 through vkd3d-proton: the fork takes texel
  buffer views at any texel offset and reports single texel alignment for storage and uniform texel buffers, the one
  device requirement of vkd3d-proton 3.1 that KosmicKrisp missed. Metal starts a texture buffer only at a multiple of
  16 bytes, so the driver starts a view's texture at the multiple below the view and the shader skips the texels in
  between. `minTexelBufferOffsetAlignment` stays 16, the larger of the two texel buffer alignments, as Vulkan defines
  it, so an application that asks for no single texel alignment still gets whole texels. The driver now meets every
  requirement vkd3d-proton refuses a device without. What still caps Direct3D 12, from vkd3d-proton's code and not
  yet from a run: feature level 11_1, as 12_0 needs tiled resources tier 2 and the driver has no sparse binding or
  residency, and 12_1 needs conservative rasterization, which Metal lacks; shader model 6.0, as 6.2 and later need
  32-bit float denormals both kept and flushed, which Metal has only from Apple11 GPUs, and 6.6 needs 64-bit buffer
  atomics and compute derivatives too. Resource binding is tier 3, the highest. A Linux guest sees the alignment
  through Venus.
- Point 2's renderer is amended a fourth time on 2026-11-15, for Direct3D's tiled resources: the fork binds sparse
  buffers and images on Metal 4's placement sparse resources at 64 KB tiles, with residency for buffers and single
  sample 2D images, aliasing and the standard 2D block shapes, and does min/max sampler reduction in the shader
  wherever Metal does not, which is on every GPU before Apple10 and for any sampler with a nearest filter. Where Metal
  takes placement sparse resources, which Apple's feature tables give every Mac with Apple silicon from macOS 26.4,
  the driver reports `sparseBinding`, `sparseResidencyBuffer`, `sparseResidencyImage2D`, `sparseResidencyAliased`,
  `residencyStandard2DBlockShape` and a queue with sparse binding; on every GPU, `samplerFilterMinmax` with
  `filterMinmaxSingleComponentFormats`. The BC, ETC2 and EAC formats get sparse binding but no residency: Metal
  misplaces levels of their placement sparse textures at sizes such as 1028 x 1028 and 1920 x 1080. From the code of
  vkd3d-proton 3.1 and DXVK on what the driver reports, not yet from a run: tiled resources tier 1, where there was
  none, for Direct3D 12 and Direct3D 11 alike, and still feature level 11_1. DXVK also enables `samplerFilterMinmax`,
  so every Direct3D 11 sample through a sampler that is not immutable pays the min/max branch, and Direct3D 11 still
  reports no min/max filtering, which it ties to tier 2. Tier 2, and with it 12_0, stays out of reach for two reasons
  in Metal, each shown by a probe on an M4 Pro with macOS 27.0.1: a write to an unbound tile is dropped, but the
  invocation that wrote it reads it back until the next barrier, so residency is not strict; and a sparse read
  through a texture view that starts at a later mip level reports the residency of the texture's level of the same
  index, not of the view's, so `shaderResourceResidency` would report a wrong code through every view of one level
  of a sparse image, which Direct3D's unordered access views are. Tier 3 needs 3D residency and the standard 3D block
  shape, which Metal's 3D tiles, slabs one texel deep, do not give. The third amendment's caps on 12_1 and the shader
  model stand. Tiles map only memory the driver allocated, which on the guest's side is the device-local type
  virglrenderer adds, when not allocated for export; memory imported from host pointers, as the guest's host-visible
  and exported memory is, binds as unbound. A 3D image's tail bound in pieces maps from a heap of the image's own,
  since Metal places such a tail across all of its tiles from one heap, so that tail neither lives in nor aliases
  its bound memory. A Linux guest sees the features through Venus.
- Point 2's renderer is amended a fifth time on 2026-11-16, for tiled resources tier 2 and with it feature level
  12_0: where Metal takes placement sparse resources, the fork also reports `shaderResourceResidency` and
  `residencyNonResidentStrict`. The fourth amendment's two reasons in Metal stand, and the driver no longer relies on
  Metal for either. Residency comes from the driver's own mappings: each sparse residency image the guest can sample,
  store to or render to gets a shadow texture whose tiles map a heap of ones wherever the image maps memory, and every
  sparse read also reads the shadow through a view made like the guest's; a texel buffer gets a mirror of one word per
  tile. Stores and atomics to sparse resources, and framebuffer reads of sparse color attachments, check the shadow or
  mirror first and skip where nothing is mapped, so a dropped write is never read back, which a later barrier alone
  did not ensure. A sparse buffer's device address and storage descriptors carry the distance to its mirror in bits
  43 to 47, which every global access drops. vkd3d-proton 3.1 reports tiled resources tier 2 and feature level 12_0
  against the fork's build on an M4 Pro with macOS 27.0.1, outside a guest; from DXVK's code, Direct3D 11 gets tier 2
  and min/max filtering from the same features. Tier 3 and the third amendment's caps on 12_1 and the shader model
  stand. Shaders compile the checks only when a device enables a sparse residency feature, as vkd3d-proton and DXVK
  do; then a read with residency of a sparse image costs a second read, a store to a sparse storage image about half
  as much again, and other accesses a uniform branch.
- Point 2 is amended on 2026-11-15 for Windows: a Windows machine's 3D needs a Mac whose Metal aligns the rows of a
  linear B8G8R8A8, R8G8B8A8, R10G10B10A2 and R16G16B16A16 float texture to 16 bytes. The Windows 3D
  driver lays out its surfaces in rows aligned to 16 bytes, and KosmicKrisp reads a linear image with Metal's
  alignment in every process that opens one ([ADR-0166](0166-vulkan-through-venus-on-kosmickrisp.md)'s amendment of
  2026-11-14), so any other alignment, larger or smaller, would skew those rows. Every Mac measured so far gives 16.
  - `MetalLinearTextures` in OSMatesPlatform asks Metal. osmatesd reads it at its start into the engine's
    `EngineLimits`, and `ResourceLimits` carries the machine's engine's, as with nested virtualization
    ([ADR-0205](0205-nested-virtualization-at-el2.md) point 1). Virtualization.framework's limits never ask.
  - `vm set <machine> --3d` on another Mac refuses, with the reason: "This Mac's GPU aligns the rows of a linear
    R16G16B16A16 float texture to 64 bytes, and the Windows 3D driver aligns its surfaces' rows to 16, so every
    Direct3D process that opened one would read it skewed." `--no-3d` is always taken.
  - A machine that has the setting already, as every Windows machine has by default, keeps it. On such a Mac,
    `vm info` and `vm_info` say "3D acceleration: on, but the machine starts on the 2D GPU here." and the reason, in
    place of the line of the Windows amendment. They ask for the machine's `ResourceLimits` for that line; their JSON
    does not change.
  - At a start, the engine asks again through the `LinearTextureSupport` port, which the worker gives it, before the
    renderer starts, and runs a Windows machine on the 2D GPU, with the reason in the worker's log, where the
    alignment differs or no port was given. A Linux guest asks Venus for each image's layout and is never asked.
- Point 2's renderer is amended a sixth time on 2026-11-19, for Windows: the fork takes linear 2D
  images as color attachments and compiles `fcanonicalize`. The Windows 3D driver makes every shared texture of one
  level, layer and sample linear, as a host that shares Venus memory as host memory binds only linear images to it, and
  Direct3D renders to them, LogonUI's shared render targets among them. KosmicKrisp refused color attachment usage on
  any linear image, so DXVK could not make those textures and LogonUI crashed. Linear color formats now report color
  attachment, blit destination and, but for snorm, blending; input attachment and depth/stencil usage, and color
  attachment usage outside 2D, stay refused on linear images, as Metal has no array views of linear textures. dxil-spirv
  asks every DXBC shader to flush 32-bit denormals whether the device offers it or not, and the driver offers no
  denormal mode at all, so `fcanonicalize` reached the Metal compiler as an unknown op and every vkd3d-proton graphics
  pipeline from DXBC failed. The driver now flushes there with a select, to +0 for either sign on an M4 Pro, and
  `shaderDenormFlushToZeroFloat32` stays false. With both, in a Debug app whose KosmicKrisp was these commits, Windows'
  desktop runs on viogpu3d, LogonUI's shared textures render and Direct3D 12 graphics pipelines build.
- Point 7 is amended on 2026-11-20: a page of BAR 2's placement where no blob is mapped gets a scratch page when the
  guest faults on it. Windows with a test build of the 3D driver stopped on the engine three times out of three, at a
  restart or a shutdown: the driver had reset the device, so the host had unmapped every blob, and a process still
  wrote to one with an access whose syndrome has no ISV, which the engine refused with "The guest raised an exception
  OSMates does not handle". A real GPU's BAR is memory wherever its driver mapped nothing.
  - A stage 2 translation fault inside the placement, with or without ISV, maps one zeroed page of the VM's, read and
    write and never executable, at the faulting page, and the vCPU runs the instruction again with its PC where it was.
    One allocation of a page of the Mac's backs every scratch page of the region, so a guest gets at most the region's
    262,144 pages this way, or 1,048,576 on a VM of 4 KiB pages, all of them that one page of the Mac's memory.
  - A blob mapped over scratch pages takes their place. A BAR that moves takes them along. Decoding off, a
    conventional reset and the driver's reset of the device drop them, and the next fault maps one again. A fault that
    finds a blob or a scratch page there by the time it holds the region's lock runs the instruction again as it is.
  - Outside the placement, and on a blob Hypervisor.framework did not map where the BAR moved, a data abort keeps its
    handling: decoded with ISV, the machine stopped without.
  - The first scratch page of a run logs a notice with the vCPU, the address, read or write, the PC and the syndrome.
    The GPU's stop logs how many faults got one. Nothing is logged for each fault, as a guest can repeat them.
- Point 7 is amended again on 2026-11-20: while BAR 2 does not decode, a fault in its last place gets the scratch page
  too. With the first amendment, Windows with a test build of the 3D driver still stopped 2 of 5 shutdowns or restarts
  with "does not handle", 1 to 14 ms after a write that got a scratch page, once on that same page: BAR 2 had left that
  place in between, which dropped the scratch page, and a process still wrote there. No refused map was logged, so
  decoding went off or the BAR moved; the worker logged no decode change, as nothing logged one. On a PCI bus a write
  that no device decodes is dropped, and such a read returns all ones.
  - While the BAR does not decode, a stage 2 translation fault in its last place, on a blob's page or a hole, maps the
    region's one zeroed scratch page there, and the vCPU runs the instruction again. It is that page and not one of all
    ones: the guest's writes land on it, so no page keeps all ones, and the engine already reads 0 from a BAR that does
    not decode.
  - Those pages stay until the BAR decodes again, anywhere, even outside the window, which drops them first, so decoding
    again at the same place leaves blobs and holes as the first amendment does. They go, and stale accesses there get
    none until the BAR decodes again, at the device's reset, at a conventional reset, and before any BAR of any function
    decodes over that place. `PCIHost` hands every function the BARs about to decode before it routes any of them, on
    each configuration write, reset and restore, the only paths that place a BAR or turn its decoding on (the Command
    register, a BAR register, PMCSR, a root port's window). The high window holds nothing but BARs, so no other device's
    registers ever sit behind a scratch page.
  - A blob Hypervisor.framework did not map where the BAR moved, the only blob that did not follow the BAR, now gets a
    scratch page as a hole does. Such pages stay behind when the BAR moves, so that the blob can reach its next place.
  - Logging as in the first amendment: stale faults count with the scratch faults, the run's first gets the one notice,
    which then says BAR 2 no longer decodes there, and the GPU's stop line says how many came while it did not decode.
    A data abort the vCPU still stops the machine for inside BAR 2's place, its last one while it does not decode, or
    the one it moved from, first logs the region's state on one line: the place, whether the BAR decodes there and
    since when, the page's state (a blob's, a scratch page or a hole), and why the fault got no page (stale accesses
    withdrawn and by what, or Hypervisor.framework's refusal).
- Point 2 is amended by [ADR-0226](0226-displays-extend-one-desktop.md) (proposed, 2026-12-04): for a Linux guest the
  scanouts are 4 ports, each connected or not through `pmodes[i].enabled` with one display event for a change, each with
  its EDID serial and its own cursor.
- Points 1, 2 and 7 are amended on 2026-12-07: a Linux machine whose GPU has the region gets 4 KiB pages too, where
  only a Windows clone did, once it recorded a 3D driver without `BLOB_ALIGNMENT`, Debian 13's Linux 6.12 among them,
  which then gets Venus on the engine; a driver with it keeps the Mac's 16 KiB. Point 7 has the rule, the record and
  the measurements, and Alternatives the first rule of that day, 4 KiB pages for every such machine.
- Point 2's renderer is amended a seventh time on 2026-12-09, for Direct3D 12 and for DXVK, vkd3d-proton and Zink
  through Venus: KosmicKrisp gives the engines `DXVK`, `vkd3d` and `mesa zink` custom border colours without a
  format, border colour swizzle and, below Apple11 GPUs, the image view min LOD, which it emulates in the shader and
  keeps from other applications, through drirc entries as Honeykrisp's; and it has
  `VK_EXT_dynamic_rendering_unused_attachments` for every application. Upstream hid the first three behind
  `MESA_KK_EXPERIMENTAL` for the cost of the emulation, not for results the conformance tests found wrong, but depth
  comparisons kept Metal's clamp-to-1 border: a compare sampler with an opaque black border compared against 1. They
  now take Metal's own border for opaque black and for custom depths of 0 and 1, and compare other custom depths in
  the shader. Metal wants a render pipeline's color formats to be the pass's and loses an attachment the pipeline has
  no format for, so a pass whose color attachments differ from the bound pipeline's draws with a variant of its render
  pipeline, made on the first such draw, that writes none of the attachments the pipeline lacks. A guest sees all
  four through Venus, whose renderer lists them and gives the Mac's instance the guest's engine name.
  `ThirdParty/mesa/README.md` has the conformance runs.
- Point 8 is amended by [ADR-0248](0248-windows-3d-saves-memory-with-the-gpu-stopped.md) (2026-12-09) for Windows:
  no reset on restore. The guest's agent stops the GPU before a save of memory, the device saves only once its
  renderer holds no context of the guest's, without the renderer's objects, and a restore builds the GPU the save
  had. Linux keeps point 8.
- Point 4 is amended by [ADR-0252](0252-120-hz-for-each-guest-display-driver.md) (2026-12-14): a Linux display
  gets 120 Hz in a DisplayID 1.3 extension past a detailed timing, and a Windows display whose driver took VIRGL one
  rate for every mode in a DisplayID 2.0 extension, 120 Hz where a Mac screen has it; viogpudo gets the 2D GPU's EDID.
- Point 3 is amended on 2026-12-14 for the engine and for Linux machines on Virtualization.framework, which share the
  renderer and its thread: fences wake the thread. The worker starts virglrenderer with `VIRGL_RENDERER_THREAD_SYNC`, so
  the eventfd emulation's pipes tell of fences: vrend's sync thread makes vrend's readable as each of its fences
  signals, and the render server makes a server context's readable as it writes the context's rings. The thread watches
  vrend's pipe and each server context's and polls when one turns readable; the millisecond poll stays for fences no
  pipe tells of. It stops watching a context's pipe before the renderer closes it, and vrend's before a reset, which
  keeps that pipe unless the sync thread the fork's `be766c1c` starts again fails to start, when it closes it and opens
  none; after the reset the thread watches whatever pipe vrend has. Under thread sync vrend's fences are
  `EGL_KHR_fence_sync` ones, even while the sync thread is down, and the thread waits on them in `eglClientWaitSyncKHR`,
  which ANGLE runs under no context lock (the fork's `b66d2e90` and `9744cadf`): ANGLE holds its share group's lock
  across a whole `glClientWaitSync`, and every GL call takes it, so a wait there held each GL call of the renderer's
  thread until the GPU finished its last work. With the fork's `5e14bf3e`, the sync thread gives up the fence it waits
  on within a second of being told to stop, and the reset or the renderer's end frees it. A fence the GPU never reaches
  then holds up a reset or stop only as long as ANGLE's own calls wait for its Metal queue, until Metal gives up on the
  command buffer. Each poll without the sync thread also makes vrend's own context current, which hid that vrend, as it
  made a context, kept the last one on record as the current one. Without the poll a guest program that opens a context
  and never draws in it, as GTK 4 with Cairo, took the X server's drawing into that context and the display stayed at
  its last frame; the fork's `b2021c56` records the new context. A capability set is filled in vrend's own context for
  the same reason (`3449364c`). A context that goes takes only its own fences from the sync thread (`d2b45350`), and the
  device answers every fence the guest numbered: one the renderer refuses, or on a ring whose context is gone, goes with
  the fence before it on its timeline. The guest's kernel waits for each without a limit, so one that never came held
  its display for good. A context's process holds the write end of its pipe and can make it readable as often as it
  likes, which costs the worker a poll for each wake, merged while the thread is busy, and retires no fence the shared
  memory doesn't already mark ([threat model](../threat-model.md)). On a Windows guest's Direct3D 12, a list and a fence
  went from 1.45 ms to 0.16 ms a round trip, and the kernel driver's presents, which wait for a vrend copy each, about
  three times as many a second. On a Debian 13 guest, glmark2's score went from about 1040 with the poll alone to 5084
  to 5867; with the sync thread waiting in `glClientWaitSync` it was 2400 and 2565, and scenes heavy on the GPU fell
  below the poll's, terrain 1002 to 319.
- Point 11 is amended on 2026-12-15: a blob of shared memory whose plane Metal takes in place is typed as a view of
  its memory in every run, not only with shared images (the fork's `29a5c333` and `07caed3a`). Without it the signed
  package's kernel driver lost its VIRGL context, `virgl-shadow-win32`, at the first present of each windowed
  Direct3D 9 device and `DISCARD` or `SEQUENTIAL` swap chain, whose windows stayed black while their programs ran at
  full rate; flip-model swap chains and exclusive full screen, which DWM draws, showed. Point 11 now says so.
  `VirglRendererTests.copiesBetweenVenusMemoryAndTexturesAsAKernelDriverPresents` runs with and without shared images:
  the copies both ways and on the display, a draw that samples the blob after the processor rewrote it, the copy of a
  plane Metal cannot take, and no plane in the layout query's answer for the typed blob.
- The Windows amendment's Direct3D 12 is amended on 2026-12-15: DXMT reports shader model 6.2, not 6.0 (the fork's
  `6d998c9` to `71adb00`). Windows' runtime refuses a pipeline whose program's shader model is above the device's, and
  Godot 4.8 builds every program for 6.2, so its Direct3D 12 renderer made no pipeline, with `E_INVALIDARG`, and drew a
  black window. The converter takes 6.2's raw buffer operations and buffer atomics inside the view, as the 32-bit buffer
  path: a load past a table view's end gives 0 and a store or atomic past it changes nothing, and the device makes each
  view within its buffer, so a view's end is never past the buffer's. A UAV's counter is taken only inside a buffer, on
  Direct3D 12's counter alignment, and left out otherwise, which gives the count 0. A table CBV's reads stop at its
  size, past which they give 0, as games that bind a constant buffer smaller than the shader declares expect. Root
  descriptors have no length and stay unchecked, as Direct3D 12 leaves them, as do Direct3D 11 constant buffers, and no
  CBV's address is checked against a buffer, as it is the guest's own GPU virtual address. Every `dx.op` call is checked
  against DXC's declaration of its operation, operand count and types, before the converter reads it, and LLVM's
  verifier checks the converted program before DXMT links its own code into it and before the optimizer; a program that
  fails either is refused. 6.1's SV_ViewID reads 0, as no pipeline has view instancing. 16-bit shader operations stay
  unclaimed, so the runtime refuses programs that use them, and the converter refuses SV_Barycentrics and
  GetAttributeAtVertex, which are unclaimed too. A program may ask for 32-bit denormals flushed or kept, which 6.2 has
  no capability bit for: each runs with the GPU's own handling, as Metal may flush denormals and has no control for it,
  and a kept one is logged once; this Mac's GPU flushes them. `03c55f6` also gives a pixel shader input with no
  interpolation mode Direct3D's default: Windows' DXBC converter leaves one so where a program declares an input it
  never reads, as D3D9On12's untextured draws with texture coordinates do, and the converter refused the pipeline, so
  those draws were dropped. DXMT's `tests/native` cover each case, and
  `RenderServerTests.dxmtMakesADirect3D12DeviceForTheRenderer` reads the shader model and the 16-bit claim from the
  built library.
- The Windows amendment's Direct3D 12 is amended on 2026-12-15 for wave operations and gathers (the fork's `265923e` to
  `96409b7`). DXMT reports shader model 6.0's wave operations with 32 lanes, the width of an Apple GPU's SIMD-group, and
  the converter translates them to Metal's SIMD-group functions; on another width it reports none and makes no pipeline
  of a program that needs them. Windows' runtime refuses such a program on a device without them, as it did 12 pipelines
  of Godot 4.8's Truck Town. A pixel shader's wave operations leave helper lanes out, as Direct3D does, and a lane index
  past the wave wraps. A gather's offset that the program leaves undef is 0: Metal's compiler service crashed on it and
  the pipeline failed, as for Godot's ambient occlusion, reflection and upscaling programs, whose compiler writes undef
  where DXC writes 0. In a Windows 11 guest every pipeline of Truck Town now builds; the game still draws nothing on
  Direct3D 12, from a cause not found yet. DXMT's `tests/native` cover both changes, and
  `RenderServerTests.dxmtMakesADirect3D12DeviceForTheRenderer` reads the wave claim and lane counts.
- The Windows amendment's place of DXMT is amended by [ADR-0254](0254-app-sandbox-for-the-render-server.md) on
  2026-12-16: every build embeds it in the render server's own bundle, `Contents/Helpers/RenderServer.app`, whose
  programs run in App Sandbox, and DXMT's shared textures lie in memory the worker makes.
- The Windows amendment's Direct3D is amended on 2026-12-16: the host checks what a guest passes before it uses it, and
  a context's rings, which decode at once, no longer race in DXMT (the DXMT fork's `6b1af72` to `beacd87`, the
  virglrenderer fork's `1b53dfee` to `04e60e56`). The decoder stays as its authors generated it; the checks sit around
  it and in DXMT, as the decoder knows a call's shape and not its objects.
  - A Direct3D 12 CPU descriptor handle is the slot of a live heap in the device's table, its generation, an index and
    the heap's type, not an address. A handle that names no live heap, another type or an index past the heap is
    refused, logged and counted by reason. A 32-bit guest driver that failed to translate a handle had crashed a
    Spelunky start in `CopyDescriptors` about once in six.
  - One lock for each command list, allocator and Direct3D 11 context, taken in address order, rather than one for the
    device: the rings of a context wait for each other only on the same object. A Direct3D 11 draw costs 41 ns, 12 ns
    more than without the checks, on an M4 Pro.
  - A call past a limit is refused or left out, not clamped, and the context goes on, as Windows' runtime does with a
    wrong call. An allocator holds 256 MB of commands and arguments between resets, where Windows has no fixed limit;
    past it `Close` gives `E_OUTOFMEMORY`.
  - `ExecuteIndirect` takes 131,072 commands at most in one call, well below what Metal's indirect command buffers hold.
  - DXMT's Direct3D 12 also gets what games use and it lacked: bundles, resolves of regions, copies between formats of
    one texel size, an answer for every feature query, and buffers placed over each other.
  - DXMT's `tests/native` and the fork's neptune suites cover each case.
- Point 11 is amended by [ADR-0270](0270-standard-checks-in-place-of-home-made-ones.md) on 2026-12-23: `release.sh`
  alone checks for the switch and for `ownGraphicsDriver`, in the built app.
