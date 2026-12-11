# release.ps1 — build every emu8 deliverable and (optionally) publish them as GitHub releases.
#
# One release per component, each with its own tag so they can be versioned independently:
#   cyd-v<ver>          ESP32 CYD (ESP32-2432S024/028)            firmware .zip
#   jc4827w543-v<ver>   Guition JC4827W543 (ESP32-S3)             firmware .zip
#   jc1060p470-v<ver>   Guition JC1060P470 (ESP32-P4)             firmware .zip
#   picocalc-v<ver>     ClockworkPi PicoCalc (Pico 2 RP2350 + Pico RP2040)  .uf2 files
#   desktop-v<ver>      Windows desktop (SDL2) build              portable .zip
#   sdmanager-v<ver>    USB-serial SD card manager (Windows .exe + web app/CLI .zip)
#
#   pwsh tools/release.ps1 -Version 1.0.0                         # build everything into dist/v1.0.0
#   pwsh tools/release.ps1 -Version 1.0.0 -Targets picocalc,desktop
#   pwsh tools/release.ps1 -Version 1.0.0 -Publish                # build + create the GitHub releases
#   pwsh tools/release.ps1 -Version 1.0.0 -Publish -SkipBuild     # publish what is already in dist/
#   pwsh tools/release.ps1 -Version 1.2.0 -Targets picocalc -Publish -WhatsNew notes.md   # prepend a changelog
#
# Needs the same one-time toolchain setup as the VS Code tasks (see README "Software prerequisites",
# src/shared/p4/README.md for the isolated P4 core, and MSYS2 MINGW32 with SDL2 for the desktop).
# -Publish needs `gh` logged in and HEAD pushed to origin (the tags are created on the HEAD commit).
param(
  [Parameter(Mandatory)] [string]$Version,
  [string[]]$Targets = @('cyd','jc4827w543','jc1060p470','picocalc','desktop','sdmanager'),
  [switch]$Publish,
  [switch]$SkipBuild,
  [switch]$Draft,
  [string]$WhatsNew,                     # markdown file, added at the top of every published release's notes
  [string]$Msys = 'C:\msys64'
)
$ErrorActionPreference = 'Stop'
$Version = $Version.TrimStart('v')
$ALL = 'cyd','jc4827w543','jc1060p470','picocalc','desktop','sdmanager'
$Targets = @($Targets | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })   # -File passes "a,b" as one string
foreach ($t in $Targets) { if ($ALL -notcontains $t) { throw "unknown target '$t' (valid: $($ALL -join ', '))" } }
$repo    = (Resolve-Path "$PSScriptRoot\..").Path
$sketch  = Join-Path $repo 'emu8'                         # the Arduino sketch folder (emu8.ino + src/)
$out     = Join-Path $repo "dist\v$Version"
$work    = Join-Path $env:LOCALAPPDATA 'emu8-release'     # build trees, outside the sketch folder
New-Item -ItemType Directory -Force $out, $work | Out-Null

$ESP_BOARDS = @{
  cyd = @{
    Name = 'ESP32 CYD (ESP32-2432S024 / 2432S028)'
    Fqbn = 'esp32:esp32:esp32:PSRAM=disabled,PartitionScheme=huge_app,CPUFreq=240,FlashMode=qio,FlashFreq=80,FlashSize=4M,UploadSpeed=921600,LoopCore=1,EventsCore=1,DebugLevel=none'
    Define = ''; Chip = 'esp32'; P4 = $false; BootAddr = '0x1000'
  }
  jc4827w543 = @{
    Name = 'Guition JC4827W543 (ESP32-S3)'
    Fqbn = 'esp32:esp32:esp32s3:PSRAM=opi,PartitionScheme=huge_app,CPUFreq=240,FlashMode=qio,FlashSize=4M,UploadSpeed=921600,USBMode=default,CDCOnBoot=default,DebugLevel=none'
    Define = '-DBOARD_JC4827W543'; Chip = 'esp32s3'; P4 = $false; BootAddr = '0x0'
  }
  jc1060p470 = @{
    Name = 'Guition JC1060P470 (ESP32-P4)'
    Fqbn = 'esp32:esp32:esp32p4:PSRAM=enabled,FlashSize=16M,PartitionScheme=huge_app,DebugLevel=none'
    Define = '-DBOARD_JC1060P470'; Chip = 'esp32p4'; P4 = $true
  }
}
$PICO_BOARDS = @(
  @{ Tag = 'rp2350'; Name = 'Pico 2 (RP2350)'
     Fqbn = 'rp2040:rp2040:rpipico2:arch=arm,os=freertos,freq=250,flash=4194304_65536,usbstack=picosdk,opt=Optimize2,exceptions=Enabled'
     # Flash writes go through pico_shim.cpp, which puts fast XIP back afterwards (see there).
     LinkFlags = '-Wl,--wrap=flash_range_erase -Wl,--wrap=flash_range_program' }
  @{ Tag = 'rp2040'; Name = 'Pico (RP2040)'
     Fqbn = 'rp2040:rp2040:rpipico:os=freertos,freq=250,flash=2097152_65536,usbstack=picosdk,opt=Optimize2,exceptions=Enabled' }
)

