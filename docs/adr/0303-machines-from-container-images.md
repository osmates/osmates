---
status: proposed
date: 2027-01-02
---

# ADR-0303: A container image becomes a template that boots OSMates' kernel on the image's files

- Builds on [ADR-0033](0033-clones-and-runs.md) for clones and runs,
  [ADR-0082](0082-workspaces-and-shares-on-virtualization.md) for the agent sandbox preset,
  [ADR-0086](0086-worker-enforces-network-egress-policy.md) for the filter,
  [ADR-0162](0162-template-for-agents.md) for templates that a first boot makes and
  [ADR-0186](0186-templates-through-oci-registries.md) for the registry client.

## Context

- People and agents name an environment by its container image, such as `python:3.12-slim`. Today they clone a machine
  and install the same things in it, or run Docker in a machine.
- A container image is a list of file system layers and a config with the environment, user, folder and command. It has
  no kernel, no init and often no shell tools.
- A sandbox made from one must keep what a sandbox is now: a virtual machine of its own, the egress filter from the
  first frame, credentials that stay on the Mac, recording, and the same questions to the person.
- Apple's [containerization](https://github.com/apple/containerization) (Apache-2.0) has both halves: Swift code that
  writes layers into an ext4 image on the Mac, and `LinuxContainer`, which owns a virtual machine, boots Apple's
  `vminitd` in it and speaks gRPC to it. Version 0.61.0's `ContainerizationEXT4` links libarchive and, through
  `ContainerizationExtras`, SwiftNIO and BoringSSL.
- Measured on 2027-01-02 with `python:3.12-slim` in the cache: an OSMates machine with the image's ext4 as its disk, a
  kernel with its drivers built in, and an initramfs with an init and `osmates-agent` answered its first command a
  median 1.54 s after `vm start`, through osmatesd and the worker. The template for agents takes 4.77 s. The filter let
  the kernel's DHCP through and refused everything off the list, with no change to either.

## Decision

1. **A machine like the others.** A container machine is a Linux machine on Virtualization.framework, with
   `BootMethod.container` and no display. Its worker, guest agent, filter, credentials, snapshots and stop are those
   of every Linux machine. What its guest lacks, a capability says.
2. **Its template.** osmatesd resolves the reference to its arm64 manifest and downloads config and layers with the
   registry client, each checked against its digest. A machine then unpacks them itself: a worker without a window
   starts it once with an empty ext4 disk, the layers in a read-only share and no network. `osmates-agent init` writes
   the layers to the disk in order, checks each against the config's `diff_ids`, and turns the machine off, as
   ADR-0162's seal does. The result is a template of the library, named by its reference and digest, and the layers are
   deleted. A sandbox is its clone, and never a clone of a template another registry names as the image's. So nothing
   on the Mac reads what is inside a layer, and Linux itself makes the owners, links and attributes the image asks for.
3. **The kernel.** One kernel for all of them: kernel.org's long-term release with its drivers built in and no
   modules, which <https://github.com/osmates/linux> builds on GitHub with the empty disk beside it. Each release there
   has the source, the configuration and a build attestation. The app carries the two files as it carries U-Boot, pinned
   by SHA-256 and with the license beside them.
4. **The init.** `osmates-agent init` is `/init` of an initramfs the app's build makes with the agent alone in it. It
   mounts the disk and the kernel's file systems, enters the disk, takes and renews the machine's address by DHCP, which
   the kernel's own `ip=dhcp` never renews, starts the agent from a tmpfs once it has the address or after two seconds,
   and reaps what is orphaned. So the
   image's files stay as pulled, and an update of OSMates updates the agent of every container machine at its next
   start.
5. **The image's config.** Its environment, user and folder are the defaults of a program run without its own, and a
   workspace goes into that folder as that user. The folder is made where no layer has it. Its entrypoint and command
   start nothing by themselves: a sandbox waits for work. The disk has no partition, so the agent has the kernel grow
   its file system, without a tool of the image's.
6. **Names.** `osmates run --image <reference> -- <program>` and `vm_run` with `image` run in a throwaway one.
   `osmates vm clone <name> --image <reference> --preset agent-sandbox` and `vm_clone` make one that stays until it is
   stopped. A reference without a registry is Docker Hub's, as Docker reads it.
7. **Private images.** The command sends the login Docker keeps for the registry, as `osmates template pull` does, and
   only while the library has no template of the image. osmatesd holds it for the job that makes the template; the
   creation's record, which is a file, never has it.
8. **Agents.** Pulling an image is a download the person allows as they allow a new machine, without a login, so an
   agent pulls public images only. It may run a private image once the person's own command made its template. What an
   agent makes from an image is an agent sandbox, whose network is never wider than the preset's, also while the image
   has no template.

## Consequences

- Each sandbox has its own kernel, so what escapes a container is still inside a virtual machine.
- Programs that need systemd, a kernel module or Docker in the guest need an ordinary machine.
- OSMates builds and updates a kernel, and its security fixes set the pace.
- The first sandbox of an image waits for its download and for one more boot. Later ones only clone.

## Alternatives

- **`LinuxContainer`.** It owns its virtual machine, so it needs a second engine beside ours, a second agent in the
  guest, and gRPC on SwiftNIO in the worker, which ADR-0150 keeps in `osmates-remoted`. Alone it took 0.96 s.
- **`ContainerizationEXT4` in osmatesd's child.** It is faster for a first start, but it puts libarchive, SwiftNIO and
  BoringSSL into osmatesd's executable, and the Mac would read layers anyone can publish. It pins swift-crypto below 5.
- **A container in the template for agents.** The template's boot comes before the container's start, and the image is
  unpacked again in every clone.
- **The image's own init or a distribution's kernel.** Most images have no init, and a distribution's kernel has its
  drivers as modules, which need an initramfs of their own.
