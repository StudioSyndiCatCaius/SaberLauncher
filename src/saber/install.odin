package saber

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import rl "vendor:raylib"
import "platforms"
import "consoles"

// Install to Library (a game card's X / right-click actions menu): copies a game off an
// inserted disc or drive, so it plays without the media.
//
//   PS1 disc             games_roms/ps1/<Title>/<serial>.bin + .cue   (more discs of it: + <Title>.m3u)
//   PS2 / PSP disc       games_roms/<ps2|psp>/<Title>/<serial>.iso
//   burned DC CD-R       games_roms/dc/<Title>/trackNN.bin + disc.cue
//   ROM / disc image     games_roms/<platform>/<file>   (a .cue brings the files it lists)
//   Switch game + add-ons  games_roms/switch/<Title>/<files>   (its updates / DLC come along)
//   _Saber game          games/<folder>   (or games_roms/<platform>/<folder> when it has rom=)
//
// Discs get _Saber/saber.ini with platform=, serial=, rom= (+ mod= for burned discs), which
// game_from_folder turns into a libretro game sharing the physical disc's memory card.
// The copy runs on a worker thread with its own drive handle, so the live disc reader (`cd`)
// stays free for a game on another drive. Files are written as *.part and renamed once
// complete: a cancelled or failed install leaves nothing behind.

INSTALL_PART :: ".part"
INSTALL_CHUNK :: 512 * 1024
INSTALL_CANCELLED :: COPY_CANCELLED
INSTALL_CARD_SEC :: 5.0 // "Installed" / "Install Stopped" stays this long
INSTALL_SPARE :: 64 * 1024 * 1024 // free space kept on top of the game's size

Install_Kind :: enum {
	Disc,   // PS1 / PS2 / PSP disc -> image
	Dc,     // burned Dreamcast CD-R -> tracks
	Folder, // a _Saber game folder
	Rom,    // a ROM file or disc image
	Device, // Install to Device: a library game -> a _Saber game folder in a drive's root
}

Install_Job :: struct {
	worker:      ^thread.Thread,
	running:     bool,
	done:        bool, // atomic: the worker finished
	cancel:      bool, // atomic
	ejected:     bool, // the disc left the drive mid-install
	kind:        Install_Kind,
	letter:      u8, // discs; .Device: the target drive
	platform:    Retro_Platform,
	game_root:   string, // Game.root of the card being installed
	title:       string,
	ini:         string, // Folder / .Device: saber.ini for a game folder that has none (Game.loose_pc); "" = it has one
	serial:      string,
	mod_name:    string,
	src:         string, // Folder: the game folder; Rom: the file
	box:         string, // discs / .Device: art copied into _Saber
	box_wait:    bool,   // .Device: box is still on its way (install_box_arrived); with box under box_lock
	box_lock:    sync.Mutex,
	src_folder:  bool,   // .Device: src is a _Saber game folder (else a loose ROM)
	strip_art:   bool,   // .Device: the copy goes without box art
	fat:         bool,   // .Device: FAT32 target, no file over 4 GB
	dest:        string, // Disc / Dc / Folder: the game folder; Rom: the platform folder
	buf:         []u8,   // worker's copy buffer
	done_bytes:  i64,    // atomic
	total_bytes: i64,    // atomic
	started:     f64,
	err:         string, // set by the worker; "" = success
	// progress card
	card_t:      f32,
	ended_at:    f64,
	ended_ok:    bool,
	ended_buf:   [192]u8,
	ended_msg:   string,
}

install: Install_Job

// A folder / file name from a title: no Windows-reserved characters, no trailing dots or spaces.
install_name :: proc(s: string) -> string {
	n := strings.trim_right(safe_file_name(s), ". ")
	return n != "" ? n : "Game"
}

// What installing `g` means; why != "" explains a game that can't be installed.
install_kind :: proc(g: ^Game) -> (kind: Install_Kind, ok: bool, why: string) {
	if !g.from_drive do return
	switch {
	case g.saber_dir != "" || g.loose_pc: return .Folder, true, ""
	case g.rom_path != "" && os.is_dir(g.rom_path): return .Folder, true, "" // a PS Vita dump kept unzipped
	case g.rom_path != "": return .Rom, true, ""
	case g.disc_letter != 0 && g.platform == .DC:
		if g.gdrom do return .Dc, false, "Pressed Dreamcast GD-ROMs can't be read by PC drives"
		return .Dc, true, ""
	case g.disc_letter != 0 && g.platform != .None: return .Disc, true, ""
	}
	return
}

// Where `g` goes (temp).
install_dest :: proc(g: ^Game, kind: Install_Kind) -> string {
	switch kind {
	case .Disc, .Dc:
		name := install_name(g.title)
		// a burned (modded) disc never lands on top of the original's copy
		if g.mod_name != "" do name = fmt.tprintf("%s (%s)", name, install_name(g.mod_name))
		return tjoin({app.roms_dir, RETRO_PLATFORM_DIR[g.platform], name})
	case .Rom:
		// a Switch or PS4 game with updates / DLC: a folder of its own, so they stay together
		if len(switch_addons(g)) > 0 || (g.platform == .PS4 && len(ps4_addons_of(g.rom_path, g.disc_serial)) > 0) do return tjoin({app.roms_dir, RETRO_PLATFORM_DIR[g.platform], install_name(g.title)})
		return tjoin({app.roms_dir, RETRO_PLATFORM_DIR[g.platform]})
	case .Folder:
		base := filepath.base(strings.trim_right(g.root, "\\/"))
		if base == "" || base == "." || strings.has_suffix(base, ":") do base = g.title // a game in a drive's root
		if g.platform != .None do return tjoin({app.roms_dir, RETRO_PLATFORM_DIR[g.platform], install_name(base)})
		return tjoin({app.games_dir, install_name(base)})
	case .Device:
	}
	return ""
}

install_disc_image :: proc(serial: string, p: Retro_Platform) -> string {
	return fmt.tprintf("%s%s", install_name(serial), p == .PS1 ? ".cue" : ".iso")
}

// `g` is already in the library.
install_exists :: proc(g: ^Game, kind: Install_Kind) -> bool {
	dest := install_dest(g, kind)
	switch kind {
	case .Disc: return os.exists(tjoin({dest, install_disc_image(g.disc_serial, g.platform)}))
	case .Rom: return os.exists(tjoin({dest, filepath.base(g.rom_path)}))
	case .Dc, .Folder: return os.exists(dest)
	case .Device:
	}
	return false
}

// The disc in this game's drive is being copied: playing it now would fight over the drive.
install_busy_with :: proc(g: ^Game) -> bool {
	if !install.running || !g.from_drive do return false
	if install.kind == .Disc || install.kind == .Dc do return g.disc_letter != 0 && g.disc_letter == install.letter
	return false
}

install_is :: proc(g: ^Game) -> bool {
	return install.running && g.root == install.game_root
}

install_start :: proc(g: ^Game) -> (ok: bool, err: string) {
	if install.running do return false, fmt.tprintf("Already installing %s", install.title)
	kind, can, why := install_kind(g)
	if !can do return false, why != "" ? why : "Only games on inserted discs and drives can be installed"
	if kind == .Folder && path_inside(win_abs(install_dest(g, kind)), strings.trim_right(win_abs(g.root), "\\")) {
		return false, "The library is inside this game's folder"
	}
	install_free()
	install.kind = kind
	install.ini = strings.clone(vault_ini(g))
	install.letter = g.disc_letter
	install.platform = g.platform
	install.game_root = strings.clone(g.root)
	install.title = strings.clone(g.title)
	install.serial = strings.clone(g.disc_serial)
	install.mod_name = strings.clone(g.mod_name)
	install.src = strings.clone(kind == .Rom ? g.rom_path : g.root)
	if (kind == .Disc || kind == .Dc) && g.box_file != "" && os.exists(g.box_file) do install.box = strings.clone(g.box_file)
	install.dest = strings.clone(install_dest(g, kind))
	install.ejected = false
	install.started = rl.GetTime()
	install.ended_at = 0
	sync.atomic_store(&install.done_bytes, 0)
	sync.atomic_store(&install.total_bytes, 0)
	sync.atomic_store(&install.cancel, false)
	sync.atomic_store(&install.done, false)
	install.running = true
	install.worker = thread.create_and_start_with_data(&install, install_worker)
	return true, ""
}

install_free :: proc() {
	delete(install.game_root)
	delete(install.title)
	delete(install.ini)
	delete(install.serial)
	delete(install.mod_name)
	delete(install.src)
	delete(install.box)
	delete(install.dest)
	delete(install.err)
	install.game_root, install.title, install.ini, install.serial, install.mod_name = "", "", "", "", ""
	install.src, install.box, install.dest, install.err = "", "", "", ""
}

// The picture a running device copy was waiting for ("" = there is none).
install_box_arrived :: proc(path: string) {
	sync.guard(&install.box_lock)
	if !install.box_wait do return
	install.box_wait = false
	delete(install.box)
	install.box = strings.clone(path)
}

// Worker: gives it a while to arrive; the copy goes without it then.
install_box_ready :: proc(j: ^Install_Job) {
	for _ in 0 ..< 150 {
		sync.mutex_lock(&j.box_lock)
		waiting := j.box_wait
		sync.mutex_unlock(&j.box_lock)
		if !waiting || install_cancelled(j) do break
		time.sleep(100 * time.Millisecond)
	}
	sync.guard(&j.box_lock)
	j.box_wait = false
}

install_cancel :: proc() {
	if install.running do sync.atomic_store(&install.cancel, true)
}

// Main loop: watches for an ejected disc and picks up a finished install.
install_update :: proc() {
	if !install.running do return
	if install.kind == .Disc || install.kind == .Dc {
		if _, present, polled := media_volume(install.letter); polled && !present && !install.ejected {
			install.ejected = true
			install_cancel()
		}
	} else if install.kind == .Device && platforms.current_drive_mask() & (1 << u32(install.letter - 'A')) == 0 && !install.ejected {
		install.ejected = true
		install_cancel()
	}
	if !sync.atomic_load(&install.done) do return
	thread_end(&install.worker)
	install.running = false
	install.ended_at = rl.GetTime()
	install.ended_ok = install.err == ""
	switch {
	case install.ended_ok && install.kind == .Device:
		install.ended_msg = fmt.bprintf(install.ended_buf[:], "%s  ·  now on %c:", install.title, install.letter)
		drive_scan_start(.Drive) // its card joins Home
		sfx_click()
	case install.ended_ok:
		lib := install.kind == .Folder && install.platform == .None ? "GAMES" : "GAMES (games_roms)"
		install.ended_msg = fmt.bprintf(install.ended_buf[:], "%s  ·  now in %s", install.title, lib)
		rescan_library()
		update_scan_message()
		sfx_click()
	case install.ejected:
		install.ended_msg = fmt.bprintf(install.ended_buf[:], install.kind == .Device ? "The device was removed" : "The disc was removed")
		sfx_back()
	case install.err == INSTALL_CANCELLED:
		install.ended_msg = fmt.bprintf(install.ended_buf[:], "Cancelled  ·  nothing was kept")
		sfx_back()
	case:
		install.ended_msg = fmt.bprintf(install.ended_buf[:], "%s", install.err)
		sfx_back()
	}
	set_status("%s: %s", install.ended_ok ? "Installed" : "Install stopped", install.ended_msg)
}

install_shutdown :: proc() {
	if install.worker == nil do return
	install_cancel() // the worker removes its partial files
	thread_end(&install.worker)
	install.running = false
}

// ---------------------------------------------------------------------------
// Worker

install_worker :: proc(data: rawptr) {
	j := (^Install_Job)(data)
	context = runtime.default_context()
	defer sync.atomic_store(&j.done, true)
	defer free_all(context.temp_allocator)
	j.buf = make([]u8, INSTALL_CHUNK)
	defer {
		delete(j.buf)
		j.buf = nil
	}
	err: string
	switch j.kind {
	case .Disc:   err = install_disc(j)
	case .Dc:     err = install_dc(j)
	case .Folder: err = install_folder(j)
	case .Rom:    err = install_rom(j)
	case .Device: err = install_device(j)
	}
	if err == "" && sync.atomic_load(&j.cancel) do err = INSTALL_CANCELLED
	if err != "" do j.err = strings.clone(err)
}

install_cancelled :: proc(j: ^Install_Job) -> bool {
	return sync.atomic_load(&j.cancel)
}

install_add :: proc(j: ^Install_Job, n: int) {
	sync.atomic_add(&j.done_bytes, i64(n))
}

// "" = enough room in `dir` (which exists) for `need` bytes.
install_check_space :: proc(dir: string, need: i64) -> string {
	if free, ok := platforms.disk_free_bytes(dir); ok && free < need + INSTALL_SPARE {
		return fmt.tprintf("Not enough space: needs %s, %s free", fmt_bytes(need), fmt_bytes(free))
	}
	return ""
}

install_bad_sector :: proc(lba: int) -> string {
	return fmt.tprintf("Couldn't read sector %d (scratched or dirty disc?)", lba)
}

// The last two sectors of a data track before an audio track / the lead-out: many drives
// refuse them (run-out blocks), and images carry them as zeros anyway.
install_runout :: proc(toc: ^Cd_Toc, lba: int) -> bool {
	for ti in 0 ..< toc.count {
		next := ti + 1 < toc.count ? toc.tracks[ti + 1].lba : toc.leadout
		if !toc.tracks[ti].audio && lba >= next - 2 && lba < next do return true
	}
	return false
}

// PS1 / PS2 / PSP disc -> <serial>.bin + .cue (PS1) or <serial>.iso, then the game's saber.ini.
install_disc :: proc(j: ^Install_Job) -> string {
	h, opened := platforms.disc_open(j.letter)
	if !opened do return fmt.tprintf("Couldn't open the disc in %c:", j.letter)
	defer platforms.disc_close(h)

	// PS1 gets raw sectors behind a .cue; PS2 / PSP a plain .iso (the same split retro_play uses)
	raw := j.platform == .PS1
	toc: Cd_Toc
	cooked := false
	sectors: int
	if raw {
		toc_ok: bool
		if toc, toc_ok = cd_read_toc(h); !toc_ok do return "Couldn't read the disc's table of contents"
		cooked = platforms.disc_profile(h) >= 0x10 // a PS1 game on DVD media: only 2048-byte reads exist
		sectors = toc.leadout
	} else {
		pvd_ok: bool
		if sectors, pvd_ok = iso_volume_sectors(h); !pvd_ok do return "Couldn't read the disc's file system"
	}
	sector := raw ? RAW_SECTOR : ISO_SECTOR
	total := i64(sectors) * i64(sector)
	sync.atomic_store(&j.total_bytes, total)

	dir := j.dest
	new_dir := !os.exists(dir)
	if os.make_directory_all(dir) != nil do return "Couldn't create the game folder"
	success := false
	defer if !success && new_dir do os.remove_all(dir)
	if e := install_check_space(dir, total); e != "" do return e

	base := install_name(j.serial)
	image := fmt.tprintf("%s%s", base, raw ? ".bin" : ".iso")
	image_path := tjoin({dir, image})
	part := strings.concatenate({image_path, INSTALL_PART}, context.temp_allocator)
	f, ferr := os.open(part, {.Write, .Create, .Trunc})
	if ferr != nil do return "Couldn't write the disc image"
	err := raw ? install_read_raw(j, h, &toc, cooked, sectors, f) : install_read_iso(j, h, sectors, f)
	os.close(f)
	if err != "" {
		os.remove(part)
		return err
	}
	if os.rename(part, image_path) != nil {
		os.remove(part)
		return "Couldn't finish the disc image"
	}
	entry := image
	if raw {
		cue := cd_cue_text(&toc, image)
		defer delete(cue)
		entry = fmt.tprintf("%s.cue", base)
		if os.write_entire_file(tjoin({dir, entry}), cue) != nil do return "Couldn't write the .cue"
	}
	if e := install_write_disc_ini(j, dir, entry); e != "" do return e
	success = true
	return ""
}

