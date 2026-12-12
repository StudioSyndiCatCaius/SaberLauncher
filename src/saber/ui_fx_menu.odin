package saber

import "core:fmt"
import rl "vendor:raylib"

// ======== Settings > Shader options ========
// The options the chosen shader theme offers (theme.css @option blocks). Only those: the look
// itself is the theme's (its shaders and stylesheet). Values save to APP/ui_shaders.ini.

Fxm_Kind :: enum {
	Header,
	Info,
	Slider,
	Toggle,
	Choice,
	Action,
}

Fxm_Ref :: enum {
	None,
	Opt, // idx = option of the chosen theme
	Reload,
	Reset,
}

Fxm_Row :: struct {
	kind:    Fxm_Kind,
	ref:     Fxm_Ref,
	idx:     int,
	label:   string,
	help:    string,
	changed: bool, // not the theme's own value
}

Fx_Menu :: struct {
	open:   bool,
	t:      f32,
	sel:    int,
	scroll: f32,
	hl_y:   f32,
	placed: bool,
	armed:  bool, // Reset pressed once
	drag:   int, // row whose slider is held, -1 none
}

fxm := Fx_Menu{drag = -1}

fx_menu_open :: proc() {
	fxm = {open = true, drag = -1, sel = -1}
	sfx_click()
}

fx_menu_close :: proc() {
	fxm.open = false
	fxm.drag = -1
	sfx_back()
}

fxm_rows :: proc() -> [dynamic]Fxm_Row {
	rows := make([dynamic]Fxm_Row, context.temp_allocator)
	m := fx_main()
	append(&rows, Fxm_Row{kind = .Header, label = "Theme options"})
	if len(m.opts) == 0 do append(&rows, Fxm_Row{kind = .Info, label = "This theme has no options."})
	for o, i in m.opts {
		kind: Fxm_Kind = o.kind == .Toggle ? .Toggle : o.kind == .Choice ? .Choice : .Slider
		append(&rows, Fxm_Row{kind = kind, ref = .Opt, idx = i, label = o.label, help = o.help, changed = abs(m.vals[i] - o.def) > 0.0001})
	}
	append(&rows, Fxm_Row{kind = .Header, label = ""})
	append(&rows, Fxm_Row{kind = .Action, ref = .Reload, label = "Reload shaders", help = "Re-reads the theme's files now. Saved edits are also picked up on their own within a second."})
	append(&rows, Fxm_Row{kind = .Action, ref = .Reset, label = "Reset options", help = "Puts this theme's options back as it ships."})
	return rows
}

fxm_selectable :: proc(r: Fxm_Row) -> bool {
	return r.kind != .Header && r.kind != .Info
}

// A row's value and range.
fxm_value :: proc(r: Fxm_Row) -> (v, lo, hi, step: f32) {
	#partial switch r.ref {
	case .Opt:
		m := fx_main()
		o := m.opts[r.idx]
		return m.vals[r.idx], o.min, o.max, o.step
	}
	return 0, 0, 1, 1
}

// Choice labels of a row.
fxm_choices :: proc(r: Fxm_Row) -> []string {
	#partial switch r.ref {
	case .Opt: return fx_main().opts[r.idx].values
	}
	return nil
}

// Sets a row's value; save = false while a slider is dragged (saved on release).
fxm_set :: proc(r: Fxm_Row, v: f32, save := true) {
	#partial switch r.ref {
	case .Opt: fx_opt_set(fx_main(), r.idx, v, save)
	}
}

// Left / Right (d = -1 / 1); choices and toggles wrap, sliders stop at their ends.
fxm_step :: proc(r: Fxm_Row, d: int) {
	v, lo, hi, step := fxm_value(r)
	switch r.kind {
	case .Header, .Info, .Action: return
	case .Toggle: fxm_set(r, d > 0 ? hi : lo)
	case .Choice:
		n := int(hi - lo + 0.5) + 1
		fxm_set(r, lo + f32(cycle(int(v - lo + 0.5), d, n)))
	case .Slider:
		next := clamp(v + f32(d) * step, lo, hi)
		if next == v do return
		fxm_set(r, next)
	}
	sfx_click()
}

