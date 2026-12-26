package burner

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:thread"
import win "core:sys/windows"
import mz "../minizip"
import rl "vendor:raylib"

// Burning a config: copy the game (folder or ROMs) to <target>\<name>, apply patches, write
// `_Saber` (saber.ini, box/logo, icon.ico + desktop.ini folder icon) and, on a drive picked as
// the game's own drive, the drive icon + label for Windows (autorun.inf), macOS
// (.VolumeIcon.icns) and Linux (.xdg-volume-info + .VolumeIcon.png).
// Pictures are encoded on the main thread (start_burn); the copy runs on a worker thread.
//
// Steam games: <target>\<name> holds only `_Saber` (platform=steam, steam_appid=): Saber asks Steam
// to start the game. On a drive the game's files go to <drive>\SteamLibrary, laid out like any Steam
// library folder, so Steam runs the game from there once the folder is added in its settings.

Step_State :: enum {
	Running,
	Done,
	Failed,
	Cancelled,
}

Step :: struct {
	name, detail: string,
	state:        Step_State,
	progress:     f32, // -1 = indeterminate, COPYING = job.bytes_done / bytes_all
}

COPYING :: f32(-2)
STEAM_LIBRARY :: "SteamLibrary"

Burn_Job :: struct {
	title:      string,
	dest:       string,
	drive_root: string, // "X:\" when the drive gets this game's icon and label
	kind:       Source_Kind,
	folder:     string,
	appid:      string, // Steam
	manifest:   string,
	steam_lib:  string, // "X:\SteamLibrary" when the game's files go along
	exe, args:  string,
	platform:   string,
	tags:       string,
	source:     string, // store games: where it came from, so the drive's copy is recognised later
	source_id:  string,
	pad:        Pad,
	roms:       [dynamic]string,
	patches:    [dynamic]string,
	box_png:    []u8,
	logo_png:   []u8,
	icon_ico:   []u8,
	icon_icns:  []u8,
	icon_png:   []u8,
	// progress, guarded by mu
	mu:         sync.Mutex,
	steps:      [dynamic]Step,
	log:        [dynamic]string,
	message:    string,
	running:    bool,
	finished:   bool,
	failed:     bool,
	cancel:     bool,
	bytes_done: i64,
	bytes_all:  i64,
}

job: ^Burn_Job
job_thread: ^thread.Thread
job_overlay: bool

CANCELLED :: "Cancelled"

cancelled :: proc() -> bool {
	return sync.atomic_load(&job.cancel)
}

step_begin :: proc(name: string) {
	sync.guard(&job.mu)
	if n := len(job.steps); n > 0 && job.steps[n - 1].state == .Running do job.steps[n - 1].state = .Done
	append(&job.steps, Step{name = strings.clone(name), progress = -1})
}

step_progress :: proc(frac: f32, detail := "") {
	sync.guard(&job.mu)
	if len(job.steps) == 0 do return
	st := &job.steps[len(job.steps) - 1]
	st.progress = frac
	if detail != "" {
		delete(st.detail)
		st.detail = strings.clone(detail)
	}
}

step_end :: proc(state := Step_State.Done, detail := "") {
	sync.guard(&job.mu)
	if len(job.steps) == 0 do return
	st := &job.steps[len(job.steps) - 1]
	if st.state != .Running do return
	st.state = state
	if detail != "" {
		delete(st.detail)
		st.detail = strings.clone(detail)
	}
}

job_log :: proc(msg: string) {
	sync.guard(&job.mu)
	append(&job.log, strings.clone(msg))
}

