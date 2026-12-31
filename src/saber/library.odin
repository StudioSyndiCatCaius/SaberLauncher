package saber

import "core:c"
import "core:fmt"
import "core:hash"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:time"
import rl "vendor:raylib"
import "platforms"
import "consoles"

Game :: struct {
	root:             string,
	saber_dir:        string,
	title:            string,
	tags:             string,
	drive_label:      string,
	from_drive:       bool,
	logo_file:        string,
	box_file:         string,
	play_bat:         string,
	exe_name:         string,
	launch_args:      string,
	steam_appid:      string,         // != "": Steam has to start this game (steam.odin); platform stays .None
	steam_library:    string,         // the drive's own Steam library folder holding it (steam_library=), may be ""
	gog_id, gog_name: string,         // GOG's product ID and title, from the game's goggame-<id>.info (vault.odin)
	loose_pc:         bool,           // a plain PC game folder without _Saber (vault.odin): its copy gets a saber.ini
	hide_console:     bool,           // saber.ini console=hide: a console program's window isn't shown
	work_dir:         string,         // saber.ini workdir=: where the exe starts (relative = the game folder); "" = the game folder
	records_path:     string,
	date_first:       string,
	date_last:        string,
	playtime_seconds: int,
	box:              rl.Texture2D,
	logo:             rl.Texture2D,
	has_box:          bool,
	custom_box:       bool,           // the box art came with the game (_Saber box, picture beside the ROM): plugins never replace it
	has_logo:         bool,
	platform:         Retro_Platform, // != .None: a console disc played by the built-in libretro host
	disc_letter:      u8,
	disc_serial:      string,         // discs: from SYSTEM.CNF; _Saber games: optional serial= in saber.ini
	meta_platform:    Retro_Platform, // platform for plugins (covers / info); = platform for discs, platform= for _Saber games
	info:             [dynamic]Meta_Line, // filled by PlatformInfo plugins
	disc_tag:         string,         // "Disc 2", "Disc 1/3", "3 Discs" (game_detect_disc); "" = single / unknown
	disc_n, disc_of:  int,            // what disc_tag was made from (0 = unknown)
	discs:            [dynamic]Game,  // group_discs: the game's other discs, folded into this card (Play picks one)
	mod_name:         string,         // != "": a burned (recordable) disc; its saves are kept apart from the original's
	rom_path:         string,         // != "": a ROM file on a drive (roms.odin), played by the libretro host
	rom_name:         string,         // its file name without extension, e.g. "Super Mario World (USA)"
	rom_crc:          string,         // CRC32 of the ROM as hex ("" when too big to hash on scan)
	gdrom:            bool,           // a pressed Dreamcast GD-ROM: listed, but unplayable from a PC drive
	bios_dir:         string,         // != "": the BIOS / core install card of a drive's _Saber_ folder (install.odin)
	suspended:        bool,           // cached game_suspended
	suspend_checked:  f64,
	mods_on, mods_total: int, // cached mods_count (game_mods), for the info panel
	mods_checked:     f64,
	// filled by a drive scan on the worker thread, finished on the main thread (game_finish_scan)
	box_img, logo_img: rl.Image,
	pending_apply:    bool,
	pending_from_ini: bool,
	// Home carousel animation (draw_main); carried across rescans by root
	drive_letter:     u8,
	anim_t:           f32, // 0 -> 1 appearing; ghosts run it back to 0
	slot_x:           f32, // eased carousel offset
	has_slot:         bool,
	last_rect:        rl.Rectangle,
}

game_from_folder :: proc(root: string, drive_label: string, from_drive: bool) -> (Game, bool) {
	saber := path_join({root, "_Saber"})
	ini_path := path_join({saber, "saber.ini"})
	if !os.exists(ini_path) do return {}, false

	g: Game
	g.root = strings.clone(root)
	g.saber_dir = strings.clone(saber)
	g.drive_label = strings.clone(drive_label)
	g.from_drive = from_drive
	g.title = strings.clone(filepath.base(root))
	g.play_bat = path_join({saber, "PLAY.bat"})
	g.records_path = path_join({saber, "records.ini"})

	if data, err := os.read_entire_file(ini_path, context.allocator); err == nil {
		defer delete(data)
		text := string(data)
		if v, found := ini_get(text, "title"); found && v != "" {
			delete(g.title)
			g.title = strings.clone(v)
		}
		ini_str(text, "tags", &g.tags)
		ini_str(text, "exe", &g.exe_name)
		ini_str(text, "args", &g.launch_args)
		ini_str(text, "workdir", &g.work_dir)
		if v, found := ini_get(text, "console"); found do g.hide_console = eq_fold(strings.trim_space(v), "hide")
		ini_str(text, "mod", &g.mod_name, nonempty = true)
		// optional: lets plugins identify the game (covers, info), e.g. a dumped PS1 disc
		if v, found := ini_get(text, "serial"); found && v != "" do g.disc_serial = ascii_upper(v)
		if v, found := ini_get(text, "platform"); found {
			for p in Retro_Platform do if p != .None && eq_fold(RETRO_PLATFORM_DIR[p], v) do g.meta_platform = p
			if eq_fold(v, STEAM_DIR) do steam_from_ini(&g, text)
		}
		// an installed disc / ROM (install.odin): played by the libretro host instead of an exe
		if v, found := ini_get(text, "rom"); found && v != "" && g.meta_platform != .None {
			g.rom_path = filepath.is_abs(v) ? strings.clone(v) : path_join({root, v})
			g.rom_name = strings.clone(filepath.stem(v))
			g.platform = g.meta_platform
		}
		// optional disc= / discs= (e.g. disc=2, discs=3)
		disc, _ := ini_get(text, "disc")
		discs, _ := ini_get(text, "discs")
		game_set_disc(&g, atoi_or0(disc), atoi_or0(discs))
		if g.disc_tag == "" do game_detect_disc(&g)
		logo, _ := ini_get(text, "logo")
		box, _ := ini_get(text, "box")
		g.logo_file = path_join({saber, logo != "" ? logo : "logo.png"})
		g.box_file = path_join({saber, box != "" ? box : "box.png"})
	}

	if rec, err := os.read_entire_file(g.records_path, context.allocator); err == nil {
		defer delete(rec)
		text := string(rec)
		ini_str(text, "date_first_played", &g.date_first)
		ini_str(text, "date_last_played", &g.date_last)
		if v, found := ini_get(text, "playtime_seconds"); found do g.playtime_seconds, _ = strconv.parse_int(v)
	}

	game_load_art(&g)
	if g.disc_serial != "" && g.meta_platform != .None do plugins_apply(&g, from_ini = true)
	return g, true
}

game_load_art :: proc(g: ^Game) {
	if scan_no_art { // only which cover there is
		g.custom_box = os.is_file(g.box_file)
		if !g.custom_box {
			delete(g.box_file)
			g.box_file = ""
		}
		return
	}
	if scan_deferred {
		g.box_img, _ = load_image_smooth(g.box_file)
		g.logo_img, _ = load_image_smooth(g.logo_file)
		g.custom_box = g.box_img.data != nil
		return
	}
	g.box, g.has_box = load_texture_smooth(g.box_file)
	g.logo, g.has_logo = load_texture_smooth(g.logo_file)
	g.custom_box = g.has_box
}

// Main-thread half of a deferred scan: upload the decoded art, then run the plugins.
game_finish_scan :: proc(g: ^Game) {
	if g.box_img.data != nil do g.box, g.has_box = texture_from_image(g.box_img)
	if g.logo_img.data != nil do g.logo, g.has_logo = texture_from_image(g.logo_img)
	unload_images(g)
	if g.pending_apply {
		g.pending_apply = false
		plugins_apply(g, from_ini = g.pending_from_ini)
	}
}

unload_images :: proc(g: ^Game) {
	if g.box_img.data != nil do rl.UnloadImage(g.box_img)
	if g.logo_img.data != nil do rl.UnloadImage(g.logo_img)
	g.box_img, g.logo_img = {}, {}
}

game_unload_art :: proc(g: ^Game) {
	unload_images(g)
	unload_tex(&g.box, &g.has_box)
	unload_tex(&g.logo, &g.has_logo)
	for &d in g.discs do game_unload_art(&d)
	delete(g.discs)
	g.discs = nil
}

// The game's exe=: absolute, or relative to the game folder, then to its _Saber folder.
// exe as given when absolute, else the first of dirs holding it (temp); `fallback` = exe itself
// when it exists relative to the working directory.
resolve_exe :: proc(exe: string, dirs: []string, fallback := false) -> (path: string, ok: bool) {
	exe := strings.trim_space(exe)
	if exe == "" do return "", false
	if filepath.is_abs(exe) do return exe, os.exists(exe)
	for dir in dirs {
		if dir == "" do continue
		if p := tjoin({dir, exe}); os.exists(p) do return p, true
	}
	return fallback ? exe : "", fallback && os.exists(exe)
}

resolve_launch_exe :: proc(g: ^Game) -> (path: string, ok: bool) {
	return resolve_exe(g.exe_name, {g.root, g.saber_dir})
}

game_launch :: proc(g: ^Game) -> (ok: bool, err: string) {
	emu_scan_cores() // a core added or removed since: Xbox goes to its app without one
	if platform_external(g.platform) do return ext_emu_play(g)
	if game_is_steam(g) do return steam_play(g)
	// a PC game with a launcher mod on starts the mod's program instead (mods.odin, mods_pc)
	if l, has := mods_pc_launcher(g); has do return pc_mod_play(g, l)
	if g.platform != .None {
		if g.gdrom do return retro_play(g) // only explains why it can't play
		splash_begin(g)
		defer splash_end()
		splash_play_intro()
		return retro_play(g)
	}
	work := g.root
	if wd := strings.trim_space(g.work_dir); wd != "" {
		work = filepath.is_abs(wd) ? wd : tjoin({g.root, wd})
		if !os.exists(work) do work = g.root
	}
	cmd, wait_name, fail_msg: string
	if exe_path, has_exe := resolve_launch_exe(g); has_exe {
		// a game with its own app script (_Saber/app.lua, e.g. a ModHack port): it prepares every start
		if os.exists(tjoin({g.saber_dir, "app.lua"})) {
			root := win_abs(g.root)
			return pc_session(g, {title = g.title, exe = win_abs(exe_path), args = g.launch_args, work = work,
				script_dir = g.saber_dir, home = root, save_kind = "library", hide_console = g.hide_console,
				vars = {{"{game_dir}", root}}})
		}
		cmd = platforms.exe_command(exe_path, strings.trim_space(g.launch_args))
		wait_name = filepath.base(exe_path)
		fail_msg = fmt.tprintf("Failed to start %s", g.exe_name)
	} else if os.exists(g.play_bat) {
		cmd = platforms.bat_command(g.play_bat)
		fail_msg = "Failed to start PLAY.bat"
	} else if strings.trim_space(g.exe_name) != "" {
		return false, fmt.tprintf("Missing exe: %s", g.exe_name)
	} else {
		return false, "Missing exe in saber.ini and no PLAY.bat"
	}

	work = strings.clone(work) // heap: splash frames free the temp allocator
	defer delete(work)
	splash_begin(g)
	pi, created := platforms.spawn_process("", cmd, work, no_console = g.hide_console)
	if !created {
		splash_end()
		return false, fail_msg
	}
	elapsed, _ := run_session(pi, .Game, g.title, wait_name)
	game_played(g, elapsed)
	return true, ""
}

// An absolute Windows path (backslashes; temp).
win_abs :: proc(p: string) -> string {
	full, _ := filepath.abs(p, context.temp_allocator)
	full, _ = strings.replace_all(full, "/", "\\", context.temp_allocator)
	return full
}

// A PC program started as g's session (pc_session).
//   script_dir  where its app.lua is looked for (app_script_find)
//   home        the script's PLUGIN_DIR, and its SAVE_DIR's name: APP/savedata/<save_kind>/<home's name>/
//   vars        {placeholder, value} pairs replaced in the arguments (after preconfig)
//   title       what the errors call it
Pc_Start :: struct {
	title, exe, args, work:      string,
	script_dir, home, save_kind: string,
	hide_console:                bool,
	vars:                        [][2]string,
}

// Starts a PC program as g's session, prepared by its app script when it has one: preconfig(ctx) may
// return this start's arguments (in place of s.args) and Set_Env for this session only, boot_error(ctx)
// explains a start that failed ("start" / "running" / "ended"). Splash, overlay, playtime: g's.
// Used by library games with a _Saber/app.lua and by launcher mods (mods.odin).
pc_session :: proc(g: ^Game, s: Pc_Start) -> (ok: bool, err: string) {
	args := s.args
	if own := app_script_begin(s.exe, s.script_dir, g, save_kind = s.save_kind, home = s.home); own != "" do args = own
	defer app_script_end()
	for v in s.vars do args, _ = strings.replace_all(args, v[0], v[1], context.temp_allocator)
	if why := app_script_boot_error(g, "start"); why != "" do return false, why
	// heap: splash frames and the session free the temp allocator
	title := strings.clone(s.title)
	defer delete(title)
	cmd := strings.clone(platforms.exe_command(s.exe, strings.trim_space(args)))
	defer delete(cmd)
	work := strings.clone(s.work)
	defer delete(work)
	exe_name := strings.clone(filepath.base(s.exe))
	defer delete(exe_name)
	splash_begin(g)
	pi, created := platforms.spawn_process("", cmd, work, no_console = s.hide_console)
	if !created {
		splash_end()
		return false, fmt.tprintf("%s: couldn't start %s", title, exe_name)
	}
	watch := Boot_Watch{g = g}
	defer delete(watch.error)
	elapsed, detached := run_session(pi, .Game, g.title, exe_name, &watch)
	if why := ext_emu_boot_failure(g, title, &watch, elapsed, detached); why != "" do return false, why
	game_played(g, elapsed)
	return true, ""
}

// After a session: playtime and dates, saved to records.ini (library installs; drive ROMs keep them
// for this run).
game_played :: proc(g: ^Game, seconds: int) {
	g.playtime_seconds += max(seconds, 0)
	today := today_iso()
	if g.date_first == "" do g.date_first = strings.clone(today)
	delete(g.date_last)
	g.date_last = strings.clone(today)
	if g.records_path != "" do game_save_records(g)
}

// ======== external emulators ========

// Platforms with no libretro core, or none installed (platform_external), are played by a separate emulator app,
// run like a PC game (run_session: Saber hides, Home opens the pause overlay, playtime counts).
// The emulator is an ordinary app in APP\apps: the default exe is found in APP\apps\<dir>\ (e.g.
// APP\apps\Eden\eden.exe), or as the exe of any installed app (APPS .toml / store install).
// APP/emulators.ini overrides the defaults per platform (key prefix = RETRO_PLATFORM_DIR):
//   switch.exe=D:\Emulators\Eden\eden.exe   (absolute, or relative to APP / APP\apps)
//   switch.args=-f -g "{rom}"               ({rom} = the game's file)

