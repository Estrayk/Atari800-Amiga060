#!/usr/bin/env python3
"""Summarise T:Atari800.pcprof by function.

usage: m68k-amigaos-nm -n Atari800-RTG > symbols.txt
       python pcprof_report.py Atari800.pcprof symbols.txt [top]

Offsets are relative to the start of each hunk, and the code hunk is
hunk 0. Symbols come from nm on the same, unstripped executable.
"""
import bisect
import collections
import sys


def main():
    prof_path, nm_path = sys.argv[1], sys.argv[2]
    top = int(sys.argv[3]) if len(sys.argv) > 3 else 40

    symbols = []
    for line in open(nm_path, encoding="latin-1"):
        parts = line.split()
        if len(parts) == 3 and parts[1] in "Tt":
            symbols.append((int(parts[0], 16), parts[2]))
    symbols.sort()
    addresses = [a for a, _ in symbols]

    header, per_hunk = [], collections.Counter()
    functions, buckets = collections.Counter(), collections.Counter()
    for line in open(prof_path, encoding="latin-1"):
        if line.startswith("#"):
            header.append(line.strip())
            continue
        hunk, offset, count = line.split()
        hunk, offset, count = int(hunk), int(offset, 16), int(count)
        per_hunk[hunk] += count
        if hunk != 0:
            continue
        i = bisect.bisect_right(addresses, offset) - 1
        name = symbols[i][1] if i >= 0 else "?"
        functions[name] += count
        buckets[(name, offset - (addresses[i] if i >= 0 else 0))] += count

    total = sum(per_hunk.values())
    print("\n".join(header))
    print("samples in hunks:", dict(per_hunk))
    print("\n%-40s %8s %6s" % ("function (hunk 0)", "samples", "%"))
    for name, count in functions.most_common(top):
        print("%-40s %8d %6.2f" % (name, count, 100.0 * count / total))
    print("\nhottest 16-byte spots: function+offset")
    for (name, offset), count in buckets.most_common(top):
        print("%-40s %8d %6.2f" % ("%s+$%x" % (name, offset), count, 100.0 * count / total))


if __name__ == "__main__":
    main()
