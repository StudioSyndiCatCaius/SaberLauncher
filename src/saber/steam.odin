package saber

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import "platforms"

// ---------------------------------------------------------------------------
// Steam games: _Saber folders whose saber.ini says platform=steam (made by SaberBurner).
//
//   platform=steam
//   steam_appid=1086940
//   exe=bg3.exe                     the game's process, for the overlay and the session
//   steam_library=..\SteamLibrary   the drive's Steam library folder holding the game, when it does
//
// These need Steam (their DRM, or steam_api), so Saber only asks Steam to start them and Steam checks
// that the account owns the game. They're their own category, never PC: no PC mods, no exe of ours.
// A DRM-free Steam game is burned as an ordinary PC game and never gets here.

STEAM_DIR :: "steam" // saber.ini platform=

// Steam may have to start, sign in and sync saves before the game shows up.
STEAM_START_SEC :: 120.0

STEAM_LOCATE := []string{`reg:HKCU\Software\Valve\Steam\SteamExe`, `reg:HKLM\SOFTWARE\Valve\Steam\InstallPath`, `%ProgramFiles(x86)%\Steam\steam.exe`}

game_is_steam :: proc(g: ^Game) -> bool {
	return g.steam_appid != ""
}

steam_from_ini :: proc(g: ^Game, text: string) {
	id, _ := ini_get(text, "steam_appid")
	if n, ok := strconv.parse_uint(id, 10); !ok || n == 0 || n > uint(max(u32)) do return
	g.steam_appid = strings.clone(id)
	if v, found := ini_get(text, "steam_library"); found && v != "" {
		g.steam_library = filepath.is_abs(v) ? strings.clone(v) : path_join({g.root, v})
	}
}

steam_play :: proc(g: ^Game) -> (ok: bool, err: string) {
	exe := platforms.app_locate(STEAM_LOCATE, "steam.exe")
	if exe == "" do return false, fmt.tprintf("%s needs Steam, and Steam isn't installed on this PC.", g.title)
	if why := steam_missing(g, filepath.dir(exe)); why != "" do return false, why
	id, _ := strconv.parse_uint(g.steam_appid, 10)
	splash_begin(g)
	platforms.open_url(fmt.tprintf("steam://rungameid/%d", id))
	elapsed, _ := run_session({}, .Game, g.title, filepath.base(strings.trim_space(g.exe_name)), steam_appid = u32(id))
	game_played(g, elapsed)
	return true, ""
}

// Why Steam can't start the game, "" = it can: none of the library folders it knows has it.
steam_missing :: proc(g: ^Game, steam_dir: string) -> string {
	manifest := fmt.tprintf("appmanifest_%s.acf", g.steam_appid)
	data, rerr := os.read_entire_file(tjoin({steam_dir, "steamapps", "libraryfolders.vdf"}), context.temp_allocator)
	if rerr != nil do return "" // can't tell: let Steam say
	for lib in steam_library_paths(string(data)) do if os.exists(tjoin({lib, "steamapps", manifest})) do return ""
	if g.steam_library != "" && os.exists(tjoin({g.steam_library, "steamapps", manifest})) {
		dir := win_abs(g.steam_library)
		return fmt.tprintf("Steam doesn't know this drive yet. In Steam > Settings > Storage, add %s, then play again.", dir)
	}
	return fmt.tprintf("%s isn't installed in Steam on this PC.", g.title)
}

// The "path" of every library folder in Steam's libraryfolders.vdf (temp).
steam_library_paths :: proc(vdf: string) -> []string {
	out := make([dynamic]string, context.temp_allocator)
	text := vdf
	for line in strings.split_lines_iterator(&text) {
		parts := strings.split(strings.trim_space(line), "\"", context.temp_allocator) // "" path "\t\t" value ""
		if len(parts) < 5 || parts[1] != "path" do continue
		p, _ := strings.replace_all(parts[3], "\\\\", "\\", context.temp_allocator)
		append(&out, p)
	}
	return out[:]
}

// With none of the game's processes around: is it still running (or on its way) by Steam's account?
steam_session_on :: proc(s: ^Session, now: f64) -> bool {
	if s.steam_appid == 0 || s.quit do return false
	if platforms.steam_running_app() == s.steam_appid {
		s.steam_seen = true
		return true
	}
	return !s.steam_seen && !s.seen_window && now - s.started < STEAM_START_SEC
}
