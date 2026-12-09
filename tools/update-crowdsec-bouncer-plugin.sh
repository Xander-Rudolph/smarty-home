#!/usr/bin/env bash
# Replaces the CrowdSec bouncer plugin that the chart hands to Traefik
# (k3s.crowdsecBouncer) with another release of
# github.com/maxlerebourg/crowdsec-bouncer-traefik-plugin:
#
#   bash tools/update-crowdsec-bouncer-plugin.sh v1.8.4
#   bash tools/update-crowdsec-bouncer-plugin.sh v1.8.4 path/to/v1.8.4.tar.gz   # tag archive already downloaded
#
# It copies, unchanged from the release tag's source archive, only the files
# Traefik loads (no tests, examples or CI files) into
# charts/smarty-home/files/crowdsec-bouncer-plugin/src, and the licenses of
# the plugin and of the modules it vendors into .../licenses, and updates
# the release and commit named in .../README.md. Nothing is built or run.
# Review the changes (git diff) before upgrading: the plugin runs inside
# Traefik and sees every HTTPS request. The upgrade then restarts Traefik
# with the new plugin.
set -euo pipefail

VERSION=${1:?usage: bash $0 <tag, e.g. v1.8.4> [tag archive .tar.gz]}
[[ $VERSION =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "not a release tag: $VERSION" >&2; exit 1; }
REPO=maxlerebourg/crowdsec-bouncer-traefik-plugin
DEST=$(cd "$(dirname "$0")/.." && pwd)/charts/smarty-home/files/crowdsec-bouncer-plugin

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

if [ -n "${2:-}" ]; then
  cp "$2" "$tmp/source.tar.gz"
else
  curl -fsSL "https://github.com/$REPO/archive/refs/tags/$VERSION.tar.gz" -o "$tmp/source.tar.gz"
fi
echo "archive sha256 $(sha256sum "$tmp/source.tar.gz" | cut -d' ' -f1)"
# GitHub writes the tagged commit into the archive's header.
commit=unknown
if command -v git >/dev/null; then
  commit=$( (gzip -dc "$tmp/source.tar.gz" 2>/dev/null || true) | git get-tar-commit-id) || commit=unknown
fi
echo "commit $commit"

mkdir "$tmp/x"
tar -xzf "$tmp/source.tar.gz" -C "$tmp/x" --no-same-owner --no-same-permissions
src=$(find "$tmp/x" -mindepth 1 -maxdepth 1 -type d)
[ "$(printf '%s\n' "$src" | wc -l)" -eq 1 ] || { echo "unexpected archive layout" >&2; exit 1; }
grep -q "pluginVersion = \"$VERSION\"" "$src/version.go" \
  || { echo "version.go doesn't say $VERSION" >&2; exit 1; }

new=$tmp/new
copy() { # <path relative to the source root> <destination dir under $new>
  mkdir -p "$new/$2/$(dirname "$1")"
  cp "$src/$1" "$new/$2/$1"
}
cd "$src"
# The plugin: its manifest, module file, root package and pkg/ packages.
for f in .traefik.yml go.mod; do copy "$f" src; done
find . -maxdepth 1 -type f -name '*.go' ! -name '*_test.go' -printf '%P\0' | sort -z \
  | while IFS= read -r -d '' f; do copy "$f" src; done
if [ -d pkg ]; then
  find pkg -name '*.go' ! -name '*_test.go' -print0 | sort -z \
    | while IFS= read -r -d '' f; do copy "$f" src; done
fi
# The plugin's own license files (and a NOTICE, which Apache-2.0 says to
# pass on, if upstream ever adds one).
find . -maxdepth 1 -type f \( -iname 'license*' -o -iname 'copying*' -o -iname 'notice*' \) -printf '%P\0' \
  | while IFS= read -r -d '' f; do copy "$f" licenses; done
# Its dependencies, from vendor/. vendor/modules.txt lists each module
# ("# <module> <version>") and, below it, the packages used from it (the
# lines without "#"): every package directory goes in, each module's
# licenses from its root.
if [ -f vendor/modules.txt ]; then
  copy vendor/modules.txt src
  grep -v '^#' vendor/modules.txt | while read -r pkg; do
    [ -n "$pkg" ] || continue
    [ -d "vendor/$pkg" ] || { echo "vendor/$pkg (listed in vendor/modules.txt) is missing" >&2; exit 1; }
    n=$(find "vendor/$pkg" -maxdepth 1 -type f -name '*.go' ! -name '*_test.go' | wc -l)
    [ "$n" -gt 0 ] || { echo "vendor/$pkg has no Go files" >&2; exit 1; }
    find "vendor/$pkg" -maxdepth 1 -type f -name '*.go' ! -name '*_test.go' -print0 \
      | while IFS= read -r -d '' f; do copy "$f" src; done
  done
  sed -n 's/^# \([^ ]*\) .*/\1/p' vendor/modules.txt | while read -r module; do
    [ -d "vendor/$module" ] || { echo "vendor/$module (listed in vendor/modules.txt) is missing" >&2; exit 1; }
    find "vendor/$module" -maxdepth 1 -type f \( -iname 'license*' -o -iname 'copying*' -o -iname 'notice*' \) -print0 \
      | while IFS= read -r -d '' f; do copy "$f" licenses; done
  done
fi
cd - >/dev/null

# Swap in the new files; README.md in $DEST stays (its provenance is
# updated below).
mkdir -p "$DEST"
for d in src licenses; do
  if [ -e "$DEST/$d" ]; then mv "$DEST/$d" "$tmp/old-$d"; fi
  mv "$new/$d" "$DEST/$d"
done
# The provenance in README.md.
if [ -f "$DEST/README.md" ]; then
  sed -i -E "s/release v[0-9]+\.[0-9]+\.[0-9]+ of\$/release $VERSION of/" "$DEST/README.md"
  if [ "$commit" != unknown ]; then
    sed -i -E "s/\(commit [0-9a-f]{40}\)/(commit $commit)/" "$DEST/README.md"
  fi
  if ! grep -q "release $VERSION of" "$DEST/README.md" \
     || { [ "$commit" != unknown ] && ! grep -q "(commit $commit)" "$DEST/README.md"; }; then
    echo "WARNING: couldn't update the release or commit in $DEST/README.md; edit it by hand" >&2
  elif [ "$commit" = unknown ]; then
    echo "WARNING: commit unknown (no git, or none in the archive): update the commit in $DEST/README.md by hand" >&2
  fi
fi
echo "plugin $VERSION in $DEST:"
(cd "$DEST" && find src licenses -type f | sort)
echo "ConfigMap size: $(find "$DEST/src" -type f -exec cat {} + | wc -c) bytes (limit 1048576)"
echo "Update the version named in charts/smarty-home/readme.md (Blocking banned IPs) if it changed,"
echo "and the Traefik version the plugin was checked with in $DEST/README.md once you've checked it."
