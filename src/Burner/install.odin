package burner

import "base:runtime"
import "core:c"
import "core:crypto/legacy/md5"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import win "core:sys/windows"
import rl "vendor:raylib"

// Installing a game from Browse. The source's install(self, game) runs on its own worker: it either
// hands over to the store's app (Steam) and returns "external", or downloads the installer into
// DOWNLOAD_DIR and runs it (GOG). One install at a time; its progress shows in Browse and the header.

Install :: struct {
	mu:          sync.Mutex, // guards phase
	active:      bool,
	cancel:      bool,
	cancellable: bool, // not while the installer itself runs
	source, id:  string,
	title:       string,
	phase:       string,
	done, total: i64, // bytes of the current file, total 0 = unknown
}

install: Install

// Steam was asked to install something: look again when the user comes back to this window.
external_wait: ^Source

download_dir :: proc(source_id: string) -> string {
	return data_path("downloads", source_id)
}

start_install :: proc(g: ^Game, kind := Task_Kind.Install) {
	s := source_by_id(g.source)
	if s == nil || !s.has_install || install.active do return
	delete(install.source); delete(install.id); delete(install.title)
	install.source, install.id, install.title = strings.clone(g.source), strings.clone(g.id), strings.clone(g.title)
	install.active, install.cancellable = true, true
	sync.atomic_store(&install.cancel, false)
	install_phase("Starting")
	if !start_task(s, kind, game = g) do install.active = false
}

installing :: proc(g: ^Game) -> bool {
	return install.active && install.source == g.source && install.id == g.id
}

install_phase :: proc(text: string, total: i64 = 0) {
	sync.guard(&install.mu)
	delete(install.phase)
	install.phase = strings.clone(text)
	sync.atomic_store(&install.done, 0)
	sync.atomic_store(&install.total, total)
}

// "Downloading 2 of 3  ·  1.2 GB of 4.0 GB" and how far (-1 = unknown).
install_progress :: proc() -> (text: string, frac: f32) {
	sync.guard(&install.mu)
	done, total := sync.atomic_load(&install.done), sync.atomic_load(&install.total)
	text = strings.clone(install.phase, context.temp_allocator)
	if total <= 0 do return text, -1
	return fmt.tprintf("%s · %s of %s", text, fmt_size(u64(done)), fmt_size(u64(total))), f32(f64(done) / f64(total))
}

// Main thread: the install task ended.
finish_install :: proc(t: ^Task) {
	install.active = false
	switch {
	case t.err != "":
		if strings.contains(t.err, CANCELLED) {
			if t.src.mods {
				set_status(fmt.tprintf("Stopped installing %s.", t.game.title), COL_WARN)
				relist_mods(t.src)
			} else do set_status(fmt.tprintf("Stopped installing %s. The download continues where it left off next time.", t.game.title), COL_WARN)
			return
		}
		source_log(t.src, fmt.tprintf("error: %s", t.err))
		set_status(fmt.tprintf("%s: %s", t.game.title, script_error(t.err)), COL_DANGER)
		// it can fail after the files are in place
		if t.src.mods do relist_mods(t.src)
	case t.external:
		external_wait = t.src
		set_status(fmt.tprintf("%s is taking it from here. %s shows up in Installed when it's done.", t.src.name, t.game.title), COL_OK)
	case:
		set_status(fmt.tprintf("Installed %s", t.game.title), COL_OK)
		if t.kind == .Remove {
			set_status(fmt.tprintf("Removed %s", t.game.title), COL_OK)
			// its burn setup points at files that are gone
			if m := game_is_mine(t.game); m != nil {
				if my_cur == m do my_cur, editing = nil, false
				delete_my_game(m)
			}
		}
		if t.src.mods do relist_mods(t.src)
		else do start_task(t.src, .List)
	}
}

// Saber's folders have one more or less, too.
relist_mods :: proc(mods: ^Source) {
	start_task(mods, .List)
	for id in ([]string{"saber", "roms"}) do if s := source_by_id(id); s != nil && s.enabled do start_task(s, .List)
}

// "gog.lua:12: Log in first" -> "Log in first"
script_error :: proc(err: string) -> string {
	s := first_line(err)
	if i := strings.index(s, ".lua:"); i >= 0 {
		rest := s[i + 5:]
		if j := strings.index(rest, ": "); j >= 0 do return rest[j + 2:]
	}
	return s
}

// Main thread, every frame: coming back from the store's app re-reads what's installed.
poll_external :: proc() {
	@(static) focused_before := true
	now := rl.IsWindowFocused()
	if now && !focused_before && external_wait != nil do start_task(external_wait, .List)
	focused_before = now
}

