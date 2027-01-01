#!/bin/bash
set -e
overrides=(--dpi 192 --font-name Helvetica --font-size 12 --output-type png)
diff <(mplot "${overrides[@]}" overrides.mplot 2>/dev/null) overrides.gnuplot
diff <(mplot "${overrides[@]}" overrides.mplot 2>&1 >/dev/null) overrides.stderr
diff <(mplot -s 'X Label 1' string_args.mplot) string_args.gnuplot
