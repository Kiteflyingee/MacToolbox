#!/bin/sh
set -eu
task_root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
src="$task_root/Resources/AppIcon.png"
out="$task_root/build/AppIcon.icns"
mkdir -p "$task_root/build"
if [ -s "$out" ] && [ ! "$src" -nt "$out" ]; then
  exit 0
fi
tmpdir=$(mktemp -d "${TMPDIR:-/tmp}/MacToolbox-icon.XXXXXX")
trap 'rm -rf "$tmpdir"' EXIT
iconset="$tmpdir/AppIcon.iconset"
mkdir -p "$iconset"
for size in 16 32 128 256 512; do
  sips -z "$size" "$size" "$src" --out "$iconset/icon_${size}x${size}.png" >/dev/null
  double=$((size * 2))
  sips -z "$double" "$double" "$src" --out "$iconset/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "$iconset" -o "$out"