install_read_raw :: proc(j: ^Install_Job, h: platforms.Disc_Handle, toc: ^Cd_Toc, cooked: bool, sectors: int, f: ^os.File) -> string {
	buf := j.buf[:CACHE_BLOCK * RAW_SECTOR]
	for lba := 0; lba < sectors; lba += CACHE_BLOCK {
		if install_cancelled(j) do return INSTALL_CANCELLED
		n := min(CACHE_BLOCK, sectors - lba)
		if cd_read_sectors(h, toc, cooked, lba, n, buf) >= 0 {
			// one by one: some drives only refuse the run-out sectors inside a bigger read
			for k in 0 ..< n {
				if cd_read_sectors(h, toc, cooked, lba + k, 1, buf[k * RAW_SECTOR:]) >= 0 && !install_runout(toc, lba + k) {
					return install_bad_sector(lba + k)
				}
			}
		}
		if _, e := os.write(f, buf[:n * RAW_SECTOR]); e != nil do return "Couldn't write the disc image (disk full?)"
		install_add(j, n * RAW_SECTOR)
	}
	return ""
}

install_read_iso :: proc(j: ^Install_Job, h: platforms.Disc_Handle, sectors: int, f: ^os.File) -> string {
	read :: proc(h: platforms.Disc_Handle, lba: int, buf: []u8) -> bool {
		for _ in 0 ..< 3 do if platforms.disc_read_user(h, lba, buf) do return true
		return false
	}
	run := len(j.buf) / ISO_SECTOR
	for lba := 0; lba < sectors; lba += run {
		if install_cancelled(j) do return INSTALL_CANCELLED
		n := min(run, sectors - lba)
		chunk := j.buf[:n * ISO_SECTOR]
		if !read(h, lba, chunk) {
			// find the sector that fails, so the error can name it
			for k in 0 ..< n {
				if !read(h, lba + k, chunk[k * ISO_SECTOR:][:ISO_SECTOR]) do return install_bad_sector(lba + k)
			}
		}
		if _, e := os.write(f, chunk); e != nil do return "Couldn't write the disc image (disk full?)"
		install_add(j, len(chunk))
	}
	return ""
}

// Writes (or updates, for another disc of the same game) _Saber/saber.ini in `dir`.
install_write_disc_ini :: proc(j: ^Install_Job, dir, entry: string) -> string {
	saber := tjoin({dir, "_Saber"})
	if os.make_directory_all(saber) != nil do return "Couldn't create the game's _Saber folder"
	ini_path := tjoin({saber, "saber.ini"})
	serial := j.serial
	box, rom_keep := "", ""
	if old, e := os.read_entire_file(ini_path, context.temp_allocator); e == nil {
		// the first disc installed keeps naming the game (save states are per serial)
		if v, found := ini_get(string(old), "serial"); found && v != "" do serial = v
		if v, found := ini_get(string(old), "box"); found do box = v
		// PS2 / PSP: another disc of the game doesn't take over from the first (no .m3u there)
		if v, found := ini_get(string(old), "rom"); found && v != "" && j.platform != .PS1 && os.exists(tjoin({dir, v})) do rom_keep = v
	}
	rom := rom_keep != "" ? rom_keep : entry
	if j.platform == .PS1 {
		if m3u, multi := install_write_m3u(j, dir); multi do rom = m3u
	}
	if j.box != "" {
		ext := ascii_lower(filepath.ext(j.box), context.temp_allocator)
		name := fmt.tprintf("box%s", ext != "" ? ext : ".png")
		if os.copy_file(tjoin({saber, name}), j.box) == nil do box = name
	}
	sb := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&sb, "[game]\ntitle=%s\ntags=%s\nplatform=%s\nserial=%s\nrom=%s\n", j.title, RETRO_PLATFORM_NAME[j.platform], RETRO_PLATFORM_DIR[j.platform], serial, rom)
	if box != "" do fmt.sbprintf(&sb, "box=%s\n", box)
	if j.mod_name != "" do fmt.sbprintf(&sb, "mod=%s\n", j.mod_name)
	if os.write_entire_file(ini_path, strings.to_string(sb)) != nil do return "Couldn't write the game's saber.ini"
	return ""
}

// More than one disc of a PS1 game in `dir`: <Title>.m3u lists them, in the order they were
// installed (disc 1 first, as a rule). Returns its name.
install_write_m3u :: proc(j: ^Install_Job, dir: string) -> (name: string, multi: bool) {
	cues := make([dynamic]string, context.temp_allocator)
	if fis, err := os.read_all_directory_by_path(dir, context.temp_allocator); err == nil {
		for fi in fis do if fi.type == .Regular && eq_fold(filepath.ext(fi.name), ".cue") do append(&cues, fi.name)
	}
	if len(cues) < 2 do return "", false
	name = fmt.tprintf("%s.m3u", install_name(j.title))
	order := make([dynamic]string, context.temp_allocator)
	has :: proc(list: []string, s: string) -> bool {
		for v in list do if eq_fold(v, s) do return true
		return false
	}
	if old, e := os.read_entire_file(tjoin({dir, name}), context.temp_allocator); e == nil {
		it := string(old)
		for line in strings.split_lines_iterator(&it) {
			l := strings.trim_space(line)
			if l != "" && has(cues[:], l) && !has(order[:], l) do append(&order, l)
		}
	}
	for c in cues do if !has(order[:], c) do append(&order, c)
	if os.write_entire_file(tjoin({dir, name}), strings.join(order[:], "\r\n", context.temp_allocator)) != nil do return "", false
	return name, true
}

// Burned Dreamcast CD-R -> trackNN.bin + disc.cue in the game folder.
install_dc :: proc(j: ^Install_Job) -> string {
	h, opened := platforms.disc_open(j.letter)
	if !opened do return fmt.tprintf("Couldn't open the disc in %c:", j.letter)
	defer platforms.disc_close(h)
	part := strings.concatenate({j.dest, INSTALL_PART}, context.temp_allocator)
	os.remove_all(part)
	if os.make_directory_all(part) != nil do return "Couldn't create the game folder"
	success := false
	defer if !success do os.remove_all(part)
	if toc, ok := cd_read_toc(h); ok {
		sync.atomic_store(&j.total_bytes, i64(toc.leadout) * RAW_SECTOR)
		if e := install_check_space(part, i64(toc.leadout) * RAW_SECTOR); e != "" do return e
	}
	progress :: proc(data: rawptr, done, total: int) -> bool {
		j := (^Install_Job)(data)
		sync.atomic_store(&j.total_bytes, i64(total) * RAW_SECTOR)
		sync.atomic_store(&j.done_bytes, i64(done) * RAW_SECTOR)
		return !install_cancelled(j)
	}
	cue, ok, err := dc_rip(h, part, progress, j, strict = true)
	if !ok do return err
	delete(cue)
	if e := install_write_disc_ini(j, part, "disc.cue"); e != "" do return e
	if os.exists(j.dest) && os.remove_all(j.dest) != nil do return "Couldn't replace the installed copy"
	if os.rename(part, j.dest) != nil do return "Couldn't finish the install"
	success = true
	return ""
}

// A _Saber game folder. A reinstall copies over the installed one, so saves and settings kept
// inside the game folder survive; a new install is copied to <folder>.part, then renamed.
install_folder :: proc(j: ^Install_Job) -> string {
	total := install_tree_size(j.src, true)
	overlays := j.platform == .PS4 ? ps4_overlays_of(j.src) : nil // its update and mods, in folders beside it
	src := strings.trim_right(j.src, "\\/")
	for s in overlays do total += install_tree_size(fmt.tprintf("%s%s", src, s), true)
	sync.atomic_store(&j.total_bytes, total)
	parent := filepath.dir(j.dest)
	if os.make_directory_all(parent) != nil do return "Couldn't create the library folder"
	if e := install_check_space(parent, total); e != "" do return e
	had_game := os.exists(j.dest)
	for s, i in overlays { // before the game, whose arrival is what makes a card
		e := install_copy_tree(j, fmt.tprintf("%s%s", src, s), fmt.tprintf("%s%s", j.dest, s), true)
		if e == "" do continue
		if !had_game do for o in overlays[:i + 1] do os.remove_all(fmt.tprintf("%s%s", j.dest, o))
		return e
	}
	if had_game {
		if e := install_copy_tree(j, j.src, j.dest, true); e != "" do return e
		return install_new_ini(j, j.dest)
	}
	part := strings.concatenate({j.dest, INSTALL_PART}, context.temp_allocator)
	os.remove_all(part)
	e := install_copy_tree(j, j.src, part, true)
	if e == "" do e = install_new_ini(j, part)
	if e == "" && os.rename(part, j.dest) != nil do e = "Couldn't finish the install"
	if e != "" {
		os.remove_all(part)
		for s in overlays do os.remove_all(fmt.tprintf("%s%s", j.dest, s))
	}
	return e
}

// The copy of a game folder without a saber.ini gets the job's (an earlier copy's own is kept).
install_new_ini :: proc(j: ^Install_Job, dir: string) -> string {
	saber := tjoin({dir, "_Saber"})
	path := tjoin({saber, "saber.ini"})
	if j.ini == "" || os.exists(path) do return ""
	if os.make_directory_all(saber) != nil && !os.is_dir(saber) do return "Couldn't create the game's _Saber folder"
	if os.write_entire_file(path, j.ini) != nil do return "Couldn't write the game's saber.ini"
	return ""
}

// Not copied: the drive's own system folders, other _Saber games inside this one (a game in a
// drive's root sits next to the drive's other games), and the play history.
// Install to Device (`device`) also leaves the cover collection (_Saber\covers) behind: the picture
// chosen in its menu goes as the copy's box art instead.
install_skip :: proc(fi: os.File_Info, top, in_saber: bool, device := false) -> bool {
	if top && (fi.name == "System Volume Information" || strings.has_prefix(fi.name, "$")) do return true
	if device && in_saber && fi.type == .Directory && eq_fold(fi.name, COVERS_DIR) do return true
	if fi.type == .Directory && fi.name != "_Saber" && os.exists(tjoin({fi.fullpath, "_Saber", "saber.ini"})) do return true
	if in_saber && eq_fold(fi.name, "records.ini") do return true
	return false
}

// `largest` (optional) gets the biggest file's size.
install_tree_size :: proc(dir: string, top: bool, in_saber := false, largest: ^i64 = nil, device := false) -> i64 {
	fis, err := os.read_all_directory_by_path(dir, context.allocator)
	if err != nil do return 0
	defer os.file_info_slice_delete(fis, context.allocator)
	total: i64
	for fi in fis {
		if install_skip(fi, top, in_saber, device) do continue
		if fi.type == .Directory {
			total += install_tree_size(fi.fullpath, false, top && fi.name == "_Saber", largest, device)
		} else if fi.type == .Regular {
			total += fi.size
			if largest != nil do largest^ = max(largest^, fi.size)
		}
	}
	return total
}

install_copy_tree :: proc(j: ^Install_Job, src, dst: string, top: bool, in_saber := false) -> string {
	if os.make_directory_all(dst) != nil do return fmt.tprintf("Couldn't create %s", dst)
	fis, err := os.read_all_directory_by_path(src, context.allocator)
	if err != nil do return fmt.tprintf("Couldn't read %s", src)
	defer os.file_info_slice_delete(fis, context.allocator)
	for fi in fis {
		if install_skip(fi, top, in_saber, j.kind == .Device) do continue
		out := tjoin({dst, fi.name})
		if fi.type == .Directory {
			if e := install_copy_tree(j, fi.fullpath, out, false, top && fi.name == "_Saber"); e != "" do return e
		} else if fi.type == .Regular {
			if e := install_copy_file(j, fi.fullpath, out); e != "" do return e
		}
	}
	return ""
}

// Copies one file through <dst>.part.
install_copy_file :: proc(j: ^Install_Job, src, dst: string) -> string {
	return copy_file_part(src, dst, j.buf, &j.cancel, &j.done_bytes)
}

// A ROM (or a .cue and the files it lists) into games_roms/<platform>/.
install_rom :: proc(j: ^Install_Job) -> string {
	src_dir := filepath.dir(j.src)
	names := device_rom_files(j.src, j.platform, j.serial, cached = false) // relative to src_dir
	total: i64
	for n in names {
		if fi, e := os.stat(tjoin({src_dir, n}), context.temp_allocator); e == nil do total += fi.size
		else do return fmt.tprintf("Missing %s next to %s", n, filepath.base(j.src))
	}
	sync.atomic_store(&j.total_bytes, total)
	if os.make_directory_all(j.dest) != nil do return "Couldn't create the library folder"
	if e := install_check_space(j.dest, total); e != "" do return e
	created := make([dynamic]string, context.temp_allocator)
	for n in names {
		out := tjoin({j.dest, n})
		os.make_directory_all(filepath.dir(out))
		existed := os.exists(out)
		if e := install_copy_file(j, tjoin({src_dir, n}), out); e != "" {
			for c in created do os.remove(c) // a .cue without its tracks would show as a broken game
			return e
		}
		if !existed do append(&created, out)
	}
	return ""
}

// ---------------------------------------------------------------------------
// Actions menu (X / right-click on a Home or Games card)

Game_Menu_Row :: enum {
	Play,
	Install,
	Cancel_Install,
	Device, // Install to Device: copies a library game to a drive (device_menu)
	Browse, // file explorer on the card's drive (fileexplorer.odin)
	Mods, // the game's Mods menu (mods.odin), when APP/mods has any for it
	Content, // a Switch game's updates / DLC: the Mods menu's UPDATES & DLC tab (switch_addons)
	Settings, // Game Settings: the emulation menu on This Game (retro_menu.odin), for emulated games
	Plugin, // a plugin's game_actions row (Game_Menu_Item.action)
	Delete, // Library only: removes the game's folder / ROM file (press twice)
	Rescan, // GAMES only: rescans drives, library, movies and apps (Y opens the platform rail there)
	Close,
}

Game_Menu_Item :: struct {
	row:    Game_Menu_Row,
	action: int, // .Plugin: index into plugin_game_actions
}

Game_Menu :: struct {
	open:      bool,
	t:         f32,
	sel:       int,
	screen:    Screen,
	root_buf:  [512]u8,
	root:      string, // the card's Game.root: drive scans replace the list, so it is looked up again
	title_buf: [128]u8,
	title:     string,
	installed: bool, // already in the library: the row reads "Reinstall"
	armed:     bool, // "Reinstall" pressed once
	del_armed: bool, // "Delete from Library" pressed once
	mods_on:   int,  // mods_count at open: the "Mods" row shows when mods_total > 0
	mods_total: int,
	content_on:    int, // content_count at open: the "Updates & DLC" row shows when content_total > 0
	content_total: int,
	play:      bool, // Play chosen: launched by game_menu_update, outside the draw pass
	pick_disc: bool, // the disc picker of a multi-disc game (group_discs): one Play row per disc
	disc:      int,  // the disc to play: 0 = the card's own, k = its discs[k - 1]; -1 = the card (may ask)
}

game_menu: Game_Menu