// ======== Lua API ========

register_install_api :: proc(L: ^lua_State) {
	lua_register(L, "Http_Download", lua_Http_Download)
	lua_register(L, "File_Md5", lua_File_Md5)
	lua_register(L, "File_Delete", lua_File_Delete)
	lua_register(L, "Run_Installer", lua_Run_Installer)
}

// Scripts only write, delete and run inside their own download folder.
download_path :: proc(name: string) -> (path: string, ok: bool) {
	if cur_task == nil do return "", false
	clean := sanitize_name(name)
	if clean == "" || clean != name do return "", false
	return fmt.tprintf("%s\\%s", download_dir(cur_task.src.id), clean), true
}

lua_fail :: proc(L: ^lua_State, msg: string) -> c.int {
	lua_pushnil(L)
	lua_push_str(L, msg)
	return 2
}

// Http_Download(url, file name, size, phase text): full path, or nil + error. A file of that size
// already there is kept; a partial one is continued.
lua_Http_Download :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	path, ok := download_path(opt_str(L, 2))
	if !ok do return lua_fail(L, "bad file name")
	size := lua_tointegerx(L, 3, nil)
	make_dirs(filepath.dir(path))
	install_phase(opt_str(L, 4), size)
	if size <= 0 || file_size(path) != size {
		err := http_download(opt_str(L, 1), path, "", size, download_tick)
		if err != "" do return lua_fail(L, err)
	}
	lua_push_str(L, path)
	return 1
}

download_tick :: proc(done, total: i64) -> bool {
	sync.atomic_store(&install.done, done)
	sync.atomic_store(&install.total, total)
	return !sync.atomic_load(&install.cancel)
}

// File_Md5(file name, phase text): lower-case hex, or nil + error
lua_File_Md5 :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	path, ok := download_path(opt_str(L, 1))
	if !ok do return lua_fail(L, "bad file name")
	install_phase(opt_str(L, 2), max(file_size(path), 0))
	f, err := os.open(path)
	if err != nil do return lua_fail(L, "could not read the file")
	defer os.close(f)
	ctx: md5.Context
	md5.init(&ctx)
	buf := make([]u8, 1 << 20)
	defer delete(buf)
	for {
		if sync.atomic_load(&install.cancel) do return lua_fail(L, CANCELLED)
		n, rerr := os.read(f, buf)
		if n > 0 {
			md5.update(&ctx, buf[:n])
			sync.atomic_add(&install.done, i64(n))
		}
		if n <= 0 || rerr != nil do break
	}
	sum: [16]u8
	md5.final(&ctx, sum[:])
	sb := strings.builder_make(context.temp_allocator)
	for b in sum do fmt.sbprintf(&sb, "%02x", b)
	lua_push_str(L, strings.to_string(sb))
	return 1
}

lua_File_Delete :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	path, ok := download_path(opt_str(L, 1))
	lua_pushboolean(L, ok && os.exists(path) && os.remove(path) == nil ? 1 : 0)
	return 1
}

// Run_Installer(file name, args, phase text): exit code, or nil + error. Waits; Windows asks for
// permission first when the installer needs it.
lua_Run_Installer :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	path, ok := download_path(opt_str(L, 1))
	if !ok || ext_lower(path) != ".exe" || !os.exists(path) do return lua_fail(L, "no installer to run")
	install_phase(opt_str(L, 3))
	install.cancellable = false
	code, ran := run_wait(path, opt_str(L, 2))
	if !ran do return lua_fail(L, "The installer didn't start (was the permission prompt declined?)")
	lua_pushinteger(L, i64(code))
	return 1
}

// Starts a program through the shell (so it can ask for elevation) and waits for it.
run_wait :: proc(exe, args: string) -> (code: u32, ok: bool) {
	if ShellExecuteExW == nil do return 0, false
	info := win.SHELLEXECUTEINFOW {
		cbSize       = size_of(win.SHELLEXECUTEINFOW),
		fMask        = 0x40 | 0x100, // SEE_MASK_NOCLOSEPROCESS | SEE_MASK_NOASYNC
		lpFile       = win.utf8_to_wstring(exe),
		lpParameters = win.utf8_to_wstring(args),
		nShow        = 1,
	}
	if !ShellExecuteExW(&info) || info.hProcess == nil do return 0, false
	defer win.CloseHandle(info.hProcess)
	win.WaitForSingleObject(info.hProcess, win.INFINITE)
	win.GetExitCodeProcess(info.hProcess, &code)
	return code, true
}
