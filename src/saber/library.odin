package saber

import "core:c"
import "core:fmt"
import "core:hash"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:time"
import rl "vendor:raylib"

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
	bios_dir:         string,         // != "": the "Install BIOS" card of a drive's bios folder (bios.odin)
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
		ini_str(text, "mod", &g.mod_name, nonempty = true)
		// optional: lets plugins identify the game (covers, info), e.g. a dumped PS1 disc
		if v, found := ini_get(text, "serial"); found && v != "" do g.disc_serial = ascii_upper(v)
		if v, found := ini_get(text, "platform"); found {
			for p in Retro_Platform do if p != .None && eq_fold(RETRO_PLATFORM_DIR[p], v) do g.meta_platform = p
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
	if platform_external(g.platform) do return ext_emu_play(g)
	if g.platform != .None {
		if g.gdrom do return retro_play(g) // only explains why it can't play
		splash_begin(g)
		defer splash_end()
		splash_play_intro()
		return retro_play(g)
	}
	cmd, wait_name, fail_msg: string
	if exe_path, has_exe := resolve_launch_exe(g); has_exe {
		cmd = exe_command(exe_path, strings.trim_space(g.launch_args))
		wait_name = filepath.base(exe_path)
		fail_msg = fmt.tprintf("Failed to start %s", g.exe_name)
	} else if os.exists(g.play_bat) {
		cmd = bat_command(g.play_bat)
		fail_msg = "Failed to start PLAY.bat"
	} else if strings.trim_space(g.exe_name) != "" {
		return false, fmt.tprintf("Missing exe: %s", g.exe_name)
	} else {
		return false, "Missing exe in saber.ini and no PLAY.bat"
	}

	splash_begin(g)
	work := g.root
	if wd := strings.trim_space(g.work_dir); wd != "" {
		work = filepath.is_abs(wd) ? wd : tjoin({g.root, wd})
		if !os.exists(work) do work = g.root
	}
	pi, created := spawn_process("", cmd, work)
	if !created {
		splash_end()
		return false, fail_msg
	}
	elapsed, _ := run_session(pi, .Game, g.title, wait_name)

	g.playtime_seconds += max(elapsed, 0)
	today := today_iso()
	if g.date_first == "" do g.date_first = strings.clone(today)
	delete(g.date_last)
	g.date_last = strings.clone(today)
	game_save_records(g)
	return true, ""
}

// ======== external emulators ========

// Platforms with no libretro core (platform_external) are played by a separate emulator app,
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
	exe, args, found := ext_emu_resolve(g.platform)
	if !found {
		plat := RETRO_PLATFORM_DIR[g.platform]
		if def.exe != "" do return false, fmt.tprintf("%s needs %s: put %s in APP\\apps\\%s, or set %s.exe= in APP\\emulators.ini", RETRO_PLATFORM_NAME[g.platform], emu_name, def.exe, def.dir, plat)
		return false, fmt.tprintf("No emulator for %s: set %s.exe= in APP\\emulators.ini", RETRO_PLATFORM_NAME[g.platform], plat)
	}
	arg_line, _ := strings.replace_all(args, "{rom}", rom, context.temp_allocator)
	if strings.trim_space(arg_line) == "" do arg_line = fmt.tprintf("\"%s\"", rom)
	cmd := strings.clone(exe_command(exe, arg_line))
	defer delete(cmd)
	exe_heap := strings.clone(exe)
	defer delete(exe_heap)
	exe = exe_heap

	// the emulator's app.lua (if any): preconfig for this game, in-app actions in the overlay
	app_script_begin(exe, "", g)
	defer app_script_end()
	splash_begin(g)
	pi, created := spawn_process("", cmd, filepath.dir(exe))
	if !created {
		splash_end()
		return false, fmt.tprintf("Failed to start %s", filepath.base(exe))
	}
	elapsed, _ := run_session(pi, .Game, g.title, filepath.base(exe))

	g.playtime_seconds += max(elapsed, 0)
	today := today_iso()
	if g.date_first == "" do g.date_first = strings.clone(today)
	delete(g.date_last)
	g.date_last = strings.clone(today)
	if g.records_path != "" do game_save_records(g) // library installs; drive ROMs keep it for this run
	return true, ""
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

// Drives are addressed by letter on every platform; drives_<os>.odin maps letters to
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
	if is_system_drive(letter) || drive_ignored(letter) do return false
	kind := drive_type(letter)
	return kind == DRIVE_REMOVABLE || kind == DRIVE_CDROM || kind == DRIVE_FIXED
}

