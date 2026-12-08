#!/usr/bin/env python3
"""Summarise T:Atari800.pcprof by function.

Build with:  build-rtg.ps1 ... -ProfileMap   (writes <exe>.map)
Then:        m68k-amigaos-nm -n amiga68k/cpu-amiga.o > cpu.sym
             python pcprof_report.py Atari800.pcprof --map Atari800-RTG.map \
                 --hunk 3=cpu.sym [--top 40]

--map    GNU ld map of the executable; names every function of the code hunk
         (hunk 0), static ones included when built with -ffunction-sections.
--nm     alternative for hunk 0: m68k-amigaos-nm -n of the executable.
--hunk N=FILE  nm -n listing of an object that forms hunk N on its own, such
         as the assembler 6502 core (hunk 3 in the current build).
"""
import argparse
import bisect
import collections
import re


def symbols_from_map(path):
    """(offset, name) pairs relative to the start of the .text output section."""
    symbols, base, in_text, pending = [], None, False, None
    section_line = re.compile(r"^\s+0x([0-9a-fA-F]+)\s+0x[0-9a-fA-F]+\s+\S")
    symbol_line = re.compile(r"^\s+0x([0-9a-fA-F]+)\s+([A-Za-z_.$][\w.$]*)\s*$")
    for line in open(path, encoding="latin-1"):
        line = line.rstrip("\n")
        if line and not line[0].isspace():
            parts = line.split()
            in_text = parts[0] == ".text"
            if in_text and len(parts) >= 2 and parts[1].startswith("0x"):
                base = int(parts[1], 16)
            pending = None
            continue
        if not in_text:
            continue
        stripped = line.strip()
        if stripped.startswith(".text"):
            parts = stripped.split()
            name = parts[0][6:] if parts[0].startswith(".text.") else None
            if len(parts) >= 3 and parts[1].startswith("0x"):
                if name:
                    symbols.append((int(parts[1], 16), name))
                pending = None
            else:
                pending = name
            continue
        if pending is not None:
            m = section_line.match(line)
            if m:
                symbols.append((int(m.group(1), 16), pending))
            pending = None
            continue
        m = symbol_line.match(line)
        if m:
            symbols.append((int(m.group(1), 16), m.group(2)))
    if base is None:
        base = min(a for a, _ in symbols) if symbols else 0
    return sorted((a - base, n) for a, n in symbols if a >= base)


def symbols_from_nm(path):
    symbols = []
    for line in open(path, encoding="latin-1"):
        parts = line.split()
        if len(parts) == 3 and parts[1] in "Tt":
            symbols.append((int(parts[0], 16), parts[2]))
    return sorted(symbols)


def resolve(symbols, offset):
    addresses = [a for a, _ in symbols]
    i = bisect.bisect_right(addresses, offset) - 1
    if i < 0:
        return "?", offset
    return symbols[i][1], offset - symbols[i][0]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("profile")
    ap.add_argument("--map")
    ap.add_argument("--nm")
    ap.add_argument("--hunk", action="append", default=[])
    ap.add_argument("--top", type=int, default=40)
    args = ap.parse_args()

    tables = {}
    if args.map:
        tables[0] = symbols_from_map(args.map)
    elif args.nm:
        tables[0] = symbols_from_nm(args.nm)
    for item in args.hunk:
        hunk, path = item.split("=", 1)
        tables[int(hunk)] = symbols_from_nm(path)

    header, per_hunk = [], collections.Counter()
    functions, spots = collections.Counter(), collections.Counter()
    for line in open(args.profile, encoding="latin-1"):
        if line.startswith("#"):
            header.append(line.strip())
            continue
        hunk, offset, count = line.split()
        hunk, offset, count = int(hunk), int(offset, 16), int(count)
        per_hunk[hunk] += count
        if hunk in tables:
            name, delta = resolve(tables[hunk], offset)
        else:
            name, delta = "hunk%d" % hunk, offset
        functions["%d:%s" % (hunk, name)] += count
        spots["%d:%s+$%x" % (hunk, name, delta)] += count

    total = sum(per_hunk.values())
    print("\n".join(header))
    print("samples in hunks:", dict(per_hunk), "total", total)
    print("\n%-44s %8s %6s" % ("hunk:function", "samples", "%"))
    for name, count in functions.most_common(args.top):
        print("%-44s %8d %6.2f" % (name, count, 100.0 * count / total))
    print("\nhottest 16-byte spots")
    for name, count in spots.most_common(args.top):
        print("%-44s %8d %6.2f" % (name, count, 100.0 * count / total))


if __name__ == "__main__":
    main()
