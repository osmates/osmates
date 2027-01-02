# Linux

The kernel a machine made from a container image starts with
([ADR-0303](../../docs/adr/0303-machines-from-container-images.md)). A container image has no kernel of its own.

- Source: kernel.org's long-term release, unchanged. <https://github.com/osmates/linux> has its version, its
  configuration and the scripts that build it on GitHub, and each release there has a build attestation.
- `scripts/build/fetch-linux.sh` downloads the release's `Image`, checks it against the SHA-256 in `component.json`, and
  puts it in the app as `ContainerMachines/Image`. It also takes `disk.tar.gz` from the same release, the empty file
  system a container image is written to, whose SHA-256 the script has.
- License: GPL-2.0-only with the syscall note. Each OSMates release puts the source beside its disk image, as
  `linux-<version>-osmates-source.tar` ([License policy](../README.md#license-policy)).

## Updating

1. Update the kernel and tag a release as the [README of osmates/linux](https://github.com/osmates/linux#update-the-kernel)
   says.
2. Check the image: `gh attestation verify Image --repo osmates/linux`.
3. Set `version`, both URLs and both `sha256` in `component.json` from the release's `SHA256SUMS`, and the disk's
   SHA-256 in `scripts/build/fetch-linux.sh` if it changed.
4. Compare the three license texts with the source's.
5. Make a sandbox of an image with the new build: `osmates run --image python:3.12-slim -- uname -r`.
