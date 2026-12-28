#!/usr/bin/env bash
# Pack the command-line runner as a standalone Linux archive.
# Usage: tool/package_cli.sh [cli-dir] [out-dir]
#   cli-dir  tool/build_cli.sh output (default build/cli/<arch>)
#   out-dir  default dist
#
# Writes, for VERSION (default: pubspec.yaml) and ARCH (x64|arm64, default: the
# machine's):
#   <out-dir>/apiworkbench-cli-<VERSION>-linux-<ARCH>.tar.gz
#   <out-dir>/apiworkbench-cli-<VERSION>-linux-<ARCH>.tar.gz.sha256
#
# The archive holds one folder, apiworkbench-cli-<VERSION>-linux-<ARCH>/, with
# bin/apiworkbench-cli, lib/ (the native library it loads from ../lib),
# assets/js/ (the script sandbox and libraries it reads from ../assets/js;
# without them no pre-request or test script can run), LICENSE and README.txt.
# It runs from any folder; nothing is installed.
set -euo pipefail

PROJ="$(cd "$(dirname "$0")/.." && pwd)"
case "${ARCH:-$(uname -m)}" in
  x86_64 | x64) ARCH=x64 ;;
  aarch64 | arm64) ARCH=arm64 ;;
  *)
    echo "error: unsupported architecture '${ARCH:-$(uname -m)}'" >&2
    exit 1
    ;;
esac
SRC="${1:-$PROJ/build/cli/$ARCH}"
OUT="${2:-$PROJ/dist}"
VERSION="${VERSION:-$(grep '^version:' "$PROJ/pubspec.yaml" | sed 's/version: *//; s/+.*//')}"
NAME="apiworkbench-cli-$VERSION-linux-$ARCH"

[ -x "$SRC/bin/apiworkbench-cli" ] || {
  echo "error: $SRC/bin/apiworkbench-cli is missing - run: tool/build_cli.sh" >&2
  exit 1
}
[ -f "$PROJ/assets/js/sandbox.js" ] || {
  echo "error: $PROJ/assets/js/sandbox.js is missing" >&2
  exit 1
}

STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT
mkdir -p "$STAGE/$NAME/bin" "$OUT"
cp "$SRC/bin/apiworkbench-cli" "$STAGE/$NAME/bin/apiworkbench-cli"
if [ -n "$(ls -A "$SRC/lib" 2> /dev/null)" ]; then
  mkdir -p "$STAGE/$NAME/lib"
  cp -a "$SRC/lib/." "$STAGE/$NAME/lib/"
fi
# The script engine reads its sandbox and libraries from files; the archive
# has no Flutter bundle to find them in, so they go in beside bin/ and lib/.
mkdir -p "$STAGE/$NAME/assets/js"
cp "$PROJ"/assets/js/*.js "$PROJ/assets/js/LICENSES.md" "$STAGE/$NAME/assets/js/"
cp "$PROJ/LICENSE" "$STAGE/$NAME/LICENSE"
sed "s/@VERSION@/$VERSION/; s/@PLATFORM@/linux $ARCH/" \
  "$PROJ/tool/cli_archive_README.txt" > "$STAGE/$NAME/README.txt"
chmod 755 "$STAGE/$NAME/bin/apiworkbench-cli"
chmod 644 "$STAGE/$NAME/LICENSE" "$STAGE/$NAME/README.txt" "$STAGE/$NAME"/assets/js/*

ARCHIVE="$OUT/$NAME.tar.gz"
rm -f "$ARCHIVE" "$ARCHIVE.sha256"
tar --owner=0 --group=0 --numeric-owner --sort=name -C "$STAGE" -czf "$ARCHIVE" "$NAME"
(cd "$OUT" && sha256sum "$NAME.tar.gz" > "$NAME.tar.gz.sha256")
echo "Packed $ARCHIVE"
cat "$ARCHIVE.sha256"
