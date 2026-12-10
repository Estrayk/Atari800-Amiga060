# Atari800 for Amiga 68060

Version **7.2.1.9** is an AmigaOS port of Atari800 7.2.1. It supports
Picasso96 RTG and experimental PAL AGA output, with POKEY audio played
through Paula DMA.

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

The build produces `amiga68k/Atari800-RTG`.

## License and credits

See [COPYING](COPYING), [NOTICE.md](NOTICE.md), and the
[upstream credits](DOC/CREDITS).