Ext_Emu :: struct {
	name: string, // shown in messages
	exe:  string, // default exe file name
	dir:  string, // default folder under APP\apps
	args: string, // default arguments; {rom} = the game's file
}

EXT_EMU_DEFAULT := #partial [Retro_Platform]Ext_Emu {
	.SWITCH = {"Eden", "eden.exe", "Eden", `-f -g "{rom}"`}, // -f fullscreen, -g game
	.XBOX   = {"xemu", "xemu.exe", "Xemu", `-full-screen -dvd_path "{rom}"`}, // boots the dashboard if it can't read the disc
	.X360   = {"Xenia", "xenia_canary.exe", "Xenia", `--fullscreen=true "{rom}"`}, // the Xenia app is the Canary build
	// without the core: installs the dump (every start) and boots it in a bare window; Vita3K's app.lua boots an
	// installed game by title ID instead (-r)
	.VITA   = {"Vita3K", "Vita3K.exe", "Vita3K", `--frontend sdl -F "{rom}"`},
}

// The emulator exe for a platform and its argument template (temp).
ext_emu_resolve :: proc(p: Retro_Platform) -> (exe: string, args: string, ok: bool) {
	def := EXT_EMU_DEFAULT[p]
	plat := RETRO_PLATFORM_DIR[p]
	args = def.args
	exe_key: string
	if data, err := os.read_entire_file(tjoin({app.exe_dir, "emulators.ini"}), context.temp_allocator); err == nil {
		text := string(data)
		if v, found := ini_get(text, fmt.tprintf("%s.exe", plat)); found do exe_key = strings.trim_space(v)
		if v, found := ini_get(text, fmt.tprintf("%s.args", plat)); found && strings.trim_space(v) != "" do args = strings.trim_space(v)
	}
	if exe_key != "" {
		exe, ok = resolve_exe(exe_key, {app.exe_dir, app.apps_dir})
		return exe, args, ok
	}
	if def.exe == "" do return "", args, false
	if exe, ok = resolve_exe(def.exe, {tjoin({app.apps_dir, def.dir}), tjoin({app.apps_dir, plat}), app.apps_dir}); ok do return exe, args, true
	for &a in app.shell_apps {
		if path, found := resolve_app_exe(&a); found && eq_fold(filepath.base(path), def.exe) do return path, args, true
	}
	return "", args, false
}

// Plays an external-emulator game; blocks like a PC game session.
ext_emu_play :: proc(g: ^Game) -> (ok: bool, err: string) {
	def := EXT_EMU_DEFAULT[g.platform]
	emu_name := def.name != "" ? def.name : "an emulator"
	rom := g.rom_path
	if rom == "" do return false, fmt.tprintf("%s has no rom= file", g.title)
	if !os.exists(rom) do return false, fmt.tprintf("Couldn't find %s", rom)
	if g.platform == .XBOX && consoles.xbox_iso_is_redump(rom) {
		return false, fmt.tprintf("%s is a full disc image: xemu needs an XISO (convert it with extract-xiso)", filepath.base(rom))
	}
	if g.platform == .VITA && vita_is_vitamin(rom) {
		return false, vita_vitamin_refused(rom)
	}
	if g.platform == .X360 && os.is_dir(rom) do rom = tjoin({rom, consoles.X360_EXE})
	exe, args, found := ext_emu_resolve(g.platform)
	if !found {
		plat := RETRO_PLATFORM_DIR[g.platform]
		if cores := RETRO_CORES[g.platform]; len(cores) > 0 && def.exe != "" {
			return false, fmt.tprintf("%s needs a core or %s: put %s in APP\\libretro\\cores, or %s in APP\\apps\\%s", RETRO_PLATFORM_NAME[g.platform], emu_name, platforms.core_file_name(cores[0]), def.exe, def.dir)
		}
		if def.exe != "" do return false, fmt.tprintf("%s needs %s: put %s in APP\\apps\\%s, or set %s.exe= in APP\\emulators.ini", RETRO_PLATFORM_NAME[g.platform], emu_name, def.exe, def.dir, plat)
		return false, fmt.tprintf("No emulator for %s: set %s.exe= in APP\\emulators.ini", RETRO_PLATFORM_NAME[g.platform], plat)
	}
	exe_heap, args_heap := strings.clone(exe), strings.clone(args)
	defer delete(exe_heap)
	defer delete(args_heap)
	exe, args = exe_heap, args_heap

	// the emulator's app.lua (if any): preconfig for this game (it may pick this start's arguments),
	// in-app actions in the overlay
	if own := app_script_begin(exe, "", g); own != "" do args = own
	defer app_script_end()
	arg_line, _ := strings.replace_all(args, "{rom}", rom, context.temp_allocator)
	if strings.trim_space(arg_line) == "" do arg_line = fmt.tprintf("\"%s\"", rom)
	cmd := strings.clone(platforms.exe_command(exe, arg_line))
	defer delete(cmd)
	// then the game's own preconfig.lua (gamedata.odin), which may override what the app's set
	gamedata_begin(g, emu_name, "", exe)
	defer gamedata_end()
	// the app script may already know the game can't start (no keys, ...)
	if why := app_script_boot_error(g, "start"); why != "" do return false, why
	splash_begin(g)
	pi, created := platforms.spawn_process("", cmd, filepath.dir(exe))
	if !created {
		splash_end()
		return false, fmt.tprintf("Failed to start %s", filepath.base(exe))
	}
	watch := Boot_Watch{g = g}
	defer delete(watch.error)
	elapsed, detached := run_session(pi, .Game, g.title, filepath.base(exe), &watch)
	if why := ext_emu_boot_failure(g, emu_name, &watch, elapsed, detached); why != "" do return false, why
	game_played(g, elapsed)
	return true, ""
}

// Why an external emulator's game didn't start (temp; "" = it did, or no idea): what the app script's
// boot_error found while it ran (Saber closed the emulator then) or finds now that it has closed,
// else the emulator's own exit code when it died early.
ext_emu_boot_failure :: proc(g: ^Game, emu_name: string, w: ^Boot_Watch, elapsed: int, detached: bool) -> string {
	if w.error != "" do return strings.clone(w.error, context.temp_allocator)
	// still running in the background, quit by the player, or it closed after the game was going
	if detached || w.quit || elapsed >= BOOT_WATCH_SEC do return ""
	if why := app_script_boot_error(g, "ended", elapsed, w.exit_code); why != "" do return why
	if w.exit_code == 0 do return ""
	if emu_name == g.title do return fmt.tprintf("%s closed with error %s right after starting.", g.title, exit_code_text(w.exit_code))
	return fmt.tprintf("%s closed with error %s before %s started. %s", emu_name, exit_code_text(w.exit_code), g.title, exit_code_hint(w.exit_code))
}

// A Windows exit code as people search for it: NTSTATUS crashes in hex, small codes in decimal.
exit_code_text :: proc(code: u32) -> string {
	return code >= 0x10000 ? fmt.tprintf("0x%08X", code) : fmt.tprintf("%d", code)
}

exit_code_hint :: proc(code: u32) -> string {
	switch code {
	case 0xC0000135: return "A DLL it needs is missing: install the latest Microsoft Visual C++ Redistributable (x64), or reinstall the emulator."
	case 0xC000007B: return "One of its files is for the wrong kind of Windows (32-bit / 64-bit): reinstall the emulator."
	case 0xC0000005: return "It crashed: update your graphics driver, or try the game with the emulator's default settings."
	case 0xC0000409, 0xC000041D: return "It stopped itself on an internal error."
	case 0xC0000017, 0xC000012D: return "Windows ran out of memory: close other programs, or give Windows a bigger page file."
	}
	return "It may have shown its own message: try the game from the emulator itself to see it."
}

game_save_records :: proc(g: ^Game) {
	_ = os.write_entire_file(g.records_path, fmt.tprintf("[records]\n\ndate_first_played=\"%s\"\ndate_last_played=\"%s\"\nplaytime_seconds=%d\n",
		g.date_first, g.date_last, g.playtime_seconds))
}

format_playtime :: proc(seconds: int) -> string {
	h, m, s := seconds / 3600, seconds % 3600 / 60, seconds % 60
	if h > 0 do return fmt.tprintf("%dh %02dm", h, m)
	if m > 0 do return fmt.tprintf("%dm %02ds", m, s)
	return fmt.tprintf("%ds", s)
}

today_iso :: proc() -> string {
	t := time.now()
	y, mo, d := time.date(t)
	return fmt.tprintf("%04d-%02d-%02d", y, int(mo), d)
}

// ======== scan ========

// Drives are addressed by letter on every platform; platforms maps letters to
// volumes (on Linux, to mount points) and provides current_drive_mask, drive_type,
// drive_root, drive_path, volume_label and volume_serial.

// Set on the drive-scan worker (drive_scan.odin): texture uploads and plugin (Lua)
// calls are recorded on each Game and finished on the main thread instead.
@(thread_local) scan_deferred: bool

DRIVE_REMOVABLE :: 2
DRIVE_FIXED :: 3
DRIVE_CDROM :: 5

scan_library :: proc(out: ^[dynamic]Game, games_dir: string) {
	scan_children(out, games_dir, "Library", false)
}

// APP/games_roms/: one folder per platform holding installed discs (<game>/_Saber/saber.ini
// with rom=, see install.odin) and loose ROMs / disc images copied as-is, also one folder down
// (<platform>/<game>/<rom>).
scan_library_roms :: proc(out: ^[dynamic]Game, roms_dir: string) {
	fis, ok := list_dir(roms_dir)
	if !ok do return
	first := len(out)
	found := 0
	scan_rom_dir(out, roms_dir, "Library", &found)
	for fi in fis {
		if fi.type != .Directory || strings.has_suffix(fi.name, INSTALL_PART) do continue
		scan_children(out, fi.fullpath, "Library", false)
		scan_rom_dir(out, fi.fullpath, "Library", &found)
		// plain game folders (no _Saber): a game kept with its files, e.g. a Switch game + update / DLC
		subs, _ := list_dir(fi.fullpath)
		for sub in subs {
			if sub.type != .Directory || sub.name == "_Saber" || strings.has_suffix(sub.name, INSTALL_PART) do continue
			if os.exists(tjoin({sub.fullpath, "_Saber"})) do continue // an installed game: scan_children's
			scan_rom_dir(out, sub.fullpath, "Library", &found)
		}
	}
	for k in first ..< len(out) do out[k].from_drive = false
	sort_games_by_title(out[first:])
}

// Alphabetical, case-insensitive, regardless of which folder each game came from.
sort_games_by_title :: proc(games: []Game) {
	slice.stable_sort_by(games, proc(a, b: Game) -> bool {
		return ascii_lower(a.title, context.temp_allocator) < ascii_lower(b.title, context.temp_allocator)
	})
}

is_insertable_drive :: proc(letter: rune) -> bool {
	if platforms.is_system_drive(letter) || drive_ignored(letter) do return false
	kind := platforms.drive_type(letter)
	return kind == DRIVE_REMOVABLE || kind == DRIVE_CDROM || kind == DRIVE_FIXED
}

scan_portable_drives :: proc(out: ^[dynamic]Game) {
	mask := platforms.current_drive_mask()
	for i in 0 ..< 26 {
		letter := rune('A' + i)
		if mask & (u32(1) << u32(i)) == 0 || !is_insertable_drive(letter) do continue
		first := len(out)
		defer for k in first ..< len(out) do out[k].drive_letter = u8(letter)
		if scan_deferred do drive_scan_note(fmt.tprintf("%c:", letter))
		label := platforms.volume_label(letter)
		if scan_deferred do drive_scan_note(label)
		root_str := platforms.drive_root(letter)
		has_files := root_str != "" // "" = an optical drive whose disc isn't mounted (audio / raw data)
		if has_files {
			if g, ok := game_from_folder(root_str, label, true); ok {
				base := filepath.base(strings.trim_right(root_str, "\\/"))
				if base == "" || base == "." || strings.has_suffix(base, ":") {
					delete(g.title)
					g.title = strings.clone(label)
				}
				append(out, g)
			}
		}
		before := len(out)
		if has_files do scan_children(out, root_str, label, true)
		if len(out) == before && platforms.drive_type(letter) == DRIVE_CDROM {
			if g, ok := disc_game(letter, label); ok do append(out, g)
		}
		if has_files {
			scan_roms(out, root_str, label)
			if g, ok := bios_game(root_str, label); ok do append(out, g)
		}
		sort_games_by_title(out[first:])
	}
}

scan_children :: proc(out: ^[dynamic]Game, parent, label: string, from_drive: bool) {
	fis, _ := list_dir(parent)
	for fi in fis {
		base := fi.name if fi.name != "" else filepath.base(fi.fullpath)
		if fi.type != .Directory || base == "." || base == ".." || base == "_Saber" || eq_fold(base, DEVICE_DIR) || strings.has_suffix(base, INSTALL_PART) do continue
		if g, ok := game_from_folder(fi.fullpath, label, from_drive); ok do append(out, g)
	}
}

// ======== roms ========

// Cartridge games: a single ROM file (.gba, .nes, .sfc...) in the root of an inserted drive,
// or one folder down (e.g. F:\GBA\Pokemon Emerald (USA).gba), becomes a Main-screen game
// played by the built-in libretro host. Its CRC32 identifies it for plugins (covers / info),
// with the file name as fallback, so No-Intro-named ROMs are found either way.
// PS1 disc images (.cue + .bin) are found the same way; SYSTEM.CNF inside the image gives the serial.

ROM_MAX_PER_DRIVE :: 1000
ROM_MAX_HASH_SIZE :: 32 * 1024 * 1024 // bigger ROMs (N64, DS) are identified by file name only

// Scans run on the main thread and on workers (drives, the vault) at the same time: rom_crc_cache,
// vita_zip_cache and ecm_serial_cache are read and written under this. What they hold is never freed.
scan_cache_lock: sync.Mutex

// "path|size|mtime" -> CRC32 hex, so rescans (every drive change) never re-read a ROM
rom_crc_cache: map[string]string

scan_roms :: proc(out: ^[dynamic]Game, root, label: string) {
	found := 0
	scan_rom_dir(out, root, label, &found)
	fis, _ := list_dir(root)
	for fi in fis {
		if fi.type != .Directory || fi.name == "_Saber" || eq_fold(fi.name, DEVICE_DIR) || strings.has_prefix(fi.name, "$") do continue
		if fi.name == "System Volume Information" do continue
		if os.exists(tjoin({fi.fullpath, "_Saber"})) do continue // a _Saber game's own files
		scan_rom_dir(out, fi.fullpath, label, &found)
	}
}

