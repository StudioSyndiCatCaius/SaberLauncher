# Saber Recomper: handoff

Where the work stands, so the next agent can pick up exactly here. Background and reference: `src/recomper/AGENTS.md`.
Last updated 2026-11-20.

## Just done

- **Moved into SaberLauncher.** Recomper source is now `src/recomper/` (core, games, src, tools, build.bat), the channel
  source is `channels/SaberRecomper/`. Copied from `D:\PROJECTS\VS\odin\SaberRecomps` (now frozen, with a "Moved"
  note at the top of its Agents.md; its git history stays there). `src\recomper\build.bat install` builds, stages and
  installs into `APP/channels/SaberRecomper`; verified: catalog lists SMW + CHIP-8 from the new location. Nothing is
  committed yet (SaberLauncher has other unrelated uncommitted changes; commit the recomper files on their own).
- **Catalog = games -> recomps.** Channel + standalone GUI: pick a game (platform box art), then one of its recomps
  (its own cover art), then install. Installing copies the recomp's cover/logo into the game's `_Saber/`.
- **Packs accept several ROMs**: `rom_sha1` / `rom_sha256` lists, N64 byte orders normalized, `[install] rom=`.
- **Super Mario World** = `SaberCustomRecomps/snes/Super Mario World/smw_SABER`, a git fork of snesrev/smw (branch
  `saber`, remote `upstream`). Saber mods: recomp-only mode (upstream swaps in the emulated ROM's result on any
  mismatch, which undid mods) and an END entry on the file select that closes the game. Not pushed (the user said
  "we'll push it later").

- **Install = ready-to-play game, no port launcher.** Pack.ini `[install] run=<cmd> {status}` runs a setup command in
  the game folder after the copy (relayed progress from its status file, non-zero exit fails the install; log in
  `_Saber/install.log`). OoT uses `soh.exe --saber-install {status}` (fork mod, see its MODS.md): oot.o2r is built
  during install, fullscreen is on, first launch goes straight to the game. The pack copy now reports
  files / MB as it goes (it was one silent ~100 s step for 20k files, which looked stuck); the channel popup shows
  percent + elapsed time. CLI test: full OoT install 135 s (copy ~100 s, o2r ~30 s).
  Idea: copying 20k small Torch yml files dominates; zip `assets/` in the pack or copy with several threads.

## Twilight Princess (Dusklight) - works from the CLI

`SaberCustomRecomps/gc/Zelda - Twilight Princess/dusklight_SABER` (fork of TwilitRealm/dusklight, branch `saber`,
no source changes, nothing committed). New in packs.odin: `rom_id` disc packs (`disc_id` reads the game ID from
.iso/.gcm/.rvz/.wia/.ciso/.wbfs headers; image copied as-is), `{ext}` in `[install] rom=`, `{rom}` in `args`.
Channel `PLATFORMS` has `gc`; `public/recomp_sources.lua` lists the game folder. Tested: install from
`D:/Games/ROMS/gc/...Twilight Princess (USA).ciso` in 2 s into `D:/tmp/tptest`, `--dvd tp.ciso` booted straight
into the title intro, data portable in `<game>/data`. Next: try it from the channel in Saber; cover/logo art in
`_SaberRecomp/`; Courage Reborn as a second TP recomp once its source is public (not as of 2026-11-20).

## In progress: Ocarina of Time (Ship of Harkinian fork)

`D:\PROJECTS\VS\odin\SaberCustomRecomps\n64\Zelda - Ocarina of Time\Shipwright_SABER`:
- Cloned with submodules from HarbourMasters/Shipwright `develop` (4c45cffdc), remote `upstream`, branch `saber`.
- Written, uncommitted: `pack.ini` (id `oot_shipwright`, 19 accepted SHA-1s, `[install] rom=oot.z64`),
  `make_pack.py`, `MODS.md`, `_SaberRecomp/game.ini`, README fork note, `.gitignore` additions, and the Saber mod in
  `soh/soh/OTRGlobals.cpp` (`RunExtract`, tagged `[Saber mod]`): with no oot.o2r and a ROM next to soh.exe, extract
  it without the three prompts and start the game; tried once, then upstream's prompts.
