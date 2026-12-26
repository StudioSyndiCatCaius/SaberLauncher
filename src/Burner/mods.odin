package burner

import "base:runtime"
import "core:c"
import "core:fmt"
import "core:hash"
import "core:os"
import "core:strings"
import "core:sync"
import "core:time"
import win "core:sys/windows"

// What a source of ports, ROM hacks and mods (`mods = true`, sources/modhack.lua) needs beyond the
// others: the games on this PC to match its catalog with, and file work on its worker thread (copy,
// unpack, patch, run, ask). Everything it writes or deletes has to be below the Burner's folder.

// ======== the games on this PC, for its scripts ========

// Main thread: what the other sources found installed.
library_snapshot :: proc() -> (out: [dynamic]^Game) {
	for s in sources {
		if !s.enabled || s.mods do continue
		for g in s.games do if game_installed(g) do append(&out, game_clone(g))
	}
	return
}

mods_source :: proc() -> ^Source {
	for s in sources do if s.mods && s.enabled do return s
	return nil
}

library_seen: u64
library_gen := -1

// Main thread, every frame: the catalog is read once the other sources are done, and again when the
// games on this PC change (which mods can be installed depends on them).
poll_mods :: proc() {
	poll_ask()
	s := mods_source()
	if s == nil || install.active || library_gen == catalog_gen || source_busy(s) do return
	h: u64 = 14695981039346656037
	for o in sources {
		if o.mods || !o.enabled do continue
		if source_busy(o) do return
		for g in o.games do if game_installed(g) {
			for v in ([]string{g.title, g.path, g.exe, DRM_KEYS[g.drm], len(g.roms) > 0 ? g.roms[0] : ""}) do h = hash.fnv64a(transmute([]u8)v, h)
		}
	}
	library_gen = catalog_gen
	if h == library_seen && s.listed do return
	library_seen = h
	start_task(s, .List)
}

// The folder (or ROM) of a port or mod is also seen by the source that reads Saber's folders: it's
// shown once, as the mod.
mods_paths :: proc() -> map[string]bool {
	out := make(map[string]bool, context.temp_allocator)
	for s in sources do if s.mods && s.enabled do for g in s.games {
		p := g.path
		if p == "" && len(g.roms) > 0 do p = parent_dir(g.roms[0])
		if p != "" do out[strings.to_lower(p, context.temp_allocator)] = true
	}
	return out
}

is_mods_path :: proc(paths: map[string]bool, g: ^Game) -> bool {
	if len(paths) == 0 do return false
	if g.path != "" && strings.to_lower(g.path, context.temp_allocator) in paths do return true
	return len(g.roms) > 0 && strings.to_lower(parent_dir(g.roms[0]), context.temp_allocator) in paths
}

// ======== questions ========

Ask_State :: enum i32 {
	None,
	Waiting, // the worker waits for the user
	Answered,
}

// One at a time: only the running install asks.
ask: struct {
	state:   Ask_State,
	text:    string,
	options: [dynamic]string, // "name" or "name\tdescription"
	answer:  int,             // 1..n, 0 = dismissed
}

// Worker: waits for the answer.
ask_user :: proc(text: string, options: []string) -> int {
	delete(ask.text)
	for o in ask.options do delete(o)
	clear(&ask.options)
	ask.text = strings.clone(text)
	for o in options do append(&ask.options, strings.clone(o))
	ask.answer = 0
	sync.atomic_store(&ask.state, .Waiting)
	for sync.atomic_load(&ask.state) == .Waiting {
		if sync.atomic_load(&install.cancel) {
			sync.atomic_store(&ask.state, .None)
			return 0
		}
		time.sleep(40 * time.Millisecond)
	}
	sync.atomic_store(&ask.state, .None)
	return ask.answer
}

poll_ask :: proc() {
	waiting := sync.atomic_load(&ask.state) == .Waiting
	if waiting && modal == .None do modal = .Ask
	if !waiting && modal == .Ask do modal = .None
}

ask_answer :: proc(i: int) {
	ask.answer = i
	sync.atomic_store(&ask.state, .Answered)
	modal = .None
}

// ======== files ========

full_path :: proc(p: string) -> string {
	buf: [2048]u16
	n := win.GetFullPathNameW(win.utf8_to_wstring(p), len(buf), cstring16(raw_data(buf[:])), nil)
	if n == 0 || n >= len(buf) do return ""
	return strings.trim_right(w2s(buf[:n]), "\\")
}