$PICOCALC_P4_FQBN = 'esp32:esp32:esp32p4:PSRAM=enabled,FlashSize=16M,ChipVariant=postv3,PartitionScheme=huge_app,DebugLevel=error'

function Invoke-Arduino([string]$Fqbn, [string]$Flags, [string]$BuildDir, [string]$OutDir, [hashtable]$Env = @{}, [string]$LinkFlags = '') {
  $saved = @{}
  foreach ($k in $Env.Keys) { $saved[$k] = [Environment]::GetEnvironmentVariable($k); [Environment]::SetEnvironmentVariable($k, $Env[$k]) }
  try {
    if (Test-Path $OutDir) { Remove-Item -Recurse -Force $OutDir }
    $cmd = @('compile', '--fqbn', $Fqbn, '--build-path', $BuildDir, '--output-dir', $OutDir,
             '--build-property', 'compiler.optimization_flags=-O2')
    if ($Flags) {
      $cmd += @('--build-property', "compiler.cpp.extra_flags=$Flags", '--build-property', "compiler.c.extra_flags=$Flags")
    }
    if ($LinkFlags) { $cmd += @('--build-property', "compiler.c.elf.extra_flags=$LinkFlags") }
    # Compiler warnings go to stderr, which Windows PowerShell 5.1 turns into terminating errors under
    # 'Stop' whenever the output is redirected; the exit code is what says whether it failed.
    $ErrorActionPreference = 'Continue'
    & arduino-cli @cmd $sketch 2>&1 | ForEach-Object { "$_" }
    $ErrorActionPreference = 'Stop'
    if ($LASTEXITCODE) { throw "arduino-cli compile failed for $Fqbn" }
  } finally {
    foreach ($k in $saved.Keys) { [Environment]::SetEnvironmentVariable($k, $saved[$k]) }
  }
}

function New-Zip([string]$Dir, [string]$Zip) {
  if (Test-Path $Zip) { Remove-Item -Force $Zip }
  # Windows' bsdtar, not Compress-Archive: PowerShell 5.1 stores entry names with backslashes, which
  # unzip on macOS/Linux turns into literal "dir\file" names instead of folders.
  & "$env:SystemRoot\System32\tar.exe" -a -cf $Zip -C $Dir *
  if ($LASTEXITCODE) { throw "zip failed: $Zip" }
  Write-Host "  -> $Zip"
}