job_finish :: proc(err: string) {
	if err != "" {
		step_end(err == CANCELLED || cancelled() ? .Cancelled : .Failed, err)
	} else {
		step_end()
	}
	sync.guard(&job.mu)
	delete(job.message)
	switch {
	case err == CANCELLED || (err != "" && cancelled()):
		job.message = strings.clone("Cancelled. What was already copied is still there.")
		job.failed = true
	case err != "":
		job.message = strings.clone(err)
		job.failed = true
	case:
		job.message = strings.clone(job.steam_lib != "" ? fmt.tprintf("Burned to %s. To play from this drive, add %s once in Steam > Settings > Storage.", job.dest, job.steam_lib) : fmt.tprintf("Burned to %s", job.dest))
	}
}

job_free :: proc(j: ^Burn_Job) {
	delete(j.title); delete(j.dest); delete(j.drive_root); delete(j.folder); delete(j.exe)
	delete(j.args); delete(j.platform); delete(j.tags); delete(j.message)
	delete(j.appid); delete(j.manifest); delete(j.steam_lib); delete(j.source); delete(j.source_id)
	for r in j.roms do delete(r)
	delete(j.roms)
	for p in j.patches do delete(p)
	delete(j.patches)
	delete(j.box_png); delete(j.logo_png); delete(j.icon_ico); delete(j.icon_icns); delete(j.icon_png)
	for s in j.steps {
		delete(s.name); delete(s.detail)
	}
	delete(j.steps)
	for l in j.log do delete(l)
	delete(j.log)
	free(j)
}

// ======== start (main thread) ========

Burn_Target :: enum {
	Drive,
	Folder,
	Library, // Saber's own games folder next to the exe
}

burn_name :: proc(m: ^My_Game, c: ^Burn_Config) -> string {
	n := sanitize_name(field_str(&c.install_name))
	if n == "" do n = sanitize_name(my_title(m))
	return n == "" ? "Game" : n
}

NO_CONSOLE :: "Pick the console this game is for."

// Checks a config can be burned; "" = OK.
burn_problem :: proc(m: ^My_Game, c: ^Burn_Config) -> string {
	switch c.kind {
	case .Folder:
		f := cfg_path(m, &c.folder)
		if f == "" do return "Pick the game folder first."
		if !os.is_dir(f) do return fmt.tprintf("The game folder doesn't exist: %s", f)
	case .Steam:
		if m.source_id == "" do return "This isn't a game from your Steam library."
		if f := cfg_path(m, &c.folder); !os.is_dir(f) do return "Install the game in Steam first."
	case .Roms:
		if len(c.roms) == 0 do return "Add the ROM files first."
		if c.platform < FIRST_CONSOLE do return NO_CONSOLE
		for r in c.roms do if !os.exists(abs_path(r, m.dir)) do return fmt.tprintf("ROM not found: %s", r)
	}
	for p in c.patches do if !os.exists(abs_path(p, m.dir)) do return fmt.tprintf("Patch not found: %s", p)
	return ""
}