// Full path of p when it's below the Burner's folder.
own_path :: proc(p: string) -> (full: string, ok: bool) {
	if p == "" do return "", false
	full = full_path(p)
	root := full_path(app_dir)
	if len(full) <= len(root) + 1 || !strings.equal_fold(full[:len(root)], root) || full[len(root)] != '\\' do return "", false
	return full, true
}

// Folders a script may delete: a game of Saber's library or something of the Burner's, never the
// library folders themselves.
removable_dir :: proc(p: string) -> (full: string, ok: bool) {
	full = own_path(p) or_return
	parts := strings.split(full[len(full_path(app_dir)) + 1:], "\\", context.temp_allocator)
	switch strings.to_lower(parts[0], context.temp_allocator) {
	case "games": return full, len(parts) >= 2
	case "games_roms": return full, len(parts) >= 3
	case "burner": return full, len(parts) >= 3 && (strings.equal_fold(parts[1], "stage") || strings.equal_fold(parts[1], "downloads"))
	}
	return "", false
}

Copy_Into :: struct {
	src, dst: string,
	total:    i64,
	err:      string,
}

// A file or a folder's contents to dst, with the install's progress; stops when it's cancelled.
copy_into :: proc(src, dst: string) -> string {
	ctx := Copy_Into{src = strings.trim_right(src, "\\/"), dst = strings.trim_right(dst, "\\/")}
	if !os.exists(src) do return fmt.tprintf("%s isn't there", src)
	if !os.is_dir(src) {
		sync.atomic_store(&install.done, 0)
		sync.atomic_store(&install.total, max(file_size(src), 0))
		make_dirs(parent_dir(ctx.dst))
		return copy_blocks(ctx.src, ctx.dst)
	}
	walk_dir(ctx.src, proc(path: string, is_dir: bool, user: rawptr) -> bool {
		if !is_dir do (^Copy_Into)(user).total += max(file_size(path), 0)
		return true
	}, &ctx)
	sync.atomic_store(&install.done, 0)
	sync.atomic_store(&install.total, ctx.total)
	make_dirs(ctx.dst)
	walk_dir(ctx.src, proc(path: string, is_dir: bool, user: rawptr) -> bool {
		x := (^Copy_Into)(user)
		if x.err != "" do return false
		to := strings.concatenate({x.dst, path[len(x.src):]})
		defer delete(to)
		if is_dir do make_dirs(to)
		else do x.err = copy_blocks(path, to)
		return x.err == ""
	}, &ctx)
	return ctx.err
}

copy_blocks :: proc(src, dst: string) -> string {
	in_, e1 := os.open(src)
	if e1 != nil do return fmt.tprintf("Could not read %s", src)
	defer os.close(in_)
	clear_attrs(dst)
	out, e2 := os.open(dst, {.Write, .Create, .Trunc})
	if e2 != nil do return fmt.tprintf("Could not write %s", dst)
	defer os.close(out)
	buf := make([]u8, 4 << 20)
	defer delete(buf)
	for {
		if sync.atomic_load(&install.cancel) do return CANCELLED
		n, rerr := os.read(in_, buf)
		if n > 0 {
			w, werr := os.write(out, buf[:n])
			if werr != nil || w != n do return fmt.tprintf("Could not write %s (is the disk full?)", dst)
			sync.atomic_add(&install.done, i64(n))
		}
		if rerr != nil && rerr != .EOF do return fmt.tprintf("Could not read %s", src)
		if n <= 0 do break
	}
	return ""
}

// ======== programs ========

// Runs a program without a window and waits for it; cancelling stops it. A program that wants
// administrator rights goes through Windows' own prompt.
run_hidden :: proc(exe, args, dir: string, stoppable: bool) -> (code: u32, err: string) {
	si := win.STARTUPINFOW{cb = size_of(win.STARTUPINFOW), dwFlags = win.STARTF_USESHOWWINDOW, wShowWindow = 1}
	pi: win.PROCESS_INFORMATION
	cmd := win.utf8_to_wstring(fmt.tprintf("\"%s\" %s", exe, args))
	if !win.CreateProcessW(win.utf8_to_wstring(exe), cmd, nil, nil, false, win.CREATE_NO_WINDOW, nil, dir != "" ? win.utf8_to_wstring(dir) : nil, &si, &pi) {
		why := win.GetLastError()
		if why == 740 { // needs elevation
			if c, ok := run_wait(exe, args); ok do return c, ""
			return 0, "The program didn't start (was the permission prompt declined?)"
		}
		return 0, fmt.tprintf("Could not start %s (error %d)", exe, why)
	}
	defer win.CloseHandle(pi.hProcess)
	win.CloseHandle(pi.hThread)
	for win.WaitForSingleObject(pi.hProcess, 100) == win.WAIT_TIMEOUT {
		if stoppable && sync.atomic_load(&install.cancel) {
			win.TerminateProcess(pi.hProcess, 1)
			win.WaitForSingleObject(pi.hProcess, 5000)
			return 1, CANCELLED
		}
	}
	win.GetExitCodeProcess(pi.hProcess, &code)
	return code, ""
}