scan_rom_dir :: proc(out: ^[dynamic]Game, dir, label: string, found: ^int, limit := ROM_MAX_PER_DRIVE) {
	fis, _ := list_dir(dir)
	for fi in fis {
		if found^ >= limit do return
		if fi.type == .Directory {
			// a PS4, PS Vita, Xbox 360 or PS3 game kept as a folder (consoles.ps4_dir_info, vita_dir_info, x360_xex_id,
			// ps3_dir_info); PS4 first: its folders have the param.sfo a Vita game is known by
			if fi.name == "_Saber" || eq_fold(fi.name, DEVICE_DIR) || strings.has_prefix(fi.name, "$") || strings.has_suffix(fi.name, INSTALL_PART) do continue
			if g, ok := ps4_folder_game(fi, label); ok {
				append(out, g)
				found^ += 1
			} else if g, ok = vita_folder_game(fi, label); ok {
				append(out, g)
				found^ += 1
			} else if g, ok = x360_folder_game(fi, label); ok {
				append(out, g)
				found^ += 1
			} else if g, ok = ps3_folder_game(fi, label); ok {
				append(out, g)
				found^ += 1
			}
			continue
		}
		if fi.type != .Regular do continue
		ext := ext_lower(fi.name)
		if ext == ".vpk" || ext == ".zip" {
			if g, ok := vita_zip_game(fi, label); ok {
				append(out, g)
				found^ += 1
			}
			continue
		}
		if ext == ".pkg" {
			if g, ok := ps4_pkg_game(fi, label); ok {
				append(out, g)
				found^ += 1
			}
			continue
		}
		if ext == ".cue" {
			if g, ok := cue_game(fi, label); ok {
				append(out, g)
				found^ += 1
			}
			continue
		}
		if ext == ".gdi" {
			if serial, ok := consoles.dc_image_serial(fi.fullpath); ok {
				append(out, rom_game(fi, label, .DC, serial, hash = false))
				found^ += 1
			}
			continue
		}
		if ext == ".ecm" {
			if g, ok := ecm_game(fi, label); ok {
				append(out, g)
				found^ += 1
			}
			continue
		}
		if ext == "" {
			if g, ok := x360_package_game(fi, label); ok {
				append(out, g)
				found^ += 1
			}
			continue
		}
		if ext == ".iso" || ext == ".xiso" {
			if g, ok := xbox_iso_game(fi, label); ok {
				append(out, g)
				found^ += 1
				continue
			}
			if ext == ".xiso" do continue
		}
		if ext == ".iso" {
			if g, ok := ps3_iso_game(fi, label); ok {
				append(out, g)
				found^ += 1
				continue
			}
		}
		if consoles.is_n3ds_ext(ext) {
			append(out, n3ds_game(fi, label))
			found^ += 1
			continue
		}
		if ext == ".iso" {
			if platform, serial, ok := consoles.ps_iso_id(fi.fullpath); ok {
				append(out, rom_game(fi, label, platform, serial, hash = false))
				found^ += 1
				continue
			}
		}
		if consoles.is_dolphin_ext(ext) {
			if platform, id, ok := consoles.dolphin_image_id(fi.fullpath, ext); ok {
				// the game ID is the serial; set before plugins_apply runs inside rom_game
				append(out, rom_game(fi, label, platform, id))
				found^ += 1
			}
			continue
		}
		platform, ok := consoles.rom_platform(ext)
		if !ok do continue
		if ext == ".md" && !consoles.md_has_sega_header(fi.fullpath) do continue // README.md etc.
		serial := ""
		if platform == .SWITCH {
			info := switch_info(fi)
			if info.kind != .Game do continue // an update / DLC: listed in its game's Mods menu (switch_addons)
			serial = info.title_id
		}
		append(out, rom_game(fi, label, platform, serial, hash = !platform_has_app(platform))) // multi-GB images: name only
		found^ += 1
	}
}

// A decrypted PS3 disc image (consoles.ps3_iso_info), played by RPCS3.
ps3_iso_game :: proc(fi: os.File_Info, label: string) -> (Game, bool) {
	title, serial, ok := consoles.ps3_iso_info(fi.fullpath)
	if !ok do return {}, false
	return ps3_game(fi, label, title, serial), true
}

// A PS3 game kept as a folder: rom_path is the folder, retro_play boots the EBOOT.BIN in it.
ps3_folder_game :: proc(fi: os.File_Info, label: string) -> (Game, bool) {
	title, serial, _, ok := consoles.ps3_dir_info(fi.fullpath)
	if !ok do return {}, false
	return ps3_game(fi, label, title, serial), true
}

ps3_game :: proc(fi: os.File_Info, label, title, serial: string) -> Game {
	g := rom_game(fi, label, .PS3, serial, hash = false)
	if title != "" {
		delete(g.title)
		g.title = strings.clone(title)
	}
	return g
}

// An Xbox or Xbox 360 image (.iso / .xiso, consoles.xbox_image), played by the xemu
// or Xenia core, or their app without it (platform_external).
xbox_iso_game :: proc(fi: os.File_Info, label: string) -> (Game, bool) {
	platform, title, serial, ok := consoles.xbox_image(fi.fullpath)
	if !ok do return {}, false
	g := rom_game(fi, label, platform, serial, hash = false)
	if title != "" {
		delete(g.title)
		g.title = strings.clone(title)
	}
	return g, true
}

// An Xbox 360 Arcade / Games on Demand package (consoles.x360_package_info): a file without extension.
x360_package_game :: proc(fi: os.File_Info, label: string) -> (Game, bool) {
	// Data0000...: a Games on Demand package's own data files, up to 160 MB each
	if fi.size < 0x2000 || strings.has_prefix(fi.name, "Data") do return {}, false
	title, serial, ok := consoles.x360_package_info(fi.fullpath)
	if !ok do return {}, false
	g := rom_game(fi, label, .X360, serial, hash = false)
	if title != "" {
		delete(g.title)
		g.title = strings.clone(title)
	}
	return g, true
}

// An extracted Xbox 360 game: rom_path is its folder, retro_play / ext_emu_play start the default.xex in it.
x360_folder_game :: proc(fi: os.File_Info, label: string) -> (Game, bool) {
	xex := tjoin({fi.fullpath, consoles.X360_EXE})
	if !os.is_file(xex) do return {}, false
	return rom_game(fi, label, .X360, consoles.x360_xex_id(xex), hash = false), true
}

// ======== Switch updates / DLC ========

// A Switch dump is the game, an update or a DLC (consoles.switch_file_info: the title ID in its name,
// else the .nsp's own file table, else words in its name). Only games get a card; the updates / DLC
// beside a game (its folder and the folders right below it) are its add-ons: listed in its Mods menu
// (UPDATES & DLC tab, on / off per file, saved in APP/savedata/content/switch/<title id>.ini) and handed
// to the emulator's app script as ctx.content (ext_emu_push_content), copied along by Install to
// Library / Device (install_rom_names).

Switch_Cached :: struct {
	kind:     consoles.Switch_Kind,
	title_id: string,
	version:  int,
}

// "path|size|mtime" -> what the dump is, so rescans don't reopen .nsp files named without a title ID.
// Drive scans run on a worker while the main thread opens menus: under switch_cache_lock.
switch_cache: map[string]Switch_Cached
switch_cache_lock: sync.Mutex

switch_info :: proc(fi: os.File_Info) -> consoles.Switch_Info {
	key := fmt.tprintf("%s|%d|%v", fi.fullpath, fi.size, fi.modification_time)
	sync.mutex_lock(&switch_cache_lock)
	defer sync.mutex_unlock(&switch_cache_lock)
	if v, ok := switch_cache[key]; ok do return {v.kind, strings.clone(v.title_id, context.temp_allocator), v.version}
	info := consoles.switch_file_info(fi.fullpath, fi.name)
	switch_cache[strings.clone(key)] = {info.kind, strings.clone(info.title_id), info.version}
	return info
}

Switch_Addon :: struct {
	path:     string, // the file (temp)
	rel:      string, // relative to the game's folder: "Game [..800].nsp", "Updates/Game v1.3.nsp" (temp)
	name:     string, // file name: what the savedata lists (temp)
	kind:     consoles.Switch_Kind,
	title_id: string, // "" = not known (temp)
	version:  int,    // -1 = not known
	size:     i64,
}

// The update / DLC files of a Switch game (temp). One is the game's when its title ID belongs to the
// game's; with either ID unknown, when its name starts with the game's or it sits in the game's own
// folder next to no other game. `cached` = false on worker threads (no shared cache).
switch_addons_of :: proc(rom, game_id: string, cached := true) -> []Switch_Addon {
	out := make([dynamic]Switch_Addon, context.temp_allocator)
	if rom == "" || os.is_dir(rom) do return out[:]
	dir := filepath.dir(rom)
	base := consoles.switch_base_id(game_id)
	stem := consoles.switch_name_stem(filepath.base(rom))
	others := 0 // other games in the game's own folder
	Cand :: struct {
		a:   Switch_Addon,
		sub: bool, // in a folder below the game's
	}
	cands := make([dynamic]Cand, context.temp_allocator)
	look :: proc(d, prefix, rom: string, cached, sub: bool, cands: ^[dynamic]Cand, others: ^int) {
		entries, ok := list_dir(d)
		if !ok do return
		for fi in entries {
			if fi.type == .Directory {
				// one level down ("Updates", "DLC"...), never below a drive's root (other games' folders)
				if !sub && fi.name != "_Saber" && !strings.has_suffix(fi.name, INSTALL_PART) && len(strings.trim_right(d, "\\/")) > 2 {
					look(fi.fullpath, fi.name, rom, cached, true, cands, others)
				}
				continue
			}
			if p, is_rom := consoles.rom_platform(ascii_lower(filepath.ext(fi.name), context.temp_allocator)); !is_rom || p != .SWITCH do continue
			if !sub && eq_fold(fi.name, filepath.base(rom)) do continue // the game itself
			info := cached ? switch_info(fi) : consoles.switch_file_info(fi.fullpath, fi.name)
			if info.kind == .Game {
				if !sub do others^ += 1
				continue
			}
			append(cands, Cand{{
				path = fi.fullpath, rel = prefix == "" ? fi.name : tjoin({prefix, fi.name}), name = fi.name,
				kind = info.kind, title_id = info.title_id, version = info.version, size = fi.size,
			}, sub})
		}
	}
	look(dir, "", rom, cached, false, &cands, &others)
	for c in cands {
		mine: bool
		if base != "" && c.a.title_id != "" {
			mine = eq_fold(consoles.switch_base_id(c.a.title_id), base)
		} else {
			s := consoles.switch_name_stem(c.a.name)
			mine = (stem != "" && strings.has_prefix(s, stem)) || (!c.sub && others == 0)
		}
		if mine do append(&out, c.a)
	}
	slice.sort_by(out[:], proc(a, b: Switch_Addon) -> bool {
		if a.kind != b.kind do return a.kind < b.kind
		if a.version != b.version do return a.version > b.version // newest update first
		return ascii_lower(a.name, context.temp_allocator) < ascii_lower(b.name, context.temp_allocator)
	})
	return out[:]
}

switch_addons :: proc(g: ^Game) -> []Switch_Addon {
	if g.platform != .SWITCH do return nil
	return switch_addons_of(g.rom_path, g.disc_serial)
}

// Where a game's add-on choices live (temp): APP/savedata/content/<platform>/<title id or ROM name>.ini,
// `off=<file name>` lines (read with mods_state_load).
content_state_path :: proc(g: ^Game) -> string {
	key := consoles.switch_base_id(g.disc_serial)
	if key == "" do key = install_name(strings.trim_suffix(filepath.base(g.rom_path), filepath.ext(g.rom_path)))
	return tjoin({app.exe_dir, "savedata", "content", RETRO_PLATFORM_DIR[g.platform], fmt.tprintf("%s.ini", key)})
}

// Add-ons on / in total (the actions menu's "Updates & DLC" row).
content_count :: proc(g: ^Game) -> (on, total: int) {
	addons := switch_addons(g)
	if len(addons) == 0 do return
	off, _ := mods_state_load(content_state_path(g))
	for a in addons {
		total += 1
		if !mods_name_in(off[:], a.name) do on += 1
	}
	return
}

// ctx.content for the emulator's preconfig: the game's updates / DLC, {path (absolute), file, kind
// ("update" | "dlc"), title_id, version (nil = not known), on}, so the script hands the emulator the
// "on" ones only (Eden: its disabled add-ons list). Left out when the game has none.
ext_emu_push_content :: proc(L: ^lua_State, g: ^Game) {
	addons := switch_addons(g)
	if len(addons) == 0 do return
	off, _ := mods_state_load(content_state_path(g))
	lua_createtable(L, c.int(len(addons)), 0)
	for a, i in addons {
		full, _ := filepath.abs(a.path, context.temp_allocator)
		full, _ = strings.replace_all(full, "/", "\\", context.temp_allocator)
		lua_createtable(L, 0, 6)
		push_field(L, "path", full)
		push_field(L, "file", a.name)
		push_field(L, "kind", a.kind == .Update ? "update" : "dlc")
		push_field(L, "title_id", a.title_id)
		if a.version >= 0 {
			lua_pushinteger(L, i64(a.version))
			lua_setfield(L, -2, "version")
		}
		lua_pushboolean(L, mods_name_in(off[:], a.name) ? 0 : 1)
		lua_setfield(L, -2, "on")
		lua_rawseti(L, -2, i64(i + 1))
	}
	lua_setfield(L, -2, "content")
}

// ======== PS Vita ========

// PS Vita dumps (consoles/vita.odin): zipped (.vpk / .zip) or unzipped folders, played by Vita3K
// (EXT_EMU_DEFAULT). The game is the dump itself (rom = the zip or the folder); its title ID is the
// serial, its icon0.png the box art unless a cover beside it / from a plugin wins.

Vita_Cached :: struct {
	ok:       bool,
	title:    string,
	title_id: string,
	icon:     []byte,
	vitamin:  bool,
}

// "path|size|mtime" of a .vpk / .zip -> what it holds (also "not a Vita game"), so rescans never
// reopen the zips.
vita_zip_cache: map[string]Vita_Cached

vita_zip_lookup :: proc(fi: os.File_Info) -> Vita_Cached {
	key := fmt.tprintf("%s|%d|%v", fi.fullpath, fi.size, fi.modification_time)
	{
		sync.guard(&scan_cache_lock)
		if v, ok := vita_zip_cache[key]; ok do return v
	}
	info, ok := consoles.vita_zip_info(fi.fullpath)
	v := Vita_Cached{ok = ok}
	if ok {
		v.title, v.title_id = strings.clone(info.title), strings.clone(info.title_id)
		v.icon = slice.clone(info.icon)
		v.vitamin = info.vitamin
	}
	sync.guard(&scan_cache_lock)
	vita_zip_cache[strings.clone(key)] = v
	return v
}

vita_zip_game :: proc(fi: os.File_Info, label: string) -> (Game, bool) {
	v := vita_zip_lookup(fi)
	if !v.ok do return {}, false
	return vita_game(fi, label, v.title, v.title_id, v.icon), true
}