start_burn :: proc(m: ^My_Game, c: ^Burn_Config, base: string, drive_root: string, steam_files := false) {
	if job_thread != nil do return
	if job != nil {
		job_free(job)
		job = nil
	}
	j := new(Burn_Job)
	name := burn_name(m, c)
	j.title = strings.clone(field_str(&c.install_name) != "" ? field_str(&c.install_name) : my_title(m))
	j.dest = strings.clone(fmt.tprintf("%s\\%s", strings.trim_right(base, "\\/"), name))
	j.drive_root = strings.clone(drive_root)
	j.kind = c.kind
	j.folder = strings.clone(cfg_path(m, &c.folder))
	j.exe = strings.clone(field_str(&c.exe))
	j.args = strings.clone(field_str(&c.args))
	j.platform = strings.clone(c.kind == .Roms ? PLATFORM_IDS[c.platform] : c.kind == .Steam ? "steam" : "")
	if c.kind == .Steam {
		j.appid = strings.clone(m.source_id)
		j.manifest = strings.clone(m.manifest)
		if steam_files do j.steam_lib = strings.clone(fmt.tprintf("%s\\%s", strings.trim_right(base, "\\/"), STEAM_LIBRARY))
	}
	j.tags = strings.clone(field_str(&c.tags))
	j.pad = my_pad(m)
	// other sources' ids are paths on this PC: no business of whoever gets the drive
	if s := source_by_id(m.source); s != nil && s.store do j.source, j.source_id = strings.clone(m.source), strings.clone(m.source_id)
	for r in c.roms do append(&j.roms, strings.clone(abs_path(r, m.dir)))
	if c.kind != .Steam do for p in c.patches do append(&j.patches, strings.clone(abs_path(p, m.dir)))

	// pictures: decoded here (the Windows decoder wants this thread)
	if img, ok := load_image(cfg_path(m, &c.cover), 1024); ok {
		j.box_png = image_png(img)
		rl.UnloadImage(img)
	}
	if img, ok := load_image(cfg_path(m, &c.logo), 1024); ok {
		j.logo_png = image_png(img)
		rl.UnloadImage(img)
	}
	icon_src := cfg_path(m, &c.icon)
	if icon_src == "" do icon_src = cfg_path(m, &c.cover)
	if img, ok := load_image(icon_src, 512); ok {
		if ext_lower(icon_src) == ".ico" {
			data, err := os.read_entire_file(icon_src, context.allocator)
			if err == nil do j.icon_ico = data
		}
		if j.icon_ico == nil do j.icon_ico = make_ico(img)
		j.icon_icns = make_icns(img)
		sq := square_icon(img, 256)
		j.icon_png = image_png(sq)
		rl.UnloadImage(sq)
		rl.UnloadImage(img)
	}

	j.running = true
	job = j
	job_overlay = true
	job_thread = thread.create(job_run)
	thread.start(job_thread)
}

// Main thread, every frame.
poll_job :: proc() {
	if job_thread == nil || !sync.atomic_load(&job.finished) do return
	thread.join(job_thread)
	thread.destroy(job_thread)
	job_thread = nil
	refresh_drives()
}

// ======== worker ========

job_run :: proc(t: ^thread.Thread) {
	context = runtime.default_context()
	defer {
		free_all(context.temp_allocator)
		sync.atomic_store(&job.running, false)
		sync.atomic_store(&job.finished, true)
	}
	job_finish(burn_steps())
}