fxm_activate :: proc(r: Fxm_Row) {
	switch r.kind {
	case .Header, .Info, .Slider:
	case .Toggle:
		v, lo, hi, _ := fxm_value(r)
		fxm_set(r, v > (lo + hi) * 0.5 ? lo : hi)
		sfx_click()
	case .Choice: fxm_step(r, 1)
	case .Action:
		#partial switch r.ref {
		case .Reload:
			ui_fx_request_reload()
			set_status("Reloading UI shaders")
			sfx_click()
		case .Reset:
			if !confirm_twice(&fxm.armed) do return
			fx_reset_options()
			set_status("\"%s\" options are back to their defaults", ui_fx_theme_name())
			sfx_click()
		}
	}
}

// X: the theme's own value for a row.
fxm_reset_row :: proc(r: Fxm_Row) -> bool {
	if !r.changed do return false
	#partial switch r.ref {
	case .Opt:
		m := fx_main()
		fx_opt_set(m, r.idx, m.opts[r.idx].def)
	case:
		return false
	}
	return true
}

fxm_nav :: proc(rows: []Fxm_Row, dir: int) {
	n := len(rows)
	i := fxm.sel
	for _ in 0 ..< n {
		i = cycle(i, dir, n)
		if fxm_selectable(rows[i]) {
			fxm.sel = i
			fxm.armed = false
			sfx_click()
			return
		}
	}
}

fxm_fix_sel :: proc(rows: []Fxm_Row) {
	if fxm.sel >= 0 && fxm.sel < len(rows) && fxm_selectable(rows[fxm.sel]) do return
	for r, i in rows {
		if fxm_selectable(r) {
			fxm.sel = i
			return
		}
	}
	fxm.sel = 0
}

fx_menu_input :: proc() {
	rows := fxm_rows()
	fxm_fix_sel(rows[:])
	if input.cancel || input.power {
		fx_menu_close()
		return
	}
	if input.up != input.down do fxm_nav(rows[:], input.up ? -1 : 1)
	if wheel := rl.GetMouseWheelMove(); wheel != 0 && !input.using_pad do fxm_nav(rows[:], wheel > 0 ? -1 : 1)
	r := rows[fxm.sel]
	if input.left != input.right do fxm_step(r, input.left ? -1 : 1)
	if input.confirm do fxm_activate(r)
	if input.action && fxm_reset_row(r) do sfx_back()
}

fx_menu_hints :: proc(w, h: f32) {
	rows := fxm_rows()
	hints := make([dynamic]Hint, context.temp_allocator)
	if fxm.sel >= 0 && fxm.sel < len(rows) {
		r := rows[fxm.sel]
		#partial switch r.kind {
		case .Slider: append(&hints, Hint{"LEFT / RIGHT", "Adjust"})
		case .Toggle: append(&hints, Hint{"A", "Toggle"})
		case .Choice: append(&hints, Hint{"LEFT / RIGHT", "Change"})
		case .Action: append(&hints, Hint{"A", "Select"})
		}
		if r.changed do append(&hints, Hint{"X", "Theme Default"})
	}
	append(&hints, Hint{"B", "Done"})
	draw_hints(w, h, hints[:])
}

// --- drawing -------------------------------------------------------------------------------

FXM_ROW_H :: 50
FXM_HEAD_H :: 42
FXM_HELP_H :: 58

