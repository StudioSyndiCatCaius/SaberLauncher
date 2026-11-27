// The recompile pipeline shared by the GUI, the CLI and (through the CLI) the Saber channel:
// ROM -> module.generate -> Odin source -> odin build -> <out>/<Title>/ with a Saber saber.ini.
package saber_recomp

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:time"
import core "../core"
import chip8 "../games/chip8"

MODULES := []core.Module{chip8.MODULE}

module_for :: proc(id_or_path: string) -> (core.Module, bool) {
	for m in MODULES do if m.id == id_or_path do return m, true
	ext := strings.to_lower(filepath.ext(id_or_path), context.temp_allocator)
	for m in MODULES do for e in m.exts do if e == ext do return m, true
	return {}, false
}

State :: enum {Idle, Running, Done, Error}

Job :: struct {
	// input
	rom_path:    string,
	module_id:   string, // "" = from the extension
	pack_id:     string, // "" = any pack made for this ROM (first found)
	title:       string, // "" = from the file name
	out_root:    string, // games folder; the game goes to <out_root>/<Title>/
	odin:        string, // "" = find it
	status_path: string, // optional key=value status file (read by the Saber channel)
	// output (guarded by mu)
	mu:          sync.Mutex,
	state:       State,
	progress:    f32,
	message:     string,
	log:         [dynamic]string,
	exe:         string,
	game_dir:    string,
}

// log = false: a progress tick (copy / extract counters): updates the message + status file only, so the log
// and the console keep one line per step.
report :: proc(j: ^Job, progress: f32, msg: string, state := State.Running, log := true) {
	sync.mutex_lock(&j.mu)
	j.state, j.progress = state, progress
	j.message = strings.clone(msg)
	if log do append(&j.log, strings.clone(msg))
	sync.mutex_unlock(&j.mu)
	if !gui_mode && log do fmt.println(msg)
	if j.status_path != "" {
		st := [State]string{.Idle = "idle", .Running = "running", .Done = "done", .Error = "error"}
		text := fmt.tprintf("state=%s\nprogress=%.2f\nmessage=%s\nexe=%s\ngame_dir=%s\n", st[state], progress, one_line(msg), j.exe, j.game_dir)
		_ = os.write_entire_file(j.status_path, text)
	}
}

fail :: proc(j: ^Job, msg: string) -> bool {
	report(j, j.progress, fmt.tprintf("Error: %s", msg), .Error)
	return false
}

safe_name :: proc(s: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	for r in s {
		switch r {
		case '\\', '/', ':', '*', '?', '"', '<', '>', '|': strings.write_byte(&b, '_')
		case: if r >= ' ' do strings.write_rune(&b, r)
		}
	}
	return strings.trim_space(strings.to_string(b))
}

// "pong_2 (1990) [PD]" -> "Pong 2"
title_from_path :: proc(path: string) -> string {
	s := filepath.stem(path)
	if i := strings.index_any(s, "([{"); i > 0 do s = s[:i]
	b := strings.builder_make(context.temp_allocator)
	up := true
	for r in strings.trim_space(s) {
		r := r == '_' || r == '-' ? ' ' : r
		if up && r >= 'a' && r <= 'z' do r -= 32
		up = r == ' '
		strings.write_rune(&b, r)
	}
	return strings.to_string(b)
}

exe_dir :: proc() -> string {
	d, _ := os.get_executable_directory(context.temp_allocator)
	return d
}

// odin.exe: SaberRecomper.ini odin=, ODIN_ROOT, PATH, common install folders
find_odin :: proc(hint: string) -> (string, bool) {
	try :: proc(p: string) -> (string, bool) {
		if p == "" do return "", false
		if os.is_file(p) do return p, true
		q := pjoin(p, "odin.exe")
		if os.is_file(q) do return q, true
		return "", false
	}
	if p, ok := try(hint); ok do return p, true
	if p, ok := try(ini_get(config_path(), "odin")); ok do return p, true
	if root, ok := os.lookup_env("ODIN_ROOT", context.temp_allocator); ok {
		if p, ok2 := try(root); ok2 do return p, true
	}
	if path, ok := os.lookup_env("PATH", context.temp_allocator); ok {
		for dir in strings.split(path, ";", context.temp_allocator) {
			if p, ok2 := try(strings.trim(dir, "\" ")); ok2 do return p, true
		}
	}
	for d in ([]string{"C:/Lang/Odin", "C:/Odin", "C:/odin", "C:/Program Files/Odin"}) {
		if p, ok := try(d); ok do return p, true
	}
	return "", false
}

