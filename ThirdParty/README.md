# Third-party components

A component is code or data from another project that OSMates links, carries in the app, puts on a guest's disc or
into its firmware, or downloads to run a machine ([ADR-0087](../docs/adr/0087-open-source-notices-and-sbom.md)).
Test-only tools, the guest systems people install, the vendors' OpenPGP keys OSMates checks downloads with, and
toolchains that add nothing of their own to the output are not components; what a toolchain links in is.

Each component has a folder here:

- its license and notice files as upstream ships them, unchanged;
- `README.md`: where it comes from and how to update it;
- `component.json`: the one place for its facts, which the build reads into the app's SPDX document and
  Help > Acknowledgments.

## Two apps

The Mac app and the iPhone and iPad app link different sets, which `usage` tells apart. The Mac app's SBOM and Help >
Acknowledgments leave out what only has `linkedIntoMobileApp`. `scripts/build/copy-mobile-licenses.sh` copies the notices
of every component with that usage into the iPhone and iPad app, for its Licenses page.

## Forks

OSMates changes another project's code only in a fork in the `osmates` GitHub organization, never with patch files
([ADR-0261](../docs/adr/0261-fork-changes-stay-in-forks.md)):

- The fork's `main` mirrors upstream's default branch.
- Its `osmates` branch is upstream at one commit plus the commits OSMates carries. A change gets no branch of its own.
- OSMates' own changes stay in the fork. They are not sent upstream.
- Each is a small signed commit with its test in upstream's suite, so a rebase moves or drops it alone. Where that suite
  can't reach the code, the component's README names the test that does: Khronos' conformance run for Mesa, which keeps
  no tests of KosmicKrisp, and an OSMates host test for virglrenderer's `src/venus`.
- A request someone else has open upstream is taken with its commits as the request has them, rebased with their author
  kept, and dropped when it lands.
- Code taken from another fork comes in under its license, with its copyright lines.
- Upstream's `main` is taken regularly. `osmates` is rebased onto it, or merges it while a side branch builds on
  `osmates`, and drops each commit upstream took. The head it replaces keeps a tag, `pinned/<commit>`, so the archive
  releases built stays reachable.
- The build takes GitHub's archive of the head of `osmates`, by the commit and SHA-256 `component.json` names.
- The component's README lists each commit and the steps to rebase.

| Component | Fork | Branch | Upstream |
| --- | --- | --- | --- |
| [DXMT](dxmt/README.md) | <https://github.com/osmates/dxmt> | `osmates` | `main` of <https://github.com/3Shain/dxmt> |
| [gvisor-tap-vsock](gvisor-tap-vsock/README.md) | <https://github.com/osmates/gvisor-tap-vsock> | `osmates` | `main` of <https://github.com/containers/gvisor-tap-vsock> |
| [Mesa](mesa/README.md) | <https://github.com/osmates/mesa> | `osmates` | `main` of <https://gitlab.freedesktop.org/mesa/mesa> |
| [U-Boot](u-boot/README.md) | <https://github.com/osmates/u-boot> | `osmates` | `u-boot-mainline` of <https://android.googlesource.com/platform/external/u-boot> |
| [virglrenderer](virglrenderer/README.md) | <https://github.com/osmates/virglrenderer> | `osmates` | `main` of <https://gitlab.freedesktop.org/virgl/virglrenderer> |

## Licenses and notices

OSMates source uses the [MIT License](../LICENSE). The official app from osmates.com adds a private part under its
[license agreement](../docs/legal/eula.md), which leaves every component below under its own license.
Help > Acknowledgments in the app lists every component OSMates links, carries or downloads.
Each entry gives its license, use and notices, from the SPDX 2.3 document the build writes into the app.
Each release puts its SBOM, `OSMates-<version>.spdx.json`, beside its disk image and links it from the release notes.
See [ADR-0087](../docs/adr/0087-open-source-notices-and-sbom.md) for how these notices are collected.

The app carries these Windows guest components unchanged:

- virtio-win's drivers, under BSD 3-Clause, with three source files' BSD 3-Clause and BSD 2-Clause notices.
- The installer of WinFsp - Windows File System Proxy, Copyright (C) Bill Zissimopoulos,
  <https://github.com/winfsp/winfsp>, under GPLv3, handed on unmodified as an aggregate beside OSMates.
  Each release that carries WinFsp puts `winfsp-2.2-source.tar.gz`, an archive of tag `v2.2`, beside the disk image.
