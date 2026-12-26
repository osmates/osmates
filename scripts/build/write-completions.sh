#!/usr/bin/env bash
set -euo pipefail

# write-completions.sh <resources folder> <osmates>: the shells' completion scripts of the osmates in the app, under
# the names each shell looks for, which Homebrew's cask and the guide link (ADR-0287).

if [[ $# -ne 2 ]]; then
    echo "usage: $(basename "$0") <resources folder> <osmates>" >&2
    exit 2
fi

FOLDER="$1/Completions"
OSMATES="$2"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

"$OSMATES" --generate-completion-script bash >"$WORK/osmates.bash"
"$OSMATES" --generate-completion-script zsh >"$WORK/_osmates"
"$OSMATES" --generate-completion-script fish >"$WORK/osmates.fish"

mkdir -p "$FOLDER"
for script in osmates.bash _osmates osmates.fish; do
    if ! grep -q osmates "$WORK/$script"; then
        echo "error: $OSMATES wrote no completion script $script" >&2
        exit 1
    fi
    cmp -s "$WORK/$script" "$FOLDER/$script" || install -m 644 "$WORK/$script" "$FOLDER/$script"
done
