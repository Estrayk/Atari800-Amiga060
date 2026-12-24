param([Parameter(Mandatory)][string]$ToolchainBin, [int]$SmokeFrames = 0, [switch]$ProfileMap, [ValidateSet('060','falcon')][string]$Core = '060')
$ErrorActionPreference = 'Stop'
$root = $PSScriptRoot
$src = Join-Path $root '../src'
$tc = (Resolve-Path -LiteralPath $ToolchainBin).Path
$env:PATH = "$tc;$env:PATH"
$env:TEMP = $root
$env:TMP = $root
$makefile = Get-Content -Raw (Join-Path $src 'Makefile.am')
$common = [regex]::Match($makefile,'(?ms)^atari800_SOURCES = .*?(?=^atari800_LDADD)').Value
$files = [regex]::Matches($common,'[\w/]+\.c\b').Value + @(
    'roms/altirraos_800.c','roms/altirraos_xl.c','roms/altirra_basic.c',
    'sound.c','pokeysnd.c','mzpokeysnd.c','remez.c','input.c','statesav.c','ui_basic.c','ui.c','artifact.c','colours.c',
    'colours_ntsc.c','colours_pal.c','colours_external.c','screen.c','cycle_map.c')
$sources = $files | ForEach-Object { Join-Path $src $_ }
$output = 'Atari800-RTG'
$flags = @()
$cpuObject = Join-Path $root 'cpu-amiga.o'
$cpuFlags = @()
if ($ProfileMap) { $cpuFlags += '-DPC6502_SAMPLE=1' }
if ($Core -eq 'falcon') {
    & "$tc\vasmm68k_mot.exe" -m68060 -Fhunk -phxass -DNEW_CYCLE_EXACT=1 -DMEMORY_MEM_POINTER=1 @cpuFlags -o $cpuObject "$root/cpu-amiga.asm"
} else {
    $flags += '-DCPU6502_060=1'
    & "$tc\vasmm68k_mot.exe" -m68060 -Fhunk -phxass -DATARI800=1 -o $cpuObject "$root/cpu6502_060.asm"
}
if ($LASTEXITCODE) { exit $LASTEXITCODE }
$c2pObject = Join-Path $root 'c2p1x1_8_c5_040.o'
& "$tc\vasmm68k_mot.exe" -m68060 -Fhunk -phxass -o $c2pObject "$root/c2p1x1_8_c5_040.s"
if ($LASTEXITCODE) { exit $LASTEXITCODE }
if ($ProfileMap) {
    # Each function in its own section, so the link map names static
    # functions too; pcprof_report.py reads the map.
    $flags += '-ffunction-sections'
    $flags += "-Wl,-Map=$root/$output.map"
}
if ($SmokeFrames -gt 0) {
    $flags += "-DAMIGA_SMOKE_FRAMES=$SmokeFrames"
    $output += '-Test'
}
& "$tc\m68k-amigaos-gcc.exe" -m68060 -mcrt=nix20 -O2 -std=gnu99 "-I$root/rtg" "-I$root" "-I$src" -DFALCON_CPUASM=1 @flags @sources "$root/rtg.c" "$root/paula.c" "$root/pcprof.c" "$root/xebank.c" "$root/fastmem.c" $cpuObject $c2pObject -lm -o "$root/$output"
exit $LASTEXITCODE






