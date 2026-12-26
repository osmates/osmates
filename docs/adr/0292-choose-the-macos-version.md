---
status: accepted
date: 2026-12-27
---

# ADR-0292: A new macOS machine installs a release the person chooses, from a list OSMates ships

## Context

A new macOS machine got Apple's newest macOS for this Mac, or an IPSW file the person found
([ADR-0017](0017-macos-machines.md), [ADR-0068](0068-restore-image-lookup-process.md)). A person who tests on an older
macOS had to look for its file.

`VZMacOSRestoreImage.latestSupported` gives one image. Checked on 2026-12-27, no source Apple documents gives the
addresses of older ones:

- Apple's IPSW feed holds the newest build only.
- Apple's software lookup service for device management names versions and builds, without addresses, and drops a
  version some months after its release.
- The files of older releases stay on Apple's server, `updates.cdn-apple.com`, at addresses with no pattern.

## Decision

1. **The list ships with the app.** `MacOSRelease.catalog` holds the version, build and Apple's own https address of
   the official releases of the current macOS and the previous one, the policy of
   [ADR-0221](0221-current-and-previous-macos.md). It holds no beta. When a new macOS becomes the current one, the
   oldest of the two leaves the list. An IPSW file installs any other version, as before.
2. **The newest stays the default**, and still comes from Virtualization.framework, so a list that is behind never
   holds it back.
3. **What is offered.** A release this Mac installs (macOS 27 needs macOS 26.6), and none newer than Apple's newest for
   this Mac once Apple has answered. `osmatesd` checks both before the download.
4. **Virtualization decides.** After the download `osmatesd` loads the file with `VZMacOSRestoreImage`. An image this
   Mac can't run is refused with Virtualization's reason, one of another build than the list's is refused, and the
   image's own minimums replace the template's.
5. **The request** carries an optional version; without one it is the newest. A version and an IPSW file together are
   refused. An IPSW handed to an interrupted creation replaces the version, and a creation that has its image goes on
   after the list drops the release.
6. **A release older than macOS 27** takes no account or regional settings from OSMates. Setup Assistant asks, and the
   person installs the guest agent, as for an IPSW of it ([ADR-0080](0080-macos-creation-installs-guest-agent.md)). The
   agent and its capture tool are built for macOS 26.0, and CI starts both on macOS 26.
7. **One cache.** A release has the entry of its build, so the newest and the same release chosen share a download. The
   partial file of a release in the list stays when another one downloads.
8. **Surfaces.** A Version pop-up in New Machine, `--macos-version` of `osmates vm create`, whose values the shells
   complete, and `macos_version` of `vm_create`. An agent picks from the shipped list and gives no address, and the
   creation asks as it did. The version is a string in the API, not an enum, so a release can leave the list.
9. **Upkeep.** `scripts/check/macos-releases.py` reads the build manifest inside each file on Apple's server and
   compares version, build and virtual machine support, without a download. It is run by hand for a release
   ([Release OSMates](../development/releasing.md)).

## Consequences

- Apple documents neither these addresses nor how long they stay. One that goes away fails as a download, and the
  person can still use an IPSW file.
- The list ages with the app. A release Apple publishes between two versions of OSMates is missing from it, unless it
  is the newest.
- The addresses were found through a public community list. Each was then checked against Apple's file, and the app
  reads only its own list.
- Apple publishes no checksum for them. As for the newest image, trust is TLS to Apple's server, then Virtualization
  and Apple's signing at the installation.
- Apple can stop signing a release. Its installation then fails after a download of 18 to 27 GB. The same goes for
  what only Virtualization knows of the Mac's own software.

## Alternatives

- A third party's index, read when the form opens: someone outside Apple and OSMates would choose what a Mac installs.
- A list OSMates hosts: it would age less, but adds a service and an input to trust.
- `softwareupdate --list-full-installers`: installer apps, which Virtualization doesn't install from.
- The digest Apple's server sends in a header of its own: undocumented.
- Every macOS back to 12: outside what ADR-0221 supports.
