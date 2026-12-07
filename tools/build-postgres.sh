#!/bin/sh
# Build PostgreSQL and install the extension into repository-local prefixes.
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
variant=${1:-heapnd}
case "$variant" in
	heapnd|stock) ;;
	*) echo "Usage: $0 [heapnd|stock] [configure options ...]" >&2; exit 2 ;;
esac
if [ "$#" -gt 0 ]; then shift; fi

SOURCE="$ROOT/postgres/source"
BUILD="$ROOT/build/postgres/$variant"
PREFIX="$ROOT/build/install/$variant"
mkdir -p "$BUILD" "$PREFIX"
if [ "$variant" = stock ]; then
	SOURCE="$ROOT/build/postgres/stock-source"
	# Reconstruct stock source from the vendored snapshot, without a second upstream checkout.
	if [ ! -d "$SOURCE" ]; then
		stage=$(mktemp -d "$ROOT/build/postgres/stock-source.XXXXXX")
		trap 'rm -rf "$stage"' EXIT
		trap 'exit 1' HUP INT TERM
		cp -a "$ROOT/postgres/source/." "$stage/"
		patch -d "$stage" -s -R --fuzz=0 -p1 < "$ROOT/postgres/patches/against-19.0.patch"
		mv "$stage" "$SOURCE"
		trap - EXIT HUP INT TERM
	fi
fi

cd "$BUILD"
"$SOURCE/configure" --prefix="$PREFIX" --enable-cassert --enable-debug --without-icu "$@"
make -C src/backend generated-headers
make -j "${JOBS:-4}"
make install
for module in amcheck pageinspect pg_visibility pgstattuple pg_buffercache; do
	make -C "contrib/$module" install
done

EXT_BUILD="$BUILD/extension"
mkdir -p "$EXT_BUILD"
cp "$ROOT/extension/Makefile" "$ROOT/extension/"*.c "$ROOT/extension/"*.h \
	"$ROOT/extension/"*.control "$ROOT/extension/heapnd--1.0.sql" \
	"$ROOT/extension/"heapnd--*--*.sql "$EXT_BUILD/"
make -C "$EXT_BUILD" -j "${JOBS:-4}" PG_CONFIG="$PREFIX/bin/pg_config"
make -C "$EXT_BUILD" install PG_CONFIG="$PREFIX/bin/pg_config"
printf 'Installed %s PostgreSQL and HeapND extension at %s\n' "$variant" "$PREFIX"