burn_steps :: proc() -> string {
	step_begin("Preparing destination")
	if job.kind == .Folder && (path_within(job.dest, job.folder) || path_within(job.folder, job.dest)) {
		return "That's where the game already is. Pick another place."
	}
	make_dirs(job.dest)
	if !os.is_dir(job.dest) do return fmt.tprintf("Could not create %s", job.dest)

	// 1. game files
	rom_rel: [dynamic]string // ROM paths relative to dest
	rom_rel.allocator = context.temp_allocator
	switch job.kind {
	case .Folder:
		step_begin("Copying game files")
		if err := copy_tree_progress(job.folder, job.dest); err != "" do return err
	case .Steam:
		if err := burn_steam_files(); err != "" do return err
	case .Roms:
		step_begin("Copying ROM files")
		files: [dynamic]string
		files.allocator = context.temp_allocator
		for r in job.roms {
			append(&files, r)
			for extra in disc_companions(r) do append(&files, extra)
		}
		total, need, biggest: i64
		for f in files {
			size := max(file_size(f), 0)
			total += size
			need += size - max(file_size(fmt.tprintf("%s\\%s", job.dest, filepath.base(f))), 0)
			biggest = max(biggest, size)
		}
		if err := room_for(job.dest, need, biggest); err != "" do return err
		sync.atomic_store(&job.bytes_all, total)
		sync.atomic_store(&job.bytes_done, 0)
		step_progress(COPYING)
		for f in files {
			if cancelled() do return CANCELLED
			dst := fmt.tprintf("%s\\%s", job.dest, filepath.base(f))
			if err := copy_one(f, dst); err != "" do return err
		}
		for r in job.roms do append(&rom_rel, filepath.base(r))
	}

	// 2. patches
	if len(job.patches) > 0 {
		step_begin("Applying patches")
		for p, i in job.patches {
			if cancelled() do return CANCELLED
			step_progress(f32(i) / f32(len(job.patches)), filepath.base(p))
			if err := apply_one_patch(p, rom_rel[:]); err != "" do return fmt.tprintf("%s: %s", filepath.base(p), err)
			job_log(fmt.tprintf("Patched with %s", filepath.base(p)))
		}
	}

	// 3. _Saber
	step_begin("Writing _Saber config")
	saber := fmt.tprintf("%s\\_Saber", job.dest)
	make_dirs(saber)
	has_box := len(job.box_png) > 0 && write_file(fmt.tprintf("%s\\box.png", saber), job.box_png)
	has_logo := len(job.logo_png) > 0 && write_file(fmt.tprintf("%s\\logo.png", saber), job.logo_png)
	has_icon := len(job.icon_ico) > 0 && write_file(fmt.tprintf("%s\\icon.ico", saber), job.icon_ico)
	if len(job.icon_png) > 0 do write_file(fmt.tprintf("%s\\icon.png", saber), job.icon_png)

	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, "[game]\n")
	ini_kv(&sb, "title", job.title)
	ini_kv(&sb, "tags", job.tags)
	if has_logo do ini_kv(&sb, "logo", "logo.png")
	if has_box do ini_kv(&sb, "box", "box.png")
	if len(job.icon_png) > 0 do ini_kv(&sb, "icon", "icon.png")
	if job.pad != .Unknown do ini_kv(&sb, "controller", PAD_KEYS[job.pad])
	if job.source != "" {
		ini_kv(&sb, "source", job.source)
		ini_kv(&sb, "source_id", job.source_id)
	}
	switch job.kind {
	case .Folder:
		ini_kv(&sb, "exe", exe_relative(job.exe, job.folder))
		ini_kv(&sb, "args", job.args)
	case .Roms:
		ini_kv(&sb, "platform", job.platform)
		ini_kv(&sb, "rom", rom_entry(rom_rel[:]))
	case .Steam:
		ini_kv(&sb, "platform", "steam")
		ini_kv(&sb, "steam_appid", job.appid)
		if job.exe != "" do ini_kv(&sb, "exe", filepath.base(job.exe)) // the process to watch; Steam starts it
		if job.steam_lib != "" do ini_kv(&sb, "steam_library", fmt.tprintf("..\\%s", STEAM_LIBRARY))
	}
	// keep keys the source's own _Saber\saber.ini has that the Burner doesn't manage
	if job.kind == .Folder do strings.write_string(&sb, extra_saber_keys(fmt.tprintf("%s\\_Saber\\saber.ini", job.folder)))
	if !write_file(fmt.tprintf("%s\\saber.ini", saber), transmute([]u8)strings.to_string(sb)) do return "Could not write saber.ini"

	// folder icon (Explorer): desktop.ini + read-only folder
	if has_icon {
		ini := "[.ShellClassInfo]\r\nIconResource=_Saber\\icon.ico,0\r\n"
		dini := fmt.tprintf("%s\\desktop.ini", job.dest)
		if write_file(dini, transmute([]u8)ini) {
			add_attrs(dini, FILE_ATTRIBUTE_HIDDEN | FILE_ATTRIBUTE_SYSTEM)
			add_attrs(job.dest, FILE_ATTRIBUTE_READONLY)
		}
	}

	// 4. drive icon + label
	if job.drive_root != "" && len(job.icon_ico) > 0 {
		step_begin("Setting the drive icon")
		root := strings.trim_right(job.drive_root, "\\")
		rel := job.dest[len(root) + 1:]
		label := job.title
		autorun := fmt.tprintf("[autorun]\r\nicon=%s\\_Saber\\icon.ico\r\nlabel=%s\r\n", rel, label)
		xdg := fmt.tprintf("[Volume Info]\nName=%s\nIconFile=.VolumeIcon.png\n", label)
		files := [?]struct {
			name: string,
			data: []u8,
		} {
			{"autorun.inf", transmute([]u8)autorun},
			{".VolumeIcon.icns", job.icon_icns},
			{".VolumeIcon.png", job.icon_png},
			{".xdg-volume-info", transmute([]u8)xdg},
		}
		for f in files {
			if len(f.data) == 0 do continue
			p := fmt.tprintf("%s\\%s", root, f.name)
			if write_file(p, f.data) {
				add_attrs(p, FILE_ATTRIBUTE_HIDDEN)
			} else {
				job_log(fmt.tprintf("Could not write %s", f.name))
			}
		}
	}
	return ""
}