- The Microsoft-signed Windows 3D driver package [viogpu3d](viogpu3d/README.md), its release's zip, under BSD
  2-Clause, BSD 3-Clause, MIT and Apache 2.0, with Mesa's notices, which OSMates installs on a Windows machine's
  accelerated GPU.

The app also carries U-Boot, the firmware an Android machine starts from, under GPLv2 as a file of its own,
`AndroidFirmware/u-boot.bin`, with its license beside it. OSMates builds it from its fork and links it into nothing.
Each release puts the source it was built from, `u-boot-<commit>-source.tar.gz`, beside the disk image.

A machine made from a container image starts with [Linux](linux/README.md), under GPLv2 with its syscall note as a file
of its own, `ContainerMachines/Image`, with its license beside it. <https://github.com/osmates/linux> builds it from
kernel.org's release, unchanged. Each release puts its source, `linux-<version>-osmates-source.tar`, beside the disk
image.

The app updates itself with [Sparkle](https://github.com/sparkle-project/Sparkle).
Sparkle uses MIT and the other licenses in its `LICENSE`, including bsdiff's BSD license.
The command-line tool links Swift Argument Parser under Apache 2.0 with its Runtime Library Exception.
`osmates-remoted` links SwiftNIO and, for the remote API, Hummingbird, Swift OpenAPI Generator Runtime, Swift HTTP Types
and what they take in, under Apache 2.0, some with its Runtime Library Exception.
In the official app, `osmatesd` links Swift OpenAPI Generator Runtime, its URLSession transport and Swift HTTP Types too,
for its account client.
`osmatesd` and `osmates-remoted` link swift-certificates, SwiftASN1, Swift Crypto and the BoringSSL it builds, under
Apache 2.0.
The worker links libtpms and OpenSSL's libcrypto.
Its bundle carries DXMT, under LGPL-2.1-or-later, as a dynamic library apart that the render server loads, with
LLVM 15's libraries and directx-native's inside it. Its entry links its source, GitHub's archive of the pinned commit
of <https://github.com/osmates/dxmt>.
OSMates links musl's SHA-512-crypt, one file carried unchanged, for an installer's password hashes.

The guest agents link Rust's standard library and their crates, plus LLVM's compiler-rt and libunwind.
They also link musl on Linux and the mingw-w64 runtime on Windows.
The Linux agent carries `osmates-agent-pipewire`, which captures Wayland screens through PipeWire. It links glibc's
start files and compiles in the SPA headers' inline functions, both from Debian trixie's packages; the C library and
libpipewire it runs with are the guest's.
Windows machines boot EDK2 as Debian packages it in `qemu-efi-aarch64`, downloaded on first use.
Their Secure Boot keys and dbx come from Microsoft's `microsoft/secureboot_objects`.
Unicode CLDR's `windowsZones` maps your Mac's time zone to Windows' under Unicode License V3.

## component.json

| Field | What it holds |
| --- | --- |
| `name` | the name the window shows |
| `supplier` | SPDX's `Organization: <name>` or `Person: <name>`; for a fork, OSMates', `Organization: TablePro` |
| `version` | a version or a commit, `{"packageResolved": "<identity>"}` for a Swift package, or `{"toolchain": "rust"}`, `"rust-llvm"` or `"llvm-mingw-llvm"` for what the build reads from the pinned toolchains; absent when nobody pins one |
| `homepage` | the project's page |
| `source` | `url` and, for a file OSMates downloads or carries, its `sha256` |
| `packages` | for a component built from Debian packages, the others the build unpacks beside `source` to link against, each with its `url` and `sha256` |
| `sourceArchive` | `name`, `url`, `sha256` and `commit` of the source each release puts beside its disk image |
| `fork` | for a component built from its fork: the fork's `repository` and `branch`, and `upstream`, with its `supplier`, `repository`, `branch`, the `commit` the branch is on and its `purl` without a version; the SBOM names upstream's supplier as the originator and adds a package for upstream's commit, which the fork descends from |
| `files` | every file of the folder but `README.md` and `component.json`, with its SHA-256 |
| `carried` | what OSMates carries of the component in its own code, such as certificates, with their SHA-256 |
| `purl` | the package URL; the build adds the version unless it names one |
| `license` | an SPDX license expression; terms outside SPDX's list are one `LicenseRef-`, whose text is the notices |
| `licenseComments` | why the expression is what it is, when that is not plain |
| `copyright` | the copyright notice |
| `notices` | the files the window shows, in order, or `{"toolchain": "rust"}` for Rust's `COPYRIGHT-library` |
| `usage` | `linkedIntoOSMates`, `loadedByOSMates`, `inOSMates`, `onAnswerDisc`, `downloadedOnFirstUse`, `linkedIntoMobileApp`, or `{"linkedIntoAgent": [<systems>]}` with a `version` of its own when the agents link it at another |
| `officialAppOnly` | `true` for what of the Mac app only the official app's private package links; the SBOM names it only in a build that carries the license agreement |
| `binaryTargets` | what it goes into: binary targets of `Packages/OSMatesKit/Package.swift`, or the frameworks and programs the app's bundles embed |
| `checkedWith` | the `rust` and `llvm-mingw` releases its facts were last checked with |

A script that downloads what the app links or carries reads the pin from the manifest, as `scripts/build/build-libtpms.sh`
reads OpenSSL's and libtpms', `scripts/build/build-guest-agent.sh` WinFsp's installer,
`scripts/build/build-pipewire-helper.sh` glibc's and PipeWire's packages and `scripts/build/build-u-boot.sh` U-Boot's
source. `ComponentManifestTests` fails
when a folder has no manifest, a notice or a listed file is missing or changed, a binary target, an xcframework or
program the Xcode project embeds or a `Package.resolved` pin has no component and isn't in the test's list of packages
that no program links, `build-libtpms.sh`, `build-virgl.sh` or
`build-guest-agent.sh` pins a version of its own, the Rust or llvm-mingw pin
moves before `checkedWith` does, the agent's `Cargo.lock` gains a crate that compiles C, a folder carries
patches, or a fork's source is not GitHub's archive of its commit. `WindowsDriverTests` and
`SecureBootCertificateTests` compare the code's digests with `virtio-win`'s, `winfsp`'s and `secureboot_objects`', and
`FirmwarePackageTests` EDK2's Debian suite and package with `edk2`'s.

## License policy

The build fails, in CI too, when code linked into anything OSMates ships is under anything but:

- MIT, Apache-2.0, BSD-2-Clause, BSD-3-Clause, BSD-2-Clause-Patent, ISC, Zlib, Unicode-3.0, NCSA or BSL-1.0;
- Apache-2.0 WITH LLVM-exception or Apache-2.0 WITH Swift-exception;
- `LicenseRef-libtpms-TCG`, `LicenseRef-mingw-w64-runtime` or `LicenseRef-Unicode-ConvertUTF`;
- LGPL-2.1-or-later WITH GCC-exception-2.0 or GCC-exception-2.0-note, under which glibc's start files may be linked
  without restriction;
- GPL-3.0-or-later WITH Bison-exception-2.2, under which the parser Bison generates may ship under any terms, as
  Mesa's SPIR-V parser does in KosmicKrisp.

OR passes when one side does, AND when both do. A crate of the agent comes in through `Cargo.lock`, so a new dependency
needs no manifest here, only an allowed license and a license file in its package.

Two copyleft licenses pass only for what OSMates keeps apart from its own code:

- `LGPL-2.1-or-later` is allowed only for a dynamic library OSMates loads at run time and links into nothing of its
  own, in Debug and official Release builds alike, with its license notice and its source: the pinned commit of its
  fork in the `osmates` organization, which its `component.json` and Help > Acknowledgments link. That library is
  DXMT, which the render server's Direct3D contexts open by name. It keeps its own install name and interface, so a
  build of the same source can replace it in the `Contents/Frameworks` of the render server's bundle,
  `RenderServer.app` in the worker's `Contents/Helpers`; a replacement then needs that bundle and the worker signed
  again, as the render server's library validation takes only libraries signed with the bundle's team.
  `ComponentManifestTests` checks that every LGPL component is loaded alone and built from its fork's commit.
- `GPL-3.0-only` and `GPL-2.0-only` are allowed only for a component OSMates carries as a file apart, linked into
  nothing, whose source each release puts beside its disk image: WinFsp's installer, unmodified, and U-Boot, built from
  its fork's commit. `ComponentManifestTests` checks that every GPL component names its
  `sourceArchive`. WinFsp's own exception for free and open source software doesn't cover an app with a proprietary
  part, so the official app doesn't rely on it.

What OSMates downloads on first use, EDK2, is not checked. The mingw-w64 runtime's headers and IDLs taken from Wine are
LGPL-2.1-or-later; none reaches the agent, which compiles no C and imports Windows through `windows-link`'s
`raw-dylib`, so no library built from an IDL is linked. Identifiers match in any case, as SPDX 2.3 annex D.2 says; the
document spells a term the policy names as the policy does.
