#!/bin/zsh
set -euo pipefail

cd -- "${0:A:h}"
mkdir -p .build/ModuleCache
fixture=$(mktemp -d "${TMPDIR:-/tmp}/panedesk-test.XXXXXXXX")
trap 'rm -rf -- "$fixture"' EXIT

swiftc -whole-module-optimization -target "$(uname -m)-apple-macosx14.0" \
    -module-cache-path "$PWD/.build/ModuleCache" \
    "$@" -o "$fixture/SmokeTest" Sources/PaneDesk/{Workspace,ZipArchive,DirectoryBrowser,NetworkShare,AutomaticReconnect,WorkspaceController}.swift Tests/SmokeTest.swift

result=0
"$fixture/SmokeTest" write "$fixture" || result=$?
if [[ $result -ne 137 ]]; then
    printf 'Expected SIGKILL, got exit status %s\n' "$result" >&2
    exit 1
fi
"$fixture/SmokeTest" verify "$fixture"
