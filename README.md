# Atari800 for Amiga 68060

Version **7.3.1.2** is an AmigaOS port of Atari800 7.3.1. It supports
P96 RTG and experimental PAL AGA output, with POKEY audio played
through Paula DMA by default. Use `-ahi` or the `AHI` icon Tool Type
for AHI Direct with the Unit 0 settings and centred mono audio.
It needs a 68060 (or a compatible accelerator such as
PiStorm/Emu68 or Vampire). With mmu.library installed, XE memory banks are
switched through the MMU; without it they are copied.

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

## License and credits

See [COPYING](COPYING), [NOTICE.md](NOTICE.md), and the
[upstream credits](DOC/CREDITS).