- Built with VS 2022's CMake (`build_configure.log`, `build_otr.log`, `build.log` in the fork root; configure
  ~11 min because vcpkg builds the dependencies, full build ~25 min). MSBuild writes `x64/Release/soh.exe` in the
  fork root; `cmake --install build/x64` still finds it.
- **Pack built and tested (works).** `python -I make_pack.py --no-build` -> `bin/oot_shipwright` (130 MB: soh.exe,
  soh.o2r, assets/ (Torch ymls), gamecontrollerdb.txt, readme.txt; make_pack strips the dependency installs'
  include/lib/debug/share). `catalog` lists it. Install with the user's ROM
  (`D:\Games\ROMS\n64\Legend of Zelda - Ocarina of Time (USA).z64` = NTSC 1.2 (US)) matched by SHA-1, wrote
  `oot.z64` + saber.ini; launching soh.exe built oot.o2r (34 MB, ~20 s) with no prompts and went straight to the
  title intro (screenshot checked). Test folder left at `D:\tmp\ootest` (delete it).

Next steps, in order:
1. Art: the user's OoT `cover.png` / `logo.png` that were in `n64/Zelda - Ocarina of Time/` are gone (not removed
   by us; ask the user). Put the recomp's cover/logo in `Shipwright_SABER/_SaberRecomp/`, then re-run
   `make_pack.py --no-build`.
2. From the channel: Saber > CHANNELS > Saber Recomper > The Legend of Zelda - Ocarina of Time > Shipwright_SABER
   > Install (never tried in Saber itself; `channel.lua` has `n64` in `PLATFORMS`). Check the "Looking for ROMs"
   time: `find` SHA-1-hashes every .z64/.n64/.v64 in the ROM sources (no `rom_size` set; add the sizes if slow).
3. SoH saves / settings go next to soh.exe (`shipofharkinian.json`, `Save/`): a Reinstall copies files over them
   but doesn't delete them; confirm that's acceptable.
4. Commit the fork's Saber changes on branch `saber` (not pushed).

## Open items

- **Releases don't ship Recomper yet.** `release.bat` / `ReleaseLatest.py` (local, gitignored) need to build
  `recomper` and copy `channels/SaberRecomper` (minus user files) into the release's `APP/channels/`.
- **Packs for users without SaberCustomRecomps**: today packs are read in place via `public/recomp_sources.lua` `localsource` (local game folders, dev only; next: online decomp git repos).
  Shipped Saber needs downloadable packs (e.g. a GitHub release asset per `_SABER` fork, listed in a catalog file the
  channel fetches with `Http_Download`, then `Unzip` into `channels/SaberRecomper/bin/packs/`).
- **CHIP-8 needs odin.exe on the user's PC**; for a shipped Saber, bundle a compiler, mark CHIP-8 as advanced, or
  fall back to a prebuilt interpreter.
- **Library integration**: Recomper still has its own `platform_windows.odin`, ini helpers and raylib GUI; sharing
  code with Saber's `src/saber/` (or dropping the standalone GUI for the channel) is not done.
- Pushing the forks (smw_SABER, Shipwright_SABER) is pending; check licenses first (SoH's source has none).
- Majora's Mask (`n64/Zelda - Majoras Mask/`, has cover/logo) is next in line: candidates 2 Ship 2 Harkinian or
  Zelda64Recomp.

## Gotchas

- `Gui_Grid` / `Gui_List` item `st.focused` / `st.t` are the whole widget's; highlight with `st.selected and st.focused`.
- Tables with nil holes break `ipairs` (`first_existing` walks by index for that reason).
- Python edits on Windows: always pass `encoding='utf-8'` (cp1252 broke `·` in Odin sources once) and keep CRLF files
  CRLF (snesrev's `smw_00.c` once turned into a 13k-line diff).
- Heredocs + `\r`/`\b` in Windows paths get mangled by Python strings; write such text with the Write tool.
- `lupa` is in the user site: run the smoke test with `python`, not `python -I`.
