---
status: proposed
date: 2027-01-02
---

# ADR-0303: A machine from a container image is a Linux machine that boots OSMates' kernel on the image's files

- Builds on [ADR-0033](0033-clones-and-runs.md) for clones and runs,
  [ADR-0082](0082-workspaces-and-shares-on-virtualization.md) for the agent sandbox preset,
  [ADR-0086](0086-worker-enforces-network-egress-policy.md) for the filter,
  [ADR-0090](0090-linux-machines-from-arm-disk-images.md) for the child that unpacks images and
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
  `vminitd` in it and speaks gRPC to it.
- Measured on 2027-01-02 with `python:3.12-slim` in the cache: an OSMates machine with the image's ext4 as its disk, a
  kernel with its drivers built in, and an initramfs with an init and `osmates-agent` answered its first command a
  median 1.54 s after `vm start`, through osmatesd and the worker. The template for agents takes 4.77 s. The filter let
  the kernel's DHCP through and refused everything off the list, with no change to either.

## Decision

1. **A machine like the others.** A container machine is a Linux machine on Virtualization.framework, with
   `BootMethod.linuxKernel` and no display. Its worker, guest agent, filter, credentials, snapshots and stop are those
   of every Linux machine. What its guest lacks, a capability says.
2. **The file system.** osmatesd resolves the reference to its arm64 manifest and pulls config and layers with
   `OCIRegistryClient`, each checked against its digest. The sandboxed child of ADR-0090 writes the layers into one
   ext4 image with `ContainerizationEXT4`, which is all OSMates links of Apple's package. The result is kept in the
   image cache under the layers' chain ID, and a machine gets a `clonefile` copy. The layers are deleted once it is
   written.
3. **The kernel.** One kernel for all of them, built from a kernel.org long-term release with its drivers built in and
   no modules, by a workflow of `osmates/linux`, whose release has the exact source and config. The app carries it as it
   carries U-Boot, with its license beside it.
4. **The init.** `osmates-agent init` is `/init` of an initramfs the app's build makes with the agent alone in it. It
   mounts the disk and the kernel's file systems, sets up the network, enters the disk, starts the agent from a tmpfs,
   and reaps what is orphaned. So the image's files stay as pulled, and an update of OSMates updates the agent of every
   container machine at its next start.
5. **The image's config.** Its environment, user and folder are the defaults of a program run without its own. Its
   entrypoint and command start nothing by themselves: a sandbox waits for work.
6. **Names.** `osmates run --image <reference> -- <program>` and `vm_run` with `image` run in a throwaway one.
   `osmates vm clone <name> --image <reference> --preset agent-sandbox` and `vm_clone` make one that stays until it is
   stopped. A reference without a registry is Docker Hub's, as Docker reads it.
7. **Agents.** Pulling an image is a download the person allows as they allow a new machine. What an agent makes from
   one is an agent sandbox.

## Consequences

- Each sandbox has its own kernel, so what escapes a container is still inside a virtual machine.
- Programs that need systemd, a kernel module or Docker in the guest need an ordinary machine.
- OSMates builds and updates a kernel, and its security fixes set the pace.
- `ContainerizationEXT4` had security fixes in 2026, in the code that reads layers. It runs only in the child, which has
  no network and can write one file.

## Alternatives

- **`LinuxContainer`.** It owns its virtual machine, so it needs a second engine beside ours, a second agent in the
  guest, and gRPC on SwiftNIO in the worker, which ADR-0150 keeps in `osmates-remoted`. Alone it took 0.96 s.
- **A container in the template for agents.** The template's boot comes before the container's start, and the image is
  unpacked again in every clone.
- **The image's own init or a distribution's kernel.** Most images have no init, and a distribution's kernel has its
  drivers as modules, which need an initramfs of their own.
