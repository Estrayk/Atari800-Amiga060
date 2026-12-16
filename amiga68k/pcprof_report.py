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
--mem    T:Atari800.mem, to disassemble the hottest 6502 code.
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


# 6502 opcodes: mnemonic and addressing mode (unofficial ones as "???").
_MODES = {"imp": 1, "acc": 1, "imm": 2, "zp": 2, "zpx": 2, "zpy": 2, "izx": 2,
          "izy": 2, "rel": 2, "abs": 3, "abx": 3, "aby": 3, "ind": 3}
_OPS = {}
for _mn, _codes in {
    "ADC": "69imm 65zp 75zpx 6Dabs 7Dabx 79aby 61izx 71izy",
    "AND": "29imm 25zp 35zpx 2Dabs 3Dabx 39aby 21izx 31izy",
    "ASL": "0Aacc 06zp 16zpx 0Eabs 1Eabx", "BCC": "90rel", "BCS": "B0rel",
    "BEQ": "F0rel", "BIT": "24zp 2Cabs", "BMI": "30rel", "BNE": "D0rel",
    "BPL": "10rel", "BRK": "00imp", "BVC": "50rel", "BVS": "70rel",
    "CLC": "18imp", "CLD": "D8imp", "CLI": "58imp", "CLV": "B8imp",
    "CMP": "C9imm C5zp D5zpx CDabs DDabx D9aby C1izx D1izy",
    "CPX": "E0imm E4zp ECabs", "CPY": "C0imm C4zp CCabs",
    "DEC": "C6zp D6zpx CEabs DEabx", "DEX": "CAimp", "DEY": "88imp",
    "EOR": "49imm 45zp 55zpx 4Dabs 5Dabx 59aby 41izx 51izy",
    "INC": "E6zp F6zpx EEabs FEabx", "INX": "E8imp", "INY": "C8imp",
    "JMP": "4Cabs 6Cind", "JSR": "20abs",
    "LDA": "A9imm A5zp B5zpx ADabs BDabx B9aby A1izx B1izy",
    "LDX": "A2imm A6zp B6zpy AEabs BEaby", "LDY": "A0imm A4zp B4zpx ACabs BCabx",
    "LSR": "4Aacc 46zp 56zpx 4Eabs 5Eabx", "NOP": "EAimp",
    "ORA": "09imm 05zp 15zpx 0Dabs 1Dabx 19aby 01izx 11izy",
    "PHA": "48imp", "PHP": "08imp", "PLA": "68imp", "PLP": "28imp",
    "ROL": "2Aacc 26zp 36zpx 2Eabs 3Eabx", "ROR": "6Aacc 66zp 76zpx 6Eabs 7Eabx",
    "RTI": "40imp", "RTS": "60imp",
    "SBC": "E9imm E5zp F5zpx EDabs FDabx F9aby E1izx F1izy",
    "SEC": "38imp", "SED": "F8imp", "SEI": "78imp",
    "STA": "85zp 95zpx 8Dabs 9Dabx 99aby 81izx 91izy",
    "STX": "86zp 96zpy 8Eabs", "STY": "84zp 94zpx 8Cabs",
    "TAX": "AAimp", "TAY": "A8imp", "TSX": "BAimp", "TXA": "8Aimp",
    "TXS": "9Aimp", "TYA": "98imp"}.items():
    for _c in _codes.split():
        _OPS[int(_c[:2], 16)] = (_mn, _c[2:])


def disassemble(mem, pc):
    """One 6502 instruction at pc: (length, text)."""
    op = mem[pc]
    mn, mode = _OPS.get(op, ("???", "imp"))
    n = _MODES[mode]
    b1 = mem[(pc + 1) & 0xffff]
    w = b1 | (mem[(pc + 2) & 0xffff] << 8)
    arg = {"imp": "", "acc": "A", "imm": "#$%02X" % b1, "zp": "$%02X" % b1,
           "zpx": "$%02X,X" % b1, "zpy": "$%02X,Y" % b1, "izx": "($%02X,X)" % b1,
           "izy": "($%02X),Y" % b1, "abs": "$%04X" % w, "abx": "$%04X,X" % w,
           "aby": "$%04X,Y" % w, "ind": "($%04X)" % w,
           "rel": "$%04X" % ((pc + 2 + (b1 - 256 if b1 & 0x80 else b1)) & 0xffff)}[mode]
    raw = " ".join("%02X" % mem[(pc + i) & 0xffff] for i in range(n))
    return n, "%04X  %-9s %s %s" % (pc, raw, mn, arg)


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
    ap.add_argument("--mem")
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
    outside, pc6502 = collections.Counter(), collections.Counter()
    for line in open(args.profile, encoding="latin-1"):
        if line.startswith("#"):
            header.append(line.strip())
            continue
        if line.startswith("outside "):
            _, address, count = line.split()
            outside[int(address, 16)] += int(count)
            continue
        if line.startswith("pc6502 "):
            _, address, count = line.split()
            pc6502[int(address, 16)] += int(count)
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

    if outside:
        all_outside = sum(outside.values())
        print("\noutside the executable (user mode): %d samples; resolve with amiga_where" % all_outside)
        for address, count in outside.most_common(args.top):
            print("  $%08X %8d %6.2f%% of outside" % (address, count, 100.0 * count / all_outside))

    if pc6502:
        all_6502 = sum(pc6502.values())
        print("\n6502 PC while inside CPU_GO: %d samples" % all_6502)
        for address, count in pc6502.most_common(args.top):
            print("  $%04X %8d %6.2f%%" % (address, count, 100.0 * count / all_6502))
        if args.mem:
            mem = open(args.mem, "rb").read()
            if len(mem) >= 65536:
                # Disassemble around the hottest addresses, merging nearby ones.
                hot = sorted(a for a, _ in pc6502.most_common(24))
                shown = set()
                print("\nhot 6502 code (count per instruction start):")
                for start in hot:
                    if start in shown:
                        continue
                    print("")
                    end = start + 24
                    pc = start
                    while pc < end:
                        n, text = disassemble(mem, pc)
                        shown.add(pc)
                        print("  %8s  %s" % (pc6502.get(pc, "") or "", text))
                        pc = (pc + n) & 0xffff


if __name__ == "__main__":
    main()
