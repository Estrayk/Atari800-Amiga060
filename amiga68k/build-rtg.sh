#!/bin/sh
# Linux/macOS equivalent of build-rtg.ps1.
#
#   amiga68k/build-rtg.sh [options]
#     TOOLCHAIN=/opt/amiga/bin   directory with m68k-amigaos-gcc and vasmm68k_mot
#     OUTPUT=Atari800-RTG        executable name, written to amiga68k/
#     OPT=-O2                    optimisation flags
#     CORE=060                   6502 core: 060 (cpu6502_060.asm) or falcon (cpu-amiga.asm)
#     CYCLE_EXACT=1              0 builds without NEW_CYCLE_EXACT (CORE=falcon only)
#     PROFILE_MAP=1              link map + 6502 PC publishing for -pcprof
#     EXTRA_CFLAGS=...           added to the gcc command line
set -e
root=$(cd "$(dirname "$0")" && pwd)
src="$root/../src"
tc=${TOOLCHAIN:-/opt/amiga/bin}
output=${OUTPUT:-Atari800-RTG}
opt=${OPT:--O2}
cycle_exact=${CYCLE_EXACT:-1}
core=${CORE:-060}
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

common=$(awk '/^atari800_SOURCES = /{f=1} /^atari800_LDADD/{f=0} f' "$src/Makefile.am" |
	grep -o '[A-Za-z0-9_/]*\.c' || true)
extra="roms/altirraos_800.c roms/altirraos_xl.c roms/altirra_basic.c
sound.c pokeysnd.c mzpokeysnd.c remez.c input.c statesav.c ui_basic.c ui.c artifact.c colours.c
colours_ntsc.c colours_pal.c colours_external.c screen.c cycle_map.c"
sources=""
for f in $common $extra; do sources="$sources $src/$f"; done

cflags="-m68060 -mcrt=nix20 $opt -std=gnu99 -I$root/rtg -I$root -I$src -DFALCON_CPUASM=1"
asflags="-m68060 -Fhunk -phxass -DMEMORY_MEM_POINTER=1"
if [ "$cycle_exact" = 1 ]; then
	asflags="$asflags -DNEW_CYCLE_EXACT=1"
else
	# config.h defines NEW_CYCLE_EXACT; a copy without it goes first on the path
	mkdir -p "$work/rtg"
	grep -v 'define NEW_CYCLE_EXACT' "$root/rtg/config.h" > "$work/rtg/config.h"
	cflags="-I$work/rtg $cflags"
	asflags="$asflags -DNEW_CYCLE_EXACT=0"
fi
if [ "${PROFILE_MAP:-0}" = 1 ]; then
	asflags="$asflags -DPC6502_SAMPLE=1"
	cflags="$cflags -ffunction-sections -Wl,-Map=$root/$output.map"
fi

if [ "$core" = falcon ]; then
	"$tc/vasmm68k_mot" $asflags -quiet -o "$root/cpu-amiga.o" "$root/cpu-amiga.asm"
else
	[ "$cycle_exact" = 1 ] || { echo "CYCLE_EXACT=0 needs CORE=falcon" >&2; exit 1; }
	cflags="$cflags -DCPU6502_060=1"
	"$tc/vasmm68k_mot" -m68060 -Fhunk -phxass -DATARI800=1 -quiet -o "$root/cpu-amiga.o" "$root/cpu6502_060.asm"
fi
"$tc/vasmm68k_mot" -m68060 -Fhunk -phxass -quiet -o "$root/c2p1x1_8_c5_040.o" "$root/c2p1x1_8_c5_040.s"
platform="$root/rtg.c $root/paula.c"
[ -f "$root/xebank.c" ] && platform="$platform $root/xebank.c"
[ -f "$root/pcprof.c" ] && platform="$platform $root/pcprof.c"
[ -f "$root/fastmem.c" ] && platform="$platform $root/fastmem.c"
"$tc/m68k-amigaos-gcc" $cflags ${EXTRA_CFLAGS:-} $sources $platform \
	"$root/cpu-amiga.o" "$root/c2p1x1_8_c5_040.o" -lm -o "$root/$output"
echo "built $root/$output"
