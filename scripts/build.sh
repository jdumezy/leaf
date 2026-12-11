#!/bin/sh
# Builds the Rust core and the app, and assembles build.noindex/Leaf.app (ad-hoc signed).
# Usage: scripts/build.sh [debug|release]   (default: release)
set -eu
cd "$(dirname "$0")/.."
CONFIG="${1:-release}"

[ -n "${LEAF_SKIP_CORE:-}" ] || (cd core && cargo build --release --quiet)
# The live preview engine (a helper process; see docs/sprig.md).
[ -n "${LEAF_SKIP_CORE:-}" ] || (cd engine && cargo build --release --quiet)
swift build -c "$CONFIG" --product Leaf
BIN="$(swift build -c "$CONFIG" --show-bin-path)"

APP=build.noindex/Leaf.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN/Leaf" "$APP/Contents/MacOS/Leaf"
cp scripts/Info.plist "$APP/Contents/Info.plist"
cp -R Sources/Leaf/Resources/katex "$APP/Contents/Resources/katex"
rm -f "$APP/Contents/Resources/katex/VERSION.txt"
cp -R Sources/Leaf/Resources/markdown "$APP/Contents/Resources/markdown"
if [ -f Sources/Leaf/Resources/mermaid/mermaid.min.js ]; then
  cp -R Sources/Leaf/Resources/mermaid "$APP/Contents/Resources/mermaid"
fi
mkdir -p "$APP/Contents/Helpers"
cp engine/target/release/sprig "$APP/Contents/Helpers/sprig"
cp engine/lua/sprig.lua "$APP/Contents/Resources/sprig.lua"
rm -rf "$APP/Contents/Resources/sprig"
cp -R engine/lua/sprig "$APP/Contents/Resources/"
# The icon is an Icon Composer document (light, dark, clear and tinted appearances). actool compiles it
# into Assets.car, which macOS 26 uses, plus an AppIcon.icns fallback.
ICONTMP="$(mktemp -d)"
# actool resolves paths in a separate service, so they must be absolute.
xcrun actool "$PWD/Sources/Leaf/Resources/AppIcon.icon" --compile "$PWD/$APP/Contents/Resources" \
  --platform macosx --minimum-deployment-target 26.0 --app-icon AppIcon \
  --output-partial-info-plist "$ICONTMP/partial.plist" >/dev/null
rm -rf "$ICONTMP"
for f in Assets.car AppIcon.icns; do
  [ -f "$APP/Contents/Resources/$f" ] || { echo "error: the app icon was not compiled ($f missing)" >&2; exit 1; }
done
codesign --force --sign - --timestamp=none "$APP/Contents/Helpers/sprig" >/dev/null
codesign --force --sign - --timestamp=none "$APP" >/dev/null
echo "Built $APP"