config_path :: proc() -> string {return pjoin(exe_dir(), "SaberRecomper.ini")}

ini_get :: proc(path, key: string) -> string {
	data, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil do return ""
	text := string(data)
	for line in strings.split_lines_iterator(&text) {
		eq := strings.index_byte(line, '=')
		if eq > 0 && strings.trim_space(line[:eq]) == key do return strings.trim_space(line[eq + 1:])
	}
	return ""
}

ini_set :: proc(path, key, value: string) {
	data, _ := os.read_entire_file(path, context.temp_allocator)
	b := strings.builder_make(context.temp_allocator)
	text := string(data)
	found := false
	for line in strings.split_lines_iterator(&text) {
		eq := strings.index_byte(line, '=')
		if eq > 0 && strings.trim_space(line[:eq]) == key {
			fmt.sbprintf(&b, "%s=%s\n", key, value)
			found = true
		} else if strings.trim_space(line) != "" {
			fmt.sbprintf(&b, "%s\n", line)
		}
	}
	if !found do fmt.sbprintf(&b, "%s=%s\n", key, value)
	_ = os.write_entire_file(path, strings.to_string(b))
}

run_job :: proc(j: ^Job) -> bool {
	start := time.now()
	report(j, 0.02, fmt.tprintf("ROM: %s", j.rom_path))
	if !os.exists(j.rom_path) do return fail(j, "can't find the ROM")

	// a prebuilt game pack for exactly this ROM wins over a generic module (packs read the file
	// themselves: disc images are never loaded whole)
	packs := load_packs(context.temp_allocator)
	if j.pack_id != "" {
		for p in packs do if p.id == j.pack_id {
			if !pack_accepts_file(p, j.rom_path) do return fail(j, fmt.tprintf("this ROM isn't the one %s (%s) was made for", p.title, p.name))
			if !install_pack(j, p, j.rom_path, j.title) do return false
			report(j, 1, fmt.tprintf("Done in %.1fs: %s", time.duration_seconds(time.since(start)), j.exe), .Done)
			return true
		}
		return fail(j, fmt.tprintf("no game pack %q", j.pack_id))
	}
	if j.module_id == "" {
		if p, found := pack_for_file(packs[:], j.rom_path); found {
			if !install_pack(j, p, j.rom_path, j.title) do return false
			report(j, 1, fmt.tprintf("Done in %.1fs: %s", time.duration_seconds(time.since(start)), j.exe), .Done)
			return true
		}
	}
	mod, ok := module_for(j.module_id != "" ? j.module_id : j.rom_path)
	if !ok {
		if pack_handles_ext(packs[:], j.rom_path) {
			if id := disc_id(j.rom_path); id != "" do return fail(j, fmt.tprintf("no game pack takes this disc (game ID %s)", id))
			data, _ := os.read_entire_file(j.rom_path, context.temp_allocator)
			return fail(j, fmt.tprintf("no game pack matches this ROM (SHA-256 %s). Packs need the exact ROM they were made for.", sha256_hex(rom_normalized(data))))
		}
		return fail(j, "no recomp module or game pack for this ROM")
	}
	rom, err := os.read_entire_file(j.rom_path, context.allocator)
	if err != nil do return fail(j, fmt.tprintf("can't read the ROM (%v)", err))
	if e := mod.check(rom); e != "" do return fail(j, e)

	odin, found := find_odin(j.odin)
	if !found do return fail(j, "odin.exe not found: install Odin, add it to PATH or set odin= in SaberRecomper.ini")

	title := j.title != "" ? j.title : title_from_path(j.rom_path)
	folder := safe_name(title)
	if folder == "" do folder = "Recomp"
	out_root := j.out_root != "" ? j.out_root : pjoin(exe_dir(), "output")
	game_dir := strings.clone(pjoin(out_root, folder))
	src_dir := pjoin(game_dir, "_Saber", "recomp", "src")
	exe_path := strings.clone(pjoin(game_dir, strings.concatenate({folder, ".exe"}, context.temp_allocator)))
	build_log := pjoin(game_dir, "_Saber", "recomp", "build.log")
	j.game_dir = game_dir

	report(j, 0.10, fmt.tprintf("Module: %s, title \"%s\"", mod.name, title))
	report(j, 0.15, "Recompiling: tracing code and translating to Odin...")
	res, gerr := mod.generate(rom, title)
	if gerr != "" do return fail(j, gerr)
	report(j, 0.30, fmt.tprintf("Translated %s", res.summary))

	os.remove_all(src_dir)
	if e := os.make_directory_all(src_dir); e != nil do return fail(j, fmt.tprintf("can't create %s (%v)", src_dir, e))
	for f in res.files {
		if e := os.write_entire_file(pjoin(src_dir, f.name), f.data); e != nil {
			return fail(j, fmt.tprintf("can't write %s (%v)", f.name, e))
		}
	}
	for f in res.extra {
		p := pjoin(game_dir, f.name)
		if !os.exists(p) do _ = os.write_entire_file(p, f.data) // keep the user's edits on a rebuild
	}

	report(j, 0.40, "Building the native exe with Odin (this takes a few seconds)...")
	os.remove(build_log)
	cmd := fmt.tprintf("\"%s\" build \"%s\" -out:\"%s\" -o:speed -subsystem:windows", odin, src_dir, exe_path)
	_ = os.write_entire_file(build_log, fmt.tprintf("> %s\n", cmd))
	code := run_hidden(cmd, build_log)
	if code != 0 {
		tail := ""
		if data, e := os.read_entire_file(build_log, context.temp_allocator); e == nil {
			s := strings.trim_space(string(data))
			tail = s[max(0, len(s) - 600):]
		}
		return fail(j, fmt.tprintf("odin build failed (exit %d), see %s\n%s", code, build_log, tail))
	}
	j.exe = exe_path

	if mod.selftest {
		report(j, 0.80, "Verifying: running the recompiled code against the interpreter (headless)...")
		st_path := pjoin(game_dir, "_Saber", "recomp", "selftest.txt")
		os.remove(st_path)
		code = run_hidden(fmt.tprintf("\"%s\" --selftest 3600 \"%s\"", exe_path, st_path), build_log)
		res_data, _ := os.read_entire_file(st_path, context.temp_allocator)
		msg := strings.trim_space(string(res_data))
		if code != 0 do return fail(j, fmt.tprintf("self-test failed (exit %d): %s", code, msg))
		report(j, 0.88, fmt.tprintf("Self-test %s", msg))
	}

	report(j, 0.90, "Writing the Saber library entry...")
	ini := fmt.tprintf(
		"[game]\ntitle=%s\ntags=recomp, %s\nexe=%s.exe\nargs=--fullscreen\nplatform_name=%s (Recomp)\nrecomp=%s\nrecomp_rom=%s\n",
		title, mod.id, folder, mod.name, mod.id, filepath.base(j.rom_path),
	)
	_ = os.write_entire_file(pjoin(game_dir, "_Saber", "saber.ini"), ini)

	report(j, 1, fmt.tprintf("Done in %.1fs: %s", time.duration_seconds(time.since(start)), exe_path), .Done)
	return true
}

job_state :: proc(j: ^Job) -> State {
	sync.mutex_lock(&j.mu)
	defer sync.mutex_unlock(&j.mu)
	return j.state
}

pjoin :: proc(elems: ..string) -> string {
	s, _ := filepath.join(elems, context.temp_allocator)
	return s
}

one_line :: proc(s: string) -> string {
	r, _ := strings.replace_all(strings.trim_space(s), "\n", " | ", context.temp_allocator)
	return r
}
