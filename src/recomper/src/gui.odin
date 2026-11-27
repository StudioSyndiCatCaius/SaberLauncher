// Standalone GUI: pick a game from the catalog, then one of its recomps (game packs grouped by
// pack.ini `game`, or a module = any game of its platform), find a ROM for it (search a folder,
// Browse or drag & drop), choose the output folder, Install / Recompile.
package saber_recomp

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:thread"
import rl "vendor:raylib"

Text_Field :: struct {
	buf:  [512]u8,
	edit: bool,
}

field_set :: proc(f: ^Text_Field, s: string) {
	f.buf = {}
	copy(f.buf[:len(f.buf) - 1], s)
}

field_str :: proc(f: ^Text_Field) -> string {
	return strings.clone(string(cstring(&f.buf[0])), context.temp_allocator)
}

field :: proc(r: rl.Rectangle, f: ^Text_Field) {
	if rl.GuiTextBox(r, cstring(&f.buf[0]), i32(len(f.buf)), f.edit) do f.edit = !f.edit
}

// <APP>/games when this exe lives inside a Saber install (e.g. APP/channels/SaberRecomper/bin)
find_saber_games :: proc() -> string {
	dir := exe_dir()
	for _ in 0 ..< 5 {
		if os.is_file(pjoin(dir, "Saber.exe")) {
			return pjoin(dir, "games")
		}
		parent := filepath.dir(dir)
		if parent == dir do break
		dir = parent
	}
	return ""
}

