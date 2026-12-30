#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
if [ "${IINE_SKIP_BUILD:-0}" != "1" ]; then
    ./build.sh
fi
DEST="${1:-/tmp/iine-resource-bench}"

# shellcheck source=Tools/verify/app-sources.sh
source "$PWD/Tools/verify/app-sources.sh"
iine_load_app_sources "$PWD"

swiftc -O -target "$(uname -m)-apple-macos12.0" -I "$PWD/.build/release" \
    "${APP_SOURCES[@]}" Tools/verify/ResourceBench.swift "$PWD/.build/release/IineCore.o" -o "$DEST"
printf '%s\n' "$DEST"