vita_folder_game :: proc(fi: os.File_Info, label: string) -> (Game, bool) {
	info, _, ok := consoles.vita_dir_info(fi.fullpath)
	if !ok do return {}, false
	return vita_game(fi, label, info.title, info.title_id, info.icon), true
}

vita_game :: proc(fi: os.File_Info, label, title, title_id: string, icon: []byte) -> Game {
	return dump_game(fi, label, .VITA, title, title_id, icon)
}

// A dump that names itself: its title (unless a plugin has a better one) and its icon as box art.
dump_game :: proc(fi: os.File_Info, label: string, platform: Retro_Platform, title, title_id: string, icon: []byte) -> Game {
	g := rom_game(fi, label, platform, title_id, hash = false)
	if title != "" && g.title == rom_display_title(g.rom_name) {
		delete(g.title)
		g.title = strings.clone(title)
	}
	if len(icon) == 0 || g.has_box || g.box_img.data != nil do return g // a cover beside it / from a plugin wins
	art := rl.LoadImageFromMemory(".png", raw_data(icon), i32(len(icon)))
	if art.data == nil do return g
	if scan_deferred {
		g.box_img = art
	} else {
		g.box, g.has_box = texture_from_image(art)
		rl.UnloadImage(art)
	}
	return g
}

// A Vitamin dump (Vita3K refuses those): checked when played.
vita_is_vitamin :: proc(path: string) -> bool {
	if os.is_dir(path) {
		info, _, ok := consoles.vita_dir_info(path)
		return ok && info.vitamin
	}
	info, ok := consoles.vita_zip_info(path)
	return ok && info.vitamin
}

vita_vitamin_refused :: proc(path: string) -> string {
	return fmt.tprintf("%s is a Vitamin dump: Vita3K needs a NoNpDrm dump (with sce_sys/package/work.bin)", filepath.base(path))
}

// ======== PlayStation 4 ========

// PS4 games (consoles/ps4.odin): a folder with eboot.bin in it, or a .pkg. rom = the folder or the .pkg,
// serial = the title ID.

// "path|size|mtime" of a .pkg -> what it holds (also "not a PS4 package"), as for vita_zip_cache.
Ps4_Cached :: struct {
	ok:   bool,
	info: consoles.Ps4_Info,
}
ps4_pkg_cache: map[string]Ps4_Cached

ps4_pkg_lookup :: proc(fi: os.File_Info) -> Ps4_Cached {
	key := fmt.tprintf("%s|%d|%v", fi.fullpath, fi.size, fi.modification_time)
	{
		sync.guard(&scan_cache_lock)
		if v, ok := ps4_pkg_cache[key]; ok do return v
	}
	info, ok := consoles.ps4_pkg_info(fi.fullpath)
	v := Ps4_Cached{ok = ok}
	if ok do v.info = {strings.clone(info.title), strings.clone(info.title_id), strings.clone(info.category), slice.clone(info.icon)}
	sync.guard(&scan_cache_lock)
	ps4_pkg_cache[strings.clone(key)] = v
	return v
}

ps4_pkg_game :: proc(fi: os.File_Info, label: string) -> (Game, bool) {
	v := ps4_pkg_lookup(fi)
	if !v.ok || !consoles.ps4_is_game(v.info) do return {}, false // an update or DLC: taken from beside its game
	return dump_game(fi, label, .PS4, v.info.title, v.info.title_id, v.info.icon), true
}

ps4_folder_game :: proc(fi: os.File_Info, label: string) -> (Game, bool) {
	info, ok := consoles.ps4_dir_info(fi.fullpath)
	if !ok do return {}, false
	return dump_game(fi, label, .PS4, info.title, info.title_id, info.icon), true
}

// The names of the updates and DLC of a .pkg game: the packages of its title ID beside it, which is where
// the core looks for them (temp). `cached` = false on worker threads.
ps4_addons_of :: proc(rom, title_id: string, cached := true) -> []string {
	out := make([dynamic]string, context.temp_allocator)
	if title_id == "" || !has_ext(rom, ".pkg") do return out[:]
	fis, _ := list_dir(filepath.dir(rom))
	for fi in fis {
		if fi.type != .Regular || !has_ext(fi.name, ".pkg") || eq_fold(fi.name, filepath.base(rom)) do continue
		info: consoles.Ps4_Info
		ok: bool
		if cached {
			v := ps4_pkg_lookup(fi)
			info, ok = v.info, v.ok
		} else {
			info, ok = consoles.ps4_pkg_info(fi.fullpath)
		}
		if ok && !consoles.ps4_is_game(info) && eq_fold(info.title_id, title_id) do append(&out, fi.name)
	}
	return out[:]
}

// The update and mods folders beside a PS4 folder game, as what follows its name ("-UPDATE", temp).
ps4_overlays_of :: proc(root: string) -> []string {
	out := make([dynamic]string, context.temp_allocator)
	dir := strings.trim_right(root, "\\/")
	if !os.is_file(tjoin({dir, consoles.PS4_EXE})) do return out[:]
	for s in consoles.PS4_OVERLAYS do if os.is_dir(fmt.tprintf("%s%s", dir, s)) do append(&out, s)
	return out[:]
}

// The focused 3DS ROM (temp), "" = none.
n3ds_focused :: proc() -> string {
	g: ^Game
	#partial switch app.screen {
	case .Main:
		if len(app.drive_games) > 0 do g = &app.drive_games[clamp(app.selected_drive, 0, len(app.drive_games) - 1)]
	case .Library:
		if len(app.library_games) > 0 do g = &app.library_games[clamp(app.selected_lib, 0, len(app.library_games) - 1)]
	}
	if g == nil || g.platform != .N3DS || g.rom_path == "" do return ""
	return g.rom_path
}

// A 3DS ROM's Game: SMDH title / publisher / icon when the ROM is decrypted, else the file name.
n3ds_game :: proc(fi: os.File_Info, label: string) -> Game {
	serial, title, publisher, art := consoles.n3ds_rom_info(fi.fullpath)
	g := rom_game(fi, label, .N3DS, serial, hash = false)
	if title != "" && g.title == rom_display_title(g.rom_name) {
		delete(g.title)
		g.title = strings.clone(title)
	}
	if publisher != "" do append(&g.info, Meta_Line{strings.clone("Publisher"), strings.clone(publisher)})
	if art.data != nil {
		if g.has_box || g.box_img.data != nil {
			rl.UnloadImage(art) // a cover beside the ROM / from a plugin wins
		} else if scan_deferred {
			g.box_img = art
		} else {
			g.box, g.has_box = texture_from_image(art)
			rl.UnloadImage(art)
		}
	}
	return g
}

// serial: the image's own ID (GameCube / Wii) or disc serial, else the ROM's CRC32 (`hash`) or
// file name.
rom_game :: proc(fi: os.File_Info, label: string, platform: Retro_Platform, serial := "", hash := true, name := "") -> Game {
	g: Game
	g.rom_path = strings.clone(fi.fullpath)
	g.rom_name = strings.clone(name != "" ? name : filepath.stem(fi.name))
	if hash do g.rom_crc = strings.clone(rom_crc(fi))
	g.root = strings.clone(g.rom_path)
	g.drive_label = strings.clone(label)
	g.from_drive = true
	g.platform = platform
	g.meta_platform = platform
	g.disc_serial = strings.clone(serial != "" ? serial : g.rom_crc != "" ? g.rom_crc : g.rom_name)
	g.title = strings.clone(rom_display_title(g.rom_name))
	game_detect_disc(&g)
	plugins_apply(&g)
	return g
}

// "<dir>\<rom stem>.png|.jpg|.jpeg" next to a ROM, "" if none (temp).
rom_side_cover :: proc(rom_path: string) -> string {
	if rom_path == "" do return ""
	base := rom_path[:len(rom_path) - len(filepath.ext(rom_path))]
	for ext in ([]string{".png", ".jpg", ".jpeg"}) {
		p := fmt.tprintf("%s%s", base, ext)
		if os.exists(p) do return p
	}
	if has_ext(rom_path, ".ecm") do return rom_side_cover(base) // "Game.bin.ecm" -> Game.png too
	return ""
}

// A cartridge ROM whose start reads as zeros: a bad copy / burn (the core would just refuse it).
rom_is_blank :: proc(path: string) -> bool {
	f, err := os.open(path)
	if err != nil do return false
	defer os.close(f)
	buf: [64 * 1024]byte
	n, _ := os.read_at(f, buf[:], 0)
	if n <= 0 do return false
	for b in buf[:n] do if b != 0 do return false
	return true
}

// A .cue whose first track holds a PlayStation filesystem (SYSTEM.CNF with BOOT=).
cue_game :: proc(fi: os.File_Info, label: string) -> (Game, bool) {
	if serial, ok := consoles.cue_ps1_serial(fi.fullpath); ok do return rom_game(fi, label, .PS1, serial, hash = false), true
	if serial, ok := consoles.dc_image_serial(fi.fullpath); ok do return rom_game(fi, label, .DC, serial, hash = false), true
	return {}, false
}

// ECM images ("Game.bin.ecm", consoles/ps1.odin): Swanstation boots them itself; Saber only reads
// SYSTEM.CNF from the stream for the serial.

ecm_serial_cache: map[string]string // "path|size|mtime" -> serial

// A PS1 disc image in ECM form: serial from SYSTEM.CNF, else a "[SLUS-00123]" tag in the name.
ecm_game :: proc(fi: os.File_Info, label: string) -> (Game, bool) {
	inner := filepath.stem(fi.name) // "Game (Disc 1).bin"
	if !has_ext(inner, ".bin", ".img", ".iso") do return {}, false
	key := fmt.tprintf("%s|%d|%v", fi.fullpath, fi.size, fi.modification_time)
	sync.mutex_lock(&scan_cache_lock)
	serial, ok := ecm_serial_cache[key]
	sync.mutex_unlock(&scan_cache_lock)
	if !ok {
		serial, ok = consoles.ecm_ps1_serial(fi.fullpath)
		if !ok do serial, ok = consoles.serial_from_name(inner)
		if ok {
			sync.guard(&scan_cache_lock)
			ecm_serial_cache[strings.clone(key)] = strings.clone(serial)
		}
	}
	if !ok do return {}, false
	return rom_game(fi, label, .PS1, serial, hash = false, name = filepath.stem(inner)), true
}

rom_crc :: proc(fi: os.File_Info) -> string {
	if fi.size <= 0 || fi.size > ROM_MAX_HASH_SIZE do return ""
	key := fmt.tprintf("%s|%d|%v", fi.fullpath, fi.size, fi.modification_time)
	{
		sync.guard(&scan_cache_lock)
		if v, ok := rom_crc_cache[key]; ok do return v
	}
	if scan_no_hash do return ""
	data, err := os.read_entire_file(fi.fullpath, context.allocator)
	if err != nil do return ""
	defer delete(data)
	body := data
	// SNES copier header: No-Intro hashes the ROM without it
	if has_ext(fi.name, ".sfc", ".smc") do body = consoles.snes_rom_body(body)
	v := fmt.aprintf("%08X", hash.crc32(body))
	sync.guard(&scan_cache_lock)
	rom_crc_cache[strings.clone(key)] = v
	return v
}

// "Legend of Zelda, The - A Link to the Past (USA) [!]" -> "The Legend of Zelda - A Link to the Past"
rom_display_title :: proc(name: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	depth := 0
	for r in name {
		switch r {
		case '(', '[': depth += 1
		case ')', ']': depth = max(depth - 1, 0)
		case:          if depth == 0 do strings.write_rune(&b, r == '_' ? ' ' : r)
		}
	}
	t := strings.trim_space(strings.to_string(b))
	for article in ([]string{"The", "A", "An"}) {
		suffix := fmt.tprintf(", %s", article)
		// "Zelda, The - Subtitle" or "Zelda, The"
		if i := strings.index(t, fmt.tprintf("%s - ", suffix)); i >= 0 {
			t = fmt.tprintf("%s %s%s", article, t[:i], t[i + len(suffix):])
			break
		}
		if strings.has_suffix(t, suffix) {
			t = fmt.tprintf("%s %s", article, t[:len(t) - len(suffix)])
			break
		}
	}
	return t != "" ? t : name
}

// ======== apps ========

Shell_App :: struct {
	title:     string,
	exe:       string,
	args:      string,
	img_file:  string,
	toml_file: string,
	dir:       string, // folder of the .toml: relative exe / img start here
	icon:      rl.Texture2D,
	has_icon:  bool,
}

// Bumped whenever APP/apps is scanned (installs, removals, rescans): cached reads of its
// files (app_store_toml_get) are redone.
apps_gen: int

scan_apps :: proc(out: ^[dynamic]Shell_App, apps_dir: string) {
	apps_gen += 1
	// APP/apps/<Name>.toml, or one folder down: APP/apps/<Name>/<Name>.toml (store installs)
	scan_apps_in(out, apps_dir, true)
}

// .toml files in one folder (and with `nested`, in its subfolders).
scan_apps_in :: proc(out: ^[dynamic]Shell_App, dir: string, nested := false) {
	fis, _ := list_dir(dir)
	for fi in fis {
		if fi.type == .Directory {
			if nested && !strings.has_suffix(fi.name, ".part") do scan_apps_in(out, fi.fullpath)
		} else if has_ext(fi.name, ".toml") {
			if a, ok := app_from_toml(fi.fullpath, dir); ok do append(out, a)
		}
	}
}

app_from_toml :: proc(toml_path, apps_dir: string) -> (Shell_App, bool) {
	data, err := os.read_entire_file(toml_path, context.allocator)
	if err != nil do return {}, false
	defer delete(data)
	text := string(data)

	a: Shell_App
	a.toml_file = strings.clone(toml_path)
	a.dir = strings.clone(apps_dir)
	stem := filepath.stem(toml_path)
	if !ini_str(text, "name", &a.title, nonempty = true) do a.title = strings.clone(stem)
	_ = ini_str(text, "exe", &a.exe, nonempty = true) || ini_str(text, "path", &a.exe)
	_ = ini_str(text, "exe_args", &a.args) || ini_str(text, "launch_args", &a.args) || ini_str(text, "args", &a.args)
	img, _ := ini_get(text, "img")
	a.img_file = resolve_app_image(apps_dir, stem, img)
	app_load_icon(&a)
	return a, true
}

// img= next to the .toml, else relative to the exe; without one, <stem>.png/.jpg/... beside it.
resolve_app_image :: proc(apps_dir, stem, img: string) -> string {
	if p := strings.trim_space(img); p != "" {
		if strings.has_prefix(p, "./") || strings.has_prefix(p, ".\\") do p = p[2:]
		if filepath.is_abs(p) do return strings.clone(p)
		if from_exe := tjoin({app.exe_dir, p}); !os.exists(tjoin({apps_dir, p})) && os.exists(from_exe) do return strings.clone(from_exe)
		return path_join({apps_dir, p})
	}
	for ext in ([]string{".png", ".jpg", ".jpeg", ".webp"}) {
		if cand := tjoin({apps_dir, fmt.tprintf("%s%s", stem, ext)}); os.exists(cand) do return strings.clone(cand)
	}
	return ""
}