// Exe stored relative to the game folder when it's inside it.
exe_relative :: proc(exe, folder: string) -> string {
	src := strings.trim_right(folder, "\\/")
	if src != "" && len(exe) > len(src) && strings.equal_fold(exe[:len(src)], src) && (exe[len(src)] == '\\' || exe[len(src)] == '/') {
		return exe[len(src) + 1:]
	}
	if src != "" && filepath.is_abs(exe) do return filepath.base(exe)
	return exe
}

// Several discs -> a .m3u playlist next to them; otherwise the first ROM.
rom_entry :: proc(roms: []string) -> string {
	if len(roms) == 0 do return ""
	discs := 0
	for r in roms {
		switch ext_lower(r) {
		case ".cue", ".chd", ".iso", ".gdi", ".cdi", ".pbp", ".ccd":
			discs += 1
		}
	}
	if len(roms) > 1 && discs == len(roms) {
		name := fmt.tprintf("%s.m3u", sanitize_name(job.title))
		body := strings.join(roms, "\n", context.temp_allocator)
		if write_file(fmt.tprintf("%s\\%s", job.dest, name), transmute([]u8)body) do return name
	}
	return roms[0]
}

// Files a disc image references (.cue FILE lines, .gdi tracks), next to it.
disc_companions :: proc(path: string) -> []string {
	out: [dynamic]string
	out.allocator = context.temp_allocator
	ext := ext_lower(path)
	if ext != ".cue" && ext != ".gdi" && ext != ".m3u" do return nil
	data, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil do return nil
	dir := filepath.dir(path)
	for raw in strings.split_lines(string(data), context.temp_allocator) {
		line := strings.trim_space(raw)
		name := ""
		switch ext {
		case ".cue":
			if !strings.has_prefix(strings.to_upper(line, context.temp_allocator), "FILE ") do continue
			if a := strings.index_byte(line, '"'); a >= 0 {
				if b := strings.last_index_byte(line, '"'); b > a do name = line[a + 1:b]
			} else {
				f := strings.fields(line, context.temp_allocator)
				if len(f) >= 2 do name = f[1]
			}
		case ".gdi":
			f := strings.fields(line, context.temp_allocator)
			if len(f) >= 5 do name = strings.trim(f[4], "\"")
		case ".m3u":
			if line != "" && line[0] != '#' do name = line
		}
		if name == "" do continue
		p := fmt.tprintf("%s\\%s", dir, name)
		if os.exists(p) {
			append(&out, p)
			if ext == ".m3u" do for c in disc_companions(p) do append(&out, c)
		}
	}
	return out[:]
}

copy_progress :: proc "system" (total, transferred, stream_size, stream_done: win.LARGE_INTEGER, stream: win.DWORD, reason: win.DWORD, src, dst: win.HANDLE, data: win.LPVOID) -> win.DWORD {
	base := (^i64)(data)^
	sync.atomic_store(&job.bytes_done, base + i64(transferred))
	return sync.atomic_load(&job.cancel) ? 1 : 0 // PROGRESS_CANCEL
}