# ---------------------------------------------------------------------------------------------
# Builders. Each returns the list of asset files to attach to its release.
# ---------------------------------------------------------------------------------------------
function Build-Esp([string]$key) {
  $b   = $ESP_BOARDS[$key]
  $bin = Join-Path $work "$key-out"
  $isoEnv = @{}
  if ($b.P4) {
    $isoEnv = @{ ARDUINO_DIRECTORIES_DATA = "$HOME\.emu6502-p4\data"; ARDUINO_DIRECTORIES_USER = "$HOME\.emu6502-p4\user" }
  }
  Invoke-Arduino $b.Fqbn $b.Define (Join-Path $work "$key-build") $bin $isoEnv

  $pkg = Join-Path $work "$key-pkg"
  if (Test-Path $pkg) { Remove-Item -Recurse -Force $pkg }
  New-Item -ItemType Directory $pkg | Out-Null
  $merged = Get-ChildItem $bin -Filter '*.merged.bin' | Select-Object -First 1
  if (-not $merged) {
    # Arduino-ESP32 2.0.x does not emit a merged image (3.x does), so build one with the core's own
    # esptool from the same four pieces, offsets and flash settings that `arduino-cli upload` writes.
    $core    = "$env:LOCALAPPDATA\Arduino15\packages\esp32"
    $esptool = Get-ChildItem "$core\tools\esptool_py" -Recurse -Filter 'esptool.exe' | Select-Object -First 1
    $bootApp = Get-ChildItem "$core\hardware\esp32" -Recurse -Filter 'boot_app0.bin' | Select-Object -First 1
    if (-not $esptool -or -not $bootApp) { throw "esptool.exe / boot_app0.bin not found under $core" }
    $mergedPath = Join-Path $bin 'emu8.ino.merged.bin'
    & $esptool.FullName --chip $b.Chip merge_bin -o $mergedPath --flash_mode dio --flash_freq 80m --flash_size 4MB `
        $b.BootAddr (Join-Path $bin 'emu8.ino.bootloader.bin') 0x8000 (Join-Path $bin 'emu8.ino.partitions.bin') `
        0xe000 $bootApp.FullName 0x10000 (Join-Path $bin 'emu8.ino.bin')
    if ($LASTEXITCODE) { throw "esptool merge_bin failed for $key" }
    $merged = Get-Item $mergedPath
  }
  foreach ($part in 'bootloader', 'partitions') {
    $f = Get-ChildItem $bin -Filter "*.$part.bin" | Select-Object -First 1
    if ($f) { Copy-Item $f.FullName (Join-Path $pkg "$part.bin") }
  }
  Copy-Item (Join-Path $bin 'emu8.ino.bin') (Join-Path $pkg 'emu8.ino.bin')
  @"
emu8 v$Version for $($b.Name)

Easiest: flash emu8-$key-v$Version-merged.bin (a separate download on the release page) at 0x0.
  esptool.py --chip $($b.Chip) --baud 921600 write_flash 0x0 emu8-$key-v$Version-merged.bin
or open https://espressif.github.io/esptool-js/ in Chrome/Edge, connect, add the merged .bin at
address 0x0 and click Program.

This zip holds the separate pieces: emu8.ino.bin is the application alone (for OTA, or for
flashing at 0x10000 over an existing huge_app layout); bootloader.bin / partitions.bin are the
matching bootloader and partition table.
"@ | Set-Content -Encoding utf8 (Join-Path $pkg 'FLASHING.txt')
  $zip = Join-Path $out "emu8-$key-v$Version-parts.zip"
  New-Zip $pkg $zip
  $mergedOut = Join-Path $out "emu8-$key-v$Version-merged.bin"
  Copy-Item $merged.FullName $mergedOut -Force
  return @($zip, $mergedOut)
}