app_load_icon :: proc(a: ^Shell_App) {
	a.icon, a.has_icon = load_texture_smooth(a.img_file)
}

unload_all_apps :: proc() {
	for &a in app.shell_apps do unload_tex(&a.icon, &a.has_icon)
}

// exe=: absolute, or relative to the .toml's folder, APP/apps, then the exe's folder (temp).
resolve_app_exe :: proc(a: ^Shell_App) -> (string, bool) {
	return resolve_exe(a.exe, {a.dir, app.apps_dir, app.exe_dir}, fallback = true)
}

is_steam_exe :: proc(path: string) -> bool {
	base := filepath.base(path)
	return eq_fold(base, "steam.exe") || base == "steam"
}

shell_app_launch :: proc(a: ^Shell_App) -> (ok: bool, detached: bool, err: string) {
	exe_path, has := resolve_app_exe(a)
	if !has {
		if strings.trim_space(a.exe) == "" do return false, false, fmt.tprintf("No exe set for %s — edit APP/apps .toml", a.title)
		return false, false, fmt.tprintf("Missing exe: %s", a.exe)
	}

	// own copies: preconfig and the session free the temp allocator
	exe_path = strings.clone(exe_path)
	defer delete(exe_path)
	_ = app_script_begin(exe_path, a.dir)
	defer app_script_end()
	cmd := platforms.exe_command(exe_path, strings.trim_space(a.args))
	pi, created := platforms.spawn_process(exe_path, cmd, filepath.dir(exe_path))
	if !created do return false, false, fmt.tprintf("Could not launch %s", a.title)
	if is_steam_exe(exe_path) do platforms.open_steam_big_picture()
	_, detached = run_session(pi, .App, a.title, filepath.base(exe_path))
	return true, detached, ""
}

// Autostart: one app (by its .toml file name) that Saber opens right after starting at
// sign-in in Autorun / Shell mode. Closing it lands back in Saber. Once per sign-in, so
// restarts / crash recovery / manual launches later in the session never reopen it.
AUTOSTART_DONE_VALUE :: "SaberAutostartDone"

app_is_autostart :: proc(a: ^Shell_App) -> bool {
	return app.settings.autostart_app != "" && eq_fold(app.settings.autostart_app, filepath.base(a.toml_file))
}

toggle_autostart_app :: proc(a: ^Shell_App) {
	if app_is_autostart(a) {
		app.settings.autostart_app = ""
		set_status("%s no longer starts at sign-in", a.title)
	} else {
		app.settings.autostart_app = strings.clone(filepath.base(a.toml_file))
		if app.settings.launch_mode == .Standalone {
			set_status("%s will autostart  ·  set Launch mode to Autorun or Shellrun in Settings", a.title)
		} else {
			set_status("%s will open at sign-in  ·  closing it returns to Saber", a.title)
		}
	}
	save_settings()
	sfx_click()
}

autostart_app_on_login :: proc() {
	if app.settings.autostart_app == "" || app.settings.launch_mode == .Standalone do return
	if !platforms.once_per_login(AUTOSTART_DONE_VALUE) do return
	for &a, i in app.shell_apps {
		if app_is_autostart(&a) {
			app.selected_app = i
			go_screen(.Apps)
			draw_splash(fmt.tprintf("Starting %s", a.title))
			activate_item(.Apps, i)
			return
		}
	}
	set_status("Autostart app %s not found in APP/apps", app.settings.autostart_app)
}

// Reloads APP/apps (store installs / removals, Register_App) without touching anything else.
apps_rescan :: proc() {
	unload_all_apps()
	for a in app.shell_apps {
		delete(a.title)
		delete(a.exe)
		delete(a.args)
		delete(a.img_file)
		delete(a.toml_file)
		delete(a.dir)
	}
	clear(&app.shell_apps)
	scan_apps(&app.shell_apps, app.apps_dir)
	clamp_selection(.Apps)
}

// Y on APPS flips between the grid and GET APPS (the app store).
apps_toggle_page :: proc() {
	app.apps_page = 1 - app.apps_page
	store.armed = -1
	if app.apps_page == 1 {
		store_on_open()
		sfx_click()
	} else {
		apps_rescan() // picks up .toml files added by hand meanwhile
		sfx_back()
	}
}

// "APPS 3   GET APPS (Y)"
draw_apps_tabs :: proc(y: f32) {
	if draw_page_tabs(y, {fmt.tprintf("APPS  %d", len(app.shell_apps)), "GET APPS"}, app.apps_page) do apps_toggle_page()
}

draw_apps :: proc(w, h: f32) {
	if app.apps_page == 1 {
		draw_app_store(w, h)
		return
	}
	draw_grid_page(.Apps, "APPS", "No apps yet. Press Y to get some, or add a .toml (name, exe, exe_args) to APP/apps.", w, h)
}

// ---------------------------------------------------------------------------
// Actions menu (X / right-click on an APPS card): Open, Autostart, Delete, [Uninstall], Close.
// Delete (press twice) = app_delete_toml without the uninstaller: store installs lose their app/
// folder, linked / hand-made apps only lose the card (.toml + art). Uninstall (press twice, only for
// store installs with an `uninstall=` command) runs that uninstaller first, then deletes the same.

App_Menu_Row :: enum {
	Open,
	Settings, // the app script's `actions` (only when it has some)
	Autostart,
	Delete,
	Uninstall,
	Close,
}

app_menu: struct {
	open:     bool,
	t:        f32,
	sel:      int,
	toml_buf: [512]u8,
	toml:     string, // the card's .toml: a rescan replaces the list, so it is looked up again
	armed:    bool,   // Delete / Uninstall pressed once (the selected row)
	program:  bool,   // app_delete_plan, read once on open: Saber installed its folder
	uninst:   bool,   // ... and it has an uninstaller
	settings: bool,   // its app.lua has `actions` (app_script.actions, collected on open)
	sub:      bool,   // showing those actions
	main_sel: int,    // the main list's row while sub is open
}

app_menu_open :: proc(i: int) {
	if input_locked() || i < 0 || i >= len(app.shell_apps) do return
	app_menu.toml = fmt.bprint(app_menu.toml_buf[:], app.shell_apps[i].toml_file)
	app_menu.sel = 0
	app_menu.armed = false
	app_menu.open = true
	plan := app_delete_plan(app.shell_apps[i].toml_file)
	app_menu.program, app_menu.uninst = plan.program != "", plan.program != "" && plan.uninstall != ""
	app_menu.sub = false
	app_menu.settings = false
	a := &app.shell_apps[i]
	exe, _ := resolve_app_exe(a)
	if path := app_script_find(exe, a.dir); path != "" && app_script_load(path, exe) != nil {
		app_menu.settings = app_script_collect("actions") > 0
	}
	sfx_click()
}

app_menu_index :: proc() -> int {
	for &a, i in app.shell_apps do if a.toml_file == app_menu.toml do return i
	return -1
}

app_menu_rows :: proc() -> []App_Menu_Row {
	rows := make([dynamic]App_Menu_Row, context.temp_allocator)
	append(&rows, App_Menu_Row.Open)
	if app_menu.settings do append(&rows, App_Menu_Row.Settings)
	append(&rows, App_Menu_Row.Autostart, App_Menu_Row.Delete)
	if app_menu.uninst do append(&rows, App_Menu_Row.Uninstall)
	append(&rows, App_Menu_Row.Close)
	return rows[:]
}

// The Settings submenu: the script's actions, then Back.
app_menu_sub_input :: proc() {
	n := len(app_script.actions) + 1
	app_menu.sel = clamp(app_menu.sel, 0, n - 1)
	nav_list(&app_menu.sel, n)
	if input.cancel || input.action || input.power {
		app_menu_sub_close()
		return
	}
	if input.confirm do app_menu_sub_choose(app_menu.sel)
}

app_menu_sub_choose :: proc(k: int) {
	if k >= len(app_script.actions) {
		app_menu_sub_close()
		return
	}
	sfx_click()
	if msg := app_script_run(k); msg != "" do set_status("%s", msg)
	app_script_collect("actions") // rows may name the new state
	app_menu.sel = clamp(k, 0, len(app_script.actions))
}

app_menu_sub_close :: proc() {
	app_menu.sub = false
	app_menu.sel = app_menu.main_sel
	sfx_back()
}

app_menu_input :: proc() {
	i := app_menu_index()
	if i < 0 {
		app_menu.open = false
		return
	}
	if app_menu.sub {
		app_menu_sub_input()
		return
	}
	rows := app_menu_rows()
	app_menu.sel = clamp(app_menu.sel, 0, len(rows) - 1)
	if nav_list(&app_menu.sel, len(rows)) do app_menu.armed = false
	if input.cancel || input.action || input.power {
		app_menu.open = false
		sfx_back()
		return
	}
	if input.confirm do app_menu_choose(i, rows[app_menu.sel])
}

app_menu_choose :: proc(i: int, row: App_Menu_Row) {
	a := &app.shell_apps[i]
	switch row {
	case .Open:
		app_menu.open = false
		app.pending_open = [2]int{int(Screen.Apps), i}
	case .Settings:
		app_menu.main_sel = app_menu.sel
		app_menu.sub = true
		app_menu.sel = 0
		sfx_click()
	case .Autostart: toggle_autostart_app(a)
	case .Delete, .Uninstall:
		if !confirm_twice(&app_menu.armed) do return
		app_menu.open = false
		name := strings.clone(a.title, context.temp_allocator)
		ok := app_delete_toml(strings.clone(a.toml_file, context.temp_allocator), name, uninstall = row == .Uninstall) // a is gone after this
		set_status(ok ? "%s deleted" : "%s deleted, but some files couldn't be removed (is it running?)", name)
		sfx_back()
	case .Close:
		app_menu.open = false
		sfx_back()
	}
}

APP_MENU_ICONS := [App_Menu_Row]Menu_Icon {
	.Open      = .Play,
	.Settings  = .Settings,
	.Autostart = .Star,
	.Delete    = .Delete,
	.Uninstall = .Delete,
	.Close     = .Close,
}

app_menu_label :: proc(a: ^Shell_App, row: App_Menu_Row, selected: bool) -> string {
	armed := app_menu.armed && selected
	switch row {
	case .Open:      return "Open"
	case .Settings:  return fmt.tprintf("%s Settings", app_script.name)
	case .Autostart: return app_is_autostart(a) ? "Don't Autostart" : "Autostart at Sign-in"
	case .Delete:
		if !armed do return "Delete"
		return app_menu.program ? "Press Again: Delete Card and App Folder" : "Press Again: Remove Card"
	case .Uninstall: return armed ? "Press Again: Run Uninstaller and Delete" : "Uninstall"
	case .Close:     return "Close"
	}
	return ""
}

draw_app_menu :: proc(w, h: f32) {
	if !modal_fade(&app_menu.t, app_menu.open) do return
	i := app_menu_index()
	if i < 0 {
		app_menu.open = false
		return
	}
	a := &app.shell_apps[i]
	if app_menu.sub {
		n := len(app_script.actions) + 1
		app_menu.sel = clamp(app_menu.sel, 0, n - 1)
		labels := make([]string, n, context.temp_allocator)
		icons := make([]Menu_Icon, n, context.temp_allocator)
		for act, k in app_script.actions {
			labels[k] = act.name
			icons[k] = .Mods
		}
		labels[n - 1] = "Back"
		icons[n - 1] = .Close
		if clicked := draw_modal_menu(fmt.tprintf("%s Settings", app_script.name), "Applied the next time it starts", labels, app_menu.sel, app_menu.t, w, h, app_menu.open, icons = icons); clicked >= 0 {
			app_menu.sel = clicked
			app_menu_sub_choose(clicked)
		}
		return
	}
	rows := app_menu_rows()
	app_menu.sel = clamp(app_menu.sel, 0, len(rows) - 1)
	labels := make([]string, len(rows), context.temp_allocator)
	icons := make([]Menu_Icon, len(rows), context.temp_allocator)
	for row, k in rows {
		labels[k] = app_menu_label(a, row, k == app_menu.sel)
		icons[k] = APP_MENU_ICONS[row]
	}
	sub := "Delete removes the card; the program itself stays installed"
	switch {
	case app_menu.uninst:  sub = "Delete: just Saber's copy  ·  Uninstall: also runs its uninstaller"
	case app_menu.program: sub = "Installed by Saber: Delete removes its folder too"
	}
	if clicked := draw_modal_menu(a.title, sub, labels, app_menu.sel, app_menu.t, w, h, app_menu.open, icons = icons); clicked >= 0 {
		if clicked != app_menu.sel do app_menu.armed = false
		app_menu.sel = clicked
		app_menu_choose(i, rows[clicked])
	}
}

// ======== app scripts ========

// An app may come with a Lua script: app.lua in its folder (APP/apps/<Folder>/app.lua; the store keeps
// the recipe there on install, hand-made apps add their own). Besides the store fields it may return:
//
//   preconfig      = function(ctx) end   -- before every start (opened from APPS, or as a game's emulator)
//                                         -- ctx = { exe, exe_dir, rom, platform, title, serial }; the game
//                                         -- fields only when it plays one (ext_emu_play). Playing a game,
//                                         -- it may return a string: this start's arguments in place of
//                                         -- the platform's template ({rom} is still replaced)
//   actions        = { { name=, description=, Do=function() return "status" end }, ... }
//                                         -- out of app: "<name> Settings" in the APPS actions menu
//   in_app_actions = { ... }              -- while it runs: "<name> Options" in the Home-button overlay
//                                         -- (Send_Keys presses keys in the app once the overlay closes)
//   freeze_in_overlay = true | function() return bool end
//                                         -- suspend the app's processes while the overlay is open
//                                         -- (nothing runs, no pad / key input reaches it)
//   boot_error     = function(ctx) return "why" end
//                                         -- playing a game: why it didn't start, shown in an alert (nil =
//                                         -- no problem / no idea). ctx as for preconfig, plus `state`:
//                                         --   "start"   after preconfig, before the emulator runs: a
//                                         --             message stops the start
//                                         --   "running" every second for its first BOOT_WATCH_SEC: a
//                                         --             message closes the emulator (it failed and sits on
//                                         --             its own error box). ctx.windows = the titles of
//                                         --             its visible windows (that error box's caption)
//                                         --   "ended"   it closed by itself within BOOT_WATCH_SEC
//                                         --             (ctx.seconds it ran, ctx.exit_code)
//                                         -- Without one (or when it says nothing), an emulator that dies
//                                         -- early with an error code still gets an alert.
//
// Either list may be a function returning the list, asked each time its menu opens, so rows can show
// state ("Console Mode: Docked"). The script gets the full plugin API (lua_saber_state) plus APP_EXE
// (the resolved exe, "" = unknown); PLUGIN_DIR = its folder, SAVE_DIR = APP/savedata/apps/<Folder>/.
// Calls run under the Lua watchdog. One state at a time: launches and the APPS menu load it fresh
// (edits apply without a restart); the overlay keeps the one preconfig ran in.

