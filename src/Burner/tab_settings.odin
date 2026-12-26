package burner

import "core:fmt"
import "core:sync"
import rl "vendor:raylib"

// Settings tab: the Burner's own settings (General), then every source: its property editor (built
// from the script's `properties`), its actions and its log.

GENERAL :: -1
src_sel := GENERAL
src_list_scroll: Scroll
src_scroll: Scroll

open_source_settings :: proc(s: ^Source) {
	for o, i in sources do if o == s do src_sel = i
	src_scroll = {}
	tab = .Settings
}

draw_settings_tab :: proc(r: rl.Rectangle) {
	LIST_W :: 280
	list := rl.Rectangle{r.x, r.y, LIST_W, r.height}
	rl.DrawRectangleRec(list, COL_SIDEBAR)
	rl.DrawRectangleRec({list.x + LIST_W - 1, list.y, 1, list.height}, COL_BORDER)
	rows := rl.Rectangle{list.x + 10, list.y + 10, LIST_W - 20, list.height - 20}
	off := scroll_begin(&src_list_scroll, rows)
	y := rows.y + 4 - off
	if settings_row({rows.x, y, rows.width, 48}, "General", "", COL_MUTED, src_sel == GENERAL, true, IC_SETTINGS) {
		src_sel = GENERAL
		src_scroll = {}
	}
	y += 64
	for title, group in ([]string{"STORES", "GAME FOLDERS", "PORTS & MODS"}) {
		draw_text(title, rows.x + 12, y, 12, COL_FAINT, true)
		y += 24
		for s, i in sources {
			if (s.mods ? 2 : s.store ? 0 : 1) != group do continue
			line, col := source_state_line(s)
			if settings_row({rows.x, y, rows.width, 58}, s.name, line, col, i == src_sel, s.enabled, 0, source_busy(s)) {
				src_sel = i
				src_scroll = {}
			}
			y += 62
		}
		y += 14
	}
	scroll_end(&src_list_scroll, rows, y + off - rows.y)

	right := rl.Rectangle{r.x + LIST_W, r.y, r.width - LIST_W, r.height}
	if src_sel < 0 || src_sel >= len(sources) do draw_general_settings(right)
	else do draw_source_editor(right, sources[src_sel])
}

settings_row :: proc(r: rl.Rectangle, name, line: string, line_col: rl.Color, sel, on: bool, ic: rune = 0, busy := false) -> bool {
	h := hovered(r)
	if h do cursor = .POINTING_HAND
	a := anim(rect_id(r, 31), h || sel)
	if sel do rounded(r, 9, alpha(COL_ACCENT, 28))
	else if a > 0.01 do rounded(r, 9, alpha(COL_TEXT, u8(a * 12)))
	x := r.x + 14
	if ic != 0 {
		draw_icon(ic, x + 8, r.y + r.height / 2, 16, sel ? COL_ACCENT_HI : COL_MUTED)
		x += 28
	}
	col := on ? COL_TEXT : COL_FAINT
	if line == "" {
		draw_text_fit(name, x, r.y + (r.height - 16) / 2 - 1, 15, col, r.width - 60, true)
		return clicked(r)
	}
	draw_text_fit(name, x, r.y + 10, 15, col, r.width - 28, true)
	if busy {
		spinner(x + 6, r.y + 40, 5, COL_ACCENT)
		x += 18
	}
	draw_text_fit(line, x, r.y + 32, 12, line_col, r.x + r.width - 12 - x)
	return clicked(r)
}

