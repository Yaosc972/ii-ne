#!/bin/bash
# Print every AppKit source an E2E harness must compile, one repo-relative path per line.
# main.swift is the app entry point and conflicts with each harness @main.
#
# Usage:
#   Tools/verify/app-sources.sh
#   source Tools/verify/app-sources.sh && iine_load_app_sources
set -euo pipefail

iine_app_source_root() {
    local root="$1"
    if [ -d "$root/Sources/Iine" ]; then
        printf '%s\n' "Sources/Iine"
    elif [ -d "$root/Sources/Yaosnap" ]; then
        printf '%s\n' "Sources/Yaosnap"
    else
        echo "No app sources under Sources/Iine or Sources/Yaosnap in $root" >&2
        return 1
    fi
}

iine_app_source_list() {
    local root="${1:-}"
    if [ -z "$root" ]; then
        root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
    fi
    local app_dir
    app_dir="$(iine_app_source_root "$root")"
    (cd "$root" && find "$app_dir" -type f -name '*.swift' ! -path "$app_dir/main.swift" | LC_ALL=C sort)
}

iine_load_app_sources() {
    APP_SOURCES=()
    local source paths
    paths="$(iine_app_source_list "${1:-}")" || return 1
    while IFS= read -r source; do
        [ -n "$source" ] || continue
        APP_SOURCES+=("$source")
    done <<< "$paths"
    if [ "${#APP_SOURCES[@]}" -eq 0 ]; then
        echo "Tools/verify/app-sources.sh found no AppKit sources to compile" >&2
        return 1
    fi
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    iine_app_source_list "${1:-}"
fi