// An environment variable an app script set (Set_Env), with the value it had before.
App_Script_Env :: struct {
	name, old: string, // heap
	had:       bool,
}

App_Script_Action :: struct {
	ref:  c.int, // Do, in the state's registry
	name: string,
}

app_script: struct {
	path:       string, // loaded script (heap), "" = none
	name:       string, // its `name` (heap)
	L:          ^lua_State,
	actions:    [dynamic]App_Script_Action, // the last collected list
	live:       string,                     // script of the running session (heap), "" = none
	live_exe:   string,                     // its exe (heap)
	live_kind:  string,                     // its save_kind and home (app_script_load; heap)
	live_home:  string,
	in_overlay: bool,                       // an in-app action runs: Send_Keys queues
	keys:       [dynamic]string,            // queued Send_Keys (heap)
	env:        [dynamic]App_Script_Env,    // Set_Env calls of the live script, undone at its end
}

// app.lua of an app: in its .toml's folder (unless that's APP/apps itself), else the nearest folder above
// the exe that is inside APP/apps (APP/apps/Eden/eden.exe, APP/apps/Eden/app/eden.exe). Temp; "" = none.
app_script_find :: proc(exe, toml_dir: string) -> string {
	key :: proc(p: string) -> string {
		s, _ := strings.replace_all(ascii_lower(p, context.temp_allocator), "/", "\\", context.temp_allocator)
		return strings.trim_right(s, "\\")
	}
	apps := key(app.apps_dir)
	if toml_dir != "" && key(toml_dir) != apps {
		if p := tjoin({toml_dir, "app.lua"}); os.exists(p) do return p
	}
	if exe == "" do return ""
	dir := filepath.dir(exe)
	for i := 0; i < 8; i += 1 {
		k := key(dir)
		if !strings.has_prefix(k, apps) || len(k) <= len(apps) || k[len(apps)] != '\\' do break
		if p := tjoin({dir, "app.lua"}); os.exists(p) do return p
		parent := filepath.dir(dir)
		if parent == dir do break
		dir = parent
	}
	return ""
}

app_script_actions_clear :: proc() {
	for a in app_script.actions {
		if app_script.L != nil do luaL_unref(app_script.L, LUA_REGISTRYINDEX, a.ref)
		delete(a.name)
	}
	clear(&app_script.actions)
}

app_script_close :: proc() {
	app_script_actions_clear()
	if app_script.L != nil {
		lua_state_forget(app_script.L)
		lua_close(app_script.L)
		app_script.L = nil
	}
	delete(app_script.path)
	delete(app_script.name)
	app_script.path, app_script.name = "", ""
}

// The script's state (nil = none / it failed, logged). `fresh` reloads it even if it's the loaded one.
// save_kind: SAVE_DIR = APP/savedata/<save_kind>/<its folder>/.
// home = the folder the script works for (PLUGIN_DIR, SAVE_DIR's name); "" = the script's own folder.
app_script_load :: proc(path, exe: string, fresh := true, save_kind := "apps", home := "") -> ^lua_State {
	if path == "" do return nil
	if !fresh && app_script.L != nil && app_script.path == path do return app_script.L
	path, exe := strings.clone(path, context.temp_allocator), strings.clone(exe, context.temp_allocator)
	home := strings.clone(home != "" ? home : filepath.dir(path), context.temp_allocator)
	app_script_close()
	L, err := lua_saber_state(path, home, save_kind = save_kind)
	if L == nil {
		plugin_logf("app script %s: %s", path, err)
		set_status("%s: %s", filepath.base(filepath.dir(path)), err)
		return nil
	}
	lua_watch_install(L)
	lua_setglobal(L, "APP")
	lua_set_global_string(L, "APP_EXE", exe)
	lua_getglobal(L, "APP")
	app_script.name = strings.clone(lua_field_string(L, -1, "name"))
	lua_pop(L, 1)
	if app_script.name == "" do app_script.name = strings.clone(filepath.base(home))
	app_script.path = strings.clone(path)
	app_script.L = L
	return L
}

// pcall under the watchdog; errors are logged (and returned).
app_script_pcall :: proc(L: ^lua_State, nargs, nresults: c.int, what: string) -> (ok: bool, err: string) {
	lua_watch_begin(L, always = true)
	ok = lua_pcall(L, nargs, nresults, 0) == LUA_OK
	lua_watch_end()
	if !ok {
		err = strings.clone(lua_string(L, -1), context.temp_allocator)
		plugin_logf("app %s: %s: %s", app_script.name, what, err)
		lua_pop(L, 1)
	}
	return
}

// Before an app starts: loads its script (if any), runs preconfig and remembers it for the overlay.
// `g` = the game it is about to play (external emulators), nil = opened on its own. args = the
// arguments preconfig returned for this start (temp; "" = none).
app_script_begin :: proc(exe, toml_dir: string, g: ^Game = nil, save_kind := "apps", home := "") -> (args: string) {
	app_script_end()
	path := app_script_find(exe, toml_dir)
	if path == "" do return
	L := app_script_load(path, exe, save_kind = save_kind, home = home)
	if L == nil do return
	app_script.live = strings.clone(path)
	app_script.live_exe = strings.clone(exe)
	app_script.live_kind = strings.clone(save_kind)
	app_script.live_home = strings.clone(home)
	top := lua_gettop(L)
	defer lua_settop(L, top)
	lua_getglobal(L, "APP")
	if lua_getfield(L, -1, "preconfig") != LUA_TFUNCTION do return
	app_script_push_ctx(L, exe, g)
	ok, err := app_script_pcall(L, 1, 1, "preconfig")
	if !ok {
		set_status("%s setup failed: %s", app_script.name, err)
		return
	}
	if g != nil && lua_type(L, -1) == LUA_TSTRING do args = strings.clone(lua_string(L, -1), context.temp_allocator)
	return
}

// The ctx table preconfig / boot_error get.
app_script_push_ctx :: proc(L: ^lua_State, exe: string, g: ^Game) {
	lua_createtable(L, 0, 10)
	push_field(L, "exe", exe)
	push_field(L, "exe_dir", filepath.dir(exe))
	if g != nil {
		push_field(L, "rom", g.rom_path)
		push_field(L, "platform", RETRO_PLATFORM_DIR[g.platform])
		push_field(L, "title", g.title)
		push_field(L, "serial", g.disc_serial)
		if game_is_pc(g) {
			// a PC game played through a launcher mod: the game's own exe and its folder
			game_exe := ""
			if p, has := resolve_launch_exe(g); has do game_exe, _ = filepath.abs(p, context.temp_allocator)
			push_field(L, "game_exe", game_exe)
			game_dir := game_exe != "" ? filepath.dir(game_exe) : g.root
			push_field(L, "game_dir", game_dir)
		}
		ext_emu_push_mods(L, g)
		ext_emu_push_content(L, g)
	}
}

// The running app script's boot_error for `state` ("start", "running", "ended"): why the game didn't
// start (temp), "" = no problem, no idea, or no such function.
app_script_boot_error :: proc(g: ^Game, state: string, seconds := 0, exit_code: u32 = 0, windows: []string = nil) -> string {
	L := app_script.L
	if L == nil || app_script.live == "" do return ""
	top := lua_gettop(L)
	defer lua_settop(L, top)
	lua_getglobal(L, "APP")
	if lua_type(L, -1) != LUA_TTABLE || lua_getfield(L, -1, "boot_error") != LUA_TFUNCTION do return ""
	app_script_push_ctx(L, app_script.live_exe, g)
	push_field(L, "state", state)
	if state == "running" {
		lua_createtable(L, c.int(len(windows)), 0)
		for t, i in windows {
			lua_pushstring(L, text_cs(t))
			lua_rawseti(L, -2, i64(i + 1))
		}
		lua_setfield(L, -2, "windows")
	}
	if state == "ended" {
		lua_pushinteger(L, i64(seconds))
		lua_setfield(L, -2, "seconds")
		lua_pushinteger(L, i64(exit_code))
		lua_setfield(L, -2, "exit_code")
	}
	if ok, _ := app_script_pcall(L, 1, 1, "boot_error"); !ok || lua_type(L, -1) != LUA_TSTRING do return ""
	return strings.clone(strings.trim_space(lua_string(L, -1)), context.temp_allocator)
}

// ctx.mods for an emulator's preconfig: every file mod Saber's Mods menu has for the game,
// {name, dir (absolute folder), on}, so the script can hand the "on" ones to the emulator (Eden: links
// in its load folder) and take the "off" ones back. Left out when the game has no mods folder.
ext_emu_push_mods :: proc(L: ^lua_State, g: ^Game) {
	folders := mods_game_folders(g)
	if len(folders) == 0 do return
	lua_createtable(L, 0, 0)
	n: i64 = 0
	for gdir in folders {
		off, _ := mods_state_load(mods_state_path(g, gdir))
		for mf in mods_in_folder(gdir, true) {
			full, _ := filepath.abs(mf.fullpath, context.temp_allocator)
			full, _ = strings.replace_all(full, "/", "\\", context.temp_allocator)
			lua_createtable(L, 0, 3)
			push_field(L, "name", mf.name)
			push_field(L, "dir", full)
			lua_pushboolean(L, mods_name_in(off[:], mf.name) ? 0 : 1)
			lua_setfield(L, -2, "on")
			n += 1
			lua_rawseti(L, -2, n)
		}
	}
	lua_setfield(L, -2, "mods")
}

// After the session: drops the overlay's script.
app_script_end :: proc() {
	delete(app_script.live)
	delete(app_script.live_exe)
	delete(app_script.live_kind)
	delete(app_script.live_home)
	app_script.live, app_script.live_exe, app_script.live_kind, app_script.live_home = "", "", "", ""
	app_script_close()
	for k in app_script.keys do delete(k)
	clear(&app_script.keys)
	for e in app_script.env {
		if e.had do os.set_env(e.name, e.old)
		else do os.unset_env(e.name)
		delete(e.name)
		delete(e.old)
	}
	clear(&app_script.env)
}

// Fills app_script.actions from APP[field] (a list, or a function returning one). Count of actions.
app_script_collect :: proc(field: cstring) -> int {
	app_script_actions_clear()
	L := app_script.L
	if L == nil do return 0
	top := lua_gettop(L)
	defer lua_settop(L, top)
	lua_getglobal(L, "APP")
	t := lua_getfield(L, -1, field)
	if t == LUA_TFUNCTION {
		if ok, _ := app_script_pcall(L, 0, 1, string(field)); !ok do return 0
	}
	if lua_type(L, -1) != LUA_TTABLE do return 0
	list := lua_gettop(L)
	for i in 1 ..= i64(lua_rawlen(L, list)) {
		lua_rawgeti(L, list, i)
		if lua_type(L, -1) == LUA_TTABLE {
			name := lua_field_string(L, -1, "name")
			if name != "" && lua_getfield(L, -1, "Do") == LUA_TFUNCTION {
				ref := luaL_ref(L, LUA_REGISTRYINDEX) // pops Do
				append(&app_script.actions, App_Script_Action{ref = ref, name = strings.clone(name)})
			} else {
				lua_pop(L, 1)
			}
		}
		lua_pop(L, 1)
	}
	return len(app_script.actions)
}

// Runs a collected action; its status message ("" = nothing to say).
app_script_run :: proc(i: int) -> string {
	L := app_script.L
	if L == nil || i < 0 || i >= len(app_script.actions) do return ""
	a := app_script.actions[i]
	top := lua_gettop(L)
	defer lua_settop(L, top)
	lua_rawgeti(L, LUA_REGISTRYINDEX, i64(a.ref))
	ok, err := app_script_pcall(L, 0, 1, a.name)
	if !ok do return fmt.tprintf("%s failed: %s", a.name, err)
	if lua_type(L, -1) == LUA_TSTRING do return strings.clone(lua_string(L, -1), context.temp_allocator)
	return ""
}

// The running session's script state (kept from preconfig; loaded again the same way if it was closed).
app_script_live_load :: proc() -> ^lua_State {
	return app_script_load(app_script.live, app_script.live_exe, fresh = false, save_kind = app_script.live_kind, home = app_script.live_home)
}

// The running session's in-app actions, from the overlay: loads the live script (kept from preconfig).
app_script_live_actions :: proc() -> int {
	if app_script.live == "" do return 0
	if app_script_live_load() == nil do return 0
	return app_script_collect("in_app_actions")
}

// A yes / no field of the running session's script (a boolean, or a function returning one), read
// from the live state; false when there is no script or it fails.
app_script_live_flag :: proc(field: cstring) -> bool {
	if app_script.live == "" do return false
	L := app_script_live_load()
	if L == nil do return false
	top := lua_gettop(L)
	defer lua_settop(L, top)
	lua_getglobal(L, "APP")
	if lua_getfield(L, -1, field) == LUA_TFUNCTION {
		if ok, _ := app_script_pcall(L, 0, 1, string(field)); !ok do return false
	}
	return lua_type(L, -1) == LUA_TBOOLEAN && lua_toboolean(L, -1) != 0
}

// Presses the keys queued by an in-app action (the app has the focus again).
app_script_press_keys :: proc() {
	if len(app_script.keys) == 0 do return
	platforms.sleep_ms(120) // let the app take the focus before the keys arrive
	for k in app_script.keys {
		if !platforms.send_keys(k) do plugin_logf("app %s: Send_Keys: unknown keys \"%s\"", app_script.name, k)
		delete(k)
		platforms.sleep_ms(40)
	}
	clear(&app_script.keys)
}

// ======== movies ========

Movie :: struct {
	title:     string,
	path:      string,
	thumb:     rl.Texture2D,
	has_thumb: bool,
	thumb_file: string,
}

VIDEO_EXTS :: []string{".mp4", ".mkv", ".avi", ".mov", ".wmv", ".webm", ".m4v", ".mpg", ".mpeg", ".flv", ".ts", ".m2ts"}

// Cached on scan; the Movies page shows it every frame.
movie_player_label: string

scan_movies :: proc(out: ^[dynamic]Movie, movies_dir: string) {
	_, _, movie_player_label, _ = platforms.movie_player()
	fis, _ := list_dir(movies_dir)
	for fi in fis {
		base := fi.name if fi.name != "" else filepath.base(fi.fullpath)
		if fi.type == .Directory || !has_ext(base, ..VIDEO_EXTS) do continue
		m: Movie
		m.path = strings.clone(fi.fullpath)
		m.title = strings.clone(filepath.stem(base))
		m.thumb_file = resolve_movie_thumb(movies_dir, filepath.stem(base), m.path)
		movie_load_thumb(&m)
		append(out, m)
	}
}

thumbs_dir :: proc(movies_dir: string) -> string {
	dir := tjoin({movies_dir, "_thumbs"})
	_ = os.make_directory(dir)
	return dir
}