game_menu_open :: proc(s: Screen, i: int) {
	if input_locked() || i < 0 || i >= grid_count(s) do return
	g := s == .Main ? &app.drive_games[i] : &app.library_games[i]
	game_menu.screen = s
	game_menu.root = fmt.bprint(game_menu.root_buf[:], g.root)
	game_menu.title = fmt.bprint(game_menu.title_buf[:], g.title)
	game_menu.sel = 0
	game_menu.armed = false
	game_menu.del_armed = false
	kind, can, _ := install_kind(g)
	game_menu.installed = can && install_exists(g, kind)
	plugins_game_actions_collect(g)
	game_menu.mods_on, game_menu.mods_total = mods_count(g)
	game_menu.content_on, game_menu.content_total = content_count(g)
	game_menu.pick_disc = false
	game_menu.open = true
	sfx_click()
}

// Play on a multi-disc card: the same modal, listing its discs.
disc_pick_open :: proc(s: Screen, i: int) {
	if input_locked() || i < 0 || i >= grid_count(s) do return
	g := s == .Main ? &app.drive_games[i] : &app.library_games[i]
	game_menu.screen = s
	game_menu.root = fmt.bprint(game_menu.root_buf[:], g.root)
	game_menu.title = fmt.bprint(game_menu.title_buf[:], g.title)
	game_menu.sel = 0
	game_menu.armed = false
	game_menu.del_armed = false
	game_menu.pick_disc = true
	game_menu.open = true
	sfx_click()
}

// Disc k of a grouped card (0 = the card itself), nil if gone.
game_disc :: proc(g: ^Game, k: int) -> ^Game {
	if k <= 0 do return g
	if k - 1 < len(g.discs) do return &g.discs[k - 1]
	return nil
}

game_menu_game :: proc() -> ^Game {
	list := game_menu.screen == .Main ? app.drive_games[:] : app.library_games[:]
	for &g in list do if g.root == game_menu.root do return &g
	return nil
}

game_menu_rows :: proc(g: ^Game) -> []Game_Menu_Item {
	rows := make([dynamic]Game_Menu_Item, context.temp_allocator)
	if game_menu.pick_disc {
		for k in 0 ..= len(g.discs) do append(&rows, Game_Menu_Item{row = .Play, action = k})
		append(&rows, Game_Menu_Item{row = .Close})
		return rows[:]
	}
	append(&rows, Game_Menu_Item{row = .Play})
	if install_is(g) {
		append(&rows, Game_Menu_Item{row = .Cancel_Install})
	} else if _, can, why := install_kind(g); can || why != "" {
		append(&rows, Game_Menu_Item{row = .Install})
	}
	if device_can(g) && !install_is(g) do append(&rows, Game_Menu_Item{row = .Device})
	if g.from_drive && g.drive_letter >= 'A' && g.drive_letter <= 'Z' do append(&rows, Game_Menu_Item{row = .Browse})
	if game_menu.mods_total > 0 do append(&rows, Game_Menu_Item{row = .Mods})
	if game_menu.content_total > 0 do append(&rows, Game_Menu_Item{row = .Content})
	if g.bios_dir == "" && emu_game_key(g) != "" do append(&rows, Game_Menu_Item{row = .Settings})
	for _, i in plugin_game_actions do append(&rows, Game_Menu_Item{row = .Plugin, action = i})
	if game_deletable(g) do append(&rows, Game_Menu_Item{row = .Delete})
	if game_menu.screen == .Library do append(&rows, Game_Menu_Item{row = .Rescan})
	append(&rows, Game_Menu_Item{row = .Close})
	return rows[:]
}

game_menu_label :: proc(g: ^Game, item: Game_Menu_Item) -> string {
	switch item.row {
	case .Play:
		if !game_menu.pick_disc do return len(g.discs) > 0 ? "Play…" : "Play"
		d := game_disc(g, item.action)
		if d == nil do return ""
		label := d.disc_n > 0 ? fmt.tprintf("Disc %d", d.disc_n) : "Disc"
		// two copies of one disc number (other region / dump): tell them apart by file
		for k in 0 ..= len(g.discs) {
			o := game_disc(g, k)
			if k == item.action || o.disc_n != d.disc_n do continue
			name := d.rom_name != "" ? d.rom_name : filepath.base(d.root)
			label = fmt.tprintf("%s  ·  %s", label, name)
			break
		}
		if game_suspended(d) do label = fmt.tprintf("%s  ·  Suspended", label)
		return label
	case .Install:
		if game_menu.armed do return "Press Again to Reinstall"
		return game_menu.installed ? "Reinstall" : "Install to Library"
	case .Cancel_Install:
		total := sync.atomic_load(&install.total_bytes)
		if total <= 0 do return "Cancel Install"
		return fmt.tprintf("Cancel Install (%d%%)", int(f64(sync.atomic_load(&install.done_bytes)) * 100 / f64(total)))
	case .Device: return "Install to Device…"
	case .Browse: return "Browse Files"
	case .Mods: return fmt.tprintf("Mods  ·  %d of %d on", game_menu.mods_on, game_menu.mods_total)
	case .Content: return fmt.tprintf("Updates & DLC  ·  %d of %d on", game_menu.content_on, game_menu.content_total)
	case .Settings: return "Game Settings"
	case .Plugin: return plugin_game_actions[item.action].name
	case .Delete: return game_menu.del_armed ? "Press Again to Delete" : "Delete from Library"
	case .Rescan: return "Rescan Library"
	case .Close: return "Close"
	}
	return ""
}

game_menu_icon :: proc(item: Game_Menu_Item) -> Menu_Icon {
	switch item.row {
	case .Play:           return game_menu.pick_disc ? .Disc : .Play
	case .Install:        return .Install
	case .Cancel_Install: return .Cancel
	case .Device:         return .Device
	case .Browse:         return .Folder
	case .Mods:           return .Mods
	case .Content:        return .Install
	case .Settings:       return .Settings
	case .Plugin:         return .Plugin
	case .Delete:         return .Delete
	case .Rescan:         return .Restart
	case .Close:          return .Close
	}
	return .None
}

game_menu_sub :: proc(g: ^Game) -> string {
	if game_menu.pick_disc do return fmt.tprintf("%d discs  ·  choose the one to start", len(g.discs) + 1)
	if install_is(g) do return install.kind == .Device ? fmt.tprintf("Copying to %c:…", install.letter) : "Installing to your library…"
	if game_menu.del_armed do return "Can't be undone. Saves in its folder go too"
	kind, can, why := install_kind(g)
	switch {
	case !g.from_drive:
		return g.platform != .None ? fmt.tprintf("%s  ·  in your library", RETRO_PLATFORM_NAME[g.platform]) : "In your library"
	case !can && why != "": return why
	case game_menu.installed: return "Already in your library  ·  reinstall to refresh it"
	case kind == .Folder && g.platform == .None: return "Install copies it to GAMES"
	case:
		return fmt.tprintf("Install copies it to GAMES  ·  %s", RETRO_PLATFORM_NAME[g.platform])
	}
}

// Start of handle_app_input: a game chosen from the menu (clicks arrive while drawing, and a
// game runs its own frame loop). true = this frame's input was used.
game_menu_update :: proc() -> bool {
	if !game_menu.play do return false
	game_menu.play = false
	g := game_menu_game()
	if g == nil do return true
	if game_menu.disc < 0 && len(g.discs) > 0 {
		for &list_g, i in (game_menu.screen == .Main ? app.drive_games[:] : app.library_games[:]) {
			if &list_g == g do disc_pick_open(game_menu.screen, i)
		}
		return true
	}
	if d := game_disc(g, max(game_menu.disc, 0)); d != nil do play_game(d)
	return true
}

game_menu_close :: proc() {
	game_menu.open = false
	sfx_back()
}

game_menu_input :: proc() {
	g := game_menu_game()
	if g == nil {
		game_menu.open = false // its drive went away
		return
	}
	rows := game_menu_rows(g)
	game_menu.sel = clamp(game_menu.sel, 0, len(rows) - 1)
	if nav_list(&game_menu.sel, len(rows)) {
		game_menu.armed = false
		game_menu.del_armed = false
	}
	if input.cancel || input.action || input.power {
		game_menu_close()
		return
	}
	if input.confirm do game_menu_choose(g, rows[game_menu.sel])
}

game_menu_choose :: proc(g: ^Game, item: Game_Menu_Item) {
	switch item.row {
	case .Play:
		game_menu.open = false
		game_menu.play = true
		game_menu.disc = game_menu.pick_disc ? item.action : -1
	case .Install:
		if install.running {
			set_status("Already installing %s  ·  one install at a time", install.title)
			sfx_back()
			return
		}
		if _, can, why := install_kind(g); !can {
			set_status("%s", why)
			sfx_back()
			return
		}
		if game_menu.installed && !confirm_twice(&game_menu.armed) do return
		if ok, err := install_start(g); !ok {
			set_status("%s", err)
			sfx_back()
			return
		}
		set_status("Installing %s…", g.title)
		game_menu.open = false
		sfx_click()
	case .Cancel_Install:
		install_cancel()
		set_status("Cancelling the install of %s…", install.title)
		game_menu_close()
	case .Device:
		game_menu.open = false
		device_menu_open(g)
	case .Browse:
		game_menu.open = false
		explorer_open(g)
	case .Mods:
		game_menu.open = false
		mods_menu_open(g)
	case .Content:
		game_menu.open = false
		mods_menu_open(g, tab = MODS_TAB_CONTENT)
	case .Settings:
		game_menu.open = false
		emu_open_game(g)
	case .Plugin:
		game_menu.open = false
		sfx_click()
		if msg := plugins_game_action_run(item.action); msg != "" do set_status("%s", msg)
	case .Rescan:
		game_menu.open = false
		rescan_all(drives_async = true)
		set_status("Rescanned drives, library, movies and apps")
		sfx_click()
	case .Delete:
		if !confirm_twice(&game_menu.del_armed) do return
		title := fmt.tprint(g.title)
		if ok, err := game_delete(g); !ok {
			set_status("%s", err)
			sfx_back()
			return
		}
		set_status("Deleted %s", title)
		game_menu_close()
	case .Close: game_menu_close()
	}
}

// path is strictly inside dir (case-insensitive, either slash).
path_inside :: proc(path, dir: string) -> bool {
	if dir == "" || len(path) <= len(dir) + 1 do return false
	if !eq_fold(path[:len(dir)], dir) do return false
	c := path[len(dir)]
	return c == '\\' || c == '/'
}

// Only library games living under GAMES or games_roms can be deleted.
game_deletable :: proc(g: ^Game) -> bool {
	if g.from_drive || g.root == "" do return false
	return path_inside(g.root, app.games_dir) || path_inside(g.root, app.roms_dir)
}

// Removes a library game (its folder, or the loose ROM file) and rescans GAMES.
game_delete :: proc(g: ^Game) -> (bool, string) {
	if !game_deletable(g) do return false, "This game can't be deleted"
	if install.running do return false, "Wait for the current install to finish"
	// a multi-disc card (group_discs) takes all of its discs with it
	roots := make([dynamic]string, context.temp_allocator)
	append(&roots, strings.clone(g.root, context.temp_allocator))
	for &d in g.discs do if game_deletable(&d) do append(&roots, strings.clone(d.root, context.temp_allocator))
	if g.platform == .PS4 { // with the update folder beside it; the player's own mods stay
		for s in ps4_overlays_of(roots[0]) do if s != "-mods" do append(&roots, fmt.tprintf("%s%s", strings.trim_right(roots[0], "\\/"), s))
	}
	failed := false
	for root in roots {
		err: os.Error
		if os.is_dir(root) {
			err = os.remove_all(root)
		} else {
			err = os.remove(root)
		}
		if err != nil do failed = true
	}
	rescan_library()
	if failed do return false, "Couldn't delete every file (is it in use?)"
	return true, ""
}

draw_game_menu :: proc(w, h: f32) {
	if !modal_fade(&game_menu.t, game_menu.open) do return
	g := game_menu_game()
	if g == nil {
		game_menu.open = false
		return
	}
	rows := game_menu_rows(g)
	labels := make([]string, len(rows), context.temp_allocator)
	icons := make([]Menu_Icon, len(rows), context.temp_allocator)
	for r, i in rows {
		labels[i] = game_menu_label(g, r)
		icons[i] = game_menu_icon(r)
	}
	if clicked := draw_modal_menu(game_menu.title, game_menu_sub(g), labels, game_menu.sel, game_menu.t, w, h, game_menu.open, icons = icons); clicked >= 0 {
		if clicked != game_menu.sel {
			game_menu.armed = false
			game_menu.del_armed = false
		}
		game_menu.sel = clicked
		game_menu_choose(g, rows[clicked])
	}
}

// ---------------------------------------------------------------------------
// Install to Device (a library game's actions menu): copies it to the root of a USB stick, SD
// card or other drive as a _Saber game folder, so it shows on Home wherever that drive goes.
//
//   _Saber game folder   <drive>:\<folder>\   (same files as the library copy, minus records.ini)
//   loose ROM / image    <drive>:\<Title>\<rom> (+ the files a .cue / .gdi lists) + _Saber/saber.ini
//
// The menu picks the drive, whether box art goes along, and which picture: the current cover
// (the game's own or a plugin's), the picture beside a ROM, or any other image in the game's
// folder / _Saber folder. The chosen one becomes _Saber/box.<ext> (box= in saber.ini).
// Runs as the install job (one at a time, same progress card), into <folder>.part when new.

FAT_MAX_FILE :: 4 * 1024 * 1024 * 1024 - 1

Device_Target :: struct {
	letter: u8,
	label:  string, // heap
	free:   i64,
	fat:    bool,   // FAT / FAT32: no file of 4 GB or more
}

Device_Art :: struct {
	path:  string, // heap
	label: string, // heap
}

Device_Row :: enum {
	Device,
	Box_Art,
	Cover,
	Install,
	Cancel,
}

DEVICE_ROW_ICONS := [Device_Row]Menu_Icon {
	.Device  = .Device,
	.Box_Art = .Image,
	.Cover   = .Image,
	.Install = .Install,
	.Cancel  = .Close,
}

DEVICE_HINTS := []Hint{{"LEFT / RIGHT", "Change"}, {"A", "Select"}, {"B", "Back"}}

DEVICE_ROW_H :: 58
DEVICE_PREVIEW_PX :: 512

device_menu: struct {
	open:        bool,
	t:           f32,
	sel:         int,
	armed:       bool, // "Replace on F:" pressed once
	vault:       bool, // the game is one of vault.games, opened over the Game Vault channel
	screen:      Screen,
	root_buf:    [512]u8,
	root:        string,
	title_buf:   [128]u8,
	title:       string,
	size:        i64, // bytes the copy needs
	mask:        u32, // drive mask the list was made from
	targets:     [dynamic]Device_Target,
	target:      int,
	art:         [dynamic]Device_Art,
	art_sel:     int,
	with_art:    bool,
	preview:     rl.Texture2D,
	has_preview: bool,
	preview_of:  int, // art index in `preview` (-1 = none)
}

// Library games with files Saber owns (GAMES / games_roms) can go to a device.
device_can :: proc(g: ^Game) -> bool {
	return game_deletable(g) && g.bios_dir == "" && (g.saber_dir != "" || g.rom_path != "")
}

// "F:\<folder>" for g (temp).
device_dest :: proc(g: ^Game, letter: u8) -> string {
	name := g.saber_dir != "" ? filepath.base(strings.trim_right(g.root, "\\/")) : g.title
	return fmt.tprintf("%c:\\%s", letter, install_name(name))
}

