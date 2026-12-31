package saber

import "base:runtime"
import "core:c"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import "consoles"
import "platforms"
import rl "vendor:raylib"

// Game vault (the Game Vault channel): games kept in folders anywhere on the PC. Saber only reads those
// folders; the channel stores which ones and draws everything. From there a game is copied to the library
// (install_start) or a drive (device_menu), or played where it is (play_game).
//
// What a folder can hold, looked for down to VAULT_DEPTH folders below it:
//   _Saber game folders           as in GAMES
//   ROMs / disc images            as in games_roms (scan_rom_dir)
//   plain PC game folders         a folder with a program that looks like a game (vault_pc_game). It has no
//                                 saber.ini, so a copy gets one written (vault_ini -> Install_Job.ini)
//   GOG games                    the same, started as their goggame-<id>.info says (vault_gog)
//   Steam's steamapps\common      the same, named after the app's manifest; played in place, Steam starts it
//
// The scan runs on a worker (vault_worker) without art or hashing (scan_no_art, scan_no_hash: a vault can be
// thousands of ROMs on a slow disk); vault_update then runs the plugins on a few games per frame. The channel
// draws covers by path; a ROM's CRC is read when it is played or copied (vault_identify).
//
//   Vault_Scan({folders})      looks through these folders (in the background; again = starts over)
//   Vault_State()              -> {scanning, found, folder, version, missing}; version changes when Vault_Games
//                              does, missing = the folders the last scan couldn't open
//   Vault_Games()              -> {{id, title, platform, platform_name, path, vault, box, disc, steam, appid,
//                              serial, file, size, added, gog, names, art, shot}, ...}
//                              platform = a RETRO_PLATFORM_DIR name, "pc" or "steam"; vault = the folder given;
//                              file = a ROM's name without extension; size = a file's bytes (0 = a folder);
//                              added = when it was put there (Unix time); gog = GOG's product ID;
//                              names = other titles it goes by (GOG's, a PSP disc's own, gamelist.xml's);
//                              art, shot = the box and the main picture an EmulationStation frontend
//                              (RetroBat, Batocera...) keeps for it: gamelist.xml beside the ROMs
//   Vault_Installed(id)        -> already in the library
//   Vault_Install(id [, cover]) -> true | nil, err: copies it to the library. cover = a picture (path or
//                              address) the copy gets when it would have none
//   Vault_Device(id [, cover]) -> true | nil, err: opens Saber's Install to Device menu, offering that cover
//   Vault_Cover(id, cover [, keep]) -> true | nil, err: gives the library's copy this cover (in the background);
//                              keep = only if it has none
//   Vault_Covered()            -> nil | {id, title, err}: a Vault_Cover that ended, told once (err = nil: done)
//   Vault_Play(id)             plays it where it is (after the frame)
//   Vault_Drives()             -> {{path, network}, ...} without asking the drives anything
//   Vault_Browse(dir)          reads a folder's subfolders in the background (the last call wins)
//   Vault_Browsed()            -> nil while it's read | {dir, ok, dirs = {names}}
//   Install_Status()           -> {id, title, device, progress} | nil: the running copy (progress < 0 = preparing)
//   Install_Cancel()
//
// Nothing here asks a drive something on the main thread just to draw: a network drive that is offline
// takes Windows 20 seconds or more to give up on.

VAULT_DEPTH :: 4
VAULT_MAX :: 10000
VAULT_FINISH_SEC :: 0.004 // main-thread time per frame for running plugins on new games

Vault_Stat :: struct {
	added: i64, // Unix time
	size:  i64, // 0 = a folder
	using listed: Vault_Listed, // heap
}

// A gamelist.xml entry.
Vault_Listed :: struct {
	name: string,
	art:  string, // <thumbnail>: the box
	shot: string, // <image>: the box, a screenshot or a mix, as the player had it scraped
}

Vault :: struct {
	worker:   ^thread.Thread,
	running:  bool,
	done:     bool, // atomic
	cancel:   bool, // atomic
	paths:    [dynamic]string, // read by the worker while it runs
	next:     [dynamic]string, // Vault_Scan during a scan: these, once it has stopped
	again:    bool,
	found:    [dynamic]Game,   // the worker's until done
	found_st: [dynamic]Vault_Stat, // found's
	listed:   map[string]Vault_Listed, // the worker's: by path, lower case (temp)
	lost:     [dynamic]string, // of paths: couldn't be opened; the worker's until done
	games:    [dynamic]Game,
	stats:    [dynamic]Vault_Stat, // games'
	index:    map[string]int,  // Game.root -> games
	finished: int,             // games[:finished] had their plugins run
	version:  int,
	missing:  [dynamic]string, // lost, of the finished scan
	play:     string,          // Vault_Play's request: root
	// progress, under lock
	lock:     sync.Mutex,
	count:    int,
	note_buf: [512]u8,
	note:     string,
}

vault: Vault

// On this thread a scan finds covers but doesn't load them / leaves unknown ROMs unhashed.
@(thread_local) scan_no_art: bool
@(thread_local) scan_no_hash: bool