function Build-PicoCalc {
  $assets = @()
  # PicoMultiLoader app folder (tools/pml-app, PicoMultiLoader docs/apps.md): emu8/ with app.ini,
  # icon.bmp, both .uf2 files and the P4 .bin under fixed names, so unzipping a new release over it upgrades.
  $pml = Join-Path $work 'picocalc-pml\emu8'
  if (Test-Path (Split-Path $pml)) { Remove-Item -Recurse -Force (Split-Path $pml) }
  New-Item -ItemType Directory -Force $pml | Out-Null
  foreach ($p in $PICO_BOARDS) {
    $bin = Join-Path $work "picocalc-$($p.Tag)-out"
    $flags = "-DBOARD_PICOCALC -DEMU8_VERSION=$Version -I$sketch/src/picocalc/pico_shim"   # version: binfo_picocalc.c
    Invoke-Arduino $p.Fqbn $flags (Join-Path $work "picocalc-$($p.Tag)-build") $bin -LinkFlags $p.LinkFlags
    $uf2 = Join-Path $out "emu8-picocalc-$($p.Tag)-v$Version.uf2"
    Copy-Item (Join-Path $bin 'emu8.ino.uf2') $uf2 -Force
    Copy-Item (Join-Path $bin 'emu8.ino.uf2') (Join-Path $pml "emu8-$($p.Tag).uf2")
    Write-Host "  -> $uf2"
    $assets += $uf2
  }
  # Waveshare ESP32-P4-WIFI6 in the Pico socket: same isolated P4 core as the JC1060P470, v3.x silicon
  # (ChipVariant=postv3; a prev3 build boot-loops). PicoMultiLoader's P4 loader takes plain .bin files.
  $bin = Join-Path $work 'picocalc-p4-out'
  Invoke-Arduino $PICOCALC_P4_FQBN '-DBOARD_PICOCALC_P4' (Join-Path $work 'picocalc-p4-build') $bin `
      @{ ARDUINO_DIRECTORIES_DATA = "$HOME\.emu6502-p4\data"; ARDUINO_DIRECTORIES_USER = "$HOME\.emu6502-p4\user" }
  $app = Join-Path $out "emu8-picocalc-p4-v$Version.bin"
  $full = Join-Path $out "emu8-picocalc-p4-v$Version-merged.bin"
  Copy-Item (Join-Path $bin 'emu8.ino.bin') $app -Force
  Copy-Item (Join-Path $bin 'emu8.ino.merged.bin') $full -Force
  Copy-Item (Join-Path $bin 'emu8.ino.bin') (Join-Path $pml 'emu8-p4.bin')
  Write-Host "  -> $app"; Write-Host "  -> $full"
  $assets += $app, $full

  $ini = (Get-Content -Raw (Join-Path $repo 'tools\pml-app\app.ini')) -replace '(?m)^(version\s*=\s*).*$', "`${1}$Version"
  [IO.File]::WriteAllText((Join-Path $pml 'app.ini'), $ini)   # ASCII, no BOM: the loader reads it raw
  Copy-Item (Join-Path $repo 'tools\pml-app\icon.bmp') $pml
  $zip = Join-Path $out "emu8-picocalc-pml-v$Version.zip"
  New-Zip (Split-Path $pml) $zip
  $assets += $zip

  return $assets
}

