#!/usr/bin/env bash
# install-cli.sh — symlink the release binary into ~/.local/bin
# (or $PREFIX/bin if PREFIX is set). For headless / non-bundle use.

set -euo pipefail

cd "$(dirname "$0")/.."

PREFIX="${PREFIX:-$HOME/.local}"
bin="$PREFIX/bin"

# Leave any other `chord` in charge: Homebrew's link, a link to an installed Chord.app, or
# a wrapper that builds from source. A link in $bin would hide it or replace it. Only a
# link into this checkout is this script's own, to be made again.
while IFS= read -r found; do
  if [[ "$(readlink "$found")" != "$(pwd)/"* ]]; then
    echo "chord is already installed: $found (nothing linked)"
    exit 0
  fi
done < <(type -aP chord || true; if [[ -x "$bin/chord" ]]; then echo "$bin/chord"; fi)

mkdir -p "$bin"

if [[ ! -x .build/release/chord ]]; then
  echo "→ swift build -c release"
  swift build -c release
fi

ln -sf "$(pwd)/.build/release/chord" "$bin/chord"
echo "installed: $bin/chord -> $(readlink "$bin/chord")"

case ":$PATH:" in
  *":$bin:"*) ;;
  *) echo "warning: $bin is not in your PATH" ;;
esac