scan_portable_drives :: proc(out: ^[dynamic]Game) {
	mask := current_drive_mask()
	for i in 0 ..< 26 {
		letter := rune('A' + i)
		if mask & (u32(1) << u32(i)) == 0 || !is_insertable_drive(letter) do continue
		first := len(out)
		defer for k in first ..< len(out) do out[k].drive_letter = u8(letter)
		if scan_deferred do drive_scan_note(fmt.tprintf("%c:", letter))
		label := volume_label(letter)
		if scan_deferred do drive_scan_note(label)
		root_str := drive_root(letter)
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
		if len(out) == before && drive_type(letter) == DRIVE_CDROM {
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
		if fi.type != .Directory || base == "." || base == ".." || base == "_Saber" || strings.has_suffix(base, INSTALL_PART) do continue
		if g, ok := game_from_folder(fi.fullpath, label, from_drive); ok do append(out, g)
	}
}

// ======== roms ========

// Cartridge games: a single ROM file (.gba, .nes, .sfc...) in the root of an inserted drive,
// or one folder down (e.g. F:\GBA\Pokemon Emerald (USA).gba), becomes a Main-screen game
// played by the built-in libretro host. Its CRC32 identifies it for plugins (covers / info),
// with the file name as fallback, so No-Intro-named ROMs are found either way.
// PS1 disc images (.cue + .bin) are found the same way; SYSTEM.CNF inside the image gives the serial.

// ext is lowercase, with the dot
rom_platform :: proc(ext: string) -> (Retro_Platform, bool) {
	switch ext {
	case ".gb":                  return .GB, true
	case ".gbc":                 return .GBC, true
	case ".gba":                 return .GBA, true
	case ".nes":                 return .NES, true
	case ".sfc", ".smc":         return .SNES, true
	case ".n64", ".z64", ".v64": return .N64, true
	case ".md", ".gen", ".smd":  return .MD, true
	case ".sms":                 return .SMS, true
	case ".gg":                  return .GG, true
	case ".nds":                 return .NDS, true
	case ".pce":                 return .PCE, true
	case ".a26":                 return .A2600, true
	case ".nsp", ".xci", ".nro":  return .SWITCH, true
	}
	return .None, false
}

ROM_MAX_PER_DRIVE :: 1000
ROM_MAX_HASH_SIZE :: 32 * 1024 * 1024 // bigger ROMs (N64, DS) are identified by file name only

// "path|size|mtime" -> CRC32 hex, so rescans (every drive change) never re-read a ROM
rom_crc_cache: map[string]string

scan_roms :: proc(out: ^[dynamic]Game, root, label: string) {
	found := 0
	scan_rom_dir(out, root, label, &found)
	fis, _ := list_dir(root)
	for fi in fis {
		if fi.type != .Directory || fi.name == "_Saber" || strings.has_prefix(fi.name, "$") do continue
		if fi.name == "System Volume Information" do continue
		if os.exists(tjoin({fi.fullpath, "_Saber"})) do continue // a _Saber game's own files
		scan_rom_dir(out, fi.fullpath, label, &found)
	}
}

scan_rom_dir :: proc(out: ^[dynamic]Game, dir, label: string, found: ^int) {
	fis, _ := list_dir(dir)
	for fi in fis {
		if found^ >= ROM_MAX_PER_DRIVE do return
		if fi.type != .Regular do continue
		ext := ext_lower(fi.name)
		if ext == ".cue" {
			if g, ok := cue_game(fi, label); ok {
				append(out, g)
				found^ += 1
			}
			continue
		}
		if ext == ".gdi" {
			if serial, ok := dc_image_serial(fi.fullpath); ok {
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
		if ext == ".iso" {
			if g, ok := ps3_iso_game(fi, label); ok {
				append(out, g)
				found^ += 1
				continue
			}
		}
		if is_n3ds_ext(ext) {
			append(out, n3ds_game(fi, label))
			found^ += 1
			continue
		}
		if ext == ".iso" {
			if platform, serial, ok := ps_iso_id(fi.fullpath); ok {
				append(out, rom_game(fi, label, platform, serial, hash = false))
				found^ += 1
				continue
			}
		}
		if is_dolphin_ext(ext) {
			if platform, id, ok := dolphin_image_id(fi.fullpath, ext); ok {
				// the game ID is the serial; set before plugins_apply runs inside rom_game
				append(out, rom_game(fi, label, platform, id))
				found^ += 1
			}
			continue
		}
		platform, ok := rom_platform(ext)
		if !ok do continue
		if ext == ".md" && !md_has_sega_header(fi.fullpath) do continue // README.md etc.
		serial := platform == .SWITCH ? switch_title_id(fi.name) : ""
		if switch_addon_id(serial) do continue // an update / DLC beside its game: the emulator's (retro.md)
		append(out, rom_game(fi, label, platform, serial, hash = !platform_external(platform))) // multi-GB images: name only
		found^ += 1
	}
}

// "[0100ABCD12340000]" in a Switch dump's file name (the usual scene naming): its title ID, the
// game's serial for plugins (temp; "" when absent).
switch_title_id :: proc(name: string) -> string {
	for i := 0; i + 18 <= len(name); i += 1 {
		if name[i] != '[' || name[i + 17] != ']' do continue
		id := name[i + 1:i + 17]
		hex := true
		for c in transmute([]u8)id do if !((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F')) do hex = false
		if hex do return ascii_upper(id, context.temp_allocator)
	}
	return ""
}

// A Switch title ID that is not a game: updates are the game's ID + 0x800, DLC the game's ID +
// 0x1000 + n, so a game's ID has its low 13 bits clear.
switch_addon_id :: proc(id: string) -> bool {
	if len(id) != 16 do return false
	v, ok := strconv.parse_u64_of_base(id, 16)
	return ok && v & 0x1FFF != 0
}

// GameCube / Wii images, played by Dolphin. .iso is shared with PS2 / PSP and .ciso with
// PSP's CSO, so every one is only taken when the disc header's magic says GameCube or Wii.
is_dolphin_ext :: proc(ext: string) -> bool {
	switch ext {
	case ".iso", ".gcm", ".ciso", ".rvz", ".wia", ".wbfs", ".gcz": return true
	}
	return false
}

GC_MAGIC  :: 0xC2339F3D // big-endian u32 at 0x1C of the disc header
WII_MAGIC :: 0x5D1C9EA3 // big-endian u32 at 0x18

// Platform and 6-character game ID (e.g. "GALE01", "" when unknown) of a GameCube / Wii image.
dolphin_image_id :: proc(path, ext: string) -> (platform: Retro_Platform, id: string, ok: bool) {
	f, err := os.open(path)
	if err != nil do return
	defer os.close(f)
	be32 :: proc(b: []byte) -> u32 { return u32(b[0]) << 24 | u32(b[1]) << 16 | u32(b[2]) << 8 | u32(b[3]) }

	head: [0x60]byte
	if n, _ := os.read_at(f, head[:], 0); n < 0x20 do return
	hdr_off: i64 // where the plain disc header lives in the file
	switch ext {
	case ".iso", ".gcm": hdr_off = 0
	case ".ciso": // "CISO" + block size + block map, data from 0x8000
		if string(head[:4]) != "CISO" do return
		hdr_off = 0x8000
	case ".rvz", ".wia": // header 1 (0x48) + header 2, whose disc header copy starts 0x10 in
		if string(head[:3]) != "RVZ" && string(head[:3]) != "WIA" do return
		hdr_off = 0x58
	case ".wbfs": // "WBFS"; the first disc's header copy sits one HD sector in
		if string(head[:4]) != "WBFS" do return
		hdr_off = i64(1) << head[8]
	case ".gcz": // compressed: only the magic word, no readable header -> name it by file name
		if be32(head[:4]) != 0x01C00BB1 do return // 0xB10BC001, little-endian
		// GCZ is GameCube or Wii; Wii games are usually far bigger than a GC disc (1.4 GB)
		fi, _ := os.stat(path, context.temp_allocator)
		return fi.size > 1_500_000_000 ? .WII : .GC, "", true
	}
	disc: [0x20]byte
	if n, _ := os.read_at(f, disc[:], hdr_off); n != len(disc) do return
	switch {
	case be32(disc[0x1C:]) == GC_MAGIC:  platform = .GC
	case be32(disc[0x18:]) == WII_MAGIC: platform = .WII
	case: return
	}
	for c in disc[:6] do if !(c >= 'A' && c <= 'Z' || c >= '0' && c <= '9') do return platform, "", true
	return platform, strings.clone(string(disc[:6]), context.temp_allocator), true
}

// A decrypted PS3 disc image: PS3_DISC.SFB in the ISO9660 root, title + serial from
// PS3_GAME/PARAM.SFO (TITLE, TITLE_ID "BLUS31426" -> "BLUS-31426"). Played by RPCS3.
ps3_iso_game :: proc(fi: os.File_Info, label: string) -> (Game, bool) {
	f, err := os.open(fi.fullpath)
	if err != nil do return {}, false
	defer os.close(f)
	read :: proc(ctx: rawptr, lba: u32, buf: []byte) -> bool {
		n, e := os.read_at((^os.File)(ctx), buf, i64(lba) * ISO_SECTOR)
		return e == nil && n == len(buf)
	}
	if _, ok := iso_find_file(read, f, "PS3_DISC.SFB", 64 * 1024, context.temp_allocator); !ok do return {}, false
	sfo, _ := iso_find_file(read, f, "PS3_GAME/PARAM.SFO", 256 * 1024, context.temp_allocator)
	serial := sfo_string(sfo, "TITLE_ID")
	if len(serial) == 9 do serial = fmt.tprintf("%s-%s", serial[:4], serial[4:])
	g := rom_game(fi, label, .PS3, serial)
	if t := sfo_string(sfo, "TITLE"); t != "" {
		delete(g.title)
		g.title = strings.clone(t)
	}
	return g, true
}

// Mega Drive ROMs carry "SEGA" at 0x100 (some pad it with a space); Markdown files never do.
md_has_sega_header :: proc(path: string) -> bool {
	f, err := os.open(path)
	if err != nil do return false
	defer os.close(f)
	buf: [16]byte
	n, _ := os.read_at(f, buf[:], 0x100)
	return n == len(buf) && strings.contains(string(buf[:]), "SEGA")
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
	if serial, ok := cue_ps1_serial(fi.fullpath); ok do return rom_game(fi, label, .PS1, serial, hash = false), true
	if serial, ok := dc_image_serial(fi.fullpath); ok do return rom_game(fi, label, .DC, serial, hash = false), true
	return {}, false
}

// ---------------------------------------------------------------------------
// Dreamcast disc images (.cue / .gdi): a data track starting with IP.BIN ("SEGA SEGAKATANA").

Dc_Image_Track :: struct {
	file:   string, // relative to the image's folder, or absolute
	offset: i64,    // byte offset of the track's first sector in `file`
	sector: i64,    // bytes per sector
}

// Product ID from IP.BIN ("DREAMCAST" if blank); ok = false when it isn't a Dreamcast image.
dc_image_serial :: proc(path: string) -> (serial: string, ok: bool) {
	data, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil || len(data) > 64 * 1024 do return
	tracks := has_ext(path, ".gdi") ? dc_gdi_tracks(string(data)) : dc_cue_tracks(string(data))
	dir := path[:len(path) - len(filepath.base(path))] // no allocation
	for t in tracks {
		p := filepath.is_abs(t.file) ? t.file : tjoin({dir, t.file})
		f, ferr := os.open(p)
		if ferr != nil do continue
		buf: [0x100]u8
		// raw sectors: MODE1 user data at 16, MODE2 form 1 at 24
		users := t.sector == 2048 ? []i64{0} : []i64{16, 24}
		for u in users {
			n, _ := os.read_at(f, buf[:], t.offset + u)
			if n == len(buf) && string(buf[:15]) == "SEGA SEGAKATANA" {
				os.close(f)
				s := strings.trim_space(string(buf[0x40:0x4A]))
				if s == "" do s = "DREAMCAST"
				return ascii_upper(s, context.temp_allocator), true
			}
		}
		os.close(f)
	}
	return
}

// Data tracks of a .cue (temp). Tracks sharing one FILE get their INDEX 01 offset.
dc_cue_tracks :: proc(text: string) -> []Dc_Image_Track {
	out := make([dynamic]Dc_Image_Track, context.temp_allocator)
	file := ""
	sector: i64 = 0
	it := text
	for line in strings.split_lines_iterator(&it) {
		l := strings.trim_space(line)
		up := ascii_upper(l, context.temp_allocator)
		switch {
		case strings.has_prefix(up, "FILE "):
			if names := cue_file_names(l); len(names) > 0 do file = names[0]
		case strings.has_prefix(up, "TRACK "):
			fields := strings.fields(up, context.temp_allocator)
			sector = 0
			if len(fields) >= 3 && fields[2] != "AUDIO" do sector = strings.has_suffix(fields[2], "/2048") ? 2048 : 2352
		case strings.has_prefix(up, "INDEX 01 ") && sector != 0 && file != "":
			msf := strings.split(strings.trim_space(l[9:]), ":", context.temp_allocator)
			if len(msf) != 3 do continue
			m, _ := strconv.parse_int(msf[0]); s, _ := strconv.parse_int(msf[1]); fr, _ := strconv.parse_int(msf[2])
			append(&out, Dc_Image_Track{file, i64((m * 60 + s) * 75 + fr) * sector, sector})
			sector = 0
		}
	}
	return out[:]
}

// Data tracks of a .gdi (temp): "<n> <lba> <type 4=data> <sector size> <file> <offset>".
dc_gdi_tracks :: proc(text: string) -> []Dc_Image_Track {
	out := make([dynamic]Dc_Image_Track, context.temp_allocator)
	it := text
	for line in strings.split_lines_iterator(&it) {
		t, ok := gdi_parse_line(line)
		if ok && t.data do append(&out, Dc_Image_Track{t.file, 0, t.sector})
	}
	return out[:]
}

Gdi_Line :: struct {
	file:   string,
	sector: i64,
	data:   bool,
}

gdi_parse_line :: proc(line: string) -> (t: Gdi_Line, ok: bool) {
	l := strings.trim_space(line)
	if l == "" do return
	fields := strings.fields(l, context.temp_allocator)
	if len(fields) < 5 do return
	// the file name may be quoted and contain spaces
	if a := strings.index_byte(l, '"'); a >= 0 {
		b := strings.last_index_byte(l, '"')
		if b <= a do return
		t.file = l[a + 1:b]
	} else do t.file = fields[4]
	sz, _ := strconv.parse_int(fields[3])
	t.sector = i64(sz)
	t.data = fields[2] == "4"
	return t, t.sector > 0
}

// Every file a .cue / .gdi image lists, relative to its folder (temp).
disc_image_files :: proc(path: string) -> []string {
	text, e := os.read_entire_file(path, context.temp_allocator)
	if e != nil do return nil
	if has_ext(path, ".cue") do return cue_file_names(string(text))
	if !has_ext(path, ".gdi") do return nil
	out := make([dynamic]string, context.temp_allocator)
	it := string(text)
	for line in strings.split_lines_iterator(&it) do if t, ok := gdi_parse_line(line); ok do append(&out, t.file)
	return out[:]
}

// A PlayStation .iso (2048-byte sectors): SYSTEM.CNF BOOT2= is PS2, BOOT= PS1;
// UMD_DATA.BIN ("ULUS-10041|...") is PSP.
ps_iso_id :: proc(path: string) -> (platform: Retro_Platform, serial: string, ok: bool) {
	f, err := os.open(path)
	if err != nil do return
	defer os.close(f)
	read :: proc(ctx: rawptr, lba: u32, buf: []byte) -> bool {
		n, e := os.read_at((^os.File)(ctx), buf, i64(lba) * ISO_SECTOR)
		return e == nil && n == len(buf)
	}
	if cnf, found := iso_find_file(read, f, "SYSTEM.CNF", 64 * 1024, context.temp_allocator); found {
		it := string(cnf)
		for line in strings.split_lines_iterator(&it) {
			k, _, v := strings.partition(line, "=")
			k = strings.trim_space(k)
			if k == "BOOT2" do platform, serial = .PS2, serial_from_boot(v)
			else if k == "BOOT" && platform == .None do platform, serial = .PS1, serial_from_boot(v)
		}
		return platform, serial, serial != ""
	}
	if umd, found := iso_find_file(read, f, "UMD_DATA.BIN", 4096, context.temp_allocator); found {
		id, _, _ := strings.partition(string(umd), "|")
		id = strings.trim_space(id)
		if id != "" do return .PSP, id, true
	}
	return
}

Cue_Bin :: struct {
	f:      ^os.File,
	sector: i64, // bytes per sector in the .bin
	user:   i64, // offset of the 2048 user bytes inside a sector
}

// Reads SYSTEM.CNF out of the first track of a .cue's .bin; "" serial = not a PS1 disc.
cue_ps1_serial :: proc(cue_path: string) -> (serial: string, ok: bool) {
	data, err := os.read_entire_file(cue_path, context.temp_allocator)
	if err != nil || len(data) > 64 * 1024 do return
	files := cue_file_names(string(data))
	if len(files) == 0 do return
	bin_name := files[0]
	mode: string
	it := string(data)
	for line in strings.split_lines_iterator(&it) {
		up := ascii_upper(strings.trim_space(line), context.temp_allocator)
		if strings.has_prefix(up, "TRACK ") {
			fields := strings.fields(up, context.temp_allocator)
			if len(fields) >= 3 do mode = fields[2]
			break
		}
	}
	cb := Cue_Bin{sector = 2352, user = 24}
	switch mode {
	case "MODE2/2352": // PS1 discs (XA)
	case "MODE1/2352": cb.user = 16
	case "MODE1/2048", "MODE2/2048": cb.sector, cb.user = 2048, 0
	case: return
	}
	bin_path := filepath.is_abs(bin_name) ? bin_name : tjoin({filepath.dir(cue_path), bin_name})
	f, ferr := os.open(bin_path)
	if ferr != nil do return
	defer os.close(f)
	cb.f = f

	read :: proc(ctx: rawptr, lba: u32, buf: []byte) -> bool {
		cb := (^Cue_Bin)(ctx)
		for i in 0 ..< len(buf) / ISO_SECTOR {
			off := (i64(lba) + i64(i)) * cb.sector + cb.user
			n, e := os.read_at(cb.f, buf[i * ISO_SECTOR:][:ISO_SECTOR], off)
			if e != nil || n != ISO_SECTOR do return false
		}
		return true
	}
	cnf, found := iso_find_file(read, &cb, "SYSTEM.CNF", 64 * 1024, context.temp_allocator)
	if !found do return
	text := string(cnf)
	for line in strings.split_lines_iterator(&text) {
		k, _, v := strings.partition(line, "=")
		if strings.trim_space(k) == "BOOT" do return serial_from_boot(v), true
	}
	return
}

// ---------------------------------------------------------------------------
// ECM images ("Game.bin.ecm": a raw .bin with the sync / EDC / ECC bytes stripped).
// Swanstation boots them itself; Saber only reads SYSTEM.CNF from the stream for the serial.

ECM_SCAN_MAX_LBA :: 20_000 // SYSTEM.CNF sits near the start; never decode a whole disc

ecm_serial_cache: map[string]string // "path|size|mtime" -> serial

is_letters :: proc(s: string) -> bool {
	for ch in transmute([]u8)s do if !(ch >= 'A' && ch <= 'Z') do return false
	return true
}

// A PS1 disc image in ECM form: serial from SYSTEM.CNF, else a "[SLUS-00123]" tag in the name.
ecm_game :: proc(fi: os.File_Info, label: string) -> (Game, bool) {
	inner := filepath.stem(fi.name) // "Game (Disc 1).bin"
	if !has_ext(inner, ".bin", ".img", ".iso") do return {}, false
	key := fmt.tprintf("%s|%d|%v", fi.fullpath, fi.size, fi.modification_time)
	serial, ok := ecm_serial_cache[key]
	if !ok {
		serial, ok = ecm_ps1_serial(fi.fullpath)
		if !ok do serial, ok = serial_from_name(inner)
		if ok do ecm_serial_cache[strings.clone(key)] = strings.clone(serial)
	}
	if !ok do return {}, false
	return rom_game(fi, label, .PS1, serial, hash = false, name = filepath.stem(inner)), true
}

// "Final Fantasy VII (E) (Disc 1) [SCES-00867]" -> "SCES-00867" (PlayStation-style tags only).
serial_from_name :: proc(name: string) -> (string, bool) {
	rest := name
	for {
		a := strings.index_byte(rest, '[')
		if a < 0 do return "", false
		b := strings.index_byte(rest[a:], ']')
		if b < 0 do return "", false
		tag := serial_from_boot(rest[a + 1:][:b - 1])
		if len(tag) == 10 && tag[4] == '-' && is_letters(tag[:4]) do return strings.clone(tag, context.temp_allocator), true
		rest = rest[a + b:]
	}
}

Ecm_Stream :: struct {
	f:     ^os.File,
	buf:   [64 * 1024]u8,
	n, at: int,
	eof:   bool,
}

ecm_byte :: proc(e: ^Ecm_Stream) -> (u8, bool) {
	if e.at >= e.n {
		if e.eof do return 0, false
		n, err := os.read(e.f, e.buf[:])
		if n <= 0 || err != nil {
			e.eof = true
			return 0, false
		}
		e.n, e.at = n, 0
	}
	e.at += 1
	return e.buf[e.at - 1], true
}

ecm_bytes :: proc(e: ^Ecm_Stream, dst: []u8) -> bool {
	for i in 0 ..< len(dst) {
		b, ok := ecm_byte(e)
		if !ok do return false
		dst[i] = b
	}
	return true
}

// Decodes the raw 2352-byte sectors of an ECM file from the start and copies the 2048 user
// bytes (Mode 2 Form 1, offset 24) of sectors lba ..< lba + len(dst)/2048 into dst.
// EDC / ECC are not rebuilt: only user data is ever read here.
ecm_read_user :: proc(path: string, lba: int, dst: []u8) -> bool {
	if lba + len(dst) / ISO_SECTOR > ECM_SCAN_MAX_LBA do return false
	f, err := os.open(path)
	if err != nil do return false
	defer os.close(f)
	e := new(Ecm_Stream, context.temp_allocator)
	e.f = f
	magic: [4]u8
	if !ecm_bytes(e, magic[:]) || magic != {'E', 'C', 'M', 0} do return false

	want_lo := i64(lba) * 2352
	want_hi := want_lo + i64(len(dst) / ISO_SECTOR) * 2352
	out: i64 // raw .bin offset of the next decoded byte
	// copies the decoded bytes [at, at+len(chunk)) that fall on a wanted sector's user data
	emit :: proc(chunk: []u8, at, want_lo: i64, dst: []u8) {
		for i in 0 ..< len(chunk) {
			pos := at + i64(i) - want_lo
			if pos < 0 do continue
			sec, in_sec := pos / 2352, pos % 2352
			if in_sec < 24 || in_sec >= 24 + ISO_SECTOR do continue
			d := int(sec) * ISO_SECTOR + int(in_sec - 24)
			if d < len(dst) do dst[d] = chunk[i]
		}
	}
	sector: [2352]u8
	for out < want_hi {
		c, ok := ecm_byte(e)
		if !ok do return false
		kind := c & 3
		num := u32(c >> 2) & 0x1F
		bits: uint = 5
		for c & 0x80 != 0 {
			if c, ok = ecm_byte(e); !ok do return false
			num |= u32(c & 0x7F) << bits
			bits += 7
		}
		if num == 0xFFFFFFFF do return false
		count := i64(num) + 1
		for _ in 0 ..< count {
			if out >= want_hi do return true
			chunk: []u8
			switch kind {
			case 0: // literal byte
				b, bok := ecm_byte(e)
				if !bok do return false
				sector[0] = b
				chunk = sector[:1]
			case 1: // Mode 1 sector: address (3) + data (2048)
				sector = {}
				if !ecm_bytes(e, sector[12:15]) || !ecm_bytes(e, sector[16:16 + 2048]) do return false
				sector[15] = 1
				chunk = sector[:]
			case 2: // Mode 2 Form 1 (2336 bytes, no sync/header): subheader (4) + data (2048)
				sector = {}
				if !ecm_bytes(e, sector[0:4]) || !ecm_bytes(e, sector[8:8 + 2048]) do return false
				copy(sector[4:8], sector[0:4])
				chunk = sector[:2336]
			case 3: // Mode 2 Form 2: subheader (4) + data (2324)
				sector = {}
				if !ecm_bytes(e, sector[0:4]) || !ecm_bytes(e, sector[8:8 + 2324]) do return false
				copy(sector[4:8], sector[0:4])
				chunk = sector[:2336]
			}
			if out + i64(len(chunk)) > want_lo do emit(chunk, out, want_lo, dst)
			out += i64(len(chunk))
		}
	}
	return true
}

ecm_ps1_serial :: proc(path: string) -> (serial: string, ok: bool) {
	read :: proc(ctx: rawptr, lba: u32, buf: []byte) -> bool {
		return ecm_read_user((^string)(ctx)^, int(lba), buf)
	}
	p := path
	cnf, found := iso_find_file(read, &p, "SYSTEM.CNF", 64 * 1024, context.temp_allocator)
	if !found do return
	text := string(cnf)
	for line in strings.split_lines_iterator(&text) {
		k, _, v := strings.partition(line, "=")
		if strings.trim_space(k) == "BOOT" do return serial_from_boot(v), true
	}
	return
}

// The FILE entries of a .cue, in order (temp): `FILE "Game (Track 1).bin" BINARY`.
cue_file_names :: proc(cue_text: string) -> []string {
	names := make([dynamic]string, context.temp_allocator)
	it := cue_text
	for line in strings.split_lines_iterator(&it) {
		l := strings.trim_space(line)
		if !strings.has_prefix(ascii_upper(l, context.temp_allocator), "FILE ") do continue
		if a := strings.index_byte(l, '"'); a >= 0 {
			if b := strings.last_index_byte(l, '"'); b > a do append(&names, l[a + 1:b])
		} else {
			fields := strings.fields(l, context.temp_allocator)
			if len(fields) >= 2 do append(&names, fields[1])
		}
	}
	return names[:]
}

rom_crc :: proc(fi: os.File_Info) -> string {
	if fi.size <= 0 || fi.size > ROM_MAX_HASH_SIZE do return ""
	key := fmt.tprintf("%s|%d|%v", fi.fullpath, fi.size, fi.modification_time)
	if v, ok := rom_crc_cache[key]; ok do return v
	data, err := os.read_entire_file(fi.fullpath, context.allocator)
	if err != nil do return ""
	defer delete(data)
	body := data
	// SNES copier header: No-Intro hashes the ROM without it
	if has_ext(fi.name, ".sfc", ".smc") && len(body) % 1024 == 512 do body = body[512:]
	v := fmt.aprintf("%08X", hash.crc32(body))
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
	app_script_begin(exe_path, a.dir)
	defer app_script_end()
	cmd := exe_command(exe_path, strings.trim_space(a.args))
	pi, created := spawn_process(exe_path, cmd, filepath.dir(exe_path))
	if !created do return false, false, fmt.tprintf("Could not launch %s", a.title)
	if is_steam_exe(exe_path) do open_steam_big_picture()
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
	if reg_read_sz(VOLATILE_ENV, AUTOSTART_DONE_VALUE) != "" do return
	_ = reg_write_sz(VOLATILE_ENV, AUTOSTART_DONE_VALUE, "1")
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
//                                         -- fields only when it plays one (ext_emu_play)
//   actions        = { { name=, description=, Do=function() return "status" end }, ... }
//                                         -- out of app: "<name> Settings" in the APPS actions menu
//   in_app_actions = { ... }              -- while it runs: "<name> Options" in the Home-button overlay
//                                         -- (Send_Keys presses keys in the app once the overlay closes)
//   freeze_in_overlay = true | function() return bool end
//                                         -- suspend the app's processes while the overlay is open
//                                         -- (nothing runs, no pad / key input reaches it)
//
// Either list may be a function returning the list, asked each time its menu opens, so rows can show
// state ("Console Mode: Docked"). The script gets the full plugin API (lua_saber_state) plus APP_EXE
// (the resolved exe, "" = unknown); PLUGIN_DIR = its folder, SAVE_DIR = APP/savedata/apps/<Folder>/.
// Calls run under the Lua watchdog. One state at a time: launches and the APPS menu load it fresh
// (edits apply without a restart); the overlay keeps the one preconfig ran in.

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
	in_overlay: bool,                       // an in-app action runs: Send_Keys queues
	keys:       [dynamic]string,            // queued Send_Keys (heap)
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
app_script_load :: proc(path, exe: string, fresh := true) -> ^lua_State {
	if path == "" do return nil
	if !fresh && app_script.L != nil && app_script.path == path do return app_script.L
	path, exe := strings.clone(path, context.temp_allocator), strings.clone(exe, context.temp_allocator)
	app_script_close()
	L, err := lua_saber_state(path, filepath.dir(path), save_kind = "apps")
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
	if app_script.name == "" do app_script.name = strings.clone(filepath.base(filepath.dir(path)))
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
// `g` = the game it is about to play (external emulators), nil = opened on its own.
app_script_begin :: proc(exe, toml_dir: string, g: ^Game = nil) {
	app_script_end()
	path := app_script_find(exe, toml_dir)
	if path == "" do return
	L := app_script_load(path, exe)
	if L == nil do return
	app_script.live = strings.clone(path)
	app_script.live_exe = strings.clone(exe)
	top := lua_gettop(L)
	defer lua_settop(L, top)
	lua_getglobal(L, "APP")
	if lua_getfield(L, -1, "preconfig") != LUA_TFUNCTION do return
	lua_createtable(L, 0, 6)
	push_field(L, "exe", exe)
	push_field(L, "exe_dir", filepath.dir(exe))
	if g != nil {
		push_field(L, "rom", g.rom_path)
		push_field(L, "platform", RETRO_PLATFORM_DIR[g.platform])
		push_field(L, "title", g.title)
		push_field(L, "serial", g.disc_serial)
		ext_emu_push_mods(L, g)
	}
	if ok, err := app_script_pcall(L, 1, 0, "preconfig"); !ok do set_status("%s setup failed: %s", app_script.name, err)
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
	app_script.live, app_script.live_exe = "", ""
	app_script_close()
	for k in app_script.keys do delete(k)
	clear(&app_script.keys)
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

// The running session's in-app actions, from the overlay: loads the live script (kept from preconfig).
app_script_live_actions :: proc() -> int {
	if app_script.live == "" do return 0
	if app_script_load(app_script.live, app_script.live_exe, fresh = false) == nil do return 0
	return app_script_collect("in_app_actions")
}

// A yes / no field of the running session's script (a boolean, or a function returning one), read
// from the live state; false when there is no script or it fails.
app_script_live_flag :: proc(field: cstring) -> bool {
	if app_script.live == "" do return false
	L := app_script_load(app_script.live, app_script.live_exe, fresh = false)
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
	sleep_ms(120) // let the app take the focus before the keys arrive
	for k in app_script.keys {
		if !send_keys(k) do plugin_logf("app %s: Send_Keys: unknown keys \"%s\"", app_script.name, k)
		delete(k)
		sleep_ms(40)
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
	_, _, movie_player_label, _ = movie_player()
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
	return extract_thumb_shell(video_path, dest_png) || extract_thumb_ffmpeg(video_path, dest_png) || extract_thumb_vlc(video_path, dest_png)
}

extract_thumb_ffmpeg :: proc(video_path, dest_png: string) -> bool {
	exe := find_ffmpeg_exe() or_return
	// 8 s in first; short clips: 1 s in
	for seek in ([2]string{"-ss 8", "-ss 1"}) {
		cmd := fmt.tprintf("%s -y %s -i %s -frames:v 1 -vf scale=640:-2 -q:v 4 %s", quote_arg(exe), seek, quote_arg(video_path), quote_arg(dest_png))
		if run_hidden_process(exe, cmd, 20000) do return os.exists(dest_png)
	}
	return false
}

extract_thumb_vlc :: proc(video_path, dest_png: string) -> bool {
	exe := find_vlc_exe() or_return
	out_dir := filepath.dir(dest_png)
	cmd := fmt.tprintf(
		"%s -I dummy --dummy-quiet --no-audio --no-video-title-show --video-filter=scene --scene-format=png --scene-ratio=100000 --scene-prefix=thumb --scene-replace --scene-path=%s --start-time=8 --stop-time=9 --run-time=1 --play-and-exit %s",
		quote_arg(exe),
		quote_arg(out_dir),
		quote_arg(video_path),
	)
	_ = run_hidden_process(exe, cmd, 25000)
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
	exe, prefix, player_name, found := movie_player()
	if !found do return false, MOVIE_PLAYER_HINT
	cmd := fmt.tprintf("%s %s %s", quote_arg(exe), prefix, quote_arg(m.path))
	pi, created := spawn_process(exe, cmd, filepath.dir(exe))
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
	handle:        Proc_Handle,
	pid:           u32,
	exe_name:      string, // also track stray processes with this name (launchers that re-spawn)
	pids:          [MAX_TRACKED]u32,
	pid_count:     int,
	started:       f64,
	main_hwnd:     Window_Handle,
	seen_window:   bool,
	windowless_at: f64,
	gone_at:       f64,
	focus_tries:   int,
	refocus_at:    f64,
	detached:      bool, // user chose "Return to Saber" while it keeps running
}

POLL_MS :: 33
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
run_session :: proc(pi: Proc_Info, kind: Launch_Kind, title, exe_name: string) -> (seconds: int, detached: bool) {
	// own copies: the loop below frees the temp allocator the caller's may live in
	title, exe_name := strings.clone(title), strings.clone(exe_name)
	defer delete(title)
	defer delete(exe_name)
	s := Session{
		kind     = kind,
		title    = title,
		handle   = proc_handle(pi),
		pid      = proc_pid(pi),
		exe_name = exe_name,
		started  = rl.GetTime(),
	}
	s.pids[0] = s.pid
	s.pid_count = 1
	defer proc_release(pi)

	defer splash_end()
	if !splash.active {
		sfx_start()
		theme_pause_for_game()
	}
	allow_foreground()
	if !splash.active do hide_for_child()
	guide_reset()

	next_track: f64 = 0
	for {
		now := rl.GetTime()
		if now >= next_track {
			next_track = now + TRACK_INTERVAL
			if session_tick(&s, now) do break
			// keep the splash up until the game has a window to cover the desktop
			if splash.active && splash_intro_done() && (s.seen_window || now - s.started >= SPLASH_MAX_SEC) {
				hide_for_child()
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
		hide_for_child()
		msg_wait(s.handle, POLL_MS)
		free_all(context.temp_allocator)
	}

	restore_after_child()
	theme_resume_after_game()
	eat_input()
	return int(rl.GetTime() - s.started), s.detached
}

// Returns true when the session is over.
session_tick :: proc(s: ^Session, now: f64) -> bool {
	session_refresh_pids(s)
	if s.pid_count == 0 {
		if s.gone_at == 0 do s.gone_at = now
		return now - s.gone_at >= EXIT_GRACE
	}
	s.gone_at = 0

	hwnd := session_find_window(s)
	if hwnd != nil {
		s.main_hwnd = hwnd
		s.seen_window = true
		s.windowless_at = 0
		// Without Explorer nobody hands focus to a new window; exclusive-fullscreen
		// games render black or flicker if they start in the background.
		fg := foreground_window()
		if now - s.started < FOCUS_WINDOW_SEC && !session_owns_window(s, fg) && s.focus_tries < 20 {
			s.focus_tries += 1
			force_foreground(hwnd)
		} else if app.in_shell && s.kind == .Game && (fg == nil || fg == native_hwnd()) && now >= s.refocus_at {
			// No taskbar to click back into the game: when focus fell to nobody (a launcher
			// or popup closed) or to Saber's hidden window, hand it back. A background game
			// gets throttled by Windows, and many pause or drop frames when unfocused.
			s.refocus_at = now + REFOCUS_SEC
			force_foreground(hwnd)
		}
	} else if s.kind == .App {
		if s.seen_window {
			if s.windowless_at == 0 do s.windowless_at = now
			return now - s.windowless_at >= APP_WINDOWLESS_SEC
		}
		root_done := !proc_alive(s.handle)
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
	rows: [1024]Proc_Row
	match_name := s.exe_name != "" && !generic_wait_exe(s.exe_name) ? s.exe_name : ""
	count := snapshot_processes(rows[:], match_name)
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
	root_alive := proc_alive(s.handle)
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

session_owns_window :: proc(s: ^Session, hwnd: Window_Handle) -> bool {
	if hwnd == nil do return false
	return session_owns_pid(s, window_pid(hwnd))
}

// ---------------------------------------------------------------------------
// Home / Guide button. The Xbox button is only exposed by the undocumented
// XInputGetStateEx (ordinal 100); other pads come through raylib's MIDDLE button.

guide_was_down: bool

guide_down :: proc() -> bool {
	down := xinput_guide_down()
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
	Quit,
}

PAUSE_CHOICE_ICONS := [Pause_Choice]Menu_Icon {
	.Resume  = .Play,
	.Home    = .Home,
	.Options = .Settings,
	.Quit    = .Power,
}

pause_label :: proc(s: ^Session, c: Pause_Choice) -> string {
	switch c {
	case .Resume:  return "Resume"
	case .Home:    return "Return to Saber"
	case .Options: return fmt.tprintf("%s Options", app_script.name)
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
}

pause_set_note :: proc(msg: string) {
	pause.note_len = len(fmt.bprint(pause.note[:], msg))
}

// Shows Saber on top of the running program. Returns true when the session should end.
pause_menu :: proc(s: ^Session) -> bool {
	target := foreground_window()
	if !session_owns_window(s, target) do target = s.main_hwnd
	shot, has_shot := capture_screen()
	defer if has_shot {
		rl.UnloadTexture(shot)
	}

	// freeze_in_overlay: the program is suspended while the menu is up (no frames, no input reaches
	// it). `frozen` keeps the processes that were suspended, so exactly those are resumed.
	frozen: Session
	if app_script_live_flag("freeze_in_overlay") {
		session_refresh_pids(s)
		frozen = s^
		session_freeze(&frozen, true)
	}
	thaw :: proc(f: ^Session) {
		if f.pid_count == 0 do return
		session_freeze(f, false)
		f.pid_count = 0
	}
	defer thaw(&frozen)

	show_window_on_top(true)
	sfx_click()
	app.pause_sel = 0
	app.pause_t = 0
	pause.sub = false
	pause.note_len = 0
	clear(&pause.rows)
	append(&pause.rows, Pause_Choice.Resume, Pause_Choice.Home)
	if app_script_live_actions() > 0 do append(&pause.rows, Pause_Choice.Options)
	append(&pause.rows, Pause_Choice.Quit)
	closing_at: f64 = 0
	done := false
	end_session := false

	for !done {
		input_poll()
		now := rl.GetTime()

		if closing_at != 0 {
			session_refresh_pids(s)
			if s.pid_count == 0 {
				done, end_session = true, true
			} else if now - closing_at > 3 {
				session_kill(s)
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
			if !proc_alive(s.handle) {
				session_refresh_pids(s)
				if s.pid_count == 0 do done, end_session = true, true
			}
			nav_list(&app.pause_sel, len(pause.rows))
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
				case .Quit:
					sfx_back()
					thaw(&frozen) // a frozen program can't answer WM_CLOSE
					session_refresh_pids(s)
					session_close(s)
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
		hide_for_child()
		force_foreground(target)
		app_script_press_keys()
	} else {
		for k in app_script.keys do delete(k)
		clear(&app_script.keys)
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
		input.confirm = true // handled next frame through the same path as the pad
	}
	draw_hints(w, h, []Hint{{"A", "Select"}, {"B", pause.sub ? "Back" : "Resume"}})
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