copy_one :: proc(src, dst: string) -> string {
	base := sync.atomic_load(&job.bytes_done)
	clear_attrs(dst)
	ok := win.CopyFileExW(win.utf8_to_wstring(src), win.utf8_to_wstring(dst), copy_progress, &base, nil, 0)
	if cancelled() do return CANCELLED
	if !ok do return fmt.tprintf("Copy failed: %s (error %d)", filepath.base(src), win.GetLastError())
	sync.atomic_store(&job.bytes_done, base + max(file_size(src), 0))
	return ""
}

Copy_Ctx :: struct {
	src, dst: string,
	total:    i64,
	need:     i64, // more bytes the target will hold
	biggest:  i64,
	err:      string,
}

// p is dir or somewhere below it.
path_within :: proc(p, dir: string) -> bool {
	a, b := strings.trim_right(p, "\\/"), strings.trim_right(dir, "\\/")
	if len(a) < len(b) || !strings.equal_fold(a[:len(b)], b) do return false
	return len(a) == len(b) || a[len(b)] == '\\' || a[len(b)] == '/'
}

// "" when the files fit on dest's drive.
room_for :: proc(dest: string, need, biggest: i64) -> string {
	if len(dest) < 2 || dest[1] != ':' do return ""
	root := win.utf8_to_wstring(fmt.tprintf("%c:\\", dest[0]))
	avail, all, free: u64
	if GetDiskFreeSpaceExW(root, &avail, &all, &free) && need > 0 && u64(need) > avail {
		return fmt.tprintf("Not enough room: %s needed, %s free on %c:", fmt_size(u64(need)), fmt_size(avail), dest[0])
	}
	fs: [64]u16
	if GetVolumeInformationW(root, nil, 0, nil, nil, nil, win.LPWSTR(raw_data(fs[:])), 64) {
		if w2s(fs[:]) == "FAT32" && biggest >= 4 << 30 {
			return fmt.tprintf("%c: is FAT32, which can't hold files over 4 GB. Reformat it as exFAT or NTFS.", dest[0])
		}
	}
	return ""
}

// The game into <drive>\SteamLibrary\steamapps. The manifest goes last: Steam only sees the game
// once all its files are there.
burn_steam_files :: proc() -> string {
	if job.steam_lib == "" do return ""
	if !os.exists(job.manifest) do return "Steam's record of this game is gone. Refresh, then try again."
	apps := fmt.tprintf("%s\\steamapps", job.steam_lib)
	to := fmt.tprintf("%s\\common\\%s", apps, filepath.base(strings.trim_right(job.folder, "\\/")))
	if path_within(to, job.folder) {
		job_log("The game is already installed in this drive's Steam library.")
		return ""
	}
	step_begin("Copying game files")
	make_dirs(to)
	if err := copy_tree_progress(job.folder, to); err != "" do return err
	step_begin("Adding it to the Steam library")
	if !copy_file(job.manifest, fmt.tprintf("%s\\%s", apps, filepath.base(job.manifest))) do return "Could not write the Steam manifest"
	return ""
}

copy_tree_progress :: proc(src, dst: string) -> string {
	ctx := Copy_Ctx{src = strings.trim_right(src, "\\/"), dst = strings.trim_right(dst, "\\/")}
	walk_dir(src, proc(path: string, is_dir: bool, user: rawptr) -> bool {
		if is_dir do return true
		c := (^Copy_Ctx)(user)
		size := max(file_size(path), 0)
		c.total += size
		c.need += size - max(file_size(strings.concatenate({c.dst, path[len(c.src):]}, context.temp_allocator)), 0)
		c.biggest = max(c.biggest, size)
		return false
	}, &ctx)
	if err := room_for(ctx.dst, ctx.need, ctx.biggest); err != "" do return err
	step_progress(COPYING)
	sync.atomic_store(&job.bytes_all, ctx.total)
	sync.atomic_store(&job.bytes_done, 0)
	walk_dir(src, proc(path: string, is_dir: bool, user: rawptr) -> bool {
		c := (^Copy_Ctx)(user)
		if c.err != "" || cancelled() do return false
		rel := path[len(c.src):]
		// saber.ini is rewritten from the config; desktop.ini too
		low := strings.to_lower(rel, context.temp_allocator)
		if low == "\\_saber\\saber.ini" || low == "\\desktop.ini" do return false
		target := strings.concatenate({c.dst, rel}, context.temp_allocator)
		if is_dir {
			make_dirs(target)
			return true
		}
		if e := copy_one(path, target); e != "" do c.err = strings.clone(e, context.temp_allocator)
		return false
	}, &ctx)
	if cancelled() do return CANCELLED
	return ctx.err
}

