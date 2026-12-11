#!/bin/sh
# Installs build.noindex/Leaf.app into /Applications (replacing an earlier install). Quit Leaf first.
set -eu
cd "$(dirname "$0")/.."
[ -d build.noindex/Leaf.app ] || { echo "Run scripts/build.sh first" >&2; exit 1; }
if pgrep -f "/Applications/Leaf.app/Contents/MacOS/Leaf" >/dev/null; then
  echo "Leaf is running from /Applications: quit it first" >&2; exit 1
fi
rm -rf /Applications/Leaf.app
ditto build.noindex/Leaf.app /Applications/Leaf.app
echo "Installed /Applications/Leaf.app"
