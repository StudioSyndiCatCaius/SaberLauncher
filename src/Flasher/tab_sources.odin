package flasher

import "core:fmt"
import "core:sync"
import rl "vendor:raylib"

// Sources tab: source list on the left, property editor for the selected one on the right
// (built from the script's `properties`), its actions, and its log.

src_sel: int
src_list_scroll: Scroll
src_scroll: Scroll

draw_sources_tab :: proc(r: rl.Rectangle) {
	LIST_W :: 300
	list := rl.Rectangle{r.x, r.y, LIST_W, r.height}
	rl.DrawRectangleRec(list, COL_SIDEBAR)
	rl.DrawRectangleRec({list.x + LIST_W - 1, list.y, 1, list.height}, COL_BORDER)
	draw_text("SOURCES", list.x + 24, list.y + 22, 13, COL_MUTED, true)

	rows := rl.Rectangle{list.x + 12, list.y + 48, LIST_W - 24, list.height - 48 - 64}
	off := scroll_begin(&src_list_scroll, rows)
	for s, i in sources {
		rr := rl.Rectangle{rows.x, rows.y + f32(i) * 68 - off, rows.width, 62}
		source_row(rr, s, i)
	}
	scroll_end(&src_list_scroll, rows, f32(len(sources)) * 68)
	if button({list.x + 16, list.y + list.height - 54, LIST_W - 32, 40}, "Open sources folder", .Ghost, IC_FOLDER) {
		make_dirs(data_path("sources"))
		shell_open(data_path("sources"))
	}

	if len(sources) == 0 {
		draw_text("No sources found.", r.x + LIST_W + 40, r.y + 40, 18, COL_MUTED)
		return
	}
	src_sel = clamp(src_sel, 0, len(sources) - 1)
	draw_source_editor({r.x + LIST_W, r.y, r.width - LIST_W, r.height}, sources[src_sel])
}

source_row :: proc(r: rl.Rectangle, s: ^Source, i: int) {
	sel := i == src_sel
	h := hovered(r)
	if h do cursor = .POINTING_HAND
	a := anim(rect_id(r, 31), h || sel)
	if sel {
		rounded(r, 10, alpha(COL_ACCENT, 28))
	} else if a > 0.01 {
		rounded(r, 10, alpha(COL_TEXT, u8(a * 12)))
	}
	// avatar
	av := rl.Rectangle{r.x + 10, r.y + 13, 36, 36}
	rounded(av, 10, s.enabled ? alpha(COL_ACCENT, 50) : COL_CARD_HI)
	initial := len(s.name) > 0 ? s.name[:1] : "?"
	draw_text(initial, av.x + (av.width - text_w(initial, 18, true)) / 2, av.y + 7, 18, s.enabled ? COL_ACCENT_HI : COL_FAINT, true)
	draw_text_fit(s.name, r.x + 58, r.y + 12, 15, s.enabled ? COL_TEXT : COL_FAINT, r.width - 70, true)
	line, col := source_state_line(s)
	if source_busy(s) {
		spinner(r.x + 64, r.y + 41, 5, COL_ACCENT)
		draw_text_fit(line, r.x + 76, r.y + 33, 12, col, r.width - 88)
	} else {
		draw_text_fit(line, r.x + 58, r.y + 33, 12, col, r.width - 70)
	}
	if clicked(r) {
		src_sel = i
		src_scroll = {}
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
	if s.has_list do px += pill(px, y, "library", COL_ACCENT) + 6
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
			if button({bx, y, bw, 40}, "Refresh games", .Primary, IC_REFRESH, busy || !s.enabled) do start_task(s, .List)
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