// A loose ROM's files, relative to its folder (temp): the ROM, then what a .cue / .gdi lists, or a
// Switch or PS4 game's updates / DLC (switch_addons_of, ps4_addons_of), or an Xbox 360 package's data, so they go along to the
// library / a device.
// cached = false on the install worker (no shared cache there).
device_rom_files :: proc(rom: string, platform: Retro_Platform, serial: string, cached := true) -> []string {
	names := make([dynamic]string, context.temp_allocator)
	append(&names, filepath.base(rom))
	for n in consoles.disc_image_files(rom) do if !filepath.is_abs(n) && !strings.contains(n, "..") do append(&names, n)
	if platform == .SWITCH do for a in switch_addons_of(rom, serial, cached) do append(&names, a.rel)
	if platform == .PS4 do for n in ps4_addons_of(rom, serial, cached) do append(&names, n)
	if platform == .X360 { // a Games on Demand package's <hash>.data folder
		data := fmt.tprintf("%s.data", filepath.base(rom))
		fis, _ := list_dir(tjoin({filepath.dir(rom), data}))
		for fi in fis do if fi.type == .Regular do append(&names, tjoin({data, fi.name}))
	}
	return names[:]
}

device_game_size :: proc(g: ^Game) -> i64 {
	if g.saber_dir != "" || g.loose_pc || os.is_dir(g.rom_path) do return install_tree_size(g.root, true, device = true)
	total: i64
	dir := filepath.dir(g.rom_path)
	for n in device_rom_files(g.rom_path, g.platform, g.disc_serial) {
		if fi, e := os.stat(tjoin({dir, n}), context.temp_allocator); e == nil do total += fi.size
	}
	return total
}

device_menu_game :: proc() -> ^Game {
	if device_menu.vault do return vault_find(device_menu.root)
	list := device_menu.screen == .Main ? app.drive_games[:] : app.library_games[:]
	for &g in list do if g.root == device_menu.root do return &g
	return nil
}

device_targets_clear :: proc() {
	for t in device_menu.targets do delete(t.label)
	clear(&device_menu.targets)
}

// Writable drives present now (no optical drives, no ignored or system drive, no empty card slot).
device_menu_list :: proc() {
	keep: u8 = 0
	if device_menu.target < len(device_menu.targets) do keep = device_menu.targets[device_menu.target].letter
	device_targets_clear()
	device_menu.target = 0
	mask := platforms.current_drive_mask()
	device_menu.mask = mask
	for i in 0 ..< u32(26) {
		letter := rune('A' + i)
		if mask & (1 << i) == 0 || !is_insertable_drive(letter) || platforms.drive_type(letter) == DRIVE_CDROM do continue
		free, ok := platforms.disk_free_bytes(platforms.drive_root(letter))
		if !ok do continue
		fs := platforms.volume_fs_name(u8(letter))
		if u8(letter) == keep do device_menu.target = len(device_menu.targets)
		append(&device_menu.targets, Device_Target{u8(letter), strings.clone(platforms.volume_label(letter)), free, eq_fold(fs, "FAT") || eq_fold(fs, "FAT32")})
	}
}

device_art_clear :: proc() {
	for a in device_menu.art {
		delete(a.path)
		delete(a.label)
	}
	clear(&device_menu.art)
}

device_art_add :: proc(path, label: string) {
	if path == "" || !os.is_file(path) do return
	for a in device_menu.art do if eq_fold(a.path, path) do return
	append(&device_menu.art, Device_Art{strings.clone(path), strings.clone(label)})
}

// The picture the Game Vault shows for its game: the first choice in the open menu.
device_art_offer :: proc(path: string) {
	if path == "" || !os.is_file(path) do return
	at := -1
	for a, i in device_menu.art do if eq_fold(a.path, path) do at = i
	if at < 0 {
		inject_at(&device_menu.art, 0, Device_Art{strings.clone(path), strings.clone("Cover from the vault")})
		at = 0
	}
	device_menu.art_sel, device_menu.with_art = at, true
	device_preview_unload() // the list moved
	device_preview_update()
}

// Box art choices, the card's current cover first.
device_art_collect :: proc(g: ^Game) {
	device_art_clear()
	if g.box_file != "" {
		own := g.saber_dir != "" && path_inside(g.box_file, g.saber_dir)
		device_art_add(g.box_file, own || g.custom_box ? "Current cover" : "Current cover (downloaded)")
	}
	device_art_add(rom_side_cover(g.rom_path), "Picture beside the ROM")
	// the game's cover collection (covers.odin, filled by the Cover Browser channel)
	if dir := game_covers_dir(g); dir != "" {
		fis, _ := list_dir(dir)
		for fi in fis {
			if fi.type != .Regular || !has_ext(fi.name, ".png", ".jpg", ".jpeg", ".bmp") do continue
			device_art_add(fi.fullpath, filepath.stem(fi.name))
		}
	}
	dirs := [2]string{g.saber_dir, g.saber_dir != "" ? g.root : ""}
	for dir in dirs {
		if dir == "" do continue
		fis, _ := list_dir(dir)
		for fi in fis {
			if fi.type != .Regular || !has_ext(fi.name, ".png", ".jpg", ".jpeg", ".bmp") do continue
			if g.logo_file != "" && eq_fold(fi.fullpath, g.logo_file) do continue
			device_art_add(fi.fullpath, fi.name)
		}
	}
}

device_preview_unload :: proc() {
	unload_tex(&device_menu.preview, &device_menu.has_preview)
	device_menu.preview_of = -1
}

// Outside the draw pass: loads the focused cover's preview.
device_preview_update :: proc() {
	want := device_menu.with_art && device_menu.art_sel < len(device_menu.art) ? device_menu.art_sel : -1
	if want == device_menu.preview_of do return
	device_preview_unload()
	if want < 0 do return
	device_menu.preview, device_menu.has_preview = load_texture_smooth(device_menu.art[want].path, DEVICE_PREVIEW_PX)
	device_menu.preview_of = want
}

device_menu_open :: proc(g: ^Game, from_vault := false) {
	device_preview_unload()
	device_menu.vault = from_vault
	device_menu.screen = game_menu.screen
	device_menu.root = fmt.bprint(device_menu.root_buf[:], g.root)
	device_menu.title = fmt.bprint(device_menu.title_buf[:], g.title)
	device_menu.size = device_game_size(g)
	device_menu.target = 0
	device_menu_list()
	device_art_collect(g)
	device_menu.art_sel = 0
	device_menu.with_art = len(device_menu.art) > 0
	device_menu.sel = 0
	device_menu.armed = false
	device_menu.open = true
	device_preview_update()
	sfx_click()
}

// back: return to the game's actions menu.
device_menu_close :: proc(back: bool) {
	device_menu.open = false
	sfx_back()
	if !back || device_menu.vault || game_menu_game() == nil do return
	game_menu.armed, game_menu.del_armed = false, false
	game_menu.open = true
}

device_menu_rows :: proc() -> []Device_Row {
	rows := make([dynamic]Device_Row, context.temp_allocator)
	append(&rows, Device_Row.Device, Device_Row.Box_Art)
	if device_menu.with_art && len(device_menu.art) > 0 do append(&rows, Device_Row.Cover)
	append(&rows, Device_Row.Install, Device_Row.Cancel)
	return rows[:]
}

device_target :: proc() -> ^Device_Target {
	if device_menu.target < len(device_menu.targets) do return &device_menu.targets[device_menu.target]
	return nil
}

device_menu_input :: proc() {
	g := device_menu_game()
	if g == nil {
		device_menu.open = false // the library was rescanned without it
		return
	}
	if platforms.current_drive_mask() != device_menu.mask {
		device_menu_list()
		device_menu.armed = false
	}
	rows := device_menu_rows()
	device_menu.sel = clamp(device_menu.sel, 0, len(rows) - 1)
	if nav_list(&device_menu.sel, len(rows)) do device_menu.armed = false
	if input.cancel || input.action || input.power {
		device_menu_close(!input.power)
		return
	}
	row := rows[device_menu.sel]
	switch {
	case input.left || input.right: device_menu_step(row, input.left ? -1 : 1)
	case input.confirm: device_menu_choose(g, row)
	}
	device_preview_update()
}

// Left / Right on a value row.
device_menu_step :: proc(row: Device_Row, d: int) {
	#partial switch row {
	case .Device:
		if len(device_menu.targets) < 2 do return
		device_menu.target = cycle(device_menu.target, d, len(device_menu.targets))
		device_menu.armed = false
	case .Box_Art:
		if len(device_menu.art) == 0 do return
		device_menu.with_art = !device_menu.with_art
	case .Cover:
		if len(device_menu.art) < 2 do return
		device_menu.art_sel = cycle(device_menu.art_sel, d, len(device_menu.art))
	case: return
	}
	sfx_click()
}

device_menu_choose :: proc(g: ^Game, row: Device_Row) {
	switch row {
	case .Device, .Box_Art, .Cover: device_menu_step(row, 1)
	case .Install: device_install(g)
	case .Cancel: device_menu_close(true)
	}
}

device_install :: proc(g: ^Game) {
	t := device_target()
	why := ""
	switch {
	case install.running: why = fmt.tprintf("Already installing %s  ·  one install at a time", install.title)
	case t == nil: why = "Plug in a USB stick, SD card or drive first"
	case !os.exists(platforms.drive_root(rune(t.letter))): why = "That device is gone"
	}
	if why != "" {
		set_status("%s", why)
		sfx_back()
		return
	}
	dest := device_dest(g, t.letter)
	if root := strings.trim_right(win_abs(g.root), "\\"); eq_fold(dest, root) || path_inside(dest, root) || path_inside(root, dest) {
		set_status("%s is already on %c:", g.title, t.letter)
		sfx_back()
		return
	}
	if os.exists(dest) && !confirm_twice(&device_menu.armed) do return
	install_free()
	install.kind = .Device
	install.ini = strings.clone(vault_ini(g))
	install.letter = t.letter
	install.platform = g.platform
	install.game_root = strings.clone(g.root)
	install.title = strings.clone(g.title)
	install.serial = strings.clone(g.disc_serial)
	install.mod_name = strings.clone(g.mod_name)
	install.src_folder = g.saber_dir != "" || g.loose_pc || os.is_dir(g.rom_path) // a PS Vita dump folder: copied as is
	install.src = strings.clone(install.src_folder ? g.root : g.rom_path)
	install.strip_art = !device_menu.with_art
	if device_menu.with_art && device_menu.art_sel < len(device_menu.art) do install.box = strings.clone(device_menu.art[device_menu.art_sel].path)
	install.box_wait = install.box == "" && device_menu.vault && vault_art_coming(g.root)
	if install.box_wait do install.strip_art = false
	install.fat = t.fat
	install.dest = strings.clone(dest)
	install.ejected = false
	install.started = rl.GetTime()
	install.ended_at = 0
	sync.atomic_store(&install.done_bytes, 0)
	sync.atomic_store(&install.total_bytes, 0)
	sync.atomic_store(&install.cancel, false)
	sync.atomic_store(&install.done, false)
	install.running = true
	install.worker = thread.create_and_start_with_data(&install, install_worker)
	set_status("Copying %s to %c:…", g.title, t.letter)
	device_menu.open = false
	sfx_click()
}

// Worker: the copy, then the copy's saber.ini (new for a loose ROM; box= set or dropped).
install_device :: proc(j: ^Install_Job) -> string {
	root := fmt.tprintf("%c:\\", j.letter)
	if !os.exists(root) do return "The device is gone"
	names: []string // loose ROM: its files, relative to src_dir
	src_dir := ""
	total, largest: i64
	if j.src_folder {
		total = install_tree_size(j.src, true, largest = &largest, device = true)
	} else {
		src_dir = filepath.dir(j.src)
		names = device_rom_files(j.src, j.platform, j.serial, cached = false)
		for n in names {
			fi, e := os.stat(tjoin({src_dir, n}), context.temp_allocator)
			if e != nil do return fmt.tprintf("Missing %s", n)
			total += fi.size
			largest = max(largest, fi.size)
		}
	}
	if j.box != "" {
		if fi, e := os.stat(j.box, context.temp_allocator); e == nil do total += fi.size
	}
	sync.atomic_store(&j.total_bytes, total)
	if j.fat && largest > FAT_MAX_FILE {
		return fmt.tprintf("%c: is FAT32, which can't hold files over 4 GB (format it as exFAT or NTFS)", j.letter)
	}
	if e := install_check_space(root, total); e != "" do return e

	// a copy already there is copied over (files only on the device stay); a new one goes
	// through <folder>.part
	replace := os.exists(j.dest)
	out := replace ? j.dest : strings.concatenate({j.dest, INSTALL_PART}, context.temp_allocator)
	if !replace do os.remove_all(out)
	success := false
	defer if !success && !replace do os.remove_all(out)
	if j.src_folder {
		if e := install_copy_tree(j, j.src, out, true); e != "" do return e
	} else {
		if os.make_directory_all(out) != nil do return "Couldn't create the game folder on the device"
		for n in names {
			dst := tjoin({out, n})
			os.make_directory_all(filepath.dir(dst))
			if e := install_copy_file(j, tjoin({src_dir, n}), dst); e != "" do return e
		}
	}
	if e := install_device_ini(j, out, len(names) > 0 ? names[0] : ""); e != "" do return e
	if !replace && os.rename(out, j.dest) != nil do return "Couldn't finish the copy"
	success = true
	return ""
}

install_device_ini :: proc(j: ^Install_Job, dir, rom: string) -> string {
	install_box_ready(j)
	saber := tjoin({dir, "_Saber"})
	ini_path := tjoin({saber, "saber.ini"})
	text: string
	if e := install_new_ini(j, dir); e != "" do return e
	if old, e := os.read_entire_file(ini_path, context.temp_allocator); e == nil {
		text = string(old)
	} else if rom != "" {
		if os.make_directory_all(saber) != nil do return "Couldn't create the game's _Saber folder"
		text = fmt.tprintf("[game]\ntitle=%s\ntags=%s\nplatform=%s\nrom=%s\n", j.title, RETRO_PLATFORM_NAME[j.platform], RETRO_PLATFORM_DIR[j.platform], rom)
		if j.serial != "" do text = ini_set(text, "serial", j.serial)
		if j.mod_name != "" do text = ini_set(text, "mod", j.mod_name)
	} else {
		// a _Saber game always has one; a console game kept as a folder has its picture beside it
		if j.box != "" {
			base := j.dest[:len(j.dest) - len(filepath.ext(j.dest))]
			return install_copy_file(j, j.box, strings.concatenate({base, ascii_lower(filepath.ext(j.box), context.temp_allocator)}, context.temp_allocator))
		}
		return ""
	}
	old_box, _ := ini_get(text, "box")
	if old_box == "" do old_box = "box.png"
	switch {
	case j.box != "":
		ext := ascii_lower(filepath.ext(j.box), context.temp_allocator)
		name := fmt.tprintf("box%s", ext != "" ? ext : ".png")
		if e := install_copy_file(j, j.box, tjoin({saber, name})); e != "" do return e
		text = ini_set(text, "box", name)
	case j.strip_art:
		// without box art: the copy loses its cover file (only one inside _Saber) and box=
		if !strings.contains(old_box, "..") && !filepath.is_abs(old_box) do os.remove(tjoin({saber, old_box}))
		text = ini_set(text, "box", "")
	}
	if os.write_entire_file(ini_path, text) != nil do return "Couldn't write the game's saber.ini"
	return ""
}