vault_find :: proc(root: string) -> ^Game {
	if i, ok := vault.index[root]; ok do return &vault.games[i]
	return nil
}

vault_scan :: proc(paths: []string) {
	list := vault.running ? &vault.next : &vault.paths
	for p in list do delete(p)
	clear(list)
	for p in paths do append(list, strings.clone(p))
	if vault.running {
		vault.again = true
		sync.atomic_store(&vault.cancel, true)
		return
	}
	vault_start()
}

vault_start :: proc() {
	vault.running, vault.again = true, false
	vault.found = make([dynamic]Game)
	for p in vault.lost do delete(p)
	clear(&vault.lost)
	vault_stats_clear(&vault.found_st)
	vault_note("", 0)
	sync.atomic_store(&vault.cancel, false)
	sync.atomic_store(&vault.done, false)
	vault.worker = thread.create_and_start_with_data(&vault, vault_worker)
}

vault_stats_clear :: proc(list: ^[dynamic]Vault_Stat) {
	for &s in list do vault_listed_free(&s)
	clear(list)
}

vault_listed_free :: proc(s: ^Vault_Stat) {
	delete(s.name)
	delete(s.art)
	delete(s.shot)
	s.listed = {}
}

vault_note :: proc(dir: string, count: int) {
	sync.guard(&vault.lock)
	vault.note = fmt.bprint(vault.note_buf[:], dir)
	vault.count = count
}

// Main loop: picks up a finished scan, then runs the plugins on its games.
vault_update :: proc() {
	if vault.running && sync.atomic_load(&vault.done) {
		thread_end(&vault.worker)
		vault.running = false
		if vault.again {
			for &g in vault.found do game_unload_art(&g)
			delete(vault.found)
			vault.found = nil
			vault.paths, vault.next = vault.next, vault.paths
			vault_start()
			return
		}
		for &g in vault.games do game_unload_art(&g)
		delete(vault.games)
		vault.games, vault.found = vault.found, nil
		vault.missing, vault.lost = vault.lost, vault.missing
		vault.stats, vault.found_st = vault.found_st, vault.stats
		clear(&vault.index)
		for g, i in vault.games do vault.index[g.root] = i
		vault.finished = 0
		vault.version += 1
	}
	if vault.finished >= len(vault.games) do return
	scan_no_art = true
	defer scan_no_art = false
	for start := rl.GetTime(); vault.finished < len(vault.games) && rl.GetTime() - start < VAULT_FINISH_SEC; {
		game_finish_scan(&vault.games[vault.finished])
		vault.finished += 1
	}
	if vault.finished == len(vault.games) do vault.version += 1 // covers, plugin titles
}

vault_shutdown :: proc() {
	vault_arts_shutdown()
	if vault.worker != nil {
		sync.atomic_store(&vault.cancel, true)
		// a worker stuck on an offline network drive ends with the process instead
		for i := 0; i < 50 && !sync.atomic_load(&vault.done); i += 1 do time.sleep(10 * time.Millisecond)
		if sync.atomic_load(&vault.done) {
			thread_end(&vault.worker)
			for &g in vault.found do game_unload_art(&g)
		}
	}
	for &g in vault.games do game_unload_art(&g)
}

// ---------------------------------------------------------------------------
// Worker

