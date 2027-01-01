#!/bin/bash
# Checks that every CPU level gives the same files, for a build with levels such as `zig build -Dtarget=x86_64-linux`.
# A level that this CPU lacks runs as the best one it has.
#     tests/levels.sh MPLOT OUTPUT_DIRECTORY [OTHER_MPLOT]
# With another program, for example a native build, its files have to be the same too.
set -u
here=$(cd "$(dirname "$0")" && pwd)
mplot=$(realpath "$1")
mkdir -p "$2" && out=$(realpath "$2") || exit 1
other=${3:+$(realpath "$3")}
failed=0
for level in v1 v2 v3 v4; do
    MPLOT_CPU=$level "$here/render/render.sh" "$mplot" "$out/$level" || failed=1
done
[ -n "$other" ] && { "$here/render/render.sh" "$other" "$out/other" || failed=1; }
for directory in v2 v3 v4 ${other:+other}; do
    diff -rq "$out/v1" "$out/$directory" || failed=1
done
[ $failed = 0 ] && echo "All levels agree."
exit $failed