draw_device_menu :: proc(w, h: f32) {
	if !modal_fade(&device_menu.t, device_menu.open) {
		if device_menu.has_preview do device_preview_unload()
		return
	}
	g := device_menu_game()
	if g == nil {
		device_menu.open = false
		return
	}
	t := device_menu.t
	rows := device_menu_rows()
	r := modal_panel({0, 0, w, h}, min(w - PAD * 2, 640), 104 + f32(len(rows)) * (DEVICE_ROW_H + 8) + 20, t)
	if t < 0.5 do return
	draw_t_fit(fmt.tprintf("Install to Device  ·  %s", device_menu.title), r.x + 28, r.y + 26, r.width - 56, 26, COL_TEXT, true)
	draw_t_fit(device_menu_sub(g), r.x + 28, r.y + 62, r.width - 56, 15, COL_MUTED, false)
	inside := false
	for row, i in rows {
		rr := rl.Rectangle{r.x + 24, r.y + 104 + f32(i) * (DEVICE_ROW_H + 8), r.width - 48, DEVICE_ROW_H}
		hovered := device_menu.open && mouse_over(rr, true)
		if hovered {
			inside = true
			if i != device_menu.sel do device_menu.armed = false
			device_menu.sel = i
		}
		focused := i == device_menu.sel
		if row == .Install || row == .Cancel {
			if ui_button(fmt.tprintf("devmenu-%d", i), rr, device_menu_label(row), focused, true, DEVICE_ROW_ICONS[row]) do device_menu_choose(g, row)
			continue
		}
		if hovered do hover_enter(fmt.tprintf("devmenu-%d", i))
		draw_panel(rr, focused)
		cy := rr.y + rr.height * 0.5
		draw_menu_icon(DEVICE_ROW_ICONS[row], {rr.x + 22 + MENU_ICON_R, cy}, MENU_ICON_R, focused ? COL_ACCENT : COL_MUTED)
		lx := rr.x + 22 + MENU_ICON_R * 2 + 14
		draw_t(device_menu_label(row), lx, cy - 10, 20, focused ? COL_TEXT : COL_MUTED)
		// value, right-aligned between < >
		value, can_step := device_menu_value(row)
		vx := lx + 130
		vw := rr.x + rr.width - 44 - vx
		tw := min(measure_t(value, 18), vw)
		draw_t_fit(value, rr.x + rr.width - 44 - tw, cy - 9, vw, 18, focused ? COL_TEXT : COL_MUTED, focused)
		if can_step {
			ac := focused ? COL_ACCENT : COL_FAINT
			ax := rr.x + rr.width - 26
			icon_tri({ax - 5, cy - 7}, {ax - 5, cy + 7}, {ax + 3, cy}, ac)
			bx := rr.x + rr.width - 52 - tw
			icon_tri({bx + 5, cy - 7}, {bx + 5, cy + 7}, {bx - 3, cy}, ac)
		}
		if hovered && rl.IsMouseButtonPressed(.LEFT) {
			// the left arrow steps back, anywhere else forward
			mx := rl.GetMousePosition().x
			device_menu_step(row, can_step && mx < rr.x + rr.width - 44 - tw && mx > rr.x + rr.width - 44 - tw - 30 ? -1 : 1)
		}
	}
	if device_menu.open && !inside && clicked_outside(r) do device_menu_close(true)

	// the chosen cover, beside the panel
	if device_menu.with_art && device_menu.has_preview {
		room := (w - r.width) * 0.5 - 48
		pw := min(room, 280)
		if pw >= 120 {
			pr := rl.Rectangle{r.x + r.width + 20, r.y, pw, min(r.height, pw * 1.45)}
			draw_panel(pr, false, with_alpha(COL_PANEL_SOLID, u8(244 * t)))
			draw_t("Box art", pr.x + 14, pr.y + 12, 16, COL_MUTED)
			draw_texture_contain(device_menu.preview, {pr.x + 14, pr.y + 40, pr.width - 28, pr.height - 54})
		}
	}
}

device_menu_label :: proc(row: Device_Row) -> string {
	switch row {
	case .Device:  return "Device"
	case .Box_Art: return "Box art"
	case .Cover:   return "Picture"
	case .Install:
		t := device_target()
		if t == nil do return "Install"
		if device_menu.armed do return fmt.tprintf("Press Again to Replace on %c:", t.letter)
		g := device_menu_game()
		if g != nil && os.exists(device_dest(g, t.letter)) do return fmt.tprintf("Replace on %c:", t.letter)
		return fmt.tprintf("Install to %c:", t.letter)
	case .Cancel:  return "Cancel"
	}
	return ""
}

// A value row's text, and whether Left / Right change it.
device_menu_value :: proc(row: Device_Row) -> (string, bool) {
	#partial switch row {
	case .Device:
		t := device_target()
		if t == nil do return "None found", false
		v := fmt.tprintf("%c:  %s  ·  %s free", t.letter, t.label, fmt_bytes(t.free))
		if t.fat do v = fmt.tprintf("%s  ·  FAT32", v)
		return v, len(device_menu.targets) > 1
	case .Box_Art:
		if len(device_menu.art) == 0 do return device_menu.vault && vault_art_coming(device_menu.root) ? "Getting the cover..." : "None found", false
		return device_menu.with_art ? "Include" : "Don't include", true
	case .Cover:
		if device_menu.art_sel >= len(device_menu.art) do return "", false
		a := device_menu.art[device_menu.art_sel]
		if len(device_menu.art) == 1 do return a.label, false
		return fmt.tprintf("%s  (%d / %d)", a.label, device_menu.art_sel + 1, len(device_menu.art)), true
	}
	return "", false
}

device_menu_sub :: proc(g: ^Game) -> string {
	t := device_target()
	size := fmt_bytes(device_menu.size)
	switch {
	case install.running: return fmt.tprintf("Wait for %s to finish installing", install.title)
	case t == nil: return "Plug in a USB stick, SD card or drive to copy the game to"
	case device_menu.size + INSTALL_SPARE > t.free: return fmt.tprintf("Not enough space on %c:  ·  needs %s, %s free", t.letter, size, fmt_bytes(t.free))
	case os.exists(device_dest(g, t.letter)): return fmt.tprintf("%s  ·  already on %c:, replacing copies over it", size, t.letter)
	}
	return fmt.tprintf("%s  ·  copies to %s", size, device_dest(g, t.letter))
}

// ---------------------------------------------------------------------------
// Progress card: bottom-right, above the drive card when both show

draw_install_card :: proc(w, h: f32) {
	now := rl.GetTime()
	show := install.running || (install.ended_at > 0 && now - install.ended_at < INSTALL_CARD_SEC)
	if !modal_fade(&install.card_t, show, 14) do return
	t := install.card_t
	r := toast_card(w, h, 440, 104, t, !install.running && !install.ended_ok)
	if t < 0.5 do return

	icon := rl.Vector2{r.x + 52, r.y + r.height * 0.5}
	time := f32(now)
	disc := install.kind == .Disc || install.kind == .Dc
	if disc {
		draw_spinning_disc(icon, 30, install.running ? time : 0)
	} else {
		draw_usb_stick(icon, 30, install.running ? time : 0)
	}
	tx := r.x + 100
	tw := r.width - (tx - r.x) - 22
	if !install.running {
		device := install.kind == .Device
		draw_t(install.ended_ok ? (device ? "Copied" : "Installed") : (device ? "Copy Stopped" : "Install Stopped"), tx, r.y + 24, 21, COL_TEXT)
		draw_t_fit(install.ended_msg, tx, r.y + 56, tw, 15, COL_MUTED, false)
		return
	}
	done := sync.atomic_load(&install.done_bytes)
	total := sync.atomic_load(&install.total_bytes)
	head := install.kind == .Device ? fmt.tprintf("Copying %s to %c:", install.title, install.letter) : fmt.tprintf("Installing %s", install.title)
	draw_t_fit(head, tx, r.y + 18, tw, 19, COL_TEXT, false)
	elapsed := now - install.started
	line, frac := progress_line(done, total, elapsed > 2 && total > done ? f64(done) / max(elapsed, 0.001) : 0, "Preparing…")
	if sync.atomic_load(&install.cancel) do line = "Cancelling…"
	draw_t_fit(line, tx, r.y + 46, tw, 14, COL_MUTED, false)
	draw_progress_bar({tx, r.y + r.height - 28, tw, 8}, frac)
}

// ======== bios ========

// BIOS and core installer: a drive with a "_Saber_" folder at its root (not the "_Saber" of a game
// folder) holding BIOS files in "_Saber_/bios" or libretro cores in "_Saber_/cores" gets an "Install
// BIOS" / "Install Cores" card on Home. Playing it opens a menu of the consoles whose BIOS files were
// found there, and the cores; picking one copies its files to where the libretro cores look
// (APP/libretro/system/...) or to APP/libretro/cores.
// Saber ships no BIOS: these are the user's own dumps, matched by file name (any case,
// any subfolder of "bios").

DEVICE_DIR :: "_Saber_"
DEVICE_BIOS_DIR :: "bios"
DEVICE_CORES_DIR :: "cores"

Bios_Known :: struct {
	name:     string,         // canonical file name, as the cores expect it
	platform: Retro_Platform,
	dest:     string,         // folder under APP/libretro/system ("" = system itself)
}

// File names the cores in RETRO_CORES load (swanstation / mednafen, flycast, mGBA / gambatte /
// SameBoy, melonDS, RPCS3, Genesis Plus GX, Mesen, Snes9x, mednafen PCE). PS2 BIOSes have no fixed
// name: see bios_is_ps2.
BIOS_KNOWN := [?]Bios_Known {
	{"scph5500.bin", .PS1, ""}, {"scph5501.bin", .PS1, ""}, {"scph5502.bin", .PS1, ""},
	{"scph1000.bin", .PS1, ""}, {"scph1001.bin", .PS1, ""}, {"scph3000.bin", .PS1, ""},
	{"scph3500.bin", .PS1, ""}, {"scph7000.bin", .PS1, ""}, {"scph7001.bin", .PS1, ""},
	{"scph7003.bin", .PS1, ""}, {"scph7502.bin", .PS1, ""}, {"scph101.bin", .PS1, ""},
	{"psxonpsp660.bin", .PS1, ""}, {"ps1_rom.bin", .PS1, ""},
	{"dc_boot.bin", .DC, "dc"}, {"dc_flash.bin", .DC, "dc"},
	{"gba_bios.bin", .GBA, ""},
	{"gb_bios.bin", .GB, ""}, {"dmg_boot.bin", .GB, ""}, {"sgb_bios.bin", .GB, ""}, {"sgb_boot.bin", .GB, ""},
	{"gbc_bios.bin", .GBC, ""}, {"cgb_boot.bin", .GBC, ""},
	{"bios7.bin", .NDS, ""}, {"bios9.bin", .NDS, ""}, {"firmware.bin", .NDS, ""},
	{"dsi_bios7.bin", .NDS, ""}, {"dsi_bios9.bin", .NDS, ""}, {"dsi_firmware.bin", .NDS, ""}, {"dsi_nand.bin", .NDS, ""},
	{"bios_MD.bin", .MD, ""}, {"bios_CD_U.bin", .MD, ""}, {"bios_CD_E.bin", .MD, ""}, {"bios_CD_J.bin", .MD, ""},
	{"bios_U.sms", .SMS, ""}, {"bios_E.sms", .SMS, ""}, {"bios_J.sms", .SMS, ""},
	{"bios.gg", .GG, ""},
	{"disksys.rom", .NES, ""},
	{"BS-X.bin", .SNES, ""}, {"STBIOS.bin", .SNES, ""},
	{"syscard3.pce", .PCE, ""}, {"syscard2.pce", .PCE, ""}, {"syscard1.pce", .PCE, ""}, {"gexpress.pce", .PCE, ""},
	// Switch: the console's keys, read here by the Eden core; the Eden app's app.lua hands them to the app
	{"prod.keys", .SWITCH, SWITCH_KEYS_DIR}, {"title.keys", .SWITCH, SWITCH_KEYS_DIR},
	// Xbox (the xemu core; the app's app.lua points xemu at them): MCPX boot ROM, flash BIOS, HDD image.
	// Both use the HDD in place, so it holds the player's saves: an existing one is never replaced.
	{"mcpx_1.0.bin", .XBOX, XBOX_BIOS_DIR},
	{"Complex_4627.bin", .XBOX, XBOX_BIOS_DIR}, {"Complex_4627v1.03.bin", .XBOX, XBOX_BIOS_DIR},
	{XBOX_HDD, .XBOX, XBOX_BIOS_DIR},
	// PS Vita: system firmware, firmware font package. The Vita3K core installs them (vita_prepare), and the
	// app's app.lua into the app.
	{"PSVUPDAT.PUP", .VITA, VITA_BIOS_DIR}, {"PSP2UPDAT.PUP", .VITA, VITA_BIOS_DIR},
	// PS4: what opens .pkg games (the console's own modules: bios_is_ps4_module)
	{PS4_PKG_KEYS, .PS4, PS4_DIR},
}

VITA_BIOS_DIR :: "vita"

XBOX_BIOS_DIR :: "xbox"
XBOX_HDD :: "xbox_hdd.qcow2"

// Switch firmware: the .nca files of one firmware dump (a folder of ~200), see bios_is_switch_fw.
SWITCH_KEYS_DIR :: "switch/keys"
SWITCH_FW_DIR :: "switch/firmware"

PS2_BIOS_SIZE :: 4 * 1024 * 1024
BIOS_MAX_DEPTH :: 3

Bios_File :: struct {
	src:       string,
	name:      string, // installed as
	platform:  Retro_Platform,
	dest:      string, // full destination path
	size:      i64,
	installed: bool,   // an identical file is already there
	core:      bool,   // a libretro core (platform .None)
	replaces:  bool,   // a core: another build of it is installed
}

// A PS2-family BIOS dump (retail consoles and PS2-based arcade boards like Namco System
// 246/256): 4 MiB holding the ROMDIR "RESET" entry pcsx2 itself checks for. Any name: pcsx2
// lists every valid image in system/pcsx2/bios.
PS2_ROMDIR_SCAN :: 512 * 1024

bios_is_ps2 :: proc(path, name: string, size: i64) -> bool {
	if size != PS2_BIOS_SIZE do return false
	ext := ascii_lower(filepath.ext(name), context.temp_allocator)
	if ext != ".bin" && ext != ".rom0" && ext != ".rom" && ext != "" do return false
	f, err := os.open(path)
	if err != nil do return false
	defer os.close(f)
	buf := make([]u8, PS2_ROMDIR_SCAN, context.temp_allocator)
	n, _ := os.read(f, buf)
	return strings.contains(string(buf[:max(n, 0)]), "RESET\x00\x00\x00\x00\x00")
}

// A PS3 system update (.pup, "SCEUF" header), whatever it's called.
bios_is_ps3 :: proc(path, name: string) -> bool {
	if !eq_fold(filepath.ext(name), ".pup") do return false
	f, err := os.open(path)
	if err != nil do return false
	defer os.close(f)
	head: [5]byte
	n, _ := os.read(f, head[:])
	return n == 5 && string(head[:]) == "SCEUF"
}

// A decrypted PS4 system module (libSceNgs2.sprx...): shadPS4 runs the console's own in place of some of its
// parts. PS3 and Vita modules can have the same names.
bios_is_ps4_module :: proc(path, name: string) -> bool {
	return (eq_fold(filepath.ext(name), ".sprx") || eq_fold(filepath.ext(name), ".prx")) && consoles.ps4_is_program(path)
}

// The folder `name` in `dir`, any case (temp-allocated, "" = none).
sub_folder :: proc(dir, name: string) -> string {
	fis, err := os.read_all_directory_by_path(dir, context.temp_allocator)
	if err != nil do return ""
	for fi in fis do if fi.type == .Directory && eq_fold(fi.name, name) do return fi.fullpath
	return ""
}

