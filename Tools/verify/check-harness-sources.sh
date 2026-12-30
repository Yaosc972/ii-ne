#!/bin/bash
# Run each harness through its normal compile-only path with a recording compiler.
set -euo pipefail
export LC_ALL=C
if [ "$#" -gt 0 ]; then
    cd "$1"
else
    cd "$(dirname "$0")/../.."
fi

helper=Tools/verify/app-sources.sh
if [ ! -f "$helper" ]; then
    echo "FAIL missing $helper" >&2
    exit 1
fi
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
find Sources/Iine -type f -name '*.swift' ! -path Sources/Iine/main.swift | sort > "$scratch/expected"
test -s "$scratch/expected"
bash "$helper" > "$scratch/helper"
diff -u "$scratch/expected" "$scratch/helper"

# Capture the expanded swiftc arguments, including any edits to APP_SOURCES.
# Source the runner in a child shell with its usual $0 so no compiler is needed on Linux.
record_compile() {
    local script="$1"
    IINE_SKIP_BUILD=1 IINE_COMPILE_ONLY=1 bash -c '
        swiftc() {
            local arg
            for arg in "$@"; do
                case "$arg" in
                    *.swift)
                        if [ ! -f "$arg" ]; then
                            echo "FAIL $0 references missing $arg" >&2
                            return 1
                        fi
                        case "${arg#"$PWD/"}" in
                            Sources/*) printf "%s\n" "${arg#"$PWD/"}" >&3 ;;
                        esac
                        ;;
                esac
            done
        }
        source "$0"
    ' "$script" 3>&1 1>&2
}

for script in Tools/verify/run-*-e2e.sh Tools/verify/build-resource-bench.sh; do
    # The CLI harness links only IineCore and also runs the real CLI.
    if [ "$script" = Tools/verify/run-cli-e2e.sh ]; then continue; fi
    echo "Checking $script"
    record_compile "$script" | sort > "$scratch/actual"
    if ! diff -u "$scratch/expected" "$scratch/actual"; then
        echo "FAIL $script must pass the complete source array from $helper to swiftc" >&2
        exit 1
    fi
done
echo "OK harnesses compile all $(wc -l < "$scratch/expected" | tr -d ' ') app sources"
