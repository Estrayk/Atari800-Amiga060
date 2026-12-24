# Atari800 for Amiga 68060

Version **7.3.1.4** is an AmigaOS port of Atari800 7.3.1. It supports
P96 RTG and PAL AGA output, with POKEY audio played
through Paula DMA by default. Use `-ahi` or the `AHI` icon Tool Type
for AHI Direct with the Unit 0 settings and centred mono audio.
It needs a 68060 (or a compatible accelerator such as
PiStorm/Emu68 or Vampire). With mmu.library installed, XE memory banks are
switched through the MMU; without it they are copied.

Since 7.3.1.4 the 6502 is emulated by a new core written in assembly for
the 68060, [cpu6502_060.asm](amiga68k/cpu6502_060.asm). It is cycle-exact
and gives the same screen and memory as Atari800's C core in every frame
of the ten demos and games it was checked with. On a 93 MHz 68060 the core
alone is 1.8 times as fast as the Falcon core used before; whole programs
gain about 3 to 6 %, because most of a frame's time goes to drawing.

The Amiga executable is [Atari800-RTG](amiga68k/Atari800-RTG). Download
the executable and the [Amiga readme](amiga68k/Atari800-RTG.readme)
into the same directory on your Amiga. Press F1 for the emulator menu
and F10 to exit. The readme describes video modes, Workbench Tool Types,
and refresh-rate settings.

Altirra replacement firmware is built in. Original Atari ROMs and games
are supplied separately by the user.

## Build on Windows

Use the Amiga GCC toolchain with libnix and vasmm68k_mot:

```powershell
.\amiga68k\build-rtg.ps1 -ToolchainBin <path-to-toolchain-bin>
```

The build produces `amiga68k/Atari800-RTG`. On Linux, `amiga68k/build-rtg.sh`
does the same (see the comments at its top for its variables).

Both scripts can still build the previous 6502 core, adapted from the Atari
Falcon port: use `-Core falcon` with `build-rtg.ps1` or `CORE=falcon` with
`build-rtg.sh`. The 6502 program counter histogram of `-pcprof` needs it.

## License and credits

See [COPYING](COPYING), [NOTICE.md](NOTICE.md), and the
[upstream credits](DOC/CREDITS).