// Every BIOS file and core in a drive's _Saber_ folder (temp-allocated), sorted by console then
// name, the cores last.
bios_find :: proc(dir: string) -> [dynamic]Bios_File {
	out := make([dynamic]Bios_File, context.temp_allocator)
	if d := sub_folder(dir, DEVICE_BIOS_DIR); d != "" do bios_walk(&out, d, 0)
	if d := sub_folder(dir, DEVICE_CORES_DIR); d != "" do cores_walk(&out, d, 0)
	slice.sort_by(out[:], proc(a, b: Bios_File) -> bool {
		if a.core != b.core do return b.core
		if a.platform != b.platform do return a.platform < b.platform
		return a.name < b.name
	})
	return out
}

// Libretro cores: any *_libretro.dll (.so on Linux) this Saber can load, whether or not it is in RETRO_CORES.
cores_walk :: proc(out: ^[dynamic]Bios_File, dir: string, depth: int) {
	fis, err := os.read_all_directory_by_path(dir, context.temp_allocator)
	if err != nil do return
	suffix := platforms.core_file_name("_libretro.dll")
	for fi in fis {
		if fi.type == .Directory {
			if depth < BIOS_MAX_DEPTH do cores_walk(out, fi.fullpath, depth + 1)
			continue
		}
		if fi.type != .Regular || len(fi.name) <= len(suffix) || !eq_fold(fi.name[len(fi.name) - len(suffix):], suffix) do continue
		if !core_loadable(fi.fullpath) do continue
		dup := false
		for o in out do if o.core && eq_fold(o.name, fi.name) do dup = true
		if dup do continue
		append(out, Bios_File{src = fi.fullpath, name = fi.name, size = fi.size, core = true,
			dest = strings.clone(retro_dir("cores", fi.name), context.temp_allocator)})
	}
}

// Whether a core's header is a library of this system's kind, so a 32-bit or cut-off one never
// replaces a working core.
core_loadable :: proc(path: string) -> bool {
	f, err := os.open(path)
	if err != nil do return false
	defer os.close(f)
	head: [64]u8
	if n, _ := os.read_at(f, head[:], 0); n != len(head) do return false
	when ODIN_OS == .Windows {
		if head[0] != 'M' || head[1] != 'Z' do return false
		pe_at := i64(head[60]) | i64(head[61]) << 8 | i64(head[62]) << 16 | i64(head[63]) << 24
		pe: [6]u8
		if n, _ := os.read_at(f, pe[:], pe_at); n != len(pe) do return false
		return string(pe[:4]) == "PE\x00\x00" && pe[4] == 0x64 && pe[5] == 0x86 // x64
	} else when ODIN_OS == .Linux {
		return string(head[:4]) == "\x7fELF" && head[4] == 2 // 64-bit
	} else {
		return true
	}
}

// Whether two builds of a core are the same: size, then samples across the file. Builds of one core
// often have the same size, and comparing 100 MB from a USB stick would hold up the menu.
core_same :: proc(a, b: string) -> bool {
	fa, ea := os.open(a)
	if ea != nil do return false
	defer os.close(fa)
	fb, eb := os.open(b)
	if eb != nil do return false
	defer os.close(fb)
	size, _ := os.file_size(fa)
	size_b, _ := os.file_size(fb)
	if size != size_b do return false
	SAMPLES :: 16
	ba := make([]u8, 64 * 1024, context.temp_allocator)
	bb := make([]u8, 64 * 1024, context.temp_allocator)
	last := max(size - i64(len(ba)), 0)
	for i in 0 ..< i64(SAMPLES) {
		off := last * i / (SAMPLES - 1)
		na, _ := os.read_at(fa, ba, off)
		nb, _ := os.read_at(fb, bb, off)
		if na <= 0 || na != nb || string(ba[:na]) != string(bb[:nb]) do return false
	}
	return true
}

bios_walk :: proc(out: ^[dynamic]Bios_File, dir: string, depth: int) {
	fis, err := os.read_all_directory_by_path(dir, context.temp_allocator)
	if err != nil do return
	for fi in fis {
		if fi.type == .Directory {
			if depth < BIOS_MAX_DEPTH do bios_walk(out, fi.fullpath, depth + 1)
			continue
		}
		if fi.type != .Regular || fi.size <= 0 do continue
		f := Bios_File{src = fi.fullpath, size = fi.size}
		for k in BIOS_KNOWN {
			if eq_fold(fi.name, k.name) {
				f.name, f.platform = k.name, k.platform
				f.dest = retro_dir("system", k.dest, k.name) if k.dest != "" else retro_dir("system", k.name)
				break
			}
		}
		if f.platform == .None && bios_is_ps2(fi.fullpath, fi.name, fi.size) {
			f.name, f.platform = fi.name, .PS2
			f.dest = retro_dir("system", "pcsx2", "bios", fi.name)
		}
		if f.platform == .None && bios_is_ps3(fi.fullpath, fi.name) {
			// any name (PS3UPDAT493.PUP...): RPCS3 installs system/rpcs3/firmware/PS3UPDAT.PUP on first start
			f.name, f.platform = "PS3UPDAT.PUP", .PS3
			f.dest = retro_dir("system", "rpcs3", "firmware", "PS3UPDAT.PUP")
		}
		if f.platform == .None && eq_fold(filepath.ext(fi.name), ".nca") && bios_fw_folder_ok(out[:], dir) {
			// firmware: every .nca of the first folder holding any (two firmware versions never mix)
			f.name, f.platform = fi.name, .SWITCH
			f.dest = retro_dir("system", SWITCH_FW_DIR, fi.name)
		}
		if f.platform == .None && bios_is_ps4_module(fi.fullpath, fi.name) {
			f.name, f.platform = fi.name, .PS4
			f.dest = retro_dir("system", PS4_MODULES_DIR, fi.name)
		}
		if f.platform == .None do continue
		// the same file twice (say bios/ and bios/ps1/): keep the first
		dup := false
		for o in out do if o.dest == f.dest do dup = true
		if dup do continue
		f.dest = strings.clone(f.dest, context.temp_allocator)
		append(out, f)
		if f.platform == .PS2 do bios_ps2_companions(out, fis, fi.name)
	}
}

// A Switch firmware .nca in `dir` is taken unless firmware from another folder was found first.
bios_fw_folder_ok :: proc(found: []Bios_File, dir: string) -> bool {
	for o in found {
		if o.platform != .SWITCH || !eq_fold(filepath.ext(o.src), ".nca") do continue
		odir, _ := filepath.split(o.src) // no allocation: runs per file on the scan thread
		return strings.trim_right(odir, `\/`) == strings.trim_right(dir, `\/`)
	}
	return true
}

// Installing Switch firmware replaces the one there: .nca files the new set doesn't have are deleted
// first (a firmware is one consistent set of titles).
bios_fw_clear_stale :: proc() {
	keep := make(map[string]bool, context.temp_allocator)
	any_fw := false
	for f in bios_menu.files do if f.platform == .SWITCH && eq_fold(filepath.ext(f.dest), ".nca") {
		keep[ascii_lower(filepath.base(f.dest), context.temp_allocator)] = true
		any_fw = true
	}
	if !any_fw do return
	fis, _ := list_dir(retro_dir("system", SWITCH_FW_DIR))
	for fi in fis {
		if fi.type == .Regular && !keep[ascii_lower(fi.name, context.temp_allocator)] do os.remove(fi.fullpath)
	}
}

// pcsx2 reads a BIOS's NVRAM / MECHACON / ROM1-2 / EROM dumps from beside it, by the same stem.
PS2_COMPANION_EXTS := [?]string{".nvm", ".mec", ".rom1", ".rom2", ".erom"}

bios_ps2_companions :: proc(out: ^[dynamic]Bios_File, fis: []os.File_Info, bin: string) {
	stem := filepath.stem(bin)
	for fi in fis {
		if fi.type != .Regular || !eq_fold(filepath.stem(fi.name), stem) do continue
		ext := ascii_lower(filepath.ext(fi.name), context.temp_allocator)
		if !slice.contains(PS2_COMPANION_EXTS[:], ext) do continue
		append(out, Bios_File{src = fi.fullpath, name = fi.name, platform = .PS2, size = fi.size,
			dest = strings.clone(retro_dir("system", "pcsx2", "bios", fi.name), context.temp_allocator)})
	}
}

// Drive scan (worker thread): the install card for a drive whose _Saber_ folder holds BIOS files or cores.
bios_game :: proc(root, label: string) -> (Game, bool) {
	found := sub_folder(root, DEVICE_DIR)
	if found == "" do return {}, false
	files := bios_find(found)
	if len(files) == 0 do return {}, false
	dir := strings.clone(found)
	g: Game
	g.root = dir
	g.bios_dir = dir
	g.title = strings.clone(bios_title(!files[0].core, files[len(files) - 1].core)) // sorted: cores last
	g.drive_label = strings.clone(label)
	g.from_drive = true
	return g, true
}

// ---------------------------------------------------------------------------
// Menu (opened by playing the card)

bios_title :: proc(bios, cores: bool) -> string {
	if bios && cores do return "Install BIOS & Cores"
	return cores ? "Install Cores" : "Install BIOS"
}

Bios_Group :: struct {
	platform: Retro_Platform,
	core:     bool, // the libretro cores, always the last group
	files:    int,
	missing:  int,
}

Bios_Menu :: struct {
	open:      bool,
	t:         f32,
	sel:       int,
	scroll:    int, // first row shown
	root_buf:  [512]u8,
	root:      string, // the card's Game.root, looked up again like game_menu
	label_buf: [128]u8,
	label:     string,
	files:     [dynamic]Bios_File, // heap: cloned when opened
	groups:    [dynamic]Bios_Group,
	note_buf:  [160]u8,
	note:      string, // last result, shown as the subtitle
}

bios_menu: Bios_Menu

bios_menu_open :: proc(g: ^Game) {
	bios_menu.root = fmt.bprint(bios_menu.root_buf[:], g.root)
	bios_menu.label = fmt.bprint(bios_menu.label_buf[:], g.drive_label)
	bios_menu.note = ""
	bios_menu.sel = 0
	bios_menu.scroll = 0
	bios_menu_refresh()
	if len(bios_menu.files) == 0 {
		set_status("No BIOS files or cores found on %s anymore", g.drive_label)
		sfx_back()
		return
	}
	bios_menu.open = true
	sfx_click()
}

bios_menu_refresh :: proc() {
	for f in bios_menu.files {
		delete(f.src)
		delete(f.dest)
	}
	clear(&bios_menu.files)
	clear(&bios_menu.groups)
	for f in bios_find(bios_menu.root) {
		c := f
		c.src = strings.clone(f.src)
		c.dest = strings.clone(f.dest)
		c.name = filepath.base(c.dest) // f.name is temp
		// big files (PS3 firmware) only match by size here; copies are verified byte for byte
		c.installed = core_same(f.src, f.dest) if f.core else files_same(f.src, f.dest, quick = true)
		c.replaces = f.core && !c.installed && os.exists(f.dest)
		// the Xbox HDD holds the player's saves once xemu has used it: never replaced
		if c.platform == .XBOX && eq_fold(c.name, XBOX_HDD) && os.exists(c.dest) do c.installed = true
		append(&bios_menu.files, c)
		if n := len(bios_menu.groups); n == 0 || bios_menu.groups[n - 1].platform != c.platform || bios_menu.groups[n - 1].core != c.core {
			append(&bios_menu.groups, Bios_Group{platform = c.platform, core = c.core})
		}
		grp := &bios_menu.groups[len(bios_menu.groups) - 1]
		grp.files += 1
		if !c.installed do grp.missing += 1
	}
}

bios_menu_has_cores :: proc() -> bool {
	n := len(bios_menu.groups)
	return n > 0 && bios_menu.groups[n - 1].core
}

bios_menu_consoles :: proc() -> int {
	return len(bios_menu.groups) - (bios_menu_has_cores() ? 1 : 0)
}

bios_group_name :: proc(grp: Bios_Group) -> string {
	return grp.core ? "Emulator Cores" : RETRO_PLATFORM_NAME[grp.platform]
}

bios_group_style :: proc(grp: Bios_Group) -> Bios_Style {
	return grp.core ? CORES_STYLE : BIOS_STYLE[grp.platform]
}

// Rows: [Install All], one per console, the cores, Close
bios_menu_has_all :: proc() -> bool {
	return len(bios_menu.groups) > 1
}

bios_menu_rows :: proc() -> int {
	return (bios_menu_has_all() ? 1 : 0) + len(bios_menu.groups) + 1
}

Bios_Row_Kind :: enum {
	All,
	Group,
	Close,
}

bios_menu_row :: proc(row: int) -> (Bios_Row_Kind, int) {
	i := row
	if bios_menu_has_all() {
		if i == 0 do return .All, -1
		i -= 1
	}
	if i < len(bios_menu.groups) do return .Group, i
	return .Close, -1
}

bios_menu_sub :: proc() -> string {
	if bios_job_running() {
		text, _ := bios_job_progress()
		return text
	}
	if bios_menu.note != "" do return bios_menu.note
	return fmt.tprintf("From %s  ·  copied into APP\\libretro", bios_menu.label)
}

// Install job: copies run on a worker thread (the PS3 firmware is ~200 MB), each file
// written as <dest>.part, verified, then renamed. The menu polls it every frame.
Bios_Copy :: struct {
	src, dest: string,
	failed:    bool, // set by the worker, logged on the main thread
}

// What a job installs: everything, the cores, or one console's BIOS files.
Bios_Target :: struct {
	all, core: bool,
	platform:  Retro_Platform,
}

Bios_Job :: struct {
	thread:   ^thread.Thread,
	target:   Bios_Target,
	copies:   [dynamic]Bios_Copy,
	total:    i64,
	copied:   i64,  // atomic
	current:  int,  // atomic: index of the file being copied
	cancel:   bool, // atomic
	finished: bool, // atomic
	done:     int,
	failed:   int,
}

bios_job: Bios_Job

bios_job_running :: proc() -> bool {
	return bios_job.thread != nil
}

// Copies every missing file of `target`.
bios_install :: proc(target: Bios_Target) {
	if bios_job_running() do return
	bios_job = {target = target}
	for f in bios_menu.files {
		if f.installed || (!target.all && (f.core != target.core || f.platform != target.platform)) do continue
		append(&bios_job.copies, Bios_Copy{src = strings.clone(f.src), dest = strings.clone(f.dest)})
		bios_job.total += f.size
	}
	if len(bios_job.copies) == 0 {
		delete(bios_job.copies)
		bios_install_report(target, 0, 0)
		return
	}
	if target.all || target.platform == .SWITCH do bios_fw_clear_stale()
	sfx_click()
	bios_job.thread = thread.create_and_start(bios_job_run)
}

bios_job_run :: proc() {
	buf := make([]byte, 1024 * 1024)
	defer delete(buf)
	for &c, i in bios_job.copies {
		if sync.atomic_load(&bios_job.cancel) do break
		sync.atomic_store(&bios_job.current, i)
		os.make_directory_all(filepath.dir(c.dest))
		if copy_file_part(c.src, c.dest, buf, &bios_job.cancel, &bios_job.copied, verify = true) == "" {
			bios_job.done += 1
		} else {
			bios_job.failed += 1
			c.failed = !sync.atomic_load(&bios_job.cancel)
		}
		free_all(context.temp_allocator)
	}
	sync.atomic_store(&bios_job.finished, true)
}