vault_worker :: proc(data: rawptr) {
	v := (^Vault)(data)
	context = runtime.default_context()
	defer sync.atomic_store(&v.done, true)
	defer free_all(context.temp_allocator)
	scan_deferred, scan_no_art, scan_no_hash = true, true, true
	for p in v.paths {
		vault_note(p, len(v.found))
		if !os.exists(p) {
			append(&v.lost, strings.clone(p))
			continue
		}
		v.listed = make(map[string]Vault_Listed, context.temp_allocator)
		vault_walk(&v.found, p, p, 0)
		for len(v.found_st) < len(v.found) do append(&v.found_st, vault_stat(v, &v.found[len(v.found_st)]))
		free_all(context.temp_allocator)
	}
	// folders inside one another list their games once
	seen := make(map[string]bool, context.temp_allocator)
	n := 0
	for &g, i in v.found {
		key, _ := strings.replace_all(ascii_lower(g.root, context.temp_allocator), `\\`, `\`, context.temp_allocator) // a drive root's: T:\\x
		if seen[key] {
			game_unload_art(&g)
			vault_listed_free(&v.found_st[i])
			continue
		}
		seen[key] = true
		v.found[n], v.found_st[n] = g, v.found_st[i]
		n += 1
	}
	resize(&v.found, n)
	resize(&v.found_st, n)
}

// What the channel is told about a game besides Saber's own fields.
vault_stat :: proc(v: ^Vault, g: ^Game) -> (s: Vault_Stat) {
	if sync.atomic_load(&v.cancel) do return
	fi, err := os.stat(g.root, context.temp_allocator)
	if err == nil do s.added, s.size = time.to_unix_seconds(fi.creation_time), fi.type == .Regular ? fi.size : 0
	l := v.listed[ascii_lower(g.root, context.temp_allocator)]
	names := make([dynamic]string, context.temp_allocator)
	if l.name != "" do append(&names, l.name)
	if g.gog_name != "" do append(&names, g.gog_name)
	if g.platform == .PSP && has_ext(g.rom_path, ".iso") {
		if t := consoles.psp_iso_title(g.rom_path); t != "" do append(&names, t)
	}
	s.name = strings.join(names[:], "\n")
	if os.is_file(l.art) do s.art = strings.clone(l.art)
	if l.shot != l.art && os.is_file(l.shot) do s.shot = strings.clone(l.shot)
	return
}

// Adds a gamelist.xml's games to `out` (temp): paths there are relative to its folder ("./x.iso", "~" = the
// player's home).
vault_gamelist :: proc(out: ^map[string]Vault_Listed, dir: string) {
	data, err := os.read_entire_file(tjoin({dir, "gamelist.xml"}), context.temp_allocator)
	if err != nil do return
	tag :: proc(entry, open, close: string) -> string {
		a := strings.index(entry, open)
		if a < 0 do return ""
		rest := entry[a + len(open):]
		b := strings.index(rest, close)
		if b < 0 do return ""
		s := strings.trim_space(rest[:b])
		if strings.index_byte(s, '&') < 0 do return s
		for e in ([][2]string{{"&lt;", "<"}, {"&gt;", ">"}, {"&quot;", "\""}, {"&apos;", "'"}, {"&#39;", "'"}, {"&amp;", "&"}}) {
			s, _ = strings.replace_all(s, e[0], e[1], context.temp_allocator)
		}
		return s
	}
	full :: proc(dir, p: string) -> string {
		if p == "" || strings.has_prefix(p, "~") do return ""
		s, _ := strings.replace_all(p, "/", "\\", context.temp_allocator)
		if filepath.is_abs(s) do return s
		return tjoin({dir, strings.trim_prefix(s, ".\\")})
	}
	rest := string(data)
	for {
		a := strings.index(rest, "<game")
		if a < 0 do break
		rest = rest[a + 5:]
		if rest == "" || (rest[0] != '>' && rest[0] != ' ') do continue // <gameList>
		b := strings.index(rest, "</game>")
		if b < 0 do break
		e := rest[:b]
		rest = rest[b:]
		p := full(dir, tag(e, "<path>", "</path>"))
		if p == "" do continue
		out[ascii_lower(p, context.temp_allocator)] = {
			tag(e, "<name>", "</name>"), full(dir, tag(e, "<thumbnail>", "</thumbnail>")), full(dir, tag(e, "<image>", "</image>")),
		}
	}
}

// Never a game, nor a place for them.
VAULT_SKIP_DIRS := [?]string {
	"_saber", "system volume information", "windows", "programdata", "appdata", "_commonredist", "commonredist", "redist",
	"redistributables", "directx", "vcredist", "dotnet", "__installer", "__support", "easyanticheat", "battleye",
}

vault_walk :: proc(out: ^[dynamic]Game, dir, label: string, depth: int) {
	if sync.atomic_load(&vault.cancel) || len(out) >= VAULT_MAX || eq_fold(dir, win_abs(app.exe_dir)) do return
	vault_note(dir, len(out))
	at_root := path_is_root(dir) // a _Saber game in a drive's root is on Home already
	if !at_root {
		if g, ok := game_from_folder(dir, label, true); ok {
			append(out, g)
			return
		}
	}
	fis, ok := list_dir(dir)
	if !ok do return
	for fi in fis do if fi.type == .Regular && eq_fold(fi.name, "gamelist.xml") do vault_gamelist(&vault.listed, dir)
	steam_apps := vault_steam_apps(dir)
	first := len(out)
	found := 0
	scan_rom_dir(out, dir, label, &found, VAULT_MAX)
	// a program next to ROMs is a tool, not the game
	if found == 0 && !at_root {
		if g, is_pc := vault_pc_game(dir, label, {}, depth == 0); is_pc {
			append(out, g)
			return
		}
	}
	if depth >= VAULT_DEPTH do return
	children: for fi in fis {
		if fi.type != .Directory || strings.has_prefix(fi.name, "$") || strings.has_suffix(fi.name, INSTALL_PART) do continue
		low := ascii_lower(fi.name, context.temp_allocator)
		for s in VAULT_SKIP_DIRS do if low == s do continue children
		for g in out[first:] do if g.root == fi.fullpath do continue children // a PS Vita game's folder
		if a, is_steam := steam_apps[low]; is_steam {
			if g, is_pc := vault_pc_game(fi.fullpath, label, a, false); is_pc do append(out, g)
			continue
		}
		vault_walk(out, fi.fullpath, label, depth + 1)
	}
}

path_is_root :: proc(dir: string) -> bool {
	return len(strings.trim_right(dir, "\\/")) <= 2
}

Vault_Steam_App :: struct {
	id, name: string,
}

// ...\steamapps\common: the installed apps by folder name, lower case (temp). Any other folder: none.
vault_steam_apps :: proc(dir: string) -> map[string]Vault_Steam_App {
	apps := make(map[string]Vault_Steam_App, context.temp_allocator)
	parent := filepath.dir(dir)
	if !eq_fold(filepath.base(dir), "common") || !eq_fold(filepath.base(parent), "steamapps") do return apps
	fis, _ := list_dir(parent)
	for fi in fis {
		if fi.type != .Regular || !strings.has_prefix(fi.name, "appmanifest_") || !has_ext(fi.name, ".acf") do continue
		data, err := os.read_entire_file(fi.fullpath, context.temp_allocator)
		if err != nil do continue
		a: Vault_Steam_App
		folder := ""
		text := string(data)
		for line in strings.split_lines_iterator(&text) {
			parts := strings.split(strings.trim_space(line), "\"", context.temp_allocator) // "" key "\t\t" value ""
			if len(parts) < 5 do continue
			switch parts[1] {
			case "appid":      a.id = parts[3]
			case "name":       a.name = parts[3]
			case "installdir": folder = parts[3]
			}
		}
		if a.id != "" && folder != "" do apps[ascii_lower(folder, context.temp_allocator)] = a
	}
	return apps
}

// Folders a game keeps its program in, looked into below the game's own.
VAULT_BIN_DIRS := [?]string{"bin", "bin32", "bin64", "binaries", "win32", "win64", "x86", "x64", "system", "release", "retail", "game", "gamedata"}
VAULT_BIN_DEPTH :: 3

// Programs that come with games but aren't them (the same words as SaberBurner's scan.odin).
VAULT_HELPERS := [?]string {
	"unins", "setup", "install", "redist", "crash", "report", "helper", "dxwebsetup", "dotnet", "vc_", "oalinst",
	"config", "settings", "benchmark", "server", "editor", "toolset", "updater", "prereq", "cefprocess", "subprocess",
}

// GOG's own description of an installed game (goggame-<id>.info): what it is, and what starts it.
Vault_Gog :: struct {
	id, name:        string, // temp, like the rest
	exe, args, work: string, // "" = it is started through a shortcut
}

vault_gog :: proc(dir: string) -> (out: Vault_Gog, ok: bool) {
	Task :: struct {
		isPrimary:                   bool,
		path, arguments, workingDir: string,
	}
	Info :: struct {
		gameId, rootGameId, name: string,
		playTasks:                []Task,
	}
	back :: proc(p: string) -> string {
		s, _ := strings.replace_all(p, "/", "\\", context.temp_allocator)
		return s
	}
	fis, _ := list_dir(dir)
	for fi in fis {
		if fi.type != .Regular || !strings.has_prefix(fi.name, "goggame-") || !has_ext(fi.name, ".info") do continue
		data, err := os.read_entire_file(fi.fullpath, context.temp_allocator)
		if err != nil do continue
		info: Info
		if json.unmarshal(data, &info, allocator = context.temp_allocator) != nil || info.gameId == "" do continue
		base := info.rootGameId == "" || info.rootGameId == info.gameId // else a DLC's
		if ok && !base do continue
		out, ok = {id = info.gameId, name = info.name}, true
		for t in info.playTasks {
			exe := back(t.path)
			if !t.isPrimary || !has_ext(exe, ".exe") || strings.contains(exe, "..") || !os.is_file(tjoin({dir, exe})) do continue
			out.exe, out.args, out.work = exe, t.arguments, back(t.workingDir)
			break
		}
		if base do return
	}
	return
}

Vault_Exe :: struct {
	rel:  string,
	size: i64,
}

vault_exes :: proc(out: ^[dynamic]Vault_Exe, dir, rel: string, depth: int) {
	fis, _ := list_dir(dir)
	for fi in fis {
		sub := rel == "" ? fi.name : tjoin({rel, fi.name})
		if fi.type == .Regular && has_ext(fi.name, ".exe") do append(out, Vault_Exe{sub, fi.size})
		if fi.type != .Directory || depth >= VAULT_BIN_DEPTH do continue
		for b in VAULT_BIN_DIRS do if eq_fold(fi.name, b) {
			vault_exes(out, fi.fullpath, sub, depth + 1)
			break
		}
	}
}

// A folder without _Saber as a PC game: the program named most like it, near the top, biggest, that isn't
// a helper. A folder the player added themselves (`added`) may just as well hold a mix of things
// (Downloads), so there the program has to be named like the folder or have a .dll beside it.
vault_pc_game :: proc(dir, label: string, steam: Vault_Steam_App, added: bool) -> (g: Game, ok: bool) {
	if os.exists(tjoin({dir, "steamapps"})) do return // Steam's own folder
	gog, is_gog := vault_gog(dir)
	exes := make([dynamic]Vault_Exe, context.temp_allocator)
	vault_exes(&exes, dir, "", 0)
	if len(exes) == 0 do return
	title := steam.name
	if title == "" {
		t, _ := strings.replace_all(filepath.base(dir), "_", " ", context.temp_allocator)
		title = strings.trim_space(t)
	}
	exe, score, named := vault_guess_exe(exes[:], title, filepath.base(dir))
	if gog.exe != "" do exe, score = gog.exe, 100
	if score <= (steam.id != "" || is_gog ? -60 : 0) do return
	if added && !named && !is_gog {
		dll := false
		fis, _ := list_dir(dir)
		for fi in fis do if has_ext(fi.name, ".dll") do dll = true
		if !dll do return
	}
	g.root = strings.clone(dir)
	g.title = strings.clone(title)
	g.drive_label = strings.clone(label)
	g.from_drive = true
	g.loose_pc = true
	g.exe_name = strings.clone(exe)
	// started where the program is, as from Explorer
	if i := strings.last_index_any(exe, "\\/"); i > 0 do g.work_dir = strings.clone(exe[:i])
	if gog.exe != "" {
		if gog.work != "" {
			delete(g.work_dir)
			g.work_dir = strings.clone(gog.work)
		}
		g.launch_args = strings.clone(gog.args)
	}
	g.gog_id, g.gog_name = strings.clone(gog.id), strings.clone(gog.name)
	g.steam_appid = strings.clone(steam.id)
	return g, true
}

vault_guess_exe :: proc(exes: []Vault_Exe, title, folder: string) -> (best: string, best_score: int, best_named: bool) {
	squash :: proc(s: string) -> string {
		b := strings.builder_make(context.temp_allocator)
		for i in 0 ..< len(s) {
			c := lower_byte(s[i])
			if (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c >= 0x80 do strings.write_byte(&b, c)
		}
		return strings.to_string(b)
	}
	best_score = min(int)
	biggest: i64 = 1
	for e in exes do biggest = max(biggest, e.size)
	names := [2]string{squash(title), squash(folder)}
	for e in exes {
		stem := squash(filepath.stem(filepath.base(e.rel)))
		low := ascii_lower(filepath.base(e.rel), context.temp_allocator)
		score := int(40 * e.size / biggest)
		match := 0
		if stem != "" do for n in names {
			switch {
			case n == "":
			case stem == n: match = 100
			case strings.contains(stem, n) || (len(stem) >= 3 && strings.contains(n, stem)): match = max(match, 50)
			}
		}
		score += match
		score -= 15 * (strings.count(e.rel, "\\") + strings.count(e.rel, "/"))
		if strings.contains(low, "launcher") do score -= 25
		for bad in VAULT_HELPERS do if strings.contains(low, bad) {
			score -= 120
			break
		}
		if score > best_score do best, best_score, best_named = e.rel, score, match > 0
	}
	return
}

// ---------------------------------------------------------------------------
// Copying and playing

// saber.ini for the copy of a plain PC game folder (temp), "" for games that don't need one written.
vault_ini :: proc(g: ^Game) -> string {
	if !g.loose_pc do return ""
	text := fmt.tprintf("[game]\ntitle=%s\nexe=%s\n", g.title, g.exe_name)
	if g.work_dir != "" do text = fmt.tprintf("%sworkdir=%s\n", text, g.work_dir)
	if g.launch_args != "" do text = fmt.tprintf("%sargs=%s\n", text, g.launch_args)
	return text
}

// The CRC the scan left out (scan_no_hash), which names a cartridge ROM to plugins, mods and its copy.
vault_identify :: proc(g: ^Game) {
	if g.rom_path == "" || g.rom_crc != "" || g.disc_serial != g.rom_name do return
	fi, err := os.stat(g.rom_path, context.temp_allocator)
	if err != nil || fi.type != .Regular do return
	crc := rom_crc(fi)
	if crc == "" do return
	g.rom_crc = strings.clone(crc)
	g.disc_serial = strings.clone(crc)
}

// Vault_Play's request, run by handle_app_input outside drawing (the game session blocks).
vault_play_pending :: proc() -> bool {
	if vault.play == "" do return false
	root := vault.play
	vault.play = ""
	defer delete(root)
	g := vault_find(root)
	if g == nil || !os.exists(g.root) {
		set_status("Couldn't find %s", root)
		sfx_back()
		return true
	}
	vault_identify(g)
	icon, has_icon := g.box, g.has_box // a picture from inside the ROM, when there's no cover
	if g.box_file != "" do g.box, g.has_box = load_texture_smooth(g.box_file) // for the splash
	play_game(g)
	if g.box_file != "" {
		unload_tex(&g.box, &g.has_box)
		g.box, g.has_box = icon, has_icon
	}
	return true
}

// ---------------------------------------------------------------------------
// Covers for copies. A picture on the web or on disk is brought to a temp file on a thread, then becomes the
// copy's box art as if the player had put it there (covers.odin), or a choice in the Install to Device menu.
// The temp file goes right after.

Vault_Art_Goal :: enum {
	Copy,   // the library's copy, once it's there, if it has no cover of its own
	Asked,  // the library's copy, whatever it has
	Device, // the open Install to Device menu, or the copy started from it (install.box_wait)
}

Vault_Art :: struct {
	worker:      ^thread.Thread,
	done:        bool, // atomic
	goal:        Vault_Art_Goal,
	root, cover: string, // the vault game, the picture's path or address (heap)
	gen:         u64,
	seq:         u64,
	file:        string, // the temp file (heap); "" = couldn't get it
	offered:     bool,   // .Device: given to the menu / the copy, kept until both are over
}

vault_arts: [dynamic]^Vault_Art
vault_art_seq: u64
vault_art_told := true // Vault_Covered has been answered
vault_art_last: struct {
	root, title, err: string, // heap
}

VAULT_COVER_NAME :: "Game Vault" // in the copy's cover collection

vault_art_start :: proc(root, cover: string, goal: Vault_Art_Goal) {
	a := new(Vault_Art)
	a.goal = goal
	a.root, a.cover = strings.clone(root), strings.clone(cover)
	a.gen = sync.atomic_load(&online_gen)
	vault_art_seq += 1
	a.seq = vault_art_seq
	append(&vault_arts, a)
	if is_url(cover) && !online_enabled() {
		sync.atomic_store(&a.done, true)
		return
	}
	a.worker = thread.create_and_start_with_data(a, vault_art_worker)
}

vault_art_worker :: proc(data: rawptr) {
	a := (^Vault_Art)(data)
	context = runtime.default_context()
	defer sync.atomic_store(&a.done, true)
	defer free_all(context.temp_allocator)
	body: [dynamic]u8
	ext: string
	if is_url(a.cover) {
		ok: bool
		if body, ext, ok = picture_fetch(a.cover, a.gen); !ok do return
	} else {
		bytes, err := os.read_entire_file(a.cover, context.allocator)
		if err != nil do return
		append(&body, ..bytes)
		delete(bytes)
		if ext = picture_ext(body[:]); ext == "" {
			delete(body)
			return
		}
	}
	defer delete(body)
	base := fmt.tprintf("%s\\saber-cover-%d-%d", os.get_env("TEMP", context.temp_allocator), os.get_pid(), a.seq)
	file := fmt.tprintf("%s%s", base, ext)
	if os.write_entire_file(file, body[:]) != nil do return
	if ext != ".png" && ext != ".jpg" { // what box art can be everywhere in Saber
		defer os.remove(file)
		platforms.thumbs_com_init()
		img, ok := load_image_smooth(file)
		if !ok do return
		defer rl.UnloadImage(img)
		png := fmt.tprintf("%s.png", base)
		if !rl.ExportImage(img, text_cs(png)) do return
		a.file = strings.clone(png)
		return
	}
	a.file = strings.clone(file)
}

vault_art_free :: proc(a: ^Vault_Art) {
	if a.file != "" do os.remove(a.file)
	delete(a.file)
	delete(a.root)
	delete(a.cover)
	free(a)
}

// A cover for the device menu's game is still on its way.
vault_art_coming :: proc(root: string) -> bool {
	for a in vault_arts do if a.goal == .Device && !a.offered && a.root == root do return true
	return false
}

// The library's copy of a vault game, nil if it has none.
vault_library_game :: proc(g: ^Game) -> ^Game {
	kind, can, _ := install_kind(g)
	if !can do return nil
	root := install_dest(g, kind)
	if kind == .Rom do root = tjoin({root, filepath.base(g.rom_path)})
	root = win_abs(root)
	for &l in app.library_games {
		if eq_fold(win_abs(l.root), root) do return &l
		for &d in l.discs do if eq_fold(win_abs(d.root), root) do return &d
	}
	return nil
}

// Main loop, after install_update: hands arrived covers to their copies.
vault_art_update :: proc() {
	for i := 0; i < len(vault_arts); {
		a := vault_arts[i]
		over := false
		if sync.atomic_load(&a.done) {
			if a.worker != nil do thread_end(&a.worker)
			over = a.goal == .Device ? vault_art_device(a) : vault_art_library(a)
		}
		if !over {
			i += 1
			continue
		}
		vault_art_free(a)
		ordered_remove(&vault_arts, i)
	}
}

vault_art_library :: proc(a: ^Vault_Art) -> (over: bool) {
	if install.running && install.game_root == a.root && install.kind != .Device do return false // still copying
	g := vault_find(a.root)
	if g == nil do return !vault.running // looked for again
	l := vault_library_game(g)
	if l == nil do return true // the copy was cancelled
	if a.goal == .Copy && game_box_on_disk(l) != "" do return true
	err := ""
	if a.file == "" {
		err = "Couldn't get the cover"
	} else {
		dir := game_covers_dir(l)
		dst := tjoin({dir, fmt.tprintf("%s%s", VAULT_COVER_NAME, filepath.ext(a.file))})
		os.make_directory_all(dir)
		if copy_small_file(a.file, dst) do err = game_set_cover(l.root, dst)
		else do err = "Couldn't write the cover"
	}
	delete(vault_art_last.root)
	delete(vault_art_last.title)
	delete(vault_art_last.err)
	vault_art_last = {strings.clone(a.root), strings.clone(g.title), strings.clone(err)}
	vault_art_told = false
	return true
}

vault_art_device :: proc(a: ^Vault_Art) -> (over: bool) {
	menu := device_menu.open && device_menu.vault && device_menu.root == a.root
	copying := install.running && install.kind == .Device && install.game_root == a.root
	if !a.offered {
		a.offered = true
		if a.file != "" && menu do device_art_offer(a.file)
		if copying do install_box_arrived(a.file)
	}
	return !menu && !copying
}

vault_arts_shutdown :: proc() {
	for a in vault_arts {
		for i := 0; i < 50 && !sync.atomic_load(&a.done); i += 1 do time.sleep(10 * time.Millisecond)
		if !sync.atomic_load(&a.done) do continue // a stuck download ends with the process
		if a.worker != nil do thread_end(&a.worker)
		vault_art_free(a)
	}
	clear(&vault_arts)
}

// ---------------------------------------------------------------------------
// Picking a folder. Every Vault_Browse has its own job and thread: one stuck on an offline drive is left
// behind and frees itself, so the player can go on.

Vault_Browse_Job :: struct {
	dir:  string,
	dirs: [dynamic]string,
	ok:   bool,
	done: bool, // under vault_browse_lock, like left
	left: bool, // nobody waits for it any more: the worker frees it
}

vault_browse_job: ^Vault_Browse_Job
vault_browse_lock: sync.Mutex

vault_browse_free :: proc(j: ^Vault_Browse_Job) {
	for d in j.dirs do delete(d)
	delete(j.dirs)
	delete(j.dir)
	free(j)
}

vault_browse_drop :: proc() {
	j := vault_browse_job
	if j == nil do return
	vault_browse_job = nil
	sync.mutex_lock(&vault_browse_lock)
	done := j.done
	j.left = true
	sync.mutex_unlock(&vault_browse_lock)
	if done do vault_browse_free(j)
}

vault_browse_worker :: proc(data: rawptr) {
	j := (^Vault_Browse_Job)(data)
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	fis, ok := list_dir(j.dir)
	for fi in fis do if fi.type == .Directory do append(&j.dirs, strings.clone(fi.name))
	j.ok = ok
	sync.mutex_lock(&vault_browse_lock)
	left := j.left
	j.done = true
	sync.mutex_unlock(&vault_browse_lock)
	if left do vault_browse_free(j)
}

// ---------------------------------------------------------------------------
// Lua

lua_vault_drives :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	DRIVE_REMOTE :: 4
	mask := platforms.current_drive_mask()
	lua_createtable(L, 0, 0)
	n: i64 = 0
	for i in 0 ..< u32(26) {
		if mask & (1 << i) == 0 do continue
		letter := rune('A' + i)
		n += 1
		lua_createtable(L, 0, 2)
		push_field(L, "path", platforms.drive_root(letter))
		lua_pushboolean(L, platforms.drive_type(letter) == DRIVE_REMOTE ? 1 : 0)
		lua_setfield(L, -2, "network")
		lua_rawseti(L, -2, n)
	}
	return 1
}

lua_vault_browse :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	vault_browse_drop()
	dir := lua_string(L, 1)
	if !filepath.is_abs(dir) do return 0
	j := new(Vault_Browse_Job)
	j.dir = strings.clone(dir)
	vault_browse_job = j
	thread.create_and_start_with_data(j, vault_browse_worker, self_cleanup = true)
	return 0
}

lua_vault_browsed :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	j := vault_browse_job
	done := false
	if j != nil {
		sync.mutex_lock(&vault_browse_lock)
		done = j.done
		sync.mutex_unlock(&vault_browse_lock)
	}
	if !done {
		lua_pushnil(L)
		return 1
	}
	lua_createtable(L, 0, 3)
	push_field(L, "dir", j.dir)
	lua_pushboolean(L, j.ok ? 1 : 0)
	lua_setfield(L, -2, "ok")
	lua_createtable(L, c.int(len(j.dirs)), 0)
	for d, i in j.dirs {
		lua_pushstring(L, text_cs(d))
		lua_rawseti(L, -2, i64(i + 1))
	}
	lua_setfield(L, -2, "dirs")
	return 1
}

lua_vault_scan :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	paths := make([dynamic]string, context.temp_allocator)
	if lua_type(L, 1) == LUA_TTABLE {
		for i in 1 ..= i64(lua_rawlen(L, 1)) {
			lua_rawgeti(L, 1, i)
			if p := lua_string(L, -1); filepath.is_abs(p) do append(&paths, win_abs(p))
			lua_pop(L, 1)
		}
	}
	vault_scan(paths[:])
	return 0
}

lua_vault_state :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	sync.mutex_lock(&vault.lock)
	folder, count := fmt.tprint(vault.note), vault.count
	sync.mutex_unlock(&vault.lock)
	lua_createtable(L, 0, 5)
	lua_createtable(L, c.int(len(vault.missing)), 0)
	for p, i in vault.missing {
		lua_pushstring(L, text_cs(p))
		lua_rawseti(L, -2, i64(i + 1))
	}
	lua_setfield(L, -2, "missing")
	lua_pushboolean(L, vault.running ? 1 : 0)
	lua_setfield(L, -2, "scanning")
	lua_pushinteger(L, i64(count))
	lua_setfield(L, -2, "found")
	push_field(L, "folder", folder)
	lua_pushinteger(L, i64(vault.version))
	lua_setfield(L, -2, "version")
	return 1
}

lua_vault_games :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	lua_createtable(L, c.int(len(vault.games)), 0)
	for &g, i in vault.games {
		steam := game_is_steam(&g)
		lua_createtable(L, 0, 18)
		push_field(L, "id", g.root)
		push_field(L, "title", g.title)
		push_field(L, "platform", steam ? STEAM_DIR : g.platform == .None ? "pc" : RETRO_PLATFORM_DIR[g.platform])
		push_field(L, "platform_name", platform_name(g.platform, steam))
		push_field(L, "path", g.root)
		push_field(L, "vault", g.drive_label)
		push_field(L, "box", g.box_file)
		push_field(L, "disc", g.disc_tag)
		push_field(L, "appid", g.steam_appid)
		push_field(L, "serial", g.disc_serial)
		push_field(L, "file", g.rom_name)
		push_field(L, "gog", g.gog_id)
		push_field(L, "art", vault.stats[i].art)
		push_field(L, "shot", vault.stats[i].shot)
		lua_createtable(L, 0, 0)
		names, n := vault.stats[i].name, i64(0)
		for name in strings.split_lines_iterator(&names) {
			n += 1
			lua_pushstring(L, text_cs(name))
			lua_rawseti(L, -2, n)
		}
		lua_setfield(L, -2, "names")
		lua_pushinteger(L, vault.stats[i].size)
		lua_setfield(L, -2, "size")
		lua_pushinteger(L, vault.stats[i].added)
		lua_setfield(L, -2, "added")
		lua_pushboolean(L, steam ? 1 : 0)
		lua_setfield(L, -2, "steam")
		lua_rawseti(L, -2, i64(i + 1))
	}
	return 1
}

lua_vault_installed :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	installed := false
	if g := vault_find(lua_string(L, 1)); g != nil {
		kind, can, _ := install_kind(g)
		installed = can && install_exists(g, kind)
	}
	lua_pushboolean(L, installed ? 1 : 0)
	return 1
}

// The game an action is for, still where it was found.
vault_arg :: proc(L: ^lua_State) -> (g: ^Game, why: string) {
	g = vault_find(lua_string(L, 1))
	if g == nil do return nil, "That game isn't in the vault any more"
	if !os.exists(g.root) do return nil, fmt.tprintf("Couldn't find %s", g.root)
	return g, ""
}

lua_vault_install :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	g, why := vault_arg(L)
	if g == nil do return lua_fail(L, why)
	vault_identify(g)
	if ok, err := install_start(g); !ok do return lua_fail(L, err)
	if cover := vault_cover_arg(L); cover != "" do vault_art_start(g.root, cover, .Copy)
	lua_pushboolean(L, 1)
	return 1
}

lua_vault_device :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	g, why := vault_arg(L)
	if g == nil do return lua_fail(L, why)
	vault_identify(g)
	device_menu_open(g, from_vault = true)
	if cover := vault_cover_arg(L); is_url(cover) do vault_art_start(g.root, cover, .Device)
	else do device_art_offer(cover)
	lua_pushboolean(L, 1)
	return 1
}

// The cover argument of Vault_Install / Vault_Device / Vault_Cover (temp), "" = none.
vault_cover_arg :: proc(L: ^lua_State) -> string {
	return lua_type(L, 2) == LUA_TSTRING ? strings.clone(lua_string(L, 2), context.temp_allocator) : ""
}

lua_vault_cover :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	g := vault_find(lua_string(L, 1))
	if g == nil do return lua_fail(L, "That game isn't in the vault any more")
	cover := vault_cover_arg(L)
	if cover == "" do return lua_fail(L, "No cover given")
	if vault_library_game(g) == nil && !install_is(g) do return lua_fail(L, "That game isn't in your library")
	if is_url(cover) && !online_enabled() do return lua_fail(L, "Turn on Online Mode to get the cover")
	vault_art_start(g.root, cover, lua_toboolean(L, 3) != 0 ? .Copy : .Asked)
	lua_pushboolean(L, 1)
	return 1
}

lua_vault_covered :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	if vault_art_told {
		lua_pushnil(L)
		return 1
	}
	vault_art_told = true
	lua_createtable(L, 0, 3)
	push_field(L, "id", vault_art_last.root)
	push_field(L, "title", vault_art_last.title)
	if vault_art_last.err != "" do push_field(L, "err", vault_art_last.err)
	return 1
}

lua_vault_play :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	delete(vault.play)
	vault.play = strings.clone(lua_string(L, 1))
	return 0
}

lua_install_status :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	if !install.running {
		lua_pushnil(L)
		return 1
	}
	total := sync.atomic_load(&install.total_bytes)
	lua_createtable(L, 0, 4)
	push_field(L, "id", install.game_root)
	push_field(L, "title", install.title)
	push_field(L, "device", install.kind == .Device ? fmt.tprintf("%c:", install.letter) : "")
	lua_pushnumber(L, total > 0 ? f64(sync.atomic_load(&install.done_bytes)) / f64(total) : -1)
	lua_setfield(L, -2, "progress")
	return 1
}

lua_install_cancel :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	install_cancel()
	return 0
}