draw_general_settings :: proc(r: rl.Rectangle) {
	x := r.x + 40
	w := min(r.width - 80, 860)
	y := r.y + 28
	draw_text("General", x, y, 28, COL_TEXT, true)
	y += 56
	setting :: proc(x, y, w: f32, on: ^bool, title, hint: string) {
		card({x, y, w, 76})
		draw_text(title, x + 24, y + 17, 15, COL_TEXT, true)
		draw_text_fit(hint, x + 24, y + 40, 13, COL_MUTED, w - 120)
		if toggle(x + w - 64, y + 27, on, "") do save_prefs()
	}
	setting(x, y, w, &prefs.steam_files, "Copy Steam games onto the drive", "Off: only a card for Saber is burned, and Steam plays the copy on the PC.")
	y += 90
	setting(x, y, w, &prefs.printables, "Show printables", "Opens the sticker and case tools in a game's editor.")
	y += 104

	field_label(x, y, "FOLDERS")
	y += 24
	bx := x
	for f in ([][2]string{{"Saved setups", "configs"}, {"Downloads", "downloads"}, {"Your own sources", "sources"}}) {
		bw := button_w(f[0], IC_FOLDER, 40)
		if button({bx, y, bw, 40}, f[0], .Secondary, IC_FOLDER) {
			make_dirs(data_path(f[1]))
			shell_open(data_path(f[1]))
		}
		bx += bw + 10
	}
}

source_state_line :: proc(s: ^Source) -> (string, rl.Color) {
	if s.load_error != "" do return "Script error", COL_DANGER
	if !s.enabled do return "Disabled", COL_FAINT
	sync.guard(&s.mu)
	if source_busy(s) do return fmt.tprintf("%s…", s.task_name), COL_ACCENT
	if s.error != "" do return first_line(s.error), COL_DANGER
	if s.status != "" do return s.status, COL_MUTED
	if s.has_list && s.listed do return fmt.tprintf("%d games", len(s.games)), COL_MUTED
	if s.has_list do return "Not loaded yet", COL_FAINT
	if s.has_search do return "Search only", COL_MUTED
	return "", COL_MUTED
}

draw_source_editor :: proc(r: rl.Rectangle, s: ^Source) {
	inner := rl.Rectangle{r.x + 40, r.y, min(r.width - 80, 860), r.height}
	off := scroll_begin(&src_scroll, {r.x, r.y, r.width, r.height})
	y := inner.y + 28 - off
	x := inner.x
	w := inner.width

	draw_text(s.name, x, y, 28, COL_TEXT, true)
	if toggle(x + w - 120, y + 8, &s.enabled, s.enabled ? "Enabled" : "Disabled") {
		sources_dirty = true
		if s.enabled && s.has_list && !s.listed do start_task(s, .List)
	}
	y += 42
	px := x
	px += pill(px, y, s.origin == "built-in" ? "built-in" : "override", s.origin == "built-in" ? COL_MUTED : COL_WARN, IC_FILE) + 6
	if s.has_list do px += pill(px, y, s.mods ? "ports & mods" : "library", COL_ACCENT) + 6
	if s.has_search do px += pill(px, y, "search", COL_ACCENT) + 6
	if s.has_details do px += pill(px, y, "details", COL_ACCENT) + 6
	y += 30
	if s.description != "" do y += draw_wrapped(s.description, x, y, w, 15, COL_MUTED, 6) + 8
	if s.origin != "built-in" do y += draw_wrapped(s.origin, x, y, w, 12, COL_FAINT, 2) + 4

	if s.load_error != "" {
		y += 10
		rounded({x, y, w, 90}, 10, alpha(COL_DANGER, 24))
		draw_text("The script failed to load", x + 16, y + 12, 15, COL_DANGER, true)
		draw_wrapped(s.load_error, x + 16, y + 36, w - 32, 13, COL_TEXT, 3)
		y += 100
		scroll_end(&src_scroll, {r.x, r.y, r.width, r.height}, y + off - r.y + 30)
		return
	}

	// properties
	if prop_editor_height(s) > 44 {
		y += 14
		card({x, y, w, prop_editor_height(s)})
		y = draw_prop_editor(s, x + 24, y + 22, w - 48) + 22
	}

	// actions
	busy := source_busy(s)
	if len(s.actions) > 0 || s.has_list {
		y += 18
		bx := x
		if s.has_list {
			bw := button_w("Refresh games", IC_REFRESH, 40)
			if button({bx, y, bw, 40}, "Refresh games", .Primary, IC_REFRESH, busy || !s.enabled) do start_task(s, .List, query = s.mods ? "refresh" : "")
			bx += bw + 10
		}
		for label, i in s.actions {
			bw := button_w(label, 0, 40)
			if bx + bw > x + w {
				bx = x
				y += 50
			}
			if button({bx, y, bw, 40}, label, .Secondary, 0, busy) do start_task(s, .Action, action = i)
			bx += bw + 10
		}
		y += 52
	}

	// log
	y += 10
	field_label(x, y, "LOG")
	y += 20
	log_h: f32 = 220
	rounded({x, y, w, log_h}, 10, COL_INPUT)
	rounded_line({x, y, w, log_h}, 10, 1, COL_BORDER)
	{
		sync.guard(&s.mu)
		lines := s.log[:]
		max_lines := int((log_h - 20) / 18)
		start := max(0, len(lines) - max_lines)
		push_clip({x + 10, y + 6, w - 20, log_h - 12})
		for l, i in lines[start:] {
			col := COL_MUTED
			if len(l) >= 6 && l[:6] == "error:" do col = COL_DANGER
			draw_text_fit(first_line(l), x + 14, y + 10 + f32(i) * 18, 13, col, w - 28)
		}
		pop_clip()
		if len(lines) == 0 do draw_text("Nothing yet.", x + 14, y + 10, 13, COL_FAINT)
	}
	y += log_h + 30
	scroll_end(&src_scroll, {r.x, r.y, r.width, r.height}, y + off - r.y)
}

