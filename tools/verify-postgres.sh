#!/bin/sh
# Verify the archived patch series and the consolidated patch against the source tree.
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
PATCHES="$ROOT/postgres/patches"
SOURCE="$ROOT/postgres/source"
WORK=$(mktemp -d "${TMPDIR:-/tmp}/heapnd-source.XXXXXX")
trap 'rm -rf "$WORK"' EXIT
trap 'exit 1' HUP INT TERM

cp -a "$SOURCE/." "$WORK/"
patch -d "$WORK" -s -R --fuzz=0 -p1 < "$PATCHES/against-19.0.patch"
while IFS= read -r name; do
	patch -d "$WORK" -s --fuzz=0 -p1 < "$PATCHES/history/$name"
done < "$PATCHES/history/series"
diff -qr "$WORK" "$SOURCE"
echo "PostgreSQL source matches the consolidated patch and archived patch series."
