#!/bin/bash
# 编译并运行 P1 验收 harness。
# 直接复用生产源码与 IineCore，程序化驱动 start / 拖拽 / 按键 / 复制 / 保存，
# 截图写到 /tmp/iine-verify/evidence。
set -euo pipefail
cd "$(dirname "$0")/../.."

if [ "${IINE_SKIP_BUILD:-0}" != "1" ]; then
    ./build.sh
fi

mkdir -p /tmp/iine-verify/build /tmp/iine-verify/evidence

# shellcheck source=Tools/verify/app-sources.sh
source "$PWD/Tools/verify/app-sources.sh"
iine_load_app_sources "$PWD"

swiftc -O -target "$(uname -m)-apple-macos12.0" \
    -I "$PWD/.build/release" \
    "${APP_SOURCES[@]}" \
    Tools/verify/P1E2E.swift \
    "$PWD/.build/release/IineCore.o" \
    -o /tmp/iine-verify/build/p1harness

if [ "${IINE_COMPILE_ONLY:-0}" != "1" ]; then
    /tmp/iine-verify/build/p1harness
fi