PROP_ROW_H :: 54
PROP_LABEL_W :: 220

prop_row_h :: proc(p: ^Prop) -> f32 {
	if p.kind == .Hidden do return 0
	h: f32 = PROP_ROW_H
	if p.hint != "" do h += 18
	return h
}

prop_editor_height :: proc(s: ^Source) -> f32 {
	h: f32 = 22 + 22
	for p in s.props do h += prop_row_h(p)
	return h
}

// Rows: label on the left, editor on the right, hint under it. Returns the y after the last row.
draw_prop_editor :: proc(s: ^Source, x, y0, w: f32) -> f32 {
	y := y0
	ix := x + PROP_LABEL_W
	iw := w - PROP_LABEL_W
	for p in s.props {
		if p.kind == .Hidden do continue
		draw_text_fit(p.label, x, y + 11, 15, COL_TEXT, PROP_LABEL_W - 16, true)
		ir := rl.Rectangle{ix, y, iw, 40}
		switch p.kind {
		case .String, .Number:
			text_input(&p.field, ir, p.def != "" ? p.def : "")
		case .Secret:
			text_input(&p.field, {ir.x, ir.y, ir.width - 48, ir.height}, "not set")
			if icon_button({ir.x + ir.width - 40, ir.y + 4, 32, 32}, IC_KEY, COL_MUTED, p.field.secret ? "Show" : "Hide") do p.field.secret = !p.field.secret
		case .Folder:
			if path_input(&p.field, ir, "Pick a folder") {
				if dir, ok := pick_folder(p.label); ok {
					field_set(&p.field, dir)
					sources_dirty = true
				}
			}
		case .File:
			if path_input(&p.field, ir, "Pick a file", IC_FILE) {
				if f, ok := pick_file("All files|*.*|"); ok {
					field_set(&p.field, f)
					sources_dirty = true
				}
			}
		case .Bool:
			if toggle(ix, y + 9, &p.on, "") do sources_dirty = true
		case .Choice:
			if len(p.options) > 0 && dropdown({ir.x, ir.y, min(ir.width, 320), ir.height}, p.options[:], &p.choice) do sources_dirty = true
		case .Info:
			v := p.info != "" ? p.info : "—"
			draw_text_fit(v, ix, y + 11, 15, p.info != "" ? COL_OK : COL_FAINT, iw)
		case .Hidden:
		}
		if p.hint != "" do draw_text_fit(p.hint, ix, y + 44, 12, COL_FAINT, iw)
		y += prop_row_h(p)
	}
	return y
}