function Build-Desktop {
  $bash  = Join-Path $Msys 'usr\bin\bash.exe'
  $bdir  = (Join-Path $work 'desktop-build') -replace '\\', '/'
  $src   = $repo -replace '\\', '/'
  $env:MSYSTEM = 'MINGW32'; $env:CHERE_INVOKING = '1'
  & $bash -lc "cmake -G 'Unix Makefiles' -S '$src' -B '$bdir' -DCMAKE_BUILD_TYPE=Release -DEMU_M32=OFF -DEMU_PORTABLE=ON && make -C '$bdir' -j8"
  if ($LASTEXITCODE) { throw 'desktop build failed' }

  $pkg = Join-Path $work 'desktop-pkg\emu8'
  if (Test-Path (Split-Path $pkg)) { Remove-Item -Recurse -Force (Split-Path $pkg) }
  New-Item -ItemType Directory -Force $pkg | Out-Null
  $bwin = Join-Path $work 'desktop-build'
  Copy-Item (Join-Path $bwin 'emu8.exe') $pkg
  Copy-Item (Join-Path $bwin 'emu8-picocalc.exe') $pkg
  Get-ChildItem $bwin -Filter '*.dll' | Copy-Item -Destination $pkg
  New-Item -ItemType Directory -Force (Join-Path $pkg 'sdcard\roms') | Out-Null
  @"
emu8 v$Version -- Windows desktop build (SDL2)

Run emu8.exe. Device menu: pick the board to simulate -- CYD (320x240), ESP32-S3 (480x272),
ESP32-P4 (1024x600), or the PicoCalc RP2040 / RP2350 (emu8-picocalc.exe: the device drawn on screen,
its keys clickable; your PC keyboard types on it too). Or start with --device=<cyd|s3|p4|picocalc-rp2040|picocalc-rp2350>.

The emulated SD card is the sdcard\ folder next to it: put disk/cartridge images
there (any sub-folder), and download the system ROMs listed under "ROM sources"
(https://github.com/hexadevti/emu8#rom-sources) into sdcard\roms\ exactly as on a real card --
the Apple II, C64, MSX, ColecoVision, ZX Spectrum and PC-XT cores need them. Set EMU_SD_DIR to use a different folder, and
EMU_PLATFORM=<apple2|c64|nes|atari|msx|sms|coleco|zx|pcxt> to boot a system directly.

Settings persist to eeprom.bin / imgui.ini (imgui-picocalc.ini) / emu8-device.cfg next to the .exe.
Keys: F10 settings + file browser, F11 / F12 platform reset / menu.

This build is primarily a debug/development target; the ESP32 / PicoCalc firmware is the main product.
"@ | Set-Content -Encoding utf8 (Join-Path $pkg 'README.txt')
  $zip = Join-Path $out "emu8-desktop-windows-v$Version.zip"
  New-Zip (Split-Path $pkg) $zip
  return @($zip)
}

function Build-SdManager {
  $web = Join-Path $repo 'tools\sdmanager\web'
  Push-Location $web
  try {
    & npm ci --no-audit --no-fund; if ($LASTEXITCODE) { throw 'npm ci failed' }
    & npm run build;               if ($LASTEXITCODE) { throw 'vite build failed' }
  } finally { Pop-Location }

  # Windows desktop app: the same web app in Electron, as one portable .exe.
  $desk = Join-Path $repo 'tools\sdmanager\desktop'
  $runAsNode = $env:ELECTRON_RUN_AS_NODE; Remove-Item Env:ELECTRON_RUN_AS_NODE -ErrorAction SilentlyContinue   # set in VS Code terminals
  Push-Location $desk
  try {
    & npm ci --no-audit --no-fund; if ($LASTEXITCODE) { throw 'npm ci (desktop) failed' }
    & npm run dist -- "-c.extraMetadata.version=$Version"; if ($LASTEXITCODE) { throw 'electron-builder failed' }
  } finally { Pop-Location; if ($runAsNode) { $env:ELECTRON_RUN_AS_NODE = $runAsNode } }
  $exe = Join-Path $out "emu8-sdmanager-v$Version-windows.exe"
  Copy-Item (Join-Path $desk "release\emu8-sdmanager-$Version-portable.exe") $exe -Force

  $pkg = Join-Path $work 'sdmanager-pkg\emu8-sdmanager'
  if (Test-Path (Split-Path $pkg)) { Remove-Item -Recurse -Force (Split-Path $pkg) }
  New-Item -ItemType Directory -Force $pkg | Out-Null
  Copy-Item -Recurse (Join-Path $web 'dist') (Join-Path $pkg 'web')
  foreach ($f in 'emu8sd.py', 'README.md', 'PROTOCOL.md') { Copy-Item (Join-Path $repo "tools\sdmanager\$f") $pkg }
  @"
emu8 SD Manager v$Version -- browse/upload/download files on the board's microSD over USB serial.

On the board: pick SD MGR on the system menu (boot splash); it reboots into the file server.

Web app (Chrome / Edge / Opera): web\ is a static site. Web Serial needs https:// or localhost, so
serve it locally, e.g.   python -m http.server 5180 --directory web   then open http://localhost:5180
(or host web\ on any HTTPS static host). Click Connect and pick the board's serial port.

CLI (any OS, Python 3.8+):   pip install pyserial
  python emu8sd.py --port COM5 info
  python emu8sd.py --port COM5 --fast put -r ./roms /roms

Full docs: README.md; wire format: PROTOCOL.md.
"@ | Set-Content -Encoding utf8 (Join-Path $pkg 'START-HERE.txt')
  $zip = Join-Path $out "emu8-sdmanager-v$Version.zip"
  New-Zip (Split-Path $pkg) $zip
  return @($zip, $exe)
}

# ---------------------------------------------------------------------------------------------
# Release notes
# ---------------------------------------------------------------------------------------------
$commit = (git -C $repo rev-parse HEAD).Trim()
$short  = $commit.Substring(0, 7)
$SDCARD = "**SD card:** FAT32. Download the system ROMs listed under [ROM sources](https://github.com/hexadevti/emu8#rom-sources) into ``/roms/`` on the card (the Apple II, C64, MSX, ColecoVision, ZX Spectrum and PC-XT cores load their system ROMs from ``/roms/``), then add your disk/cartridge images — see [microSD card preparation](https://github.com/hexadevti/emu8#microsd-card-preparation)."
$NOTES = @{
  cyd = @{ Title = "emu8 v$Version — ESP32 CYD"; Body = @"
Firmware for the **ESP32 Cheap Yellow Display** (ESP32-2432S024 2.4″ / ESP32-2432S028 2.8″, ILI9341, no PSRAM).

**Flash:** ``esptool.py --chip esp32 --baud 921600 write_flash 0x0 emu8-cyd-v$Version-merged.bin``, or load the merged ``.bin`` at address ``0x0`` in [esptool-js](https://espressif.github.io/esptool-js/) (Chrome/Edge).
The ``.zip`` also has the app-only ``emu8.ino.bin``, ``bootloader.bin`` and ``partitions.bin``.

Input: PS/2 keyboard + analog joystick; touch on-screen keyboard.

$SDCARD
"@ }
  jc4827w543 = @{ Title = "emu8 v$Version — Guition JC4827W543 (ESP32-S3)"; Body = @"
Firmware for the **Guition JC4827W543** (ESP32-S3, NV3041A 480×272 QSPI, OPI PSRAM).

**Flash:** hold **BOOT**, tap **RST**, release **BOOT**, then ``esptool.py --chip esp32s3 --baud 921600 write_flash 0x0 emu8-jc4827w543-v$Version-merged.bin`` (or use [esptool-js](https://espressif.github.io/esptool-js/) at address ``0x0``). Tap **RST** to run.

Input: USB SNES gamepad / USB keyboard on the native USB port, plus the touch on-screen keyboard.

$SDCARD
"@ }
  jc1060p470 = @{ Title = "emu8 v$Version — Guition JC1060P470 (ESP32-P4)"; Body = @"
Firmware for the **Guition JC1060P470** (ESP32-P4, JD9165 1024×600 MIPI-DSI, 32 MB PSRAM). Built on Arduino-ESP32 core 3.x.

**Flash:** ``esptool.py --chip esp32p4 --baud 921600 write_flash 0x0 emu8-jc1060p470-v$Version-merged.bin`` (or [esptool-js](https://espressif.github.io/esptool-js/) at address ``0x0``).

Input: GT911 touch + on-screen keyboard; USB keyboard/gamepad on the OTG USB-C port.

$SDCARD
"@ }
  picocalc = @{ Title = "emu8 v$Version — ClockworkPi PicoCalc"; Body = @"
Firmware for the **ClockworkPi PicoCalc**. Pick the file that matches the Pico module on your mainboard:

| File | Module |
| --- | --- |
| ``emu8-picocalc-rp2350-v$Version.uf2`` | Raspberry Pi **Pico 2** (RP2350) — all systems, including the experimental PC-XT |
| ``emu8-picocalc-rp2040-v$Version.uf2`` | Raspberry Pi **Pico** (RP2040) — no PC-XT (not enough RAM) |
| ``emu8-picocalc-p4-v$Version.bin`` | Waveshare **ESP32-P4-WIFI6** (chip v3.x) — all systems |

**Install on the ESP32-P4:**
- With [PicoMultiLoader](https://github.com/hexadevti/PicoMultiLoader) for the ESP32-P4: unzip ``emu8-picocalc-pml-v$Version.zip`` into the root of the SD card (its ``emu8/`` folder has the P4 build too) and pick emu8 on Home. Or copy ``emu8-picocalc-p4-v$Version.bin`` to the card, pick it and press ``Enter`` to flash it. From emu8, ``Ctrl``+``Shift``+``Up`` goes back to the loader.
- Without it: ``esptool.py --chip esp32p4 --baud 921600 write_flash 0x0 emu8-picocalc-p4-v$Version-merged.bin`` over the module's USB-C port. This replaces the loader, if you had one.

**Install on a Pico / Pico 2:**
- With [PicoMultiLoader](https://github.com/hexadevti/PicoMultiLoader): unzip ``emu8-picocalc-pml-v$Version.zip`` into the root of the SD card (it makes an ``emu8/`` folder with the Pico, Pico 2 and ESP32-P4 builds; the loader picks the one for your board). emu8 then shows on Home with its icon. From emu8, ``Ctrl``+``Shift``+``Up`` goes back to the loader.
- With the [UF2 Loader](https://github.com/pelrun/uf2loader) (v2.4.1+): copy the ``.uf2`` into ``pico1-apps`` (Pico) or ``pico2-apps`` (Pico 2) on the SD card and pick it in the loader menu. From emu8, ``Ctrl``+``Shift``+``Up`` goes back to that menu.
- Without it: hold **BOOTSEL** while powering on / plugging USB in, then copy the ``.uf2`` onto the ``RPI-RP2`` / ``RP2350`` drive. The board reboots into emu8 by itself. (This replaces the loader, if you had one.)

Controls: ``Ctrl``+``F1`` settings, ``Ctrl``+``Shift``+``F1`` system menu, ``Ctrl``+``Shift``+``F3`` hard reset, ``Ctrl``+``Shift``+``Up`` loader menu (PicoMultiLoader / UF2 Loader) — see the [README](https://github.com/hexadevti/emu8#controls).

$SDCARD
"@ }
  desktop = @{ Title = "emu8 v$Version — Windows desktop"; Body = @"
Portable **Windows** build of emu8 (SDL2 + Dear ImGui). The same emulator cores as the firmware, with the hardware swapped for a desktop window — mainly a development/debug target.

Unzip anywhere and run ``emu8\emu8.exe``. The emulated SD card is the ``sdcard\`` folder next to the exe (override with ``EMU_SD_DIR``); download the system ROMs listed under [ROM sources](https://github.com/hexadevti/emu8#rom-sources) into ``sdcard\roms\`` (the Apple II, C64, ColecoVision, ZX Spectrum and PC-XT cores load their system ROMs from there). ``F10`` opens the settings / file browser.
"@ }
  sdmanager = @{ Title = "emu8 SD Manager v$Version"; Body = @"
Manage the board's **microSD card over USB serial** without removing it — browse, upload (drag & drop, folders), download (zip), rename, delete, reboot.

1. On the board pick **SD MGR** on the system menu; it reboots into the file server.
2. Pick a client:
   - **Windows app** (``emu8-sdmanager-v$Version-windows.exe``): portable, no install — run it and click **Connect**. Windows SmartScreen may warn because the exe is unsigned (*More info* → *Run anyway*).
   - From ``emu8-sdmanager-v$Version.zip``, the **Web app** (``web/``, Chrome / Edge / Opera): serve it on localhost, e.g. ``python -m http.server 5180 --directory web``, open http://localhost:5180 and click **Connect**. Installable as an app.
   - Also in the zip, the **CLI** (``emu8sd.py``, Python 3.8+ with ``pyserial``): ``python emu8sd.py --port COM5 --fast put -r ./roms /roms``

Works with every emu8 board (CYD, JC4827W543, JC1060P470, PicoCalc). Protocol: ``PROTOCOL.md``.
"@ }
}

# ---------------------------------------------------------------------------------------------
$assets = @{}
foreach ($t in $Targets) {
  Write-Host "=== $t ===" -ForegroundColor Cyan
  if ($SkipBuild) {
    $assets[$t] = @(Get-ChildItem $out | Where-Object { $_.Name -like "emu8-$t-*" -or ($t -eq 'sdmanager' -and $_.Name -like 'emu8-sdmanager-*') } |
                    ForEach-Object FullName)
    if (-not $assets[$t]) { throw "no built assets for $t in $out" }
    continue
  }
  switch ($t) {
    'picocalc'  { $assets[$t] = Build-PicoCalc }
    'desktop'   { $assets[$t] = Build-Desktop }
    'sdmanager' { $assets[$t] = Build-SdManager }
    default     { $assets[$t] = Build-Esp $t }
  }
}

if ($Publish) {
  git -C $repo fetch -q origin
  if (-not (git -C $repo branch -r --contains $commit)) { throw "HEAD $short is not pushed to origin; push first" }
  foreach ($t in $Targets) {
    $tag = "$t-v$Version"
    $n = $NOTES[$t]
    $notesFile = Join-Path $work "$t-notes.md"
    $body = $n.Body
    if ($WhatsNew) { $body = "## What's new`n`n" + (Get-Content -Raw -Encoding utf8 $WhatsNew).Trim() + "`n`n---`n`n" + $body }
    [IO.File]::WriteAllText($notesFile, $body + "`n`n---`nBuilt from $short.")   # no BOM
    $ghArgs = @('release', 'create', $tag) + $assets[$t] + @('--title', $n.Title, '--notes-file', $notesFile, '--target', $commit)
    if ($Draft) { $ghArgs += '--draft' }
    Write-Host "Publishing $tag" -ForegroundColor Green
    & gh @ghArgs
    if ($LASTEXITCODE) { throw "gh release create $tag failed" }
  }
}
Write-Host "Done. Artifacts in $out"
