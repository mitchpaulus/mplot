#!/usr/bin/env python3
"""Summarizes `profile --sample` output: hot.py BINARY < SAMPLES

Shows the share of cycles per function as compiled, then per source line with inlined code put where it was written.
"""
import collections, subprocess, sys

samples = [(a, int(n)) for a, n in (l.split() for l in sys.stdin)]
total = sum(n for _, n in samples) or 1
out = subprocess.run(["llvm-symbolizer", "--obj=" + sys.argv[1], "--output-style=GNU", "-f", "-i", "-a"],
                     input="\n".join("0x" + a for a, _ in samples), capture_output=True, text=True).stdout
frames, blocks = None, []
for line in out.splitlines():
    if line.startswith("0x"):
        frames = []
        blocks.append(frames)
    elif frames is not None and line:
        frames.append(line)
outer, lines = collections.Counter(), collections.Counter()
for (_, n), f in zip(samples, blocks):
    names, places = f[0::2], f[1::2]
    if not names: continue
    outer[names[-1]] += n
    lines[names[0].split("__")[0][:60] + "  " + places[0].split("/")[-1].split(" ")[0]] += n
print(f"{total} samples")
for title, counter in (("function", outer), ("line", lines)):
    print(f"-- by {title}")
    for k, n in counter.most_common(14):
        print(f"{100 * n / total:6.1f}%  {k}")