file_mtime :: proc(path: string) -> (time.Time, bool) {
	fi, err := os.stat(path, context.temp_allocator)
	return fi.modification_time, err == nil
}

// The cached thumbnail is at least as new as the video.
cache_is_fresh :: proc(cache_path, video_path: string) -> bool {
	ct, cok := file_mtime(cache_path)
	if !cok do return false
	vt, vok := file_mtime(video_path)
	return !vok || time.time_to_unix_nano(ct) >= time.time_to_unix_nano(vt)
}

// <stem>.png/.jpg/... beside the video, else a frame grabbed into _thumbs (cached).
resolve_movie_thumb :: proc(movies_dir, stem, video_path: string) -> string {
	for ext in ([]string{".png", ".jpg", ".jpeg", ".webp"}) {
		if cand := tjoin({movies_dir, fmt.tprintf("%s%s", stem, ext)}); os.exists(cand) do return strings.clone(cand)
	}
	cache := path_join({thumbs_dir(movies_dir), fmt.tprintf("%s.png", stem)})
	if cache_is_fresh(cache, video_path) || extract_movie_thumb(video_path, cache) || os.exists(cache) do return cache
	// Empty marker: rescans skip the slow extractors (delete _thumbs to retry).
	_ = os.write_entire_file(cache, []u8{})
	delete(cache)
	return ""
}

movie_load_thumb :: proc(m: ^Movie) {
	if m.thumb_file == "" do return
	if fi, err := os.stat(m.thumb_file, context.temp_allocator); err != nil || fi.size == 0 do return
	m.thumb, m.has_thumb = load_texture_smooth(m.thumb_file)
}

extract_movie_thumb :: proc(video_path, dest_png: string) -> bool {
	return platforms.extract_thumb_shell(video_path, dest_png) || extract_thumb_ffmpeg(video_path, dest_png) || extract_thumb_vlc(video_path, dest_png)
}

extract_thumb_ffmpeg :: proc(video_path, dest_png: string) -> bool {
	exe := platforms.find_ffmpeg_exe() or_return
	// 8 s in first; short clips: 1 s in
	for seek in ([2]string{"-ss 8", "-ss 1"}) {
		cmd := fmt.tprintf("%s -y %s -i %s -frames:v 1 -vf scale=640:-2 -q:v 4 %s", platforms.quote_arg(exe), seek, platforms.quote_arg(video_path), platforms.quote_arg(dest_png))
		if platforms.run_hidden_process(exe, cmd, 20000) do return os.exists(dest_png)
	}
	return false
}

extract_thumb_vlc :: proc(video_path, dest_png: string) -> bool {
	exe := platforms.find_vlc_exe() or_return
	out_dir := filepath.dir(dest_png)
	cmd := fmt.tprintf(
		"%s -I dummy --dummy-quiet --no-audio --no-video-title-show --video-filter=scene --scene-format=png --scene-ratio=100000 --scene-prefix=thumb --scene-replace --scene-path=%s --start-time=8 --stop-time=9 --run-time=1 --play-and-exit %s",
		platforms.quote_arg(exe),
		platforms.quote_arg(out_dir),
		platforms.quote_arg(video_path),
	)
	_ = platforms.run_hidden_process(exe, cmd, 25000)
	for name in ([]string{"thumb.png", "thumb00001.png", "thumb00000.png"}) {
		if c := tjoin({out_dir, name}); os.exists(c) {
			if c != dest_png do _ = os.rename(c, dest_png)
			break
		}
	}
	return os.exists(dest_png)
}

unload_all_movies :: proc() {
	for &m in app.movies do unload_tex(&m.thumb, &m.has_thumb)
}

movie_launch :: proc(m: ^Movie) -> (ok: bool, err: string) {
	if m == nil || m.path == "" || !os.exists(m.path) do return false, "Movie file missing"
	exe, prefix, player_name, found := platforms.movie_player()
	if !found do return false, platforms.MOVIE_PLAYER_HINT
	cmd := fmt.tprintf("%s %s %s", platforms.quote_arg(exe), prefix, platforms.quote_arg(m.path))
	pi, created := platforms.spawn_process(exe, cmd, filepath.dir(exe))
	if !created do return false, fmt.tprintf("Could not start %s", player_name)
	run_session(pi, .Movie, m.title, filepath.base(exe))
	return true, ""
}

// ======== session ========

// A running game / app / movie that Saber is hidden behind.

Launch_Kind :: enum {
	Game,
	App,
	Movie,
}

MAX_TRACKED :: 64

Session :: struct {
	kind:          Launch_Kind,
	title:         string,
	handle:        platforms.Proc_Handle,
	pid:           u32,
	steam_appid:   u32,    // != 0: started by Steam, which knows whether it still runs (steam.odin)
	exe_name:      string, // also track stray processes with this name (launchers that re-spawn)
	pids:          [MAX_TRACKED]u32,
	pid_count:     int,
	started:       f64,
	main_hwnd:     platforms.Window_Handle,
	seen_window:   bool,
	steam_seen:    bool, // Steam said the game runs
	window_at:     f64,  // when its first window showed
	windowless_at: f64,
	gone_at:       f64,
	focus_tries:   int,
	refocus_at:    f64,
	detached:      bool, // user chose "Return to Saber" while it keeps running
	quit:          bool, // user chose "Quit" in the overlay
}

// An external emulator's start, watched for a failed boot (ext_emu_play, app script boot_error).
BOOT_WATCH_SEC :: 60

Boot_Watch :: struct {
	g:         ^Game,
	next_at:   f64,
	error:     string, // heap: why the game didn't start (Saber closed the emulator), "" = none seen
	quit:      bool,   // the player quit it from the overlay
	exit_code: u32,    // the launched process's, once it ended
}

POLL_MS :: 33
VCURSOR_POLL_MS :: 8
TRACK_INTERVAL :: 0.25
EXIT_GRACE :: 0.7
// Apps like Steam/Discord drop to the tray instead of exiting; treat "no windows" as closed.
APP_WINDOWLESS_SEC :: 4.0
APP_NEVER_SHOWN_SEC :: 15.0
FOCUS_WINDOW_SEC :: 10.0
REFOCUS_SEC :: 1.0

// Blocks until the launched program (and anything it spawned) is gone, or the
// user leaves it from the Home-button overlay. Returns seconds spent, and whether
// it was left running.
run_session :: proc(pi: platforms.Proc_Info, kind: Launch_Kind, title, exe_name: string, watch: ^Boot_Watch = nil, steam_appid: u32 = 0) -> (seconds: int, detached: bool) {
	// own copies: the loop below frees the temp allocator the caller's may live in
	title, exe_name := strings.clone(title), strings.clone(exe_name)
	defer delete(title)
	defer delete(exe_name)
	s := Session{
		kind     = kind,
		title    = title,
		handle   = platforms.proc_handle(pi),
		pid      = platforms.proc_pid(pi),
		exe_name = exe_name,
		started  = rl.GetTime(),
		steam_appid = steam_appid,
	}
	if s.pid != 0 { // Steam's games have no process of ours to start from
		s.pids[0] = s.pid
		s.pid_count = 1
	}
	defer platforms.proc_release(pi)

	defer splash_end()
	if !splash.active {
		sfx_start()
		theme_pause_for_game()
	}
	platforms.allow_foreground()
	if !splash.active do platforms.hide_for_child()
	guide_reset()
	// a virtual cursor turned on for this program (vcursor.odin) goes off with it
	vcursor_was_on := vcursor.on
	defer if vcursor.on && !vcursor_was_on do vcursor_set(false)

	next_track: f64 = 0
	for {
		now := rl.GetTime()
		if now >= next_track {
			next_track = now + TRACK_INTERVAL
			if session_tick(&s, now) do break
			if watch != nil && session_boot_failed(&s, watch, now) do break
			// keep the splash up until the game has a window to cover the desktop
			if splash.active && splash_intro_done() && (s.seen_window || now - s.started >= SPLASH_MAX_SEC) {
				platforms.hide_for_child()
				splash_end()
			}
		}
		if guide_pressed() {
			if pause_menu(&s) do break
			splash_end()
			next_track = 0
		}
		if splash.active {
			splash_frame() // paced by vsync; pumps messages
			continue
		}
		platforms.hide_for_child()
		vcursor_update()
		// the virtual cursor needs a smooth rate; otherwise idle at POLL_MS. Wait on the root process
		// only while it runs: an exited one stays signalled, and the loop would spin (launchers that
		// start the game and quit, games that restart themselves)
		root := platforms.proc_alive(s.handle) ? s.handle : nil
		platforms.msg_wait(root, vcursor.on ? VCURSOR_POLL_MS : POLL_MS)
		free_all(context.temp_allocator)
	}

	if watch != nil {
		watch.quit = s.quit
		if code, done := platforms.proc_exit_code(s.handle); done do watch.exit_code = code
	}
	platforms.restore_after_child()
	theme_resume_after_game()
	eat_input()
	return int(rl.GetTime() - s.started), s.detached
}

// While the game boots, asks the app script's boot_error once a second; when it names a failure the
// emulator is closed (it would sit on its own error box) and the session ends.
session_boot_failed :: proc(s: ^Session, w: ^Boot_Watch, now: f64) -> bool {
	if now - s.started >= BOOT_WATCH_SEC || now < w.next_at do return false
	w.next_at = now + 1
	why := app_script_boot_error(w.g, "running", windows = platforms.pids_window_titles(s.pids[:s.pid_count]))
	if why == "" do return false
	w.error = strings.clone(why)
	session_refresh_pids(s)
	platforms.pids_kill(s.pids[:s.pid_count], s.handle)
	return true
}

// Returns true when the session is over.
session_tick :: proc(s: ^Session, now: f64) -> bool {
	session_refresh_pids(s)
	if s.pid_count == 0 {
		if steam_session_on(s, now) do return false
		if s.gone_at == 0 do s.gone_at = now
		return now - s.gone_at >= EXIT_GRACE
	}
	s.gone_at = 0

	hwnd := platforms.pids_main_window(s.pids[:s.pid_count])
	if hwnd != nil {
		s.main_hwnd = hwnd
		if !s.seen_window do s.window_at = now
		s.seen_window = true
		s.windowless_at = 0
		// Without Explorer nobody hands focus to a new window; exclusive-fullscreen
		// games render black or flicker if they start in the background.
		fg := platforms.foreground_window()
		since := s.steam_appid != 0 ? s.window_at : s.started // Steam can take a while to get to the game
		if now - since < FOCUS_WINDOW_SEC && !session_owns_window(s, fg) && s.focus_tries < 20 {
			s.focus_tries += 1
			platforms.force_foreground(hwnd)
		} else if app.in_shell && s.kind == .Game && (fg == nil || fg == platforms.native_hwnd()) && now >= s.refocus_at {
			// No taskbar to click back into the game: when focus fell to nobody (a launcher
			// or popup closed) or to Saber's hidden window, hand it back. A background game
			// gets throttled by Windows, and many pause or drop frames when unfocused.
			s.refocus_at = now + REFOCUS_SEC
			platforms.force_foreground(hwnd)
		}
	} else if s.kind == .App {
		if s.seen_window {
			if s.windowless_at == 0 do s.windowless_at = now
			return now - s.windowless_at >= APP_WINDOWLESS_SEC
		}
		root_done := !platforms.proc_alive(s.handle)
		return root_done && now - s.started >= APP_NEVER_SHOWN_SEC
	}
	return false
}

generic_wait_exe :: proc(name: string) -> bool {
	for n in ([]string{"cmd.exe", "powershell.exe", "pwsh.exe", "conhost.exe", "explorer.exe", "Saber.exe"}) {
		if eq_fold(name, n) do return true
	}
	return false
}

// Track the root, its live descendants (including orphans whose parent we already
// knew) and same-named processes, using one snapshot per tick.
session_refresh_pids :: proc(s: ^Session) {
	rows: [1024]platforms.Proc_Row
	match_name := s.exe_name != "" && !generic_wait_exe(s.exe_name) ? s.exe_name : ""
	count := platforms.snapshot_processes(rows[:], match_name)
	if count < 0 do return

	known := s.pids
	known_n := s.pid_count
	in_known :: proc(list: []u32, pid: u32) -> bool {
		for p in list {
			if p == pid do return true
		}
		return false
	}
	next: [MAX_TRACKED]u32
	n := 0
	self := u32(os.get_pid())
	root_alive := platforms.proc_alive(s.handle)
	if root_alive {
		next[0] = s.pid
		n = 1
	}
	changed := true
	for changed && n < MAX_TRACKED {
		changed = false
		for r in rows[:count] {
			if r.pid == 0 || r.pid == self || r.pid == s.pid || in_known(next[:n], r.pid) do continue
			if r.named || in_known(known[:known_n], r.pid) || in_known(known[:known_n], r.ppid) || in_known(next[:n], r.ppid) {
				next[n] = r.pid
				n += 1
				changed = true
				if n == MAX_TRACKED do break
			}
		}
	}
	s.pids = next
	s.pid_count = n
}

session_owns_pid :: proc(s: ^Session, pid: u32) -> bool {
	for p in s.pids[:s.pid_count] {
		if p == pid do return true
	}
	return false
}

session_owns_window :: proc(s: ^Session, hwnd: platforms.Window_Handle) -> bool {
	if hwnd == nil do return false
	return session_owns_pid(s, platforms.window_pid(hwnd))
}

// ---------------------------------------------------------------------------
// Home / Guide button. The Xbox button is only exposed by the undocumented
// XInputGetStateEx (ordinal 100); other pads come through raylib's MIDDLE button.

guide_was_down: bool

guide_down :: proc() -> bool {
	down := platforms.xinput_guide_down()
	for i in 0 ..< MAX_PADS {
		if rl.IsGamepadAvailable(i32(i)) && rl.IsGamepadButtonDown(i32(i), .MIDDLE) do down = true
	}
	return down
}

guide_reset :: proc() {
	guide_was_down = guide_down()
}

// `poll` refreshes raylib's pad state; only needed while no frames are being drawn.
guide_pressed :: proc(poll := true) -> bool {
	if poll do rl.PollInputEvents()
	down := guide_down()
	pressed := down && !guide_was_down
	guide_was_down = down
	return pressed
}

// ---------------------------------------------------------------------------
// In-game overlay

Pause_Choice :: enum {
	Resume,
	Home,
	Options, // the app script's in_app_actions (only when it has some)
	Cursor,  // virtual cursor on / off after the overlay (vcursor.odin); also Y
	Quit,
}

PAUSE_CHOICE_ICONS := [Pause_Choice]Menu_Icon {
	.Resume  = .Play,
	.Home    = .Home,
	.Options = .Settings,
	.Cursor  = .Pointer,
	.Quit    = .Power,
}

