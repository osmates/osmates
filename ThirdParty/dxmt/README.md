# DXMT

Direct3D 11 and 12 on Metal: the library a Direct3D context's process of the render server opens to replay a Windows
guest's Direct3D calls, which virglrenderer's Direct3D renderer decodes ([virglrenderer](../virglrenderer/README.md)).
OSMates builds it from its fork, <https://github.com/osmates/dxmt>
([ADR-0183](../../docs/adr/0183-third-party-changes-in-forks.md)). `scripts/build/build-dxmt.sh` downloads GitHub's
archive of the commit `component.json` names and checks its SHA-256, puts the DirectX headers of the fork's
`include/native/directx` submodule and [directx-native](../directx-native/README.md) at the commit the fork's wrap file
names where Meson expects them, builds [LLVM](../llvm/README.md)'s libraries the shader converter links, and builds
`libdxmt-native.dylib` with Meson, Direct3D 12 included. The script signs it ad hoc into `libdxmt-native.xcframework`;
the render server's bundle in the worker carries it in `Contents/Frameworks`, signed as the libraries beside it are,
where the server's rpath finds it by name. It links nothing but macOS.

Every build carries DXMT's Direct3D 12, and every Windows machine with 3D reaches it, Direct3D 9, 8 and 7 and
DirectDraw included through Windows' D3D9On12 ([ADR-0193](../../docs/adr/0193-accelerated-gpu-on-the-engine.md)'s
Windows amendment). OpenGL reaches it only where someone installed Microsoft's Compatibility Pack in the guest, which
OSMates doesn't do ([ADR-0251](../../docs/adr/0251-windows-compatibility-pack-left-to-the-person.md)).

- Upstream: <https://github.com/3Shain/dxmt>, `main` at `f9bff574266e` (2026-12-14), after the v0.81 release. Upstream
  builds DXMT for Wine; its native build has no single library, no interface for an embedder such as the render server,
  and no Direct3D 12. Upstream's Direct3D 12 is in `main` but not released: the v0.81 notes call it a super alpha with
  no plan to ship it soon. As built here it reports feature level 11_1 at most, shader model 6.2 with wave operations
  of 32 lanes and without 16-bit shader operations, resource binding tier 2 and no tiled resources, and it takes DXBC
  and DXIL shaders, DXIL through airconv's DXIL converter. A Windows program gets the feature level of the guest's
  user-mode driver instead, 12_1.
