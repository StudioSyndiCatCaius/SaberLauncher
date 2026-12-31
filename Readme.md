# Saber Game Launcher
![](res/saber.ico)

Saber is a free minimal Game Launcher & Frontend with support for running games off of physical devices & keeping a local curated library.

### Features:
* Detects & run games off of external physical deviced like, CDs, USBs, external Hard Drives, SD cards & more.
* Installs your own BIOS files and libretro cores from a device: put them in `_Saber_/bios/` and `_Saber_/cores/` at its root and play the install card that appears on Home.
* Includes customized retroarch built-in for seemless retro game emulation.
* Emulation settings menu (Settings → Emulation, Game Settings in a game's menu, or Emulation Settings in the in-game overlay): core options in the core's own categories, aspect ratio / integer scaling / smoothing / scanlines / speed, game volume and audio latency, button mapping with a live controller picture and a Map All Buttons wizard, a choice of core per console, and per-game settings (Y switches All Games / This Game).
* Mild support for playing retro games directly of their disc.
* SaberBurner lists the games on your PC (Steam, GOG, ROM folders, Saber's own library), installs more from your Steam & GOG libraries, and burns them onto external devices ready for Saber, with your own mods and artwork. It also installs ports, ROM hacks and PC mods from ModHack's catalog as games of their own. It shows which games support controllers and what's on each drive you plug in. DRM-free Steam games burn like any PC game; the rest become STEAM games, which Steam starts.
* A lua plugin system for add custom launcher features yourself

### Screenshots

| | |
|---|---|
| ![Home](res/screenshots/home.png) Home: inserted games | ![Games](res/screenshots/games.png) Games library |
| ![Apps](res/screenshots/apps.png) Apps | ![Plugins](res/screenshots/plugins.png) Plugins |
| ![Get Plugins](res/screenshots/get_plugins.png) Plugin store | ![Settings](res/screenshots/settings.png) Settings |
 

### Off-The-Disc Play Support

| Symbol | Meaning |
| - | - |
| ✅ | Supported |
| ❌ | Unsupported |
| ➖ | Not applicable |

*Real Disc* = an original disc. *Burned Disc* = a burned copy of a disc (an `.iso` / `.cue` image written to CD/DVD). *File Loading* = ROM files on any drive, including a data disc, USB stick, SD card or external hard drive. Cartridge consoles never had discs, so only File Loading applies to them.

| Console | Real Disc | Burned Disc | File Loading | Note |
| - | - | - | - | - |
| NES | ➖ | ➖ | ✅ | `.nes` |
| Master System | ➖ | ➖ | ✅ | `.sms` |
| PC Engine / TurboGrafx-16 | ➖ | ➖ | ✅ | `.pce`; CD games not supported |
| Mega Drive / Genesis | ➖ | ➖ | ✅ | `.md` `.gen` `.smd` |
| Game Boy | ➖ | ➖ | ✅ | `.gb` |
| Game Gear | ➖ | ➖ | ✅ | `.gg` |
| SNES | ➖ | ➖ | ✅ | `.sfc` `.smc` |
| Sega CD / Saturn / 3DO / PC-FX | ❌ | ❌ | ❌ | RetroArch has cores; Saber doesn't load them yet |
| PlayStation | ✅ | ✅ | ❌ | `.cue` / `.bin` / `.iso` files not loaded yet |
| Nintendo 64 | ➖ | ➖ | ✅ | `.n64` `.z64` `.v64` |
| Game Boy Color | ➖ | ➖ | ✅ | `.gbc` |
| Dreamcast | ❌ | ✅ | ❌ | PC drives can't read pressed GD-ROMs; self-boot CD-Rs only, copied to disk on first play |
| PlayStation 2 | ✅ | ✅ | ❌ | `.iso` files not loaded yet |
| Game Boy Advance | ➖ | ➖ | ✅ | `.gba` |
| GameCube / Wii | ❌ | ❌ | ❌ | RetroArch has a core; Saber doesn't load it yet |
| Nintendo DS | ➖ | ➖ | ✅ | `.nds` |
| PlayStation Portable | ❌ | ✅ | ❌ | PC drives can't read real UMDs; burned game discs only |
| Nintendo 3DS | ➖ | ➖ | ❌ | RetroArch has a core; Saber doesn't load it yet |
| Xbox | ❌ | ❌ | ✅ | `.iso` / `.xiso` images, played in Saber's window by the xemu core (`xemu_libretro.dll`), or by the xemu app (APPS store) without it; needs your own BIOS + MCPX ROM (Install BIOS card). Only the app needs full redump images converted with extract-xiso |
| Xbox 360 | ❌ | ❌ | ✅ | `.iso` disc images, extracted folders (`default.xex`), Arcade / Games on Demand packages, `.zar`; played in Saber's window by the Xenia core (`xenia_edge_libretro.dll`), or by the Xenia app (APPS store) without it. No BIOS needed, no save states |
| Nintendo Switch | ➖ | ➖ | ✅ | `.nsp` / `.xci` / `.nro`, played in Saber's window by the Eden core (`eden_libretro.dll`), or by the Eden app (APPS store) without it. Needs your own console's `prod.keys`; firmware optional, except for Mario Kart 8 Deluxe. Updates, DLC and mods from the Mods menu. No save states |
| PlayStation Vita | ➖ | ➖ | ✅ | NoNpDrm dumps (`.vpk` / `.zip`, or the same files in a folder), played in Saber's window by the Vita3K core (`vita3k_libretro.dll`), or by the Vita3K app (APPS store) without it. No save states. Firmware optional for many games (Install BIOS card) |
| PlayStation 4 | ❌ | ❌ | ✅ | Games in a folder (`eboot.bin`) or fake-signed `.pkg` files, played in Saber's window by the shadPS4 core (`shadps4_libretro.dll`). `.pkg` files need your own `pkg_keys.txt`, some games need system modules from your own console (Install BIOS card). No save states. shadPS4 is young: many games don't run yet |

Only NES, SNES, Game Boy Color and Game Boy Advance ROM loading has been run in the real app; the rest is implemented but untested (Xbox was tested with Halo, through both the xemu core and the app; PS Vita with Minecraft, through the Vita3K core; Xbox 360 with Minecraft and Project Sylpheed, through the Xenia core; Switch with Mario Kart 8 Deluxe, through the Eden core; PS4 only with a homebrew test program, no commercial game yet).
