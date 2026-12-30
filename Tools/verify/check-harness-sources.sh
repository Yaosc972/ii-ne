#!/bin/bash
# Fail when an E2E compile script omits an AppKit source file.
#
# Hardcoded compile lists drifted before: ScrollDebug.swift landed in 9e27d5a,
# then a095ac2 had to add it to the P1/P2 scripts after both harnesses stopped
# compiling with "cannot find ScrollDebug in scope". Later features kept
# patching the same lists by hand (InlineTranslationBar in 80a02a4).
#
# Fix: compile every app source except main.swift via Tools/verify/app-sources.sh.
# This check is pure bash + find, so it runs on Linux CI as well as macOS.
set -euo pipefail

ROOT="${1:-}"
if [ -z "$ROOT" ]; then
    ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
fi
ROOT="$(cd "$ROOT" && pwd)"

fail() {
    echo "FAIL $*" >&2
    exit 1
}

app_dir=""
if [ -d "$ROOT/Sources/Iine" ]; then
    app_dir="Sources/Iine"
elif [ -d "$ROOT/Sources/Yaosnap" ]; then
    app_dir="Sources/Yaosnap"
else
    fail "no app sources under Sources/Iine or Sources/Yaosnap"
fi

expected_file="$(mktemp)"
compiled_file="$(mktemp)"
trap 'rm -f "$expected_file" "$compiled_file"' EXIT

(cd "$ROOT" && find "$app_dir" -name '*.swift' ! -name 'main.swift' | LC_ALL=C sort) > "$expected_file"
if [ ! -s "$expected_file" ]; then
    fail "found no compilable sources under $app_dir"
fi

helper="$ROOT/Tools/verify/app-sources.sh"
if [ -x "$helper" ] || [ -f "$helper" ]; then
    helper_list="$(mktemp)"
    bash "$helper" "$ROOT" | LC_ALL=C sort > "$helper_list"
    if ! cmp -s "$expected_file" "$helper_list"; then
        echo "FAIL Tools/verify/app-sources.sh drifted from $app_dir" >&2
        echo "helper output:" >&2
        cat "$helper_list" >&2
        echo "expected:" >&2
        cat "$expected_file" >&2
        rm -f "$helper_list"
        exit 1
    fi
    rm -f "$helper_list"
fi

swiftc_block() {
    local script="$1"
    awk '
        /swiftc/ { in_cmd = 1 }
        in_cmd { print }
        in_cmd && $0 !~ /\\$/ { in_cmd = 0 }
    ' "$script"
}

script_compiles_app_sources() {
    local script="$1"
    local block
    block="$(swiftc_block "$script")"
    printf '%s\n' "$block" | grep -Eq "app-sources\\.sh|iine_load_app_sources|APP_SOURCES|$app_dir"
}

extract_hardcoded_app_sources() {
    local script="$1"
    swiftc_block "$script" | grep -Eo "${app_dir}/[^[:space:]\"']+\\.swift" | LC_ALL=C sort -u || true
}

extract_swift_paths() {
    local script="$1"
    grep -Eo '(Sources|Tools)/[^[:space:]]+\.swift' "$script" | LC_ALL=C sort -u || true
}

status=0
checked=0

shopt -s nullglob
for script in "$ROOT"/Tools/verify/*.sh; do
    rel="${script#"$ROOT"/}"
    if ! grep -q 'swiftc' "$script"; then
        continue
    fi

    while IFS= read -r swift_path; do
        [ -n "$swift_path" ] || continue
        if [ ! -f "$ROOT/$swift_path" ]; then
            echo "FAIL $rel references missing $swift_path" >&2
            echo "Fix: restore the file or update $rel so every compiled source exists." >&2
            status=1
        fi
    done < <(extract_swift_paths "$script")

    if ! script_compiles_app_sources "$script"; then
        continue
    fi
    checked=$((checked + 1))

    uses_helper=0
    if swiftc_block "$script" | grep -Eq 'app-sources\.sh|iine_load_app_sources|APP_SOURCES'; then
        uses_helper=1
    fi

    if [ "$uses_helper" -eq 1 ]; then
        if swiftc_block "$script" | grep -Eq "${app_dir}/[^[:space:]\"']+\\.swift"; then
            echo "FAIL $rel still hardcodes $app_dir/*.swift paths." >&2
            echo "Fix: compile \"\${APP_SOURCES[@]}\" from Tools/verify/app-sources.sh and drop the file list." >&2
            status=1
        fi
        cp "$expected_file" "$compiled_file"
    else
        extract_hardcoded_app_sources "$script" > "$compiled_file"
        if [ ! -s "$compiled_file" ]; then
            echo "FAIL $rel compiles app sources without listing them or calling Tools/verify/app-sources.sh." >&2
            echo "Fix: source Tools/verify/app-sources.sh and compile \"\${APP_SOURCES[@]}\" so new files cannot be omitted." >&2
            status=1
            continue
        fi
    fi

    missing="$(LC_ALL=C comm -23 "$expected_file" "$compiled_file" || true)"
    extra="$(LC_ALL=C comm -13 "$expected_file" "$compiled_file" || true)"
    if [ -n "$missing" ]; then
        echo "FAIL $rel omits AppKit sources that the harness must compile:" >&2
        printf '%s\n' "$missing" | sed 's/^/  /' >&2
        echo "Fix: compile every $app_dir file except main.swift. Source Tools/verify/app-sources.sh and pass \"\${APP_SOURCES[@]}\" to swiftc. A hardcoded list previously omitted ScrollDebug.swift and broke P1/P2 (a095ac2)." >&2
        status=1
    fi
    if [ -n "$extra" ]; then
        echo "FAIL $rel lists AppKit sources that are not in $app_dir:" >&2
        printf '%s\n' "$extra" | sed 's/^/  /' >&2
        echo "Fix: remove the stale path or restore the missing file." >&2
        status=1
    fi
done

if [ "$checked" -eq 0 ]; then
    fail "no Tools/verify/*.sh script compiles $app_dir sources"
fi

if [ "$status" -ne 0 ]; then
    exit 1
fi

echo "OK harness compile lists cover $(wc -l < "$expected_file" | tr -d ' ') $app_dir sources"