- Fork: `main` mirrors upstream's `main`. `osmates` has `f9bff574266e` merged in, and adds, in this order, each commit
  signed. None is for upstream, whose contribution rules refuse code an agent wrote.
  - Another fork of DXMT's native build, taken under DXMT's license with their authors kept, rebased onto
    `ca4f7fb1865e`: `77ae344` builds every Direct3D module into one `libdxmt-native.dylib`, `58e1a7a` shared
    textures and events between processes, `950dc1d` skips draws with no pipeline, `e84be5a` retries a failed
    pipeline without integer attachment writes, `f0ff3c4` retains errors that cross into the Metal layer, `60f3268`
    typed shader outputs for integer render targets, `9ddd373` names shared memory for the App Sandbox, `752b66e` and
    `35dc2e0` build changes, `b41025c` and `2a591c0` the Metal language versions the shader converter targets,
    `fbf2ad1` headless Apple platforms, `8ac05ee` the native test suite, `71c1b9c` BC textures emulated where the GPU
    has none, `7f26d7b` version 2 of the shared texture handle, `2f86db4`, `25ecc5c` and `0e6ef65` the build's private
    Metal symbols and logic operations, `17b7a51` an occlusion query ending in a chunk without draws, `0849ab1` an
    embedder's shared memory behind a dynamic buffer's renames, `21e2119` UpdateSubresource into staging resources,
    `9ff84c1` the embedder interface, events and shared memory from directx-native, `d6f21c6` the x86-64 calling
    convention, `88b71d7` all 32 vertex buffer slots. Where upstream had changed the same code, a commit says how it
    was rebased in a bracketed line; one commit of the series, the R32Sint capabilities, upstream already has.
  - `60485b3` takes directx-native `942bd55dc51c`, the commit virglrenderer's Direct3D renderer compiles, so the
    renderer and DXMT share one interface.
  - `8624288` compiles Direct3D 12 against mingw-w64's `d3d12.h` and `d3d12sdklayers.h` at `57b59503`, unchanged in
    `include/native/mingw-w64`, which the native build searches before the 2022 headers of `include/native/directx`
    that lack the newer `ID3D12Device` revisions. The same commit has a struct-returning method take its return slot
    after `this`, as the Microsoft ABI and the renderer's C tables do, and makes the flag operators `constexpr`.
  - `7c26eac` builds Direct3D 12 into the one image: `DllMain` only on Windows, the Win32 shims the native build
    already has, file-local swapchain helpers whose names Direct3D 11 and DXGI also define, and `SetEvent` signalling
    the embedder's directx-native event.
  - `c93d9b7` exports `dxmt_open_existing_heap_from_fd`, directx-native's heap import, from an image built with
    Direct3D 12: it maps a window of the embedder's shared memory as an `ID3D12Heap` of type upload, readback or
    custom, and a buffer placed on it is a no-copy Metal buffer over those pages, which keep the mapping alive after
    the heap goes; a texture can't be placed on it.
  - `eec93ca` gives a freed staging buffer's Metal buffer to the next staging allocation of its length and options,
    four kept at most. Windows' Notepad makes a staging texture of its text box and frees it twice at each paint, and
    a fresh Metal buffer each time faulted its pages in on the GPU's copy into it and again on the CPU's read, which
    the render server's map makes. A reused buffer keeps its contents, as D3D11 leaves a staging resource's undefined
    without initial data, and never leaves the process, which runs one guest context.
  - `aa10401` reports the SIMD-group width Metal gives a compute pipeline, `threadExecutionWidth`, 32 on Apple GPUs,
    as `D3D12_FEATURE_D3D12_OPTIONS1`'s `WaveLaneCountMin` and `WaveLaneCountMax`, and 32 such waves as
    `TotalLaneCount`, vkd3d-proton's count when the GPU's core count is unknown; Metal makes none public. Windows'
    D3D12 runtime refuses a driver's device whose lane counts are below 4 or out of order, wave operations or not,
    so the zeros DXMT reported failed every Direct3D 12 device of a guest.
  - `bd25a1a` claims 16-bit shader operations only from shader model 6.2, which the runtime also checks: at 6.0 the
    claim failed the device too.
  - `5b1102a` takes empty stream output targets and predication turned off as the no-ops they are instead of
    aborting. The translation layers under D3D9On12 and D3D11On12 bind both after every list reset.
  - `d9fa19c` shares a texture committed on a shared heap through directx-native's descriptor, as a guest's
    swapchain buffer is: `CreateSharedHandle` describes its linear memory in Direct3D 11 terms, `OpenSharedHandle`
    opens it, and so does a Direct3D 11 device's `OpenSharedResource`, as the guest's compositor does.
  - `56a7c0c` sends the native log to the system log as well as to stderr or `DXMT_LOG_PATH`. The render server runs
    with stderr on `/dev/null`, so DXMT's errors show only in `log stream`, sender `libdxmt-native.dylib`.
  - `e2f5a1f` logs each pipeline state it refuses with its shader sizes, render targets, depth format and result,
    and `e4bd0eb` the header and parts of a shader container it refuses.
  - `befea98` builds a vertex shader's input layout without its input signature when no element reads one. Windows'
    runtime hands a guest's driver bare DXIL, which the driver wraps in a container with the DXIL part alone, so
    every such pipeline failed: the runtime's own at device creation, D3D9On12's and Vulkan's Dozen's.
  - `3cf9ffa` sends a process's first 200 log lines to the system log, and one more that says so; later lines go to
    stderr or `DXMT_LOG_PATH` alone. A guest can make DXMT log without end, as one that retries a pipeline DXMT
    refuses does through `e2f5a1f` and `e4bd0eb`, and the worker keeps 200 of virglrenderer's lines the same way.
    `RenderServerTests.dxmtSendsAProcesssFirstLinesToTheSystemLog` asks the library's Direct3D 12 for an unknown
    feature 250 times and reads the test process's own log.
  - `6d998c9` reports shader model 6.2, not 6.0. Windows' runtime refuses a pipeline whose program's shader model
    is above the device's, and programs built for 6.2 are common: every one of Godot 4.8's, so its Direct3D 12 renderer
    got no pipeline and drew nothing. The converter takes 6.2's raw buffer operations and 6.1's SV_ViewID, as 0, as no
    pipeline has view instancing. 16-bit shader operations stay unclaimed until the converter's 16-bit paths are
    tested, so Windows' runtime refuses programs that use them; SV_Barycentrics and GetAttributeAtVertex are unclaimed
    and the converter refuses them with a logged reason.
  - `03c55f6` gives a pixel shader input with no interpolation mode Direct3D's default, linear with perspective or
    constant for integers. Windows' DXBC converter leaves an input so where a program declares one it never reads, as
    D3D9On12's untextured draws with texture coordinates do, and the converter refused those pipelines, so the draws
    were dropped.
  - `ae21be8` keeps 6.2's raw buffer operations, which every byte address and structured buffer access of a 6.2
    program is, and buffer atomics inside the view, as the 32-bit buffer path does: the byte offset in 64 bits, a
    32-bit word index checked against the view's length, loads past the end give 0, stores and atomics past it change
    nothing, and elements of other widths are refused. Root descriptors have no length and stay unchecked, as Direct3D
    12 leaves them. It also runs a program that asks to keep 32-bit denormals as any other, logging it once: 6.2 has
    no capability bit for the mode, and Metal may flush denormals, with no control for it. `46b68fa` checks operand
    counts in the resource scan too, records raw buffer loads and stores among a program's resource reads and writes,
    and names SV_Barycentrics' refusal.
  - `427fe00` checks every `dx.op` call against DXC's declaration of its operation before the converter reads an
    operand: the operand count and each operand's type, the overload among those DXC allows, in the resource scan,
    the handle resolver and the emitter alike, with an operation DXC's table lacks or the converter does not take
    refused. The table, `src/airconv/nt/dxil_signatures.hpp`, is generated from DXC v1.10.2611's
    `DxilOperations.cpp` by `gen_dxil_signatures.py`. Every compile path then runs LLVM's verifier on the AIR before
    the optimizer and refuses a program it fails. A guest's own declarations could have the converter read past a
    call's operands, or build invalid IR that reached the optimizer and Metal: a float index and a byte-wide constant
    buffer load made pipelines before. It also makes buffer views within their buffer when they are created, in 64
    bits: a view running past the end stops there, unless what is left from its start is over 4 GiB, more than a
    32-bit length holds, and a view like that, or one starting past the end or past what a 32-bit offset holds, is a
    null descriptor. Before, a first element past 32 bits of bytes wrapped to the buffer's start, and a view longer
    than its buffer reached the memory placed after it.
  - `0042151` takes a UAV's counter only from a buffer, at an offset on `D3D12_UAV_COUNTER_PLACEMENT_ALIGNMENT` with 4
    bytes of the buffer after it, kept in 64 bits to the descriptor; any other counter is left out, as a view without
    one. Before, a texture passed as the counter was read as a buffer, an offset off the alignment counted there, and
    one within 4 bytes of 2^64 wrapped past the bounds check and, cut to 32 bits, put the counter nearly 4 GiB past its
    buffer's start. It first bounded a table CBV's reads by its size, with a 64-bit compare and a select on the pointer.
    Each compile path now runs the verifier on the converted program before DXMT links its own msad, sample position and
    tessellation code into it.
  - `71adb00` gives a counter left out, or a view without one, the count 0 without an atomic, in DXIL and DXBC alike;
    before, the atomic went to address 0, which Apple's GPUs read as a page of zeros and other GPUs may fault on. A
    table CBV's descriptor now carries its whole 16-byte rows, set when the view is made, and each read compares its row
    to them in 32 bits, loads at row 0 when past them and gives 0, through both DXIL loads and the DXBC path; games bind
    constant buffers smaller than the shader declares and read 0 past them. A root CBV and a Direct3D 11 constant buffer
    have no size here and are not bounded, and no CBV's address is checked against a buffer, as it is the guest's own
    GPU virtual address. On a compute program of 256 reads at constant rows it runs within 1.5% of `427fe00` and makes
    its pipeline in 105 ms against 70, and with dynamic rows it runs 6% faster; `0042151`'s bound cost 8% and 18%, and
    150 ms. `AIRCONV_VERSION` is 34, so the shader cache, whose version it is, drops what earlier converters made.
  - `265923e` translates every wave and quad operation of shader model 6.0 to Metal's SIMD-group and quad-group
    functions, for integers of 16, 32 and 64 bits, floats and bools, and reports `WaveOps` where the SIMD-group is 32
    lanes wide. Windows' runtime refused the programs that use them, 12 of the pipelines of Godot 4.8's Truck Town among
    them. In a pixel shader the wave operations leave helper lanes out, as Direct3D does and Metal's functions do not,
    and quad operations keep them. A Metal vertex function can't read its lane, so there the lane comes from a ballot
    and a prefix count. Doubles, which the device does not offer, are refused. `a1579bc` wraps a lane index past the
    wave or the quad, for which Metal reads another lane or gives 0, and keeps the load that holds a loop's break block
    inside its loop, without which a wave operation there counted every lane and not the lanes of its pass. `7a888fb`
    makes no pipeline of a program that needs wave operations on a SIMD-group of another width, where the device does
    not offer them, as Windows' runtime does.
  - `417828e` and `567494c` give 0 for each part of a gather's offset that is undef once the program is optimized.
    Metal's compiler service crashed on such a gather and the pipeline failed. DXC writes 0 for an offset a gather
    leaves out, but Mesa's compiler, which makes Godot's DXIL, writes undef, so Godot 4.8's ambient occlusion,
    reflection and upscaling programs made no pipeline. Gather's channel must be an immediate from 0 to 3, which
    `96409b7` asks of Gather alone, as GatherCmp reads none.
  - `6b1af72` to `beacd87` check what a guest passes before DXMT uses it, make DXMT safe from a context's rings, which
    call it at once, and fill in calls of Direct3D 12 it lacked. One commit a subject, each with its test in
    `tests/native`; by area:
    - Descriptors: a CPU descriptor handle is the slot of a live heap in the device's table, that heap's generation, an
      index and the heap's type, looked up under a lock at each use. Slot 0 stays empty, so a 32-bit value a guest's
      driver failed to translate names no heap. A refused handle changes nothing, is counted by reason and is logged,
      the first 32 and every 4096th after.
    - Views: a texture or buffer view Metal can't make is a null descriptor in Direct3D 12 and an error in Direct3D 11,
      and a clear's rects are clipped to the view; a count of no rects clears it whole.
    - Copies and updates: ranges, boxes, pitches and block edges are held to the resource in 64 bits, and a texture
      copy goes between formats Direct3D lets it: of one family in Direct3D 11, of one texel size in Direct3D 12, and
      of one sample count. R8G8_B8G8 and G8R8_G8B8 take Direct3D's two bytes a texel.
    - Pipelines, states and signatures: enums, counts, formats, slots, strides, blob offsets and an argument's place in
      a root signature are held to Direct3D's limits and DXMT's tables.
    - Lists and allocators: a list holds its resources and heaps until its allocator is reset, records only while it is
      open for that allocator, and a bundle replays on the list that executes it. An allocator takes more argument
      buffers as it needs them and holds 256 MB between resets; past that `Close` gives `E_OUTOFMEMORY`.
    - Draws: an indexed draw without an index buffer, a tessellation draw of less than a patch and a draw without a
      root signature draw nothing. `ExecuteIndirect` puts a vertex buffer view in its slot's entry, reads indices in
      their view's format, and takes 131,072 commands a call at most.
    - Memory: an allocation Metal refuses is `E_OUTOFMEMORY`, and an address is found in any of the buffers placed over
      each other. `4c3f8b6` takes the memory of shared textures from the embedder (`dxmt_set_shared_memory`), as App
      Sandbox refuses `shm_open`.
    - Threads: the queue, fences, private data, resource views and a shader's variants are locked or published whole, a
      Direct3D 11 context's lock is always taken, `ID3D11Multithread::Enter` sleeps rather than spins, and a device
      lasts while a child of it is referenced and ends after its work.
    - Calls DXMT has nothing for are left out and counted in `dxmt_unsupported_calls`, where they ended the process,
      and `CheckFeatureSupport` answers every feature `d3d12.h` names.
    - The converter: DXBC is read inside its chunk, with its registers, operands, counts and control flow checked, and
      held to Direct3D 11's limits and to 65,536 instructions; a refused program's log line says why. DXIL is read as
      bitcode alone, for callers that ask for it, passes LLVM's verifier first, and is held to the types, metadata and
      stage limits it has. Signature elements load and store the columns they declare, and 16-bit values, discards and
      divisions by 0 follow Direct3D.
  - `9528721` and `0357d19` are upstream's [pull request 251](https://github.com/3Shain/dxmt/pull/251), its author
    kept, not merged there yet: an event query is done no sooner than the timestamps ended before it, as Windows orders
    them, and stream output queries have an answer. Unreal Engine 5's Direct3D 11 stops at its start when they aren't
    ([issue 230](https://github.com/3Shain/dxmt/issues/230)). `b5b38cb` turns that order on in the native build.
  - `34a85c6` claims blending only for the formats Metal blends, so not for integer ones. `0a8ee09` gives Direct3D 12
    the logic operations Direct3D 11 has, on the same Metal calls, for integer targets. D3D11On12, which Unity's
    Direct3D 12 and Direct2D over Direct3D 12 use, needs them: Windows' Direct3D 11 runtime refuses a device over a
    driver of feature level 11_1 without them.
  - `8e4d464` puts the updates of a Direct3D 11 buffer of default usage in one page of memory. Each update made a Metal
    buffer before, and encoding slows with their number: 24,000 draws with an update each took 109 ms on an M4 Pro, and
    take 15.
  - `e75f0b7` to `5acf0da` check a staging texture's subresource and a structured buffer's stride, and keep a swap
    chain's back buffer until the new one is made. `82c8f74` to `87e1595` go over a DXIL program's bitcode before LLVM
    reads it, and refuse what Microsoft's compiler doesn't write.
  - `e5ad03e` gives Direct3D 11 unordered access and render target views of a 3D texture that start at any depth slice.
    Metal can't make such a view, so the shader gets the first slice and count beside the view
    ([issue 246](https://github.com/3Shain/dxmt/issues/246)). `4e9875f` adds NV12 textures to Direct3D 11, as two
    planes, for video through Media Foundation ([issue 229](https://github.com/3Shain/dxmt/issues/229)).

  The series' own tests are in `tests/native`, offscreen suites that run on the Mac, here on an empty shader cache: on
  `4e9875f` the Direct3D 11 suite's 21592 checks and the Direct3D 12 suite's 3631 pass. Their README in the fork says
  what each covers. All 159 compute and 148 graphics programs of Godot 4.8's Truck Town make a pipeline on `96409b7`;
  on `71adb00`, 13 of the compute ones crashed Metal's compiler when compiled fresh.
- What the library does without a guest: `RenderServerTests` checks that the built library answers the interface
  version virglrenderer's Direct3D renderer checks and makes a Direct3D 11 device on the Mac's GPU, and that its
  Direct3D 12 makes a device whose wave lane counts Windows' runtime accepts, serializes a root signature through its
  own calling convention and imports a heap whose placed buffer reads and writes the same pages as the memory it came
  from.
  `VirglRendererTests.offersDXMTsDirect3D12` checks that the capability set offers Direct3D 12 and DXIL with this
  library, 0xF7, where a library without `D3D12CreateDevice` gives 0xB6. `D3D11On12CreateDevice` answers `E_NOTIMPL`,
  as upstream's does.
- License: `LICENSE` and `COPYING.LIB`, the commit's own, unchanged: LGPL-2.1-or-later. `LICENSE.OLD`, unchanged, is
  the MIT license of DXMT's releases before it. `LICENSE-dxvk` is `src/util/dxvk.LICENSE`, unchanged, Zlib, for the
  files based on DXVK. Two parts came from other projects under MIT with only a line naming the license in their
  files: `LICENSE-dxbc-spirv` is dxbc-spirv's `LICENSE` at `4d57904509a0`, for `src/util/util_md5` and
  `util_svector`, and `LICENSE-DXBCParser` Microsoft's D3D12TranslationLayer's `LICENSE` at `81f92db74cfc`, for
  `libs/DXBCParser`. `LICENSE-bcdec` is lines 1434 to 1489 of `src/util/bcdec/bcdec.h`, unchanged, MIT or the
  Unlicense. The Direct3D 12 headers in `include/native/mingw-w64` are generated from Wine's IDL under the
  LGPL-2.1-or-later, `COPYING.LIB`'s license. The library is a separate dynamic library that OSMates loads and never
  links, with its own install name, so it can be replaced by a build of the same source, GitHub's archive of the
  commit `component.json` names, which Help > Acknowledgments links
  ([License policy](../README.md#license-policy)). The fork keeps every commit a release built under a
  `pinned/<commit>` tag, so that link keeps working; the tag of `50db4cc` keeps 0.5.0's.

## Updating

To take a newer upstream, in a clone of the fork with upstream as the remote `upstream`:

```sh
git fetch --all
git push origin upstream/main:main
old=$(git rev-parse origin/osmates)
git tag -s "pinned/$old" "$old" -m "osmates before the rebase onto upstream"
git push origin "pinned/$old"
git switch -C osmates origin/osmates
git rebase upstream/main
git push --force-with-lease origin osmates
```

- `git rebase` drops a commit whose change upstream already has; drop one that upstream took in another form with
  `git rebase --skip`, and remove it above. Once upstream's native build compiles Direct3D 12 with its own headers,
  `8624288` and `7c26eac` may go.
- Build the library with `-Denable_d3d12=true` and `tests/native` as its README says and run the suite, then, in
  OSMates, set `version` to the new head, `source.url` to `https://github.com/osmates/dxmt/archive/<head>.tar.gz`,
  `source.sha256` to the archive's digest (`curl -fsSL <url> | shasum -a 256`) and `fork.upstream.commit` to
  upstream's commit. Set `DIRECTX_HEADERS_REVISION` and `DIRECTX_HEADERS_SHA256` in `scripts/build/build-dxmt.sh` to
  the commit the fork's `include/native/directx` submodule names and its archive's digest. Compare the notice files
  with the source, then run `make dxmt` and
  `swift test --filter "RenderServerTests|VirglRendererTests"`.