// Main thread, every frame: finishes a completed job.
bios_job_poll :: proc() {
	if !bios_job_running() || !sync.atomic_load(&bios_job.finished) do return
	thread_end(&bios_job.thread)
	cancelled := sync.atomic_load(&bios_job.cancel)
	target, done, failed := bios_job.target, bios_job.done, bios_job.failed
	for c in bios_job.copies {
		if c.failed do plugin_logf("BIOS: couldn't copy %s to %s", c.src, c.dest)
		delete(c.src)
		delete(c.dest)
	}
	delete(bios_job.copies)
	bios_job = {}
	if target.all || target.core do emu_scan_cores() // a console may have just got its core
	if cancelled {
		bios_menu.note = fmt.bprintf(bios_menu.note_buf[:], "Install stopped")
		set_status("%s", bios_menu.note)
	} else {
		bios_install_report(target, done, failed)
	}
	if bios_menu.open || bios_menu_card_present() do bios_menu_refresh()
}

// The progress line shown as the menu subtitle while copying.
bios_job_progress :: proc() -> (text: string, frac: f32) {
	i := clamp(sync.atomic_load(&bios_job.current), 0, len(bios_job.copies) - 1)
	frac = f32(f64(sync.atomic_load(&bios_job.copied)) / f64(max(bios_job.total, 1)))
	return fmt.tprintf("Copying %s  ·  %d%%  (%d/%d)", filepath.base(bios_job.copies[i].dest), int(frac * 100), i + 1, len(bios_job.copies)), frac
}

bios_install_report :: proc(target: Bios_Target, done, failed: int) {
	what := fmt.tprintf("%s BIOS", RETRO_PLATFORM_NAME[target.platform])
	if target.core do what = "core"
	if target.all do what = !bios_menu_has_cores() ? "BIOS" : bios_menu_consoles() == 0 ? "core" : "BIOS / core"
	switch {
	case failed > 0:
		bios_menu.note = fmt.bprintf(bios_menu.note_buf[:], "Couldn't copy %d %s file(s)  ·  is APP writable?", failed, what)
		sfx_back()
	case done == 0:
		bios_menu.note = fmt.bprintf(bios_menu.note_buf[:], "%s already installed", target.core ? "Cores" : what)
		sfx_click()
	case:
		bios_menu.note = fmt.bprintf(bios_menu.note_buf[:], "Installed %d %s file%s", done, what, done == 1 ? "" : "s")
		sfx_click()
	}
	set_status("%s", bios_menu.note)
}

// Stops a running copy (drive pulled, Saber quitting) and waits for the worker.
bios_job_cancel :: proc() {
	if !bios_job_running() do return
	sync.atomic_store(&bios_job.cancel, true)
	for !sync.atomic_load(&bios_job.finished) do platforms.sleep_ms(5)
	bios_job_poll()
}

bios_menu_choose :: proc(row: int) {
	if bios_job_running() {
		kind, _ := bios_menu_row(row)
		if kind == .Close do bios_menu_close()
		return
	}
	switch kind, gi := bios_menu_row(row); kind {
	case .All: bios_install({all = true})
	case .Group: bios_install({core = bios_menu.groups[gi].core, platform = bios_menu.groups[gi].platform})
	case .Close: bios_menu_close()
	}
}

bios_menu_close :: proc() {
	bios_menu.open = false
	sfx_back()
}

bios_menu_card_present :: proc() -> bool {
	for g in app.drive_games do if g.bios_dir != "" && g.root == bios_menu.root do return true
	return false
}

bios_menu_input :: proc() {
	if !bios_menu_card_present() {
		bios_job_cancel()
		bios_menu.open = false // the drive was pulled
		return
	}
	bios_menu.sel = clamp(bios_menu.sel, 0, bios_menu_rows() - 1)
	nav_list(&bios_menu.sel, bios_menu_rows())
	if input.cancel || input.action || input.power {
		bios_menu_close()
		return
	}
	if input.confirm do bios_menu_choose(bios_menu.sel)
}

draw_bios_menu :: proc(w, h: f32) {
	if !modal_fade(&bios_menu.t, bios_menu.open) do return
	if bios_menu.open && !bios_menu_card_present() do bios_menu.open = false
	t := bios_menu.t
	interactive := bios_menu.open

	ROW_H :: 64
	GAP :: 8
	HEAD :: 112
	rows := bios_menu_rows()
	ph := max(min(h - 48, HEAD + f32(rows) * (ROW_H + GAP) + 24), min(h - 48, 420))
	r := modal_panel({0, 0, w, h}, min(f32(940), w - 48), ph, t)
	if t < 0.5 do return

	// header: chip badge, title, source, overall tally
	total, missing := 0, 0
	for grp in bios_menu.groups {
		total += grp.files
		missing += grp.missing
	}
	draw_bios_tile(BIOS_STYLE[.None], {r.x + 26, r.y + 24, 60, 60})
	draw_t_fit(bios_title(bios_menu_consoles() > 0, bios_menu_has_cores()), r.x + 102, r.y + 26, r.width - 360, 28, COL_TEXT, true)
	draw_t_fit(bios_menu_sub(), r.x + 102, r.y + 64, r.width - 360, 15, bios_menu.note != "" || bios_job_running() ? COL_ACCENT : COL_MUTED, true)
	{
		right := r.x + r.width - 30
		label := missing == 0 ? "All installed" : fmt.tprintf("%d of %d installed", total - missing, total)
		lw := measure_t(label, 17)
		draw_t_right(label, right, r.y + 42, 17, missing == 0 ? BIOS_OK : COL_MUTED)
		if bios_job_running() {
			_, frac := bios_job_progress()
			draw_bios_progress({right - 180, r.y + 70, 180, 5}, frac)
		} else if missing == 0 {
			draw_bios_check(right - lw - 18, r.y + 52, 11)
		} else {
			draw_bios_progress({right - 180, r.y + 70, 180, 5}, f32(total - missing) / f32(max(total, 1)))
		}
	}
	rl.DrawRectangle(i32(r.x + 24), i32(r.y + HEAD - 14), i32(r.width - 48), 1, COL_FAINT)

	// list (left) + details of the focused row (right, when there's room)
	wide := r.width >= 720
	list := rl.Rectangle{r.x + 24, r.y + HEAD, wide ? r.width * 0.5 - 24 : r.width - 48, r.height - HEAD - 22}
	visible := max(1, int((list.height + GAP) / (ROW_H + GAP)))
	bios_menu.sel = clamp(bios_menu.sel, 0, rows - 1)
	scroll_follow(&bios_menu.scroll, bios_menu.sel, visible, rows)

	clicked := -1
	for i in bios_menu.scroll ..< min(rows, bios_menu.scroll + visible) {
		br := rl.Rectangle{list.x, list.y + f32(i - bios_menu.scroll) * (ROW_H + GAP), list.width - (rows > visible ? 12 : 0), ROW_H}
		if interactive && list_row_mouse("bios", i, br, &bios_menu.sel) do clicked = i
		draw_bios_row(i, br, i == bios_menu.sel)
	}
	draw_scrollbar({list.x + list.width - 5, list.y, 5, f32(visible) * (ROW_H + GAP) - GAP}, f32(bios_menu.scroll), visible, rows, with_alpha(COL_ACCENT, 200))
	if wide {
		d := rl.Rectangle{list.x + list.width + 16, list.y, r.x + r.width - 24 - (list.x + list.width + 16), list.height}
		draw_bios_details(d)
	}
	if clicked >= 0 do bios_menu_choose(clicked)
}

// ---------------------------------------------------------------------------
// Menu pieces

BIOS_OK :: rl.Color{72, 196, 120, 255}

Bios_Icon :: enum {
	Chip,
	Disc,
	Handheld,      // upright, screen over the buttons
	Wide_Handheld, // landscape, buttons either side of the screen
	Dual_Screen,
	Cartridge,
	Monitor, // PC games (platform_style)
}

Bios_Style :: struct {
	icon:  Bios_Icon,
	color: rl.Color,
	tag:   string,
}

// Saber's own simple device drawings in a colour per console, not the consoles' logos:
// nothing here copies a trademark, so it ships with Saber.
BIOS_STYLE := [Retro_Platform]Bios_Style {
	.None  = {.Chip, {90, 180, 255, 255}, ""},
	.PS1   = {.Disc, {156, 168, 194, 255}, "PS1"},
	.PS2   = {.Disc, {72, 112, 224, 255}, "PS2"},
	.PSP   = {.Wide_Handheld, {136, 146, 170, 255}, "PSP"},
	.DC    = {.Disc, {242, 136, 52, 255}, "DC"},
	.GB    = {.Handheld, {150, 178, 72, 255}, "GB"},
	.GBC   = {.Handheld, {170, 96, 216, 255}, "GBC"},
	.GBA   = {.Wide_Handheld, {104, 96, 216, 255}, "GBA"},
	.NES   = {.Cartridge, {216, 68, 62, 255}, "NES"},
	.SNES  = {.Cartridge, {152, 132, 216, 255}, "SNES"},
	.N64   = {.Cartridge, {52, 170, 102, 255}, "N64"},
	.MD    = {.Cartridge, {228, 82, 72, 255}, "MD"},
	.SMS   = {.Cartridge, {72, 132, 228, 255}, "SMS"},
	.GG    = {.Wide_Handheld, {82, 178, 228, 255}, "GG"},
	.NDS   = {.Dual_Screen, {178, 188, 206, 255}, "NDS"},
	.PCE   = {.Cartridge, {238, 152, 62, 255}, "PCE"},
	.A2600 = {.Cartridge, {208, 148, 78, 255}, "2600"},
	.GC    = {.Disc, {122, 100, 202, 255}, "GC"},
	.WII   = {.Disc, {188, 208, 228, 255}, "Wii"},
	.PS3   = {.Disc, {150, 150, 160, 255}, "PS3"},
	.N3DS  = {.Dual_Screen, {222, 70, 70, 255}, "3DS"},
	.SWITCH = {.Wide_Handheld, {230, 64, 64, 255}, "Switch"},
	.XBOX   = {.Disc, {110, 190, 70, 255}, "Xbox"},
	.X360   = {.Disc, {150, 205, 60, 255}, "360"},
	.VITA   = {.Wide_Handheld, {70, 120, 230, 255}, "Vita"},
	.PS4    = {.Disc, {40, 96, 200, 255}, "PS4"},
}

CORES_STYLE :: Bios_Style{.Chip, {72, 196, 120, 255}, ""}

// A rounded tile tinted with the console's colour, its device drawn inside.
draw_bios_tile :: proc(st: Bios_Style, r: rl.Rectangle) {
	rl.DrawRectangleRounded(r, 0.32, 8, with_alpha(st.color, 46))
	rl.DrawRectangleRoundedLinesEx(r, 0.32, 8, 1.5, with_alpha(st.color, 120))
	pad := r.width * 0.14
	draw_bios_icon(st, {r.x + pad, r.y + pad, r.width - pad * 2, r.height - pad * 2})
}

draw_bios_icon :: proc(st: Bios_Style, r: rl.Rectangle) {
	col := st.color
	ink := rl.Color{18, 22, 34, 235}
	cx, cy := r.x + r.width * 0.5, r.y + r.height * 0.5
	s := min(r.width, r.height)
	dpad :: proc(x, y, size: f32, c: rl.Color) {
		t := size * 0.36
		rl.DrawRectangleRec({x - size * 0.5, y - t * 0.5, size, t}, c)
		rl.DrawRectangleRec({x - t * 0.5, y - size * 0.5, t, size}, c)
	}
	switch st.icon {
	case .Chip:
		body := rl.Rectangle{cx - s * 0.3, cy - s * 0.3, s * 0.6, s * 0.6}
		for i in 0 ..< 4 {
			o := body.x + body.width * (0.2 + f32(i) * 0.2) - s * 0.035
			p := body.y + body.height * (0.2 + f32(i) * 0.2) - s * 0.035
			rl.DrawRectangleRec({o, body.y - s * 0.14, s * 0.07, s * 0.14}, {226, 184, 92, 255})
			rl.DrawRectangleRec({o, body.y + body.height, s * 0.07, s * 0.14}, {226, 184, 92, 255})
			rl.DrawRectangleRec({body.x - s * 0.14, p, s * 0.14, s * 0.07}, {226, 184, 92, 255})
			rl.DrawRectangleRec({body.x + body.width, p, s * 0.14, s * 0.07}, {226, 184, 92, 255})
		}
		rl.DrawRectangleRounded(body, 0.18, 6, {40, 46, 60, 255})
		die := rl.Rectangle{body.x + body.width * 0.25, body.y + body.height * 0.25, body.width * 0.5, body.height * 0.5}
		rl.DrawRectangleRoundedLinesEx(die, 0.2, 6, max(1, s * 0.03), col)
	case .Disc:
		rad := s * 0.46
		rl.DrawCircleV({cx, cy}, rad, col)
		rl.DrawCircleSector({cx, cy}, rad * 0.96, 200, 250, 12, {255, 255, 255, 90})
		rl.DrawCircleSector({cx, cy}, rad * 0.96, 20, 60, 12, {255, 255, 255, 50})
		rl.DrawRing({cx, cy}, rad * 0.3, rad * 0.38, 0, 360, 32, {0, 0, 0, 60})
		rl.DrawCircleV({cx, cy}, rad * 0.17, ink)
	case .Handheld:
		b := rl.Rectangle{cx - s * 0.3, cy - s * 0.46, s * 0.6, s * 0.92}
		rl.DrawRectangleRounded(b, 0.22, 6, col)
		rl.DrawRectangleRounded({b.x + b.width * 0.13, b.y + b.height * 0.09, b.width * 0.74, b.height * 0.4}, 0.14, 4, ink)
		dpad(b.x + b.width * 0.3, b.y + b.height * 0.7, b.width * 0.26, ink)
		rl.DrawCircleV({b.x + b.width * 0.66, b.y + b.height * 0.73}, b.width * 0.075, ink)
		rl.DrawCircleV({b.x + b.width * 0.8, b.y + b.height * 0.66}, b.width * 0.075, ink)
	case .Wide_Handheld:
		b := rl.Rectangle{cx - s * 0.5, cy - s * 0.27, s, s * 0.54}
		rl.DrawRectangleRounded(b, 0.5, 8, col)
		rl.DrawRectangleRounded({b.x + b.width * 0.29, b.y + b.height * 0.16, b.width * 0.42, b.height * 0.68}, 0.12, 4, ink)
		dpad(b.x + b.width * 0.15, b.y + b.height * 0.5, b.height * 0.36, ink)
		rl.DrawCircleV({b.x + b.width * 0.82, b.y + b.height * 0.6}, b.height * 0.08, ink)
		rl.DrawCircleV({b.x + b.width * 0.9, b.y + b.height * 0.42}, b.height * 0.08, ink)
	case .Dual_Screen:
		top := rl.Rectangle{cx - s * 0.36, cy - s * 0.47, s * 0.72, s * 0.44}
		bot := rl.Rectangle{top.x, cy + s * 0.03, top.width, top.height}
		for b in ([2]rl.Rectangle{top, bot}) {
			rl.DrawRectangleRounded(b, 0.2, 6, col)
			rl.DrawRectangleRounded({b.x + b.width * 0.2, b.y + b.height * 0.15, b.width * 0.6, b.height * 0.7}, 0.1, 4, ink)
		}
		rl.DrawRectangleRec({top.x + top.width * 0.1, cy - s * 0.03, top.width * 0.8, s * 0.06}, with_alpha(col, 160))
	case .Cartridge:
		b := rl.Rectangle{cx - s * 0.36, cy - s * 0.46, s * 0.72, s * 0.92}
		rl.DrawRectangleRounded(b, 0.12, 4, col)
		rl.DrawRectangleRec({b.x + b.width * 0.3, b.y, b.width * 0.4, b.height * 0.06}, {0, 0, 0, 70}) // grip
		lab := rl.Rectangle{b.x + b.width * 0.12, b.y + b.height * 0.14, b.width * 0.76, b.height * 0.5}
		rl.DrawRectangleRounded(lab, 0.12, 4, {245, 245, 250, 230})
		if st.tag != "" {
			size := min(lab.height * 0.5, lab.width / max(f32(len(st.tag)), 1) * 1.5)
			draw_t_center(st.tag, lab.x + lab.width * 0.5, lab.y + (lab.height - size) * 0.5, size, ink)
		}
		for k in 0 ..< 3 {
			y := b.y + b.height * (0.74 + f32(k) * 0.07)
			rl.DrawRectangleRec({b.x + b.width * 0.18, y, b.width * 0.64, max(1, s * 0.025)}, {0, 0, 0, 70})
		}
	case .Monitor:
		scr := rl.Rectangle{cx - s * 0.46, cy - s * 0.38, s * 0.92, s * 0.6}
		rl.DrawRectangleRounded(scr, 0.14, 6, col)
		rl.DrawRectangleRounded({scr.x + s * 0.07, scr.y + s * 0.07, scr.width - s * 0.14, scr.height - s * 0.14}, 0.1, 4, ink)
		rl.DrawRectangleRec({cx - s * 0.06, scr.y + scr.height, s * 0.12, s * 0.13}, col) // neck
		rl.DrawRectangleRounded({cx - s * 0.24, scr.y + scr.height + s * 0.12, s * 0.48, s * 0.08}, 1, 6, col) // foot
	}
}