gui_run :: proc() {
	rl.SetConfigFlags({.WINDOW_RESIZABLE, .VSYNC_HINT, .MSAA_4X_HINT})
	rl.SetTraceLogLevel(.WARNING)
	rl.InitWindow(960, 640, "Saber Recomper")
	defer rl.CloseWindow()
	rl.SetWindowMinSize(720, 480)
	rl.SetTargetFPS(60)

	FONT_SIZE :: 20
	font_path := "C:/Windows/Fonts/segoeui.ttf"
	if os.is_file(font_path) {
		font := rl.LoadFontEx(strings.clone_to_cstring(font_path, context.temp_allocator), FONT_SIZE * 2, nil, 0)
		rl.SetTextureFilter(font.texture, .BILINEAR)
		rl.GuiSetFont(font)
	}
	rl.GuiSetStyle(.DEFAULT, i32(rl.GuiDefaultProperty.TEXT_SIZE), FONT_SIZE)

	rom, title, out, odin: Text_Field
	saber_games := find_saber_games()
	packs := load_packs()
	out_default := ini_get(config_path(), "out")
	if out_default == "" do out_default = saber_games != "" ? saber_games : pjoin(exe_dir(), "output")
	field_set(&out, out_default)
	if p, ok := find_odin(""); ok do field_set(&odin, p)

	// catalog: games (packs grouped by pack.ini `game`), then one entry per module (any game of its
	// platform); each game lists its recomps
	Entry :: struct {title, sub: string, pack: Maybe(Pack), exts: []string, module_id: string}
	Game :: struct {title, sub: string, recomps: [dynamic]Entry}
	catalog: [dynamic]Game
	for p in packs {
		gi := -1
		for g, i in catalog do if g.title == p.game do gi = i
		if gi < 0 {
			append(&catalog, Game{title = p.game, sub = fmt.aprintf("%s game", strings.to_upper(p.platform))})
			gi = len(catalog) - 1
		}
		append(&catalog[gi].recomps, Entry{p.name, fmt.aprintf("game pack  -  %s", p.source), p, p.exts, ""})
	}
	for &g in catalog do if len(g.recomps) > 1 do g.sub = fmt.aprintf("%s  -  %d recomps", g.sub, len(g.recomps))
	for m in MODULES {
		g := Game{title = fmt.aprintf("%s games", m.name), sub = "any game"}
		append(&g.recomps, Entry{fmt.aprintf("%s Recompiler", m.name), "recompiles any ROM to Odin (needs odin.exe)", nil, m.exts, m.id})
		append(&catalog, g)
	}
	sel, sel_rc := -1, -1
	find_msg := ""

	// search dir for ROMs of catalog[i]; fills the ROM field with the first hit
	search :: proc(e: Entry, dir: string, rom: ^Text_Field, msg: ^string) {
		hits := find_roms(slice_of(dir), e.pack, e.exts, 50)
		if len(hits) == 0 {
			msg^ = fmt.aprintf("No ROM for %s in %s", e.title, dir)
			return
		}
		field_set(rom, hits[0])
		msg^ = len(hits) == 1 ? fmt.aprintf("Found %s", hits[0]) : fmt.aprintf("Found %d ROMs, using %s (Browse to pick another)", len(hits), filepath.base(hits[0]))
		ini_set(config_path(), "rom_dir", dir)
	}

	job: ^Job
	worker: ^thread.Thread
	last_rom := ""

	BG :: rl.Color{24, 28, 44, 255}
	ACCENT :: rl.Color{90, 170, 255, 255}

	for !rl.WindowShouldClose() {
		free_all(context.temp_allocator)
		busy := job != nil && job_state(job) == .Running

		if rl.IsFileDropped() {
			files := rl.LoadDroppedFiles()
			if files.count > 0 do field_set(&rom, string(files.paths[0]))
			rl.UnloadDroppedFiles(files)
		}
		// new ROM -> suggest a title
		if r := field_str(&rom); r != last_rom {
			last_rom = strings.clone(r)
			if r != "" do field_set(&title, title_from_path(r))
		}

		W := f32(rl.GetScreenWidth())
		h := f32(rl.GetScreenHeight())
		rl.BeginDrawing()
		rl.ClearBackground(BG)
		rl.DrawRectangleGradientH(0, 0, i32(W), 64, {40, 80, 160, 255}, {120, 60, 170, 255})
		gui_text("SABER RECOMP", 24, 14, 32, rl.WHITE)
		gui_text("static recompiler for Saber Game Launcher", 270, 26, 18, {220, 230, 255, 200})

		// sidebar: the catalog
		SIDE :: 260
		rl.DrawRectangleRounded({16, 80, SIDE, h - 96}, 0.03, 8, {0, 0, 0, 60})
		gui_text("GAMES", 32, 90, 16, {150, 165, 200, 255})
		if busy do rl.GuiLock()
		for e, i in catalog {
			r := rl.Rectangle{24, 118 + f32(i) * 64, SIDE - 16, 58}
			hot := rl.CheckCollisionPointRec(rl.GetMousePosition(), r)
			rl.DrawRectangleRounded(r, 0.2, 8, i == sel ? rl.Color{70, 110, 220, 200} : hot ? rl.Color{255, 255, 255, 25} : rl.Color{0, 0, 0, 0})
			gui_text(e.title, r.x + 12, r.y + 6, 20, rl.WHITE)
			gui_text(e.sub, r.x + 12, r.y + 32, 16, {170, 185, 210, 255})
			if hot && rl.IsMouseButtonPressed(.LEFT) && !busy && sel != i {
				sel, sel_rc = i, -1
				field_set(&rom, "")
				find_msg = ""
			}
		}
		if busy do rl.GuiUnlock()

		x, y: f32 = 24 + SIDE + 8, 88
		w := W - SIDE - 8
		if sel < 0 {
			gui_text("Pick a game on the left, then one of its recomps, then find a ROM for it.", x + 8, y + 8, 22, {220, 230, 255, 255})
			gui_text("Game packs need the exact ROM they were made for; recompilers take any game of their platform.", x + 8, y + 44, 18, {170, 185, 210, 255})
			rl.EndDrawing()
			continue
		}
		game := catalog[sel]

		// the game's recomps: pick one
		gui_text(game.title, x + 8, y, 28, rl.WHITE)
		y += 40
		gui_text(len(game.recomps) > 1 ? "RECOMPS  -  pick one to install" : "RECOMP  -  pick it to install", x + 8, y, 16, {150, 165, 200, 255})
		y += 26
		{
			CW :: 320
			cx := x
			if busy do rl.GuiLock()
			for rc, i in game.recomps {
				if cx + CW > W - 24 {cx = x; y += 76}
				r := rl.Rectangle{cx, y, CW, 66}
				hot := rl.CheckCollisionPointRec(rl.GetMousePosition(), r)
				rl.DrawRectangleRounded(r, 0.2, 8, i == sel_rc ? rl.Color{70, 110, 220, 220} : hot ? rl.Color{255, 255, 255, 35} : rl.Color{0, 0, 0, 60})
				if i == sel_rc do rl.DrawRectangleRoundedLinesEx(r, 0.2, 8, 2, ACCENT)
				gui_text(rc.title, r.x + 14, r.y + 8, 20, rl.WHITE)
				gui_text(rc.sub, r.x + 14, r.y + 36, 16, {170, 185, 210, 255})
				if hot && rl.IsMouseButtonPressed(.LEFT) && !busy && sel_rc != i {
					sel_rc = i
					field_set(&rom, "")
					find_msg = ""
					// look in the last searched folder right away
					if d := ini_get(config_path(), "rom_dir"); d != "" do search(rc, d, &rom, &find_msg)
				}
				cx += CW + 12
			}
			if busy do rl.GuiUnlock()
			y += 86
		}
		if sel_rc < 0 {
			rl.EndDrawing()
			continue
		}
		cur := game.recomps[sel_rc]
		LW :: 130
		row :: proc(x: f32, y: ^f32, label: string) -> f32 {
			gui_text(label, x, y^ + 6, 20, {200, 210, 230, 255})
			yy := y^
			y^ += 48
			return yy
		}
		if busy do rl.GuiLock()

		ry := row(x, &y, "ROM")
		field({x + LW, ry, w - LW - 48 - 280, 36}, &rom)
		if rl.GuiButton({x + w - 48 - 270, ry, 140, 36}, "Find in folder...") {
			if d, ok := pick_folder_dialog(fmt.tprintf("Search a folder for %s", cur.title)); ok do search(cur, d, &rom, &find_msg)
		}
		if rl.GuiButton({x + w - 48 - 120, ry, 120, 36}, "Browse...") {
			exts := strings.builder_make(context.temp_allocator)
			for e in cur.exts do fmt.sbprintf(&exts, "*%s;", e)
			if p, ok := open_file_dialog("Choose a ROM", fmt.tprintf("ROMs|%s|All files|*.*", strings.to_string(exts))); ok do field_set(&rom, p)
		}
		ry = row(x, &y, "Title")
		field({x + LW, ry, w - LW - 48, 36}, &title)
		ry = row(x, &y, "Output")
		field({x + LW, ry, w - LW - 48 - (saber_games != "" ? 170 : 0), 36}, &out)
		if saber_games != "" && rl.GuiButton({x + w - 48 - 160, ry, 160, 36}, "Saber Library") do field_set(&out, saber_games)
		ry = row(x, &y, "Odin")
		field({x + LW, ry, w - LW - 48, 36}, &odin)

		// what this recomp needs
		mod_text := find_msg
		if mod_text == "" {
			if p, is_pack := cur.pack.?; is_pack {
				mod_text = fmt.tprintf("%s needs one of the ROMs it was made for (%s); it's checked by its hash. Find it in a folder, Browse or drop it here.", p.title, strings.join(p.exts, " ", context.temp_allocator))
			} else {
				mod_text = fmt.tprintf("Any %s ROM. Find one in a folder, Browse or drop it here.", strings.join(cur.exts, " ", context.temp_allocator))
			}
		}
		gui_text(mod_text, x + LW, y, 18, {170, 185, 210, 255})
		y += 36

		_, is_pack := cur.pack.?
		if rl.GuiButton({x, y, 200, 44}, busy ? "Working..." : is_pack ? "#131# Install" : "#131# Recompile") && !busy {
			if job != nil && worker != nil {thread.destroy(worker); worker = nil}
			job = new(Job)
			job.rom_path = strings.clone(field_str(&rom))
			job.title = strings.clone(field_str(&title))
			job.out_root = strings.clone(field_str(&out))
			job.odin = strings.clone(field_str(&odin))
			if p, ok := cur.pack.?; ok do job.pack_id = p.id
			job.module_id = cur.module_id
			ini_set(config_path(), "out", job.out_root)
			if job.odin != "" do ini_set(config_path(), "odin", job.odin)
			worker = thread.create_and_start_with_data(job, proc(p: rawptr) {run_job((^Job)(p))})
		}
		done := job != nil && job_state(job) == .Done
		if !done do rl.GuiDisable()
		if rl.GuiButton({x + 216, y, 140, 44}, "#131# Play") && done do run_detached(job.exe)
		if rl.GuiButton({x + 372, y, 180, 44}, "#1# Open Folder") && done do shell_open(job.game_dir)
		rl.GuiEnable()
		if busy do rl.GuiUnlock()
		y += 60

		// progress + log
		prog: f32 = 0
		if job != nil {
			sync.mutex_lock(&job.mu)
			prog = job.progress
			col := job.state == .Error ? rl.Color{255, 110, 110, 255} : job.state == .Done ? rl.Color{120, 230, 150, 255} : ACCENT
			rl.DrawRectangleRounded({x, y, w - 48, 10}, 1, 8, {255, 255, 255, 30})
			rl.DrawRectangleRounded({x, y, (w - 48) * prog, 10}, 1, 8, col)
			y += 24
			rl.DrawRectangleRounded({x, y, w - 48, h - y - 20}, 0.02, 8, {0, 0, 0, 70})
			ly := y + 10
			lines := job.log[:]
			max_lines := int((h - y - 40) / 24)
			if len(lines) > max_lines do lines = lines[len(lines) - max_lines:]
			for l in lines {
				for part in strings.split_lines(l, context.temp_allocator) {
					c := strings.has_prefix(l, "Error") ? rl.Color{255, 140, 140, 255} : rl.Color{215, 225, 240, 255}
					gui_text(part, x + 12, ly, 18, c)
					ly += 24
				}
			}
			sync.mutex_unlock(&job.mu)
		}
		rl.EndDrawing()
	}
}

gui_text :: proc(s: string, x, y, size: f32, col: rl.Color) {
	rl.DrawTextEx(rl.GuiGetFont(), strings.clone_to_cstring(s, context.temp_allocator), {x, y}, size, 1, col)
}

run_detached :: proc(exe: string) {
	shell_open(exe)
}
