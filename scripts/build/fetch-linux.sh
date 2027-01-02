#!/usr/bin/env bash
set -euo pipefail

# Usage: fetch-linux.sh <folder>
# Writes what a container machine starts from: Image, the kernel, its license Image-COPYING.txt, and disk.tar.gz, an
# empty file system its image is written to (ADR-0303). https://github.com/osmates/linux builds them on GitHub, and
# ThirdParty/linux pins the kernel.

if [[ $# -ne 1 ]]; then
    echo "usage: $0 <folder>" >&2
    exit 64
fi
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
mkdir -p "$1"
OUTPUT="$(cd "$1" && pwd)"
DOWNLOADS="$ROOT/.build/linux"

manifest() {
    plutil -extract "$1" raw -o - "$ROOT/ThirdParty/linux/component.json"
}
IMAGE_URL="$(manifest source.url)"
DISK_SHA256="0629c46253bdbce2b3d5f2da4576ea8dbe46fff616a6c03fd53ed872f004d69c"

# fetch <url> <sha256>: the file, downloaded once and kept while its SHA-256 holds; prints its path.
fetch() {
    local file="$DOWNLOADS/$2"
    if ! echo "$2  $file" | shasum -a 256 -c -s 2>/dev/null; then
        mkdir -p "$DOWNLOADS"
        curl --fail --silent --show-error --location --retry 3 --output "$file.download" "$1"
        if ! echo "$2  $file.download" | shasum -a 256 -c -s; then
            echo "error: $1 does not have the SHA-256 its pin names" >&2
            rm -f "$file.download"
            exit 1
        fi
        mv "$file.download" "$file"
    fi
    printf '%s\n' "$file"
}

image="$(fetch "$IMAGE_URL" "$(manifest source.sha256)")"
disk="$(fetch "${IMAGE_URL%/*}/disk.tar.gz" "$DISK_SHA256")"
install -m 0644 "$image" "$OUTPUT/Image"
install -m 0644 "$disk" "$OUTPUT/disk.tar.gz"
cat "$ROOT"/ThirdParty/linux/{COPYING,GPL-2.0,Linux-syscall-note} >"$OUTPUT/Image-COPYING.txt"
