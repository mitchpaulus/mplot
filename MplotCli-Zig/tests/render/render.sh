#!/bin/bash
# Draws every script here as png, svg and eps, and fails if one of them gives an error, a warning or an empty image.
#     tests/render/render.sh [MPLOT] [OUTPUT_DIRECTORY]
set -u
here=$(cd "$(dirname "$0")" && pwd)
mplot=$(realpath "${1:-$here/../../zig-out/bin/mplot}")
out=${2:-$here/../../zig-out/render}
mkdir -p "$out" && cd "$out" || exit 1
failed=0
count=0
for script in "$here"/*.mplot; do
    name=$(basename "$script" .mplot)
    for type in png svg eps; do
        # The fourth and fifth argument name the files of the script with two plots.
        errors=$("$mplot" --output-type $type -s "First argument" -s "Second argument" -s "Third argument" \
            -s "multi_1.$type" -s "multi_2.$type" "$script" 2>&1 >"$name.$type")
        file=$name.$type
        [ "$name" = multi ] && file=multi_2.$type
        if [ -n "$errors" ] || [ ! -s "$file" ]; then
            echo "FAILED $name as $type: $errors"
            failed=$((failed + 1))
        fi
        count=$((count + 1))
    done
done
echo "$((count - failed)) of $count drawn in $out"
[ $failed = 0 ]