find_7zip :: proc() -> string {
	for v in ([]string{"ProgramW6432", "ProgramFiles", "ProgramFiles(x86)"}) {
		d := os.get_env(v, context.temp_allocator)
		if p := fmt.tprintf("%s\\7-Zip\\7z.exe", d); d != "" && os.exists(p) do return p
	}
	p := fmt.tprintf("%s\\apps\\7-Zip\\7z.exe", app_dir)
	return os.exists(p) ? p : ""
}

// "zip", "7z", "rar" from its first bytes; "" = not an archive
archive_kind :: proc(path: string) -> string {
	f, err := os.open(path)
	if err != nil do return ""
	defer os.close(f)
	b: [8]u8
	n, _ := os.read(f, b[:])
	head := string(b[:max(n, 0)])
	switch {
	case strings.has_prefix(head, "PK\x03\x04"): return "zip"
	case strings.has_prefix(head, "7z\xbc\xaf\x27\x1c"): return "7z"
	case strings.has_prefix(head, "Rar!\x1a\x07"): return "rar"
	}
	return ""
}

// Windows' tar.exe reads zip (and newer ones 7z and rar); 7-Zip, when it's installed, everything.
unpack_archive :: proc(archive, dest: string) -> string {
	kind := archive_kind(archive)
	if kind == "" do return "not an archive"
	make_dirs(dest)
	tar := fmt.tprintf("%s\\System32\\tar.exe", os.get_env("SystemRoot", context.temp_allocator))
	seven := find_7zip()
	if kind == "zip" && os.exists(tar) || seven == "" {
		code, err := run_hidden(tar, fmt.tprintf("-xf \"%s\" -C \"%s\"", archive, dest), "", true)
		if err == CANCELLED || err == "" && code == 0 do return err
		if seven == "" do return kind == "zip" ? "the archive is damaged" : "Install 7-Zip (7-zip.org) and try again: it's needed for this download."
	}
	code, err := run_hidden(seven, fmt.tprintf("x -y -bd \"-o%s\" \"%s\"", dest, archive), "", true)
	if err != "" do return err
	return code > 1 ? fmt.tprintf("7-Zip couldn't unpack it (exit code %d)", code) : ""
}

// ======== Lua API ========

register_mods_api :: proc(L: ^lua_State) {
	lua_register(L, "Library", lua_Library)
	lua_register(L, "Ask", lua_Ask)
	lua_register(L, "Phase", lua_Phase)
	lua_register(L, "Exists", lua_Exists)
	lua_register(L, "List_Dir", lua_List_Dir)
	lua_register(L, "List_Dirs", lua_List_Dirs)
	lua_register(L, "Make_Dir", lua_Make_Dir)
	lua_register(L, "Remove_Dir", lua_Remove_Dir)
	lua_register(L, "Copy_Path", lua_Copy_Path)
	lua_register(L, "Fetch_File", lua_Fetch_File)
	lua_register(L, "Unpack", lua_Unpack)
	lua_register(L, "Run_Hidden", lua_Run_Hidden)
	lua_register(L, "Patch_File", lua_Patch_File)
	lua_register(L, "Crc32_File", lua_Crc32_File)
	lua_register(L, "Disk_Free", lua_Disk_Free)
}

// true, or nil + error
lua_done :: proc(L: ^lua_State, err: string) -> c.int {
	if err != "" do return lua_fail(L, err)
	lua_pushboolean(L, 1)
	return 1
}

// The games on this PC, as list() of the other sources gave them.
lua_Library :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	lua_createtable(L, 0, 0)
	if cur_task != nil do for g, i in cur_task.library {
		push_game(L, g)
		lua_rawseti(L, -2, i64(i + 1))
	}
	return 1
}

// Ask(text, options): the picked one's number, nil when it was dismissed. "name\tdescription".
lua_Ask :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	opts := make([dynamic]string, context.temp_allocator)
	if lua_type(L, 2) == LUA_TTABLE do for i in 1 ..= i64(lua_rawlen(L, 2)) {
		lua_rawgeti(L, 2, i)
		append(&opts, strings.clone(lua_string(L, -1), context.temp_allocator))
		lua_pop(L, 1)
	}
	if len(opts) == 0 do append(&opts, "OK")
	i := cur_task != nil && task_beside(cur_task.kind) ? ask_user(opt_str(L, 1), opts[:]) : 0
	if i == 0 do lua_pushnil(L)
	else do lua_pushinteger(L, i64(i))
	return 1
}