// .ips/.bps/.ups patch a ROM (same name as the patch, else the first ROM); a folder or .zip is
// copied over the game.
apply_one_patch :: proc(patch: string, roms: []string) -> string {
	if os.is_dir(patch) do return copy_tree_progress(patch, job.dest)
	switch ext_lower(patch) {
	case ".zip":
		data, err := os.read_entire_file(patch, context.temp_allocator)
		if err != nil do return "could not read the zip"
		files, zerr := mz.extract(data, nil)
		defer {
			for _, v in files do delete(v)
			delete(files)
		}
		if zerr != "" do return zerr
		if failed := mz.write_files(files, job.dest); failed != "" do return fmt.tprintf("could not write %s", failed)
		return ""
	case ".ips", ".bps", ".ups":
		target := ""
		stem := strings.to_lower(filepath.stem(patch), context.temp_allocator)
		if len(roms) > 0 do target = roms[0]
		for r in roms do if strings.to_lower(filepath.stem(r), context.temp_allocator) == stem do target = r
		if target == "" {
			// folder games: a file with the patch's name
			found := [2]string{stem, ""}
			walk_dir(job.dest, proc(path: string, is_dir: bool, user: rawptr) -> bool {
				t := (^[2]string)(user)
				if !is_dir && t[1] == "" && ext_lower(path) != ".ips" && ext_lower(path) != ".bps" && ext_lower(path) != ".ups" && strings.to_lower(filepath.stem(path), context.temp_allocator) == t[0] {
					t[1] = strings.clone(path, context.temp_allocator)
				}
				return true
			}, &found)
			if found[1] == "" do return "no file to patch (name the patch like the file it patches)"
			target = found[1]
		}
		full := filepath.is_abs(target) ? target : fmt.tprintf("%s\\%s", job.dest, target)
		rom, rerr := os.read_entire_file(full, context.allocator)
		if rerr != nil do return fmt.tprintf("could not read %s", target)
		defer delete(rom)
		pdata, perr := os.read_entire_file(patch, context.allocator)
		if perr != nil do return "could not read the patch"
		defer delete(pdata)
		out, err := apply_patch(rom, pdata)
		if err != "" do return err
		defer delete(out)
		if !write_file(full, out) do return fmt.tprintf("could not write %s", target)
		return ""
	}
	return "unsupported patch (use .ips, .bps, .ups, .zip or a folder)"
}

// Keys from an existing saber.ini that the Burner doesn't write itself (screenshot=, mod=...).
extra_saber_keys :: proc(ini: string) -> string {
	data, err := os.read_entire_file(ini, context.temp_allocator)
	if err != nil do return ""
	sb := strings.builder_make(context.temp_allocator)
	for line in strings.split_lines(strings.trim_prefix(string(data), "\uFEFF"), context.temp_allocator) {
		k, sep, _ := strings.partition(line, "=")
		k = strings.trim_space(k)
		if sep == "" do continue
		switch k {
		case "title", "tags", "logo", "box", "icon", "exe", "args", "platform", "rom", "steam_appid", "steam_library", "controller", "source", "source_id", "date_added", "date_first_played", "date_last_played", "playtime_seconds":
			continue
		}
		fmt.sbprintf(&sb, "%s\n", strings.trim_space(line))
	}
	return strings.to_string(sb)
}