pause_label :: proc(s: ^Session, c: Pause_Choice) -> string {
	switch c {
	case .Resume:  return "Resume"
	case .Home:    return "Return to Saber"
	case .Options: return fmt.tprintf("%s Options", app_script.name)
	case .Cursor:  return pause.cursor ? "Virtual Cursor: On" : "Virtual Cursor: Off"
	case .Quit:
		if s.kind == .App do return "Close App"
		if s.kind == .Movie do return "Stop Movie"
		return "Quit Game"
	}
	return ""
}

// The overlay's state besides app.pause_sel / pause_t.
pause: struct {
	rows:     [dynamic]Pause_Choice,
	sub:      bool, // showing the in-app actions
	main_sel: int,  // the main list's row while sub is open
	note:     [256]u8,
	note_len: int,  // last action's status, shown as the subtitle
	cursor:   bool, // the virtual cursor once the overlay closes (it rests while the overlay is up)
	clicked:  bool, // a row was clicked while drawing: acted on next frame (input_poll clears input)
}

pause_set_note :: proc(msg: string) {
	pause.note_len = len(fmt.bprint(pause.note[:], msg))
}

// Shows Saber on top of the running program. Returns true when the session should end.
pause_menu :: proc(s: ^Session) -> bool {
	target := platforms.foreground_window()
	if !session_owns_window(s, target) do target = s.main_hwnd
	shot, has_shot := platforms.capture_screen()
	defer if has_shot {
		rl.UnloadTexture(shot)
	}

	// freeze_in_overlay: the program is suspended while the menu is up (no frames, no input reaches
	// it). `frozen` keeps the processes that were suspended, so exactly those are resumed.
	frozen: Session
	if app_script_live_flag("freeze_in_overlay") {
		session_refresh_pids(s)
		frozen = s^
		platforms.pids_freeze(frozen.pids[:frozen.pid_count], true)
	}
	thaw :: proc(f: ^Session) {
		if f.pid_count == 0 do return
		platforms.pids_freeze(f.pids[:f.pid_count], false)
		f.pid_count = 0
	}
	defer thaw(&frozen)

	platforms.show_window_on_top(true)
	sfx_click()
	app.pause_sel = 0
	app.pause_t = 0
	pause.sub = false
	pause.note_len = 0
	clear(&pause.rows)
	append(&pause.rows, Pause_Choice.Resume, Pause_Choice.Home)
	if app_script_live_actions() > 0 do append(&pause.rows, Pause_Choice.Options)
	if s.kind != .Movie do append(&pause.rows, Pause_Choice.Cursor)
	append(&pause.rows, Pause_Choice.Quit)
	// the virtual cursor rests while the overlay is up: the pad drives the overlay as usual
	pause.cursor = vcursor.on
	cursor_toggled := false
	vcursor_suspend(true)
	pause.clicked = false
	closing_at: f64 = 0
	done := false
	end_session := false

	for !done {
		input_poll()
		if pause.clicked { // a click last frame (draw_pause_overlay): same path as the pad's A
			pause.clicked = false
			input.confirm = true
		}
		now := rl.GetTime()

		if closing_at != 0 {
			session_refresh_pids(s)
			if s.pid_count == 0 {
				done, end_session = true, true
			} else if now - closing_at > 3 {
				platforms.pids_kill(s.pids[:s.pid_count], s.handle)
				done, end_session = true, true
			}
		} else if pause.sub {
			// in-app actions + Back
			n := len(app_script.actions) + 1
			nav_list(&app.pause_sel, n)
			if input.cancel || input.power {
				pause.sub = false
				app.pause_sel = pause.main_sel
				sfx_back()
			} else if guide_pressed(false) {
				done = true
			} else if input.confirm {
				if app.pause_sel >= len(app_script.actions) {
					pause.sub = false
					app.pause_sel = pause.main_sel
					sfx_back()
				} else {
					sfx_click()
					app_script.in_overlay = true
					msg := app_script_run(app.pause_sel)
					app_script.in_overlay = false
					pause_set_note(msg)
					if len(app_script.keys) > 0 {
						done = true // the keys go to the app: back to it
					} else {
						sel := app.pause_sel
						app_script_collect("in_app_actions") // rows may name the new state
						app.pause_sel = clamp(sel, 0, len(app_script.actions))
					}
				}
			}
		} else {
			if !platforms.proc_alive(s.handle) {
				session_refresh_pids(s)
				if s.pid_count == 0 && !steam_session_on(s, now) do done, end_session = true, true
			}
			nav_list(&app.pause_sel, len(pause.rows))
			// Y toggles the virtual cursor
			if s.kind != .Movie && input.extra {
				for c, i in pause.rows do if c == .Cursor do app.pause_sel = i
				input.confirm = true
			}
			if guide_pressed(false) || input.cancel || input.power {
				app.pause_sel = 0 // Resume
				input.confirm = true
			}
			if input.confirm {
				switch pause.rows[clamp(app.pause_sel, 0, len(pause.rows) - 1)] {
				case .Resume: done = true
				case .Home:
					s.detached = true
					done, end_session = true, true
				case .Options:
					pause.main_sel = app.pause_sel
					pause.sub = true
					app.pause_sel = 0
					pause.note_len = 0
					sfx_click()
				case .Cursor:
					// back to the program either way: on = to use the cursor there, off = to play
					pause.cursor = !pause.cursor
					cursor_toggled = true
					sfx_click()
					done = true
				case .Quit:
					s.quit = true
					sfx_back()
					thaw(&frozen) // a frozen program can't answer WM_CLOSE
					session_refresh_pids(s)
					platforms.pids_close(s.pids[:s.pid_count])
					closing_at = now
				}
			}
		}

		w := f32(rl.GetScreenWidth())
		h := f32(rl.GetScreenHeight())
		rl.BeginDrawing()
		draw_pause_overlay(s, shot, has_shot, w, h, closing_at != 0)
		rl.EndDrawing()
		free_all(context.temp_allocator)
	}

	thaw(&frozen) // before the program gets the focus / queued keys back
	if !end_session {
		platforms.hide_for_child()
		platforms.force_foreground(target)
		app_script_press_keys()
	} else {
		for k in app_script.keys do delete(k)
		clear(&app_script.keys)
	}
	// the virtual cursor back as it was, or as the overlay's row / Y left it
	switch {
	case cursor_toggled && pause.cursor:  vcursor_set(true)
	case cursor_toggled && !pause.cursor: vcursor_suspend(false); vcursor_set(false) // closes its keyboard, says so
	case pause.cursor:                    vcursor_suspend(false)
	}
	return end_session
}

draw_pause_overlay :: proc(s: ^Session, shot: rl.Texture2D, has_shot: bool, w, h: f32, closing: bool) {
	app.pause_t = smooth_to(app.pause_t, 1, 12)
	rl.ClearBackground(COL_BG)
	if has_shot do draw_texture_cover(shot, {0, 0, w, h})
	dim_screen(w, h, 150 * app.pause_t)
	n := pause.sub ? len(app_script.actions) + 1 : len(pause.rows)
	labels := make([]string, n, context.temp_allocator)
	icons := make([]Menu_Icon, n, context.temp_allocator)
	title := s.title
	sub := fmt.tprintf("%s  ·  %s", format_playtime(int(rl.GetTime() - s.started)), clock_label())
	if pause.sub {
		title = fmt.tprintf("%s Options", app_script.name)
		for a, i in app_script.actions {
			labels[i] = a.name
			icons[i] = .Mods
		}
		labels[n - 1] = "Back"
		icons[n - 1] = .Close
	} else {
		for c, i in pause.rows {
			labels[i] = pause_label(s, c)
			icons[i] = PAUSE_CHOICE_ICONS[c]
		}
	}
	if pause.note_len > 0 do sub = string(pause.note[:pause.note_len])
	if closing do sub = "Closing…"
	if clicked := draw_modal_menu(title, sub, labels, app.pause_sel, app.pause_t, w, h, !closing, icons = icons); clicked >= 0 {
		app.pause_sel = clicked
		pause.clicked = true // handled next frame through the same path as the pad (pause_menu)
	}
	if pause.sub || s.kind == .Movie {
		draw_hints(w, h, []Hint{{"A", "Select"}, {"B", pause.sub ? "Back" : "Resume"}})
	} else {
		draw_hints(w, h, []Hint{{"A", "Select"}, {"Y", "Virtual Cursor"}, {"B", "Resume"}})
	}
}

// ======== disc numbers ========

atoi_or0 :: proc(s: string) -> int {
	n, _ := strconv.parse_int(strings.trim_space(s))
	return max(n, 0)
}

// Sets g.disc_tag from a disc number and / or count (0 = unknown). Single-disc games get no tag.
game_set_disc :: proc(g: ^Game, n, of: int) {
	if n > 0 do g.disc_n = n
	if of > 0 do g.disc_of = of
	tag: string
	switch {
	case n > 0 && of > 1: tag = fmt.tprintf("Disc %d/%d", n, of)
	case n > 1:           tag = fmt.tprintf("Disc %d", n)
	case n == 1 && of == 0: tag = "Disc 1"
	case n == 0 && of > 1: tag = fmt.tprintf("%d Discs", of)
	case: return
	}
	delete(g.disc_tag)
	g.disc_tag = strings.clone(tag)
}

// Disc number from a ROM / folder name: "(Disc 2)", "(Disc 2 of 3)", "Disk1", "CD 2", "disc_2/3".
// Returns 0, 0 when the name says nothing.
disc_from_name :: proc(name: string) -> (n, of: int) {
	n, of, _, _ = disc_marker(name)
	return
}

// disc_from_name, plus where the marker sits in name: name[start:end] is "disc 2 of 3 ".
disc_marker :: proc(name: string) -> (n, of, start, end: int) {
	s := ascii_lower(name, context.temp_allocator)
	is_alpha :: proc(c: u8) -> bool { return (c >= 'a' && c <= 'z') }
	is_digit :: proc(c: u8) -> bool { return c >= '0' && c <= '9' }
	read_num :: proc(s: string, i: ^int) -> int {
		v := 0
		for i^ < len(s) && is_digit(s[i^]) { v = v * 10 + int(s[i^] - '0'); i^ += 1 }
		return v
	}
	skip_sep :: proc(s: string, i: ^int) {
		for i^ < len(s) && (s[i^] == ' ' || s[i^] == '_' || s[i^] == '-' || s[i^] == '.') do i^ += 1
	}
	for i := 0; i < len(s); i += 1 {
		if i > 0 && is_alpha(s[i - 1]) do continue // word start only ("abcd1" isn't CD 1)
		kw := 0
		for k in ([]string{"disc", "disk", "cd"}) do if strings.has_prefix(s[i:], k) { kw = len(k); break }
		if kw == 0 do continue
		j := i + kw
		skip_sep(s, &j)
		if j >= len(s) || !is_digit(s[j]) do continue
		n = read_num(s, &j)
		if n == 0 || n > 99 { n = 0; continue }
		k := j
		skip_sep(s, &j)
		if j < len(s) && s[j] == '/' {
			j += 1
		} else if strings.has_prefix(s[j:], "of") {
			j += 2
		} else do return n, 0, i, k
		skip_sep(s, &j)
		if j < len(s) && is_digit(s[j]) do of = read_num(s, &j)
		if of < n do of = 0
		return n, of, i, j
	}
	return 0, 0, 0, 0
}

// Fills g.disc_tag from what's on hand: an .m3u playlist (counts its entries), else the ROM
// file name, else the game folder name.
game_detect_disc :: proc(g: ^Game) {
	if has_ext(g.rom_path, ".m3u") {
		if data, err := os.read_entire_file(g.rom_path, context.temp_allocator); err == nil {
			count := 0
			text := string(data)
			for line in strings.split_lines_iterator(&text) {
				l := strings.trim_space(line)
				if l != "" && l[0] != '#' do count += 1
			}
			game_set_disc(g, 0, count)
			if g.disc_tag != "" do return
		}
	}
	n, of := disc_from_name(g.rom_name)
	if n == 0 && g.root != "" do n, of = disc_from_name(filepath.base(g.root))
	game_set_disc(g, n, of)
}

// ======== multi-disc games ========

// One card per multi-disc game: discs of one game (same platform, name without its disc
// marker, mod and source) are folded into the lowest-numbered disc's card; the others go to
// its `discs` in disc order, and playing the card asks which disc (disc_pick_open).
group_discs :: proc(list: ^[dynamic]Game) {
	groups := make(map[string][dynamic]int, allocator = context.temp_allocator)
	order := make([dynamic]string, context.temp_allocator)
	for &g, i in list {
		if g.platform == .None || g.disc_n <= 0 || len(g.discs) > 0 do continue
		key := disc_group_key(&g)
		if key == "" do continue
		if key not_in groups {
			groups[key] = make([dynamic]int, context.temp_allocator)
			append(&order, key)
		}
		append(&groups[key], i)
	}
	drop := make([]bool, len(list), context.temp_allocator)
	any_group := false
	for key in order {
		idx := groups[key][:]
		if len(idx) < 2 do continue
		// insertion sort by disc number (stable; a handful of discs at most)
		for a in 1 ..< len(idx) {
			for b := a; b > 0 && list[idx[b]].disc_n < list[idx[b - 1]].disc_n; b -= 1 do idx[b], idx[b - 1] = idx[b - 1], idx[b]
		}
		head := &list[idx[0]]
		for k in idx[1:] {
			append(&head.discs, list[k])
			drop[k] = true
		}
		total := max(head.disc_of, len(idx))
		delete(head.disc_tag)
		head.disc_tag = strings.clone(fmt.tprintf("%d Discs", total))
		any_group = true
	}
	if !any_group do return
	out := 0
	for i in 0 ..< len(list) {
		if drop[i] do continue
		list[out] = list[i]
		out += 1
	}
	resize(list, out)
}

// The name that ties a game's discs together, lowercased letters and digits only, with the
// disc marker and [tags] cut out (each disc has its own serial there):
// "Final Fantasy VII (E) (Disc 2) [SCES-10867]" -> "finalfantasyviie|...".
disc_group_key :: proc(g: ^Game) -> string {
	name := g.title
	if n, _ := disc_from_name(g.rom_name); n > 0 {
		name = g.rom_name
	} else if g.rom_path == "" && g.root != "" {
		if n2, _ := disc_from_name(filepath.base(g.root)); n2 > 0 do name = filepath.base(g.root)
	}
	b := strings.builder_make(context.temp_allocator)
	_, _, start, end := disc_marker(name)
	square := 0
	for i in 0 ..< len(name) {
		if end > start && i >= start && i < end do continue
		c := name[i]
		if c == '[' do square += 1
		if c == ']' do square = max(square - 1, 0)
		if square > 0 do continue
		if c >= 'A' && c <= 'Z' do c += 'a' - 'A'
		if (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c >= 0x80 do strings.write_byte(&b, c)
	}
	base := strings.to_string(b)
	if base == "" do return ""
	return fmt.tprintf("%d|%s|%s|%s|%d", int(g.platform), base, g.mod_name, g.drive_label, g.drive_letter)
}
