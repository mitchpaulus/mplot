#!/bin/sh
# Checks the dumps in tests/cases. Extra arguments go to the dump program instead, for example:
#     tests/run.sh --update tests/cases
set -e
cd "$(dirname "$0")/.."
cache="${ZIG_LOCAL_CACHE_DIR:-.zig-cache}"
[ $# -gt 0 ] || set -- --check tests/cases
exec zig run --cache-dir "$cache" --dep script -Mroot=tests/dump.zig -Mscript=src/script.zig -- "$@"
