#!/bin/sh
# Copies the web layer of the app (desktop Studio editor bundle, rhwp engine, fonts, studio-host.js) from
# app/src/main/assets into ios/Hwpxxx/Web, which Xcode bundles as a folder. Runs before every Xcode build.
#
# Like the Android Gradle build, it fails when the engine or the Studio bundle is missing or stale:
#   node scripts/verify-engine.mjs   (app/src/main/assets/engine matches config/android-engine.json)
#   node scripts/verify-studio.mjs   (app/src/main/assets/studio matches config/android-studio.json and the engine)
# Build them first as README.md describes (scripts/build-engine.sh, scripts/install-engine.mjs, scripts/build-studio.mjs).
set -eu

here="$(cd "$(dirname "$0")" && pwd)"
repo="$(cd "$here/../.." && pwd)"
source_dir="$repo/app/src/main/assets"
target_dir="$repo/ios/Hwpxxx/Web"

# Xcode runs build scripts with a short PATH: add the usual Homebrew and Node locations.
PATH="/opt/homebrew/bin:/usr/local/bin:$HOME/.volta/bin:$PATH"
export PATH

if ! command -v node >/dev/null 2>&1; then
  echo "error: Node.js (node) was not found. Install it (for example: brew install node) and build again." >&2
  exit 1
fi

cd "$repo"
if ! node scripts/verify-engine.mjs; then
  echo "error: The rhwp engine in app/src/main/assets/engine is missing or stale. Build it first (README.md, docs/IOS.md)." >&2
  exit 1
fi
if ! node scripts/verify-studio.mjs; then
  echo "error: The Studio editor bundle in app/src/main/assets/studio is missing or stale. Run: node scripts/build-studio.mjs --upstream <rhwp checkout>" >&2
  exit 1
fi

mkdir -p "$target_dir"
# Dot files are never packaged (as on Android) and the placeholder .gitkeep in the target stays.
rsync -a --delete --exclude '.*' "$source_dir/" "$target_dir/"
echo "Copied web assets to ios/Hwpxxx/Web"