// Phase(text): what the progress line says. Raises when the user cancelled.
lua_Phase :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	install_phase(opt_str(L, 1))
	if !sync.atomic_load(&install.cancel) do return 0
	lua_push_str(L, CANCELLED)
	return lua_error(L)
}

lua_Exists :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	lua_pushboolean(L, os.exists(opt_str(L, 1)) ? 1 : 0)
	return 1
}

list_names :: proc(L: ^lua_State, dirs: bool) -> c.int {
	lua_createtable(L, 0, 0)
	n: i64
	for e in list_dir(opt_str(L, 1)) do if e.is_dir == dirs {
		n += 1
		lua_push_str(L, e.name)
		lua_rawseti(L, -2, n)
	}
	return 1
}

lua_List_Dir :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	return list_names(L, false)
}

lua_List_Dirs :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	return list_names(L, true)
}

lua_Make_Dir :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	p, ok := own_path(opt_str(L, 1))
	if !ok do return lua_fail(L, "outside the Burner's folder")
	make_dirs(p)
	return lua_done(L, os.is_dir(p) ? "" : fmt.tprintf("could not make %s", p))
}

lua_Remove_Dir :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	p, ok := removable_dir(opt_str(L, 1))
	if !ok do return lua_fail(L, "not a folder the Burner may delete")
	return lua_done(L, delete_tree(p) ? "" : fmt.tprintf("Could not delete everything in %s. Is it open or running?", p))
}

// Copy_Path(from, to): a file, or everything in a folder
lua_Copy_Path :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	to, ok := own_path(opt_str(L, 2))
	if !ok do return lua_fail(L, "outside the Burner's folder")
	return lua_done(L, copy_into(full_path(opt_str(L, 1)), to))
}

// Fetch_File(url, path)
lua_Fetch_File :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	path, ok := own_path(opt_str(L, 2))
	if !ok do return lua_fail(L, "outside the Burner's folder")
	make_dirs(parent_dir(path))
	os.remove(fmt.tprintf("%s.part", path))
	return lua_done(L, http_download(opt_str(L, 1), path, "", 0, download_tick))
}

lua_Unpack :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	to, ok := own_path(opt_str(L, 2))
	if !ok do return lua_fail(L, "outside the Burner's folder")
	return lua_done(L, unpack_archive(full_path(opt_str(L, 1)), to))
}

// Run_Hidden(exe, args, dir): exit code, or nil + error. It can't be cancelled: it may be in the
// middle of changing files.
lua_Run_Hidden :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	install.cancellable = false
	code, err := run_hidden(full_path(opt_str(L, 1)), opt_str(L, 2), opt_str(L, 3), false)
	install.cancellable = true
	if err != "" do return lua_fail(L, err)
	lua_pushinteger(L, i64(i32(code)))
	return 1
}

// Patch_File(rom, patch, out)
lua_Patch_File :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	out, ok := own_path(opt_str(L, 3))
	if !ok do return lua_fail(L, "outside the Burner's folder")
	rom, e1 := os.read_entire_file(opt_str(L, 1), context.allocator)
	if e1 != nil do return lua_fail(L, "could not read the ROM")
	defer delete(rom)
	patch, e2 := os.read_entire_file(opt_str(L, 2), context.allocator)
	if e2 != nil do return lua_fail(L, "could not read the patch")
	defer delete(patch)
	data, err := apply_patch(rom, patch)
	if err != "" do return lua_fail(L, err)
	defer delete(data)
	make_dirs(parent_dir(out))
	return lua_done(L, write_file(out, data) ? "" : fmt.tprintf("could not write %s", out))
}

// Crc32_File(path): lower-case hex without a 512-byte copier header, whether it had one; nil when
// it can't be read
lua_Crc32_File :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	data, err := os.read_entire_file(opt_str(L, 1), context.allocator)
	if err != nil do return lua_fail(L, "could not read the file")
	defer delete(data)
	headered := len(data) % 1024 == 512
	lua_push_str(L, fmt.tprintf("%08x", hash.crc32(headered ? data[512:] : data)))
	lua_pushboolean(L, headered ? 1 : 0)
	return 2
}

// Disk_Free(): free bytes on the drive the games go to
lua_Disk_Free :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	avail, total, free: u64
	GetDiskFreeSpaceExW(win.utf8_to_wstring(app_dir), &avail, &total, &free)
	lua_pushinteger(L, i64(avail))
	return 1
}