draw_bios_check :: proc(cx, cy, rad: f32) {
	rl.DrawCircleV({cx, cy}, rad, BIOS_OK)
	lw := max(2, rad * 0.24)
	a := rl.Vector2{cx - rad * 0.46, cy + rad * 0.02}
	b := rl.Vector2{cx - rad * 0.12, cy + rad * 0.36}
	c := rl.Vector2{cx + rad * 0.48, cy - rad * 0.34}
	rl.DrawLineEx(a, b, lw, rl.WHITE)
	rl.DrawLineEx(b, c, lw, rl.WHITE)
	rl.DrawCircleV(b, lw * 0.5, rl.WHITE)
}

// Not there yet: a downward arrow into a tray, in the accent colour.
draw_bios_pending :: proc(cx, cy, rad: f32, col: rl.Color) {
	rl.DrawRing({cx, cy}, rad - max(1.5, rad * 0.14), rad, 0, 360, 32, col)
	lw := max(1.5, rad * 0.18)
	rl.DrawLineEx({cx, cy - rad * 0.5}, {cx, cy + rad * 0.3}, lw, col)
	rl.DrawLineEx({cx - rad * 0.36, cy}, {cx, cy + rad * 0.38}, lw, col)
	rl.DrawLineEx({cx + rad * 0.36, cy}, {cx, cy + rad * 0.38}, lw, col)
}

draw_bios_progress :: proc(r: rl.Rectangle, frac: f32) {
	draw_progress_bar(r, clamp(frac, 0, 1), frac >= 1 ? BIOS_OK : COL_ACCENT, segs = 4)
}

// Right-aligned state: a green check once everything's in, else how much is new.
draw_bios_state :: proc(right, cy: f32, files, missing: int, hot: bool) {
	if missing == 0 {
		draw_t_right("Installed", right - 30, cy - 9, 16, BIOS_OK)
		draw_bios_check(right - 12, cy, 11)
		return
	}
	label := missing == files ? (hot ? "Install" : fmt.tprintf("%d new", missing)) : fmt.tprintf("%d new", missing)
	col := hot ? COL_ACCENT : COL_MUTED
	draw_t_right(label, right - 30, cy - 9, 16, col)
	draw_bios_pending(right - 12, cy, 11, col)
}

draw_bios_row :: proc(row: int, br: rl.Rectangle, hot: bool) {
	kind, gi := bios_menu_row(row)
	if hot {
		draw_glass(br, 18, mix_color(COL_PANEL_HI, COL_ACCENT, 0.25), 0.85, COL_ACCENT, 0.7, refract = 2)
	} else {
		draw_glass(br, 18, COL_PANEL_SOLID, 0.72, refract = 2)
	}
	cy := br.y + br.height * 0.5
	tile := rl.Rectangle{br.x + 10, br.y + 8, br.height - 16, br.height - 16}
	tx := tile.x + tile.width + 14
	right := br.x + br.width - 16
	switch kind {
	case .Close: draw_t_center("Close", br.x + br.width * 0.5, cy - 10, 20, hot ? COL_TEXT : COL_MUTED)
	case .All:
		files, missing := 0, 0
		for grp in bios_menu.groups {
			files += grp.files
			missing += grp.missing
		}
		draw_bios_tile(BIOS_STYLE[.None], tile)
		draw_t_fit("Install everything", tx, br.y + 12, right - tx - 120, 19, COL_TEXT, hot)
		consoles_n := bios_menu_consoles()
		draw_t(fmt.tprintf("%d console%s%s  ·  %d files", consoles_n, consoles_n == 1 ? "" : "s", bios_menu_has_cores() ? " + cores" : "", files), tx, br.y + 36, 14, COL_MUTED)
		draw_bios_state(right, cy, files, missing, hot)
	case .Group:
		grp := bios_menu.groups[gi]
		draw_bios_tile(bios_group_style(grp), tile)
		draw_t_fit(bios_group_name(grp), tx, br.y + 12, right - tx - 120, 19, COL_TEXT, hot)
		draw_t(grp.files == 1 ? "1 file" : fmt.tprintf("%d files", grp.files), tx, br.y + 36, 14, COL_MUTED)
		draw_bios_state(right, cy, grp.files, grp.missing, hot)
	}
}

// "APP\libretro\system\..." for a destination path.
bios_dest_label :: proc(dest: string) -> string {
	dir, _ := filepath.split(dest) // no allocation: this runs every frame
	dir = strings.trim_right(dir, "\\/")
	if i := strings.index(dir, "libretro"); i >= 0 do return fmt.tprintf("APP\\%s", dir[i:])
	return dir
}

draw_bios_details :: proc(d: rl.Rectangle) {
	draw_glass(d, 18, COL_PANEL_SOLID, 0.6, refract = 2)
	kind, gi := bios_menu_row(bios_menu.sel)
	x, y := d.x + 20, d.y + 18
	inner := d.width - 40
	bottom := d.y + d.height - 16
	LINE :: 30
	switch kind {
	case .Close:
		draw_bios_tile(BIOS_STYLE[.None], {x, y, 64, 64})
		draw_t("Bring your own firmware", x + 80, y + 10, 20, COL_TEXT)
		draw_t_fit("Saber ships no BIOS files", x + 80, y + 38, inner - 80, 14, COL_MUTED, false)
		lines := [?]string {
			"BIOS: dumps from your own consoles, in",
			DEVICE_DIR + "\\" + DEVICE_BIOS_DIR + " on the drive.",
			"Cores: in " + DEVICE_DIR + "\\" + DEVICE_CORES_DIR + ". They are programs:",
			"only install ones you trust.",
			"Nothing is copied until you pick a row.",
		}
		for l, i in lines do draw_t_fit(l, x, y + 96 + f32(i) * 24, inner, 15, COL_MUTED, false)
	case .All:
		draw_t("Everything on this drive", x, y, 20, COL_TEXT)
		y += 40
		for grp, i in bios_menu.groups {
			if y + LINE + 4 > bottom {
				draw_t(fmt.tprintf("+ %d more", len(bios_menu.groups) - i), x, y + 4, 14, COL_MUTED)
				break
			}
			draw_bios_tile(bios_group_style(grp), {x, y, 30, 30})
			draw_t_fit(bios_group_name(grp), x + 42, y + 6, inner - 150, 16, COL_TEXT, false)
			done := grp.files - grp.missing
			draw_t_right(fmt.tprintf("%d/%d", done, grp.files), x + inner - 28, y + 7, 15, grp.missing == 0 ? BIOS_OK : COL_MUTED)
			if grp.missing == 0 do draw_bios_check(x + inner - 10, y + 15, 9)
			else do draw_bios_pending(x + inner - 10, y + 15, 9, COL_MUTED)
			y += LINE + 6
		}
	case .Group:
		grp := bios_menu.groups[gi]
		st := bios_group_style(grp)
		draw_bios_tile(st, {x, y, 64, 64})
		draw_t_fit(bios_group_name(grp), x + 80, y + 6, inner - 80, 22, COL_TEXT, true)
		dest := ""
		for f in bios_menu.files do if f.platform == grp.platform && f.core == grp.core {
			dest = bios_dest_label(f.dest)
			break
		}
		draw_t_fit(dest, x + 80, y + 38, inner - 80, 14, COL_MUTED, true)
		draw_bios_progress({x, y + 80, inner, 5}, f32(grp.files - grp.missing) / f32(max(grp.files, 1)))
		y += 100
		shown := 0
		for f in bios_menu.files {
			if f.platform != grp.platform || f.core != grp.core do continue
			if y + LINE > bottom {
				draw_t(fmt.tprintf("+ %d more", grp.files - shown), x, y + 4, 14, COL_MUTED)
				break
			}
			if f.installed do draw_bios_check(x + 9, y + 11, 9)
			else do draw_bios_pending(x + 9, y + 11, 9, COL_MUTED)
			sz := fmt_bytes(f.size)
			if f.replaces do sz = fmt.tprintf("replaces yours  ·  %s", sz)
			draw_t_fit(f.name, x + 28, y + 2, inner - 28 - measure_t(sz, 14) - 12, 16, f.installed ? COL_TEXT : COL_MUTED, false)
			draw_t_right(sz, x + inner, y + 3, 14, COL_MUTED)
			y += LINE
			shown += 1
		}
	}
}

// ---------------------------------------------------------------------------
// Box art: a made-up "system software" case, drawn once into a texture

BIOS_ART_W :: 600
BIOS_ART_H :: 840

bios_art: rl.Texture2D
bios_art_ok: bool

// Main thread, outside BeginDrawing (render textures can't nest inside the frame's own).
bios_art_ensure :: proc() {
	if bios_art_ok do return
	W, H :: f32(BIOS_ART_W), f32(BIOS_ART_H)
	rt := rl.LoadRenderTexture(BIOS_ART_W, BIOS_ART_H)
	if rt.id == 0 do return
	defer rl.UnloadRenderTexture(rt)

	ink := rl.Color{232, 238, 250, 255}
	dim := rl.Color{150, 164, 196, 255}
	gold := rl.Color{226, 184, 92, 255}
	glow := rl.Color{90, 180, 255, 255}

	rl.BeginTextureMode(rt)
	rl.ClearBackground({8, 12, 26, 255})
	rl.DrawRectangleGradientV(0, 0, BIOS_ART_W, BIOS_ART_H, {20, 34, 72, 255}, {6, 8, 18, 255})

	// circuit traces fanning out from the chip
	cx, cy: f32 = W * 0.5, 400
	traces := [?][4]f32{
		{-1, -1, 0.9, 0.3}, {1, -1, 0.7, 0.5}, {-1, 1, 0.6, 0.8}, {1, 1, 0.85, 0.2},
		{-1, 0, 0.95, 0.6}, {1, 0, 0.9, 0.4}, {0, -1, 0.5, 0.7}, {0, 1, 0.6, 0.3},
	}
	for t, i in traces {
		for k in 0 ..< 3 {
			off := (f32(k) - 1) * 26
			sx := cx + t[0] * 150 + (t[0] == 0 ? off : 0)
			sy := cy + t[1] * 150 + (t[1] == 0 ? off : 0)
			// out, then bend at 45° toward the edge
			mx := sx + t[0] * 60 * t[2] + (t[0] == 0 ? off * 0.5 : 0)
			my := sy + t[1] * 60 * t[2] + (t[1] == 0 ? off * 0.5 : 0)
			ex := mx + (t[0] != 0 ? t[0] : (i % 2 == 0 ? -1 : 1)) * 220 * t[3]
			ey := my + (t[1] != 0 ? t[1] : (k % 2 == 0 ? -1 : 1)) * 220 * t[3]
			ey = clamp(ey, 130, 560)
			my = clamp(my, 130, 560)
			col := with_alpha(glow, 60)
			rl.DrawLineEx({sx, sy}, {mx, my}, 3, col)
			rl.DrawLineEx({mx, my}, {ex, ey}, 3, col)
			rl.DrawCircleV({ex, ey}, 6, with_alpha(glow, 90))
			rl.DrawCircleV({ex, ey}, 2.5, with_alpha(ink, 200))
		}
	}

	// glow behind the chip
	for r := f32(260); r > 120; r -= 14 do rl.DrawCircleV({cx, cy}, r, with_alpha(glow, 7))

	// the chip: gold pins on four sides, a dark package and a polished die
	chip := rl.Rectangle{cx - 130, cy - 130, 260, 260}
	for i in 0 ..< 9 {
		px := chip.x + 26 + f32(i) * 26
		py := chip.y + 26 + f32(i) * 26
		rl.DrawRectangleRounded({px - 6, chip.y - 22, 12, 26}, 0.4, 4, gold)
		rl.DrawRectangleRounded({px - 6, chip.y + chip.height - 4, 12, 26}, 0.4, 4, gold)
		rl.DrawRectangleRounded({chip.x - 22, py - 6, 26, 12}, 0.4, 4, gold)
		rl.DrawRectangleRounded({chip.x + chip.width - 4, py - 6, 26, 12}, 0.4, 4, gold)
	}
	rl.DrawRectangleRounded({chip.x, chip.y + 8, chip.width, chip.height}, 0.08, 8, {0, 0, 0, 120})
	rl.DrawRectangleRounded(chip, 0.08, 8, {34, 38, 48, 255})
	rl.DrawRectangleRoundedLinesEx(chip, 0.08, 8, 2, {80, 88, 108, 255})
	rl.DrawCircleV({chip.x + 26, chip.y + 26}, 8, {22, 24, 32, 255}) // pin-1 dot
	die := rl.Rectangle{chip.x + 50, chip.y + 50, chip.width - 100, chip.height - 100}
	rl.DrawRectangleGradientV(i32(die.x), i32(die.y), i32(die.width), i32(die.height), {58, 66, 86, 255}, {30, 34, 46, 255})
	rl.DrawRectangleLinesEx(die, 2, with_alpha(glow, 140))
	draw_t_center("SB-1000", cx, cy - 22, 34, ink)
	draw_t_center("FIRMWARE", cx, cy + 22, 18, dim)

	// top banner, like a console case's system strip
	rl.DrawRectangle(0, 0, BIOS_ART_W, 96, {4, 6, 14, 235})
	rl.DrawRectangle(0, 96, BIOS_ART_W, 5, glow)
	draw_t("SABER", 34, 26, 40, ink)
	draw_t_right("SYSTEM SOFTWARE", W - 34, 38, 22, dim)

	// title block
	draw_t_center("BIOS & CORES", cx, 608, 66, ink)
	draw_t_center("INSTALLER", cx, 688, 40, gold)
	rl.DrawRectangle(i32(cx - 120), 744, 240, 3, with_alpha(glow, 160))
	draw_t_center("Bring your own firmware", cx, 764, 22, dim)

	// spine edge highlight
	rl.DrawRectangleGradientH(0, 0, 18, BIOS_ART_H, {255, 255, 255, 30}, {255, 255, 255, 0})
	rl.EndTextureMode()

	img := rl.LoadImageFromTexture(rt.texture)
	rl.ImageFlipVertical(&img) // render textures come out upside down
	bios_art, bios_art_ok = texture_from_image(img)
	rl.UnloadImage(img)
}

bios_art_unload :: proc() {
	if bios_art_ok do rl.UnloadTexture(bios_art)
	bios_art_ok = false
}