fx_menu_draw :: proc(w, h: f32) {
	if !modal_fade(&fxm.t, fxm.open) do return
	dim_screen(w, h, 190 * fxm.t)
	if fxm.t < 0.5 || !fxm.open do return

	pw := min(w - PAD * 2, 980)
	ph := h - 2 * PAD - FOOTER_H
	pr := rl.Rectangle{(w - pw) * 0.5, PAD, pw, ph}
	draw_panel(pr, false, with_alpha(COL_PANEL_SOLID, 248))

	// which theme, and what it says about itself
	m := fx_main()
	rl.DrawRectangleRounded({pr.x + 28, pr.y + 26, 4, 28}, 1, 4, COL_ACCENT)
	draw_t("SHADER OPTIONS", pr.x + 44, pr.y + 22, 26, COL_TEXT)
	sub := m.name
	if m.author != "" do sub = fmt.tprintf("%s  ·  by %s", m.name, m.author)
	draw_t_fit(sub, pr.x + 44, pr.y + 58, pw * 0.6, 16, COL_ACCENT, false)
	tag := fmt.tprintf("themes/%s", m.folder)
	draw_t_right(tag, pr.x + pw - 28, pr.y + 30, 14, COL_MUTED)
	top := pr.y + 86
	if m.desc != "" {
		emu_draw_wrapped(m.desc, pr.x + 44, top, pw - 88, 15, 2, COL_MUTED)
		top += 46
	}
	rl.DrawRectangleRec({pr.x + 28, top, pw - 56, 1}, COL_FAINT)

	rows := fxm_rows()
	fxm_fix_sel(rows[:])
	content := rl.Rectangle{pr.x + 28, top + 12, pw - 56, pr.y + ph - 16 - (top + 12)}
	list := rl.Rectangle{content.x, content.y, content.width - 12, content.height - FXM_HELP_H}

	ys := make([]f32, len(rows) + 1, context.temp_allocator)
	for r, i in rows {
		hgt: f32 = FXM_ROW_H + 6
		if r.kind == .Header do hgt = r.label == "" ? 14 : FXM_HEAD_H
		ys[i + 1] = ys[i] + hgt
	}
	total := ys[len(rows)]
	target := fxm.scroll
	view_top := fxm.sel > 0 && rows[fxm.sel - 1].kind == .Header ? ys[fxm.sel - 1] : ys[fxm.sel]
	if view_top < target do target = view_top
	if ys[fxm.sel] + FXM_ROW_H + 8 > target + list.height do target = ys[fxm.sel] + FXM_ROW_H + 8 - list.height
	target = clamp(target, 0, max(total - list.height, 0))
	fxm.scroll = fxm.placed ? smooth_to(fxm.scroll, target, 16) : target
	fxm.hl_y = fxm.placed ? smooth_to(fxm.hl_y, ys[fxm.sel], 22) : ys[fxm.sel]
	fxm.placed = true

	push_clip({list.x - 6, list.y - 2, list.width + 12, list.height + 4})
	draw_glass({list.x, list.y + fxm.hl_y - fxm.scroll, list.width, FXM_ROW_H}, 12, mix_color(COL_PANEL_HI, COL_ACCENT, 0.3), 0.45, COL_ACCENT, 0.4, refract = 6)
	for r, i in rows {
		y := list.y + ys[i] - fxm.scroll
		if y + FXM_ROW_H < list.y - 2 || y > list.y + list.height do continue
		rr := rl.Rectangle{list.x, y, list.width, FXM_ROW_H}
		if fxm_selectable(r) && fxm.drag < 0 && mouse_over(rr, true) && rl.CheckCollisionPointRec(rl.GetMousePosition(), list) && rl.GetMouseDelta() != {} && fxm.sel != i {
			fxm.sel = i
			fxm.armed = false
			hover_enter(fmt.tprintf("fxm-%d", i))
		}
		fxm_draw_row(rr, r, i, i == fxm.sel)
	}
	pop_clip()
	if total > list.height {
		track := rl.Rectangle{list.x + list.width + 6, list.y, 4, list.height}
		rl.DrawRectangleRounded(track, 1, 4, with_alpha(COL_TINT, 20))
		th := track.height * list.height / total
		rl.DrawRectangleRounded({track.x, track.y + (track.height - th) * fxm.scroll / (total - list.height), 4, th}, 1, 4, COL_ACCENT_SOFT)
	}
	if !rl.IsMouseButtonDown(.LEFT) && fxm.drag >= 0 {
		// slider released: save where it ended
		if fxm.drag < len(rows) {
			v, _, _, _ := fxm_value(rows[fxm.drag])
			fxm_set(rows[fxm.drag], v)
		}
		fxm.drag = -1
	}

	help_y := content.y + content.height - FXM_HELP_H + 12
	rl.DrawRectangleRec({content.x, help_y - 8, content.width, 1}, COL_FAINT)
	emu_draw_wrapped(rows[fxm.sel].help, content.x + 4, help_y, content.width - 8, 15, 2, COL_MUTED)
}

