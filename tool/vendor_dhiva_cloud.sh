#!/usr/bin/env bash
# Refreshes packages/dhiva_cloud from the Dhiva Developer Cloud repository.
#
# The package is kept inside this repository so that every build (snap,
# PPA source package, store builds, CI) finds it without a sibling
# checkout. Run this after the package changes upstream, then commit.
#
#   tool/vendor_dhiva_cloud.sh [path-to-developer-cloud]
set -euo pipefail

here="$(cd "$(dirname "$0")/.." && pwd)"
cloud="${1:-$here/../developer-cloud}"
src="$cloud/clients/dart/dhiva_cloud"
dest="$here/packages/dhiva_cloud"

if [ ! -f "$src/pubspec.yaml" ]; then
  echo "No dhiva_cloud package at $src" >&2
  exit 1
fi

commit="$(git -C "$cloud" log -1 --format=%H -- clients/dart/dhiva_cloud)"
rm -rf "$dest"
mkdir -p "$dest"
# The library and its manifest only: the package's own tests run in its
# repository, not here.
cp -R "$src/lib" "$dest/lib"
cp "$src/pubspec.yaml" "$src/README.md" "$dest/"
[ -f "$src/analysis_options.yaml" ] && cp "$src/analysis_options.yaml" "$dest/"
cat > "$dest/VENDORED.md" <<NOTE
# Vendored copy

This is a copy of \`clients/dart/dhiva_cloud\` from the Dhiva Developer
Cloud repository at commit \`$commit\`. Do not edit it here: change it
upstream and run \`tool/vendor_dhiva_cloud.sh\`.
NOTE
echo "Vendored dhiva_cloud at $commit into $dest"
