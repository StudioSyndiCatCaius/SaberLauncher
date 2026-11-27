# Flasher and Updater

## Flasher

`Saber Flasher` 
Flasher implementation: `src/Flasher/flasher.odin` (Odin + static raylib/raygui, single `APP/SaberFlasher.exe`), build with `src/Flasher/build.bat`.
Flasher `Configs` tab: browses preconfig sources (local folders, saved in `APP/SaberFlasher.ini`; default `D:\Github\SaberLauncherPreconfigs`). A source is scanned at its root and `games\`; each subfolder with `_Saber\saber.ini` is a preconfig, optional `config.lua` = install script, run on flash (API: `src/Flasher/SCRIPTING.md`). Lua 5.4 is vendored in `src/Flasher/lua/` and linked statically (`src/Flasher/lua/build_lua.bat` builds `lua54_static.lib`). Tests: `odin test src/Flasher -define:ODIN_TEST_THREADS=1`.
Flasher `Dump disc` tab (`src/Flasher/dumpers.odin`): picks a PS1/PS2 disc (platform + serial from `SYSTEM.CNF`) and fills the wizard; the dump runs inside the flash job straight into the destination (PS2 -> `.iso`, PS1 -> raw `.bin/.cue`, multi-disc waits for swaps + `.m3u`), then adds `SimpRetro.exe` + core + BIOS (Settings: SimpRetro folder, BIOS folder). Per-platform `src/Flasher/dumpers/*.lua` are embedded; `covers_source` gives box art by serial.
Flasher `Settings` tab: GOG games folder (`gog_dir=` in `APP/SaberFlasher.ini`, Detect checks common paths); scripts get it via `GetDir_GogGames([game])`.


## Updater

`Updater/` builds `APP/SaberUpdater.exe` (console, WinHTTP, no raylib). Saber itself never updates. Reads `api.github.com/repos/<repo>/releases/tags/latest` (rolling public release; `RELEASE_TAG`, or `tag=` in `APP/SaberUpdater.ini`). The version is the `Version: x.y.z` line of the release notes (else a version in the release name, else the tag), compared to `APP/version.ini`, which also keeps the installed zip's `sha256=`: same version + different GitHub `digest` = rebuilt = update; a release without any version is compared by checksum only. The `SaberLauncher_Windows.zip` asset (`PLATFORM`; any `SaberLauncher*.zip` as fallback) is downloaded, checked against GitHub's sha256 `digest`, and only `Saber.exe`, `SaberFlasher.exe`, `SaberUpdater.exe` are extracted (`src/minizip/zip.odin`, also used by Saber; stored/deflate, CRC-checked) to `*.new`, then swapped (`.old` kept for rollback, cleaned next run). Refuses while a target exe is running. Repo: `DEFAULT_REPO` in `Updater/updater.odin`, or `repo=` in `APP/SaberUpdater.ini`. Flags: `-y` (no prompts), `--force`.
Release (public): `ReleaseLatest.py` (Tk GUI) builds via `release.bat`, writes `dist/SaberLauncher_<platform>.zip` (overwritten each time) and with gh uploads it to the `latest` release (`gh release upload --clobber` + `edit` notes `Version: x.y.z`, or `create` if missing). Older flow: bump root `VERSION`, run `make_release_zip.bat` (local, gitignored; builds via `release.bat`, writes `dist/SaberLauncher-v<VERSION>.zip`, must use Windows' `System32	ar.exe`, Git's tar writes a tar), then upload the zip, or `release.bat publish` (needs `gh`).