fxm_draw_row :: proc(r: rl.Rectangle, row: Fxm_Row, i: int, focused: bool) {
	switch row.kind {
	case .Header:
		if row.label == "" do return
		label := ascii_upper(row.label, context.temp_allocator)
		draw_t(label, r.x + 10, r.y + 16, 14, COL_ACCENT)
		lx := r.x + 22 + measure_t(label, 14)
		rl.DrawRectangleRec({lx, r.y + 23, r.x + r.width - lx - 6, 1}, COL_FAINT)
		return
	case .Info:
		rl.DrawRectangleRounded(r, roundness(r, 12), 8, with_alpha(COL_ACCENT, 22))
		rl.DrawRectangleRounded({r.x + 8, r.y + 12, 3, r.height - 24}, 1, 4, COL_ACCENT)
		draw_t_fit(row.label, r.x + 24, r.y + (r.height - 16) * 0.5, r.width - 40, 16, COL_TEXT, false)
		return
	case .Slider, .Toggle, .Choice, .Action:
	}
	if !focused do rl.DrawRectangleRounded(r, roundness(r, 12), 8, with_alpha(COL_TINT, 12))
	clicked := focused && fxm.drag < 0 && mouse_over(r, true) && rl.IsMouseButtonPressed(.LEFT)
	cy := r.y + r.height * 0.5
	label := row.label
	lcol := focused ? COL_TEXT : COL_MUTED
	if row.ref == .Reset && focused && fxm.armed {
		label = "Press again to reset"
		lcol = COL_WARN
	}
	if row.changed do rl.DrawCircleV({r.x + 11, cy}, 3, COL_ACCENT)
	split := r.width * 0.46
	draw_t_fit(label, r.x + 22, cy - 9.5, split - 30, 19, lcol, focused)
	val := rl.Rectangle{r.x + split, r.y + 6, r.width - split - 12, r.height - 12}
	v, lo, hi, _ := fxm_value(row)

	switch row.kind {
	case .Header, .Info:
	case .Slider:
		track := rl.Rectangle{val.x + 12, cy - 3, val.width - 110, 6}
		hit := rl.Rectangle{track.x - 10, r.y, track.width + 20, r.height}
		if fxm.drag < 0 && mouse_over(hit, true) && rl.IsMouseButtonPressed(.LEFT) do fxm.drag = i
		if fxm.drag == i && rl.IsMouseButtonDown(.LEFT) {
			k := clamp((rl.GetMousePosition().x - track.x) / track.width, 0, 1)
			_, _, _, step := fxm_value(row)
			nv := lo + (hi - lo) * k
			if step > 0 do nv = lo + f32(int((nv - lo) / step + 0.5)) * step
			fxm_set(row, nv, save = false)
			v = nv
		}
		f := hi > lo ? clamp((v - lo) / (hi - lo), 0, 1) : 0
		rl.DrawRectangleRounded(track, 1, 6, with_alpha(COL_SHADE, 90))
		rl.DrawRectangleRounded({track.x, track.y, track.width * f, track.height}, 1, 6, focused ? COL_ACCENT : COL_MUTED)
		kr: f32 = focused ? 12 : 10
		knob := rl.Rectangle{track.x + track.width * f - kr * 1.4, cy - kr, kr * 2.8, kr * 2}
		draw_soft_shadow(knob, kr, 0.6)
		draw_glass(knob, kr, rl.WHITE, ui_theme_light ? 0.5 : 0.28, COL_ACCENT, focused ? 0.5 : 0, refract = 6, fx = .Button)
		draw_t_right(fxm_value_text(row, v), r.x + r.width - 18, cy - 9, 18, focused ? COL_TEXT : COL_MUTED)
	case .Toggle:
		on := v > (lo + hi) * 0.5
		sw := rl.Rectangle{r.x + r.width - 76, cy - 15, 58, 30}
		draw_switch(sw, on ? 1 : 0, focused)
		draw_t_right(on ? "On" : "Off", sw.x - 14, cy - 8, 16, COL_MUTED)
		if clicked do fxm_activate(row)
	case .Choice:
		choices := fxm_choices(row)
		n := len(choices)
		cur := clamp(int(v - lo + 0.5), 0, max(n - 1, 0))
		value := n > 0 ? choices[cur] : ""
		if d := draw_stepper(val, value, cur, n > 2 ? n : 0, focused, modal = true); d != 0 {
			fxm_step(row, d)
		} else if clicked {
			fxm_activate(row)
		}
	case .Action:
		draw_glyph("A", r.x + r.width - 40, cy)
		if clicked do fxm_activate(row)
	}
}

fxm_value_text :: proc(row: Fxm_Row, v: f32) -> string {
	if row.ref == .Opt {
		o := fx_main().opts[row.idx]
		if o.min >= 0 && o.max == 1 do return fmt.tprintf("%d%%", int(v * 100 + 0.5))
	}
	return fx_fmt_num(v)
}
