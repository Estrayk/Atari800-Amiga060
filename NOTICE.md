# Licenses and credits

## Atari800

This AmigaOS port is based on [Atari800 7.3.1](https://github.com/atari800/atari800/tree/ATARI800_7_3_1), originally written by David Firth and maintained by the Atari800 Development Team. See [the full upstream credits](DOC/CREDITS) and [COPYING](COPYING). The Atari800 code and the derivative port are distributed under the GNU GPL, version 2 or later, subject to the notices in individual files.

Estrayk maintains the AmigaOS 68060 RTG port. The 7.2.1.9 ANTIC and RTG optimization patch and the 7.2.1.10 performance and POKEY sound work were contributed by Claude.

## Components and acknowledgments

- **6502 core for the 68060:** [cpu6502_060.asm](amiga68k/cpu6502_060.asm), used since 7.3.1.4, was written from scratch for this port by Claude.
- **Falcon 6502 core:** Used until 7.3.1.3 and still available as a build option. Karel Rous (Empty Head), Gerhard Janka, and the Atari800 Development Team. The Amiga port adapts the Falcon assembly core. The original source includes its copyright notice, and [the Falcon port documentation](DOC/INSTALL.falcon) records the contributions of Petr Stehlik and Miro Kropacek.
- **POKEY emulation:** Ron Fries wrote the sound core used by the Paula backend. The upstream sources also include Michael Borisov's alternative POKEY engine. See the copyright notices in [pokeysnd.c](src/pokeysnd.c) and [mzpokeysnd.c](src/mzpokeysnd.c).
- **Altirra firmware and character set:** Avery Lee. The firmware in [src/roms](src/roms) is Altirra replacement firmware. Redistribution permissions and copyright dates are recorded in the ROM source files. Keep those notices with copies. See [emuos](emuos) for the firmware source.
- **AGA chunky-to-planar conversion:** Mikael Kalms. The included 8-plane routine is public domain as stated in its source header.
- **Amiga build tools:** [AmigaPorts GCC](https://github.com/AmigaPorts/m68k-amigaos-gcc), its libnix runtime, and vasm. See [build-rtg.ps1](amiga68k/build-rtg.ps1) for the compiler target and build options. AmigaOS and Picasso96 are runtime prerequisites.

## Distribution

Keep the matching source, build script, copyright notices and license texts available to anyone who can download the executable. For a release, link to the exact source tag. The original Atari ROM files and user games are supplied separately by the user.
