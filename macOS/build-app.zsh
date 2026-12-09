#!/bin/zsh
set -euo pipefail

cd -- "${0:A:h}"
mkdir -p .build/ModuleCache dist
stage=$(mktemp -d "$PWD/dist/.build.XXXXXXXX")
trap 'rm -rf -- "$stage"' EXIT

bundle="$stage/PaneDesk.app"
mkdir -p "$bundle/Contents/MacOS" "$bundle/Contents/Resources"
swiftc -O -whole-module-optimization -target "$(uname -m)-apple-macosx14.0" \
    -module-cache-path "$PWD/.build/ModuleCache" \
    "$@" -o "$bundle/Contents/MacOS/PaneDesk" Sources/PaneDesk/*.swift
cp Info.plist "$bundle/Contents/Info.plist"
cp Artwork/PaneDeskIcon.icns "$bundle/Contents/Resources/PaneDeskIcon.icns"
codesign --force --sign - "$bundle"

if [[ -e dist/PaneDesk.app ]]; then
    mv -- dist/PaneDesk.app "$stage/previous.app"
fi
if ! mv -- "$bundle" dist/PaneDesk.app; then
    if [[ -e "$stage/previous.app" ]]; then
        mv -- "$stage/previous.app" dist/PaneDesk.app
    fi
    exit 1
fi
printf '%s\n' "$PWD/dist/PaneDesk.app"
