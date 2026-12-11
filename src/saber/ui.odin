package saber

import "core:fmt"
import "core:math"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:time"
import "core:unicode/utf8"
import rl "vendor:raylib"
import "consoles"

HEADER_H :: 84
FOOTER_H :: 56
PAD :: 40
RADIUS :: 18
TITLE_STRIP :: 40

// ---------------------------------------------------------------------------
// Primitives

roundness :: proc(r: rl.Rectangle, px: f32) -> f32 {
	m := min(r.width, r.height)
	return m <= 0 ? 0 : min(1, px * 2 / m)
}

// A glass pane. `fill`'s alpha fades it (dialogs animating in); a near-opaque
// fill frosts it more, for panels that carry a lot of text.
// `tint` (a != 0) colours the glass itself, e.g. a game card's type (CARD_KIND_COL).
draw_panel :: proc(r: rl.Rectangle, hi: bool, fill := rl.Color{}, fx := Ui_Fx.Panel, tint := rl.Color{}) {
	fill := fill.a == 0 ? COL_PANEL : fill
	alpha := clamp(f32(fill.a) / 190, 0, 1)
	frost := (ui_theme_light ? f32(0.42) : f32(0.30)) + 0.22 * clamp((f32(fill.a) - 196) / 48, 0, 1)
	draw_soft_shadow(r, RADIUS, alpha * (hi ? 1.4 : 1))
	if tint.a != 0 {
		base := hi ? COL_PANEL_HI : fill
		col := mix_color(base, tint, hi ? 0.55 : 0.45)
		col.a = base.a
		draw_glass(r, RADIUS, col, frost + (hi ? 0.18 : 0.12), hi ? COL_ACCENT : rl.Color{}, hi ? 0.55 : 0, alpha, fx = fx)
	} else if hi {
		draw_glass(r, RADIUS, COL_PANEL_HI, frost * 0.8, COL_ACCENT, 0.55, alpha, fx = fx)
	} else {
		draw_glass(r, RADIUS, fill, frost, alpha = alpha, fx = fx)
	}
}

// Theme focus.glsl; without it, pulsing accent outlines.
draw_focus_ring :: proc(r: rl.Rectangle) {
	if fx_begin(.Focus, r, {}, color_vec4(COL_ACCENT, 1), {RADIUS, 1, fx_light(), 0}) {
		fx_quad(r)
		return
	}
	pulse := 0.5 + 0.5 * math.sin(f32(rl.GetTime()) * 3.2)
	for i in 0 ..< 3 {
		g := f32(3 + i * 3)
		o := rl.Rectangle{r.x - g, r.y - g, r.width + g * 2, r.height + g * 2}
		a := u8((f32(70) - f32(i) * 22) * (0.6 + 0.4 * pulse))
		rl.DrawRectangleRoundedLinesEx(o, roundness(o, RADIUS + g), 10, 2, with_alpha(COL_ACCENT, a))
	}
	o := rl.Rectangle{r.x - 2, r.y - 2, r.width + 4, r.height + 4}
	rl.DrawRectangleRoundedLinesEx(o, roundness(o, RADIUS + 2), 10, 1.5, with_alpha(COL_ACCENT, u8(150 + 80 * pulse)))
}

// Scissor stack that follows the swipe offset and survives nesting (marquees inside cards).
clip_stack: [8]rl.Rectangle
clip_n: int
draw_dx: f32

push_clip :: proc(r: rl.Rectangle) {
	c := rl.Rectangle{r.x + draw_dx, r.y, r.width, r.height}
	if clip_n > 0 {
		p := clip_stack[clip_n - 1]
		x0 := max(c.x, p.x)
		y0 := max(c.y, p.y)
		x1 := min(c.x + c.width, p.x + p.width)
		y1 := min(c.y + c.height, p.y + p.height)
		c = {x0, y0, max(0, x1 - x0), max(0, y1 - y0)}
	}
	clip_stack[clip_n] = c
	clip_n += 1
	rl.BeginScissorMode(i32(c.x), i32(c.y), i32(c.width), i32(c.height))
}

pop_clip :: proc() {
	clip_n -= 1
	if clip_n > 0 {
		c := clip_stack[clip_n - 1]
		rl.BeginScissorMode(i32(c.x), i32(c.y), i32(c.width), i32(c.height))
	} else {
		rl.EndScissorMode()
	}
}

mouse_over :: proc(r: rl.Rectangle, modal := false) -> bool {
	if input.using_pad || (!modal && input_locked()) do return false
	return rl.CheckCollisionPointRec(rl.GetMousePosition(), r)
}

ui_button :: proc(id: string, r: rl.Rectangle, label: string, focused := false, modal := false, icon := Menu_Icon.None) -> bool {
	hovered := mouse_over(r, modal)
	if hovered do hover_enter(id)
	hot := hovered || focused
	// modal menus sit over busy pictures (paused games): frost them nearly solid so labels stay readable
	frost: f32 = modal ? 0.5 : 0
	refract: f32 = modal ? 2 : 8
	if hot {
		draw_glass(r, r.height * 0.5, mix_color(COL_PANEL_HI, COL_ACCENT, 0.25), 0.35 + frost, COL_ACCENT, 0.7, refract = refract, fx = .Button)
	} else {
		draw_glass(r, r.height * 0.5, modal ? COL_PANEL_SOLID : COL_PANEL, 0.22 + frost, refract = refract, fx = .Button)
	}
	col := hot ? COL_TEXT : COL_MUTED
	cx := r.x + r.width * 0.5
	if icon != .None {
		ix := r.x + 22 + MENU_ICON_R
		draw_menu_icon(icon, {ix, r.y + r.height * 0.5}, MENU_ICON_R, hot ? COL_ACCENT : COL_MUTED)
		// centred, but never under the icon
		left := ix + MENU_ICON_R + 14
		if tw := measure_t(label, 20); cx - tw * 0.5 < left do cx = left + tw * 0.5
	}
	draw_t_center(label, cx, r.y + (r.height - 20) * 0.5, 20, col)
	if hovered && rl.IsMouseButtonPressed(.LEFT) {
		sfx_click()
		return true
	}
	return false
}

draw_texture_cover :: proc(tex: rl.Texture2D, dest: rl.Rectangle, tint := rl.WHITE) {
	tw := f32(tex.width)
	th := f32(tex.height)
	if tw <= 0 || th <= 0 || dest.width <= 0 || dest.height <= 0 do return
	// crop the source instead of scissoring the destination
	s := max(dest.width / tw, dest.height / th)
	sw := dest.width / s
	sh := dest.height / s
	rl.DrawTexturePro(tex, {(tw - sw) * 0.5, (th - sh) * 0.5, sw, sh}, dest, {}, 0, tint)
}

// Whole image inside `dest`, centred, aspect kept: no cropping, no stretching.
// Covers from different consoles (PS1 jewel case vs PS2 DVD case vs 3D renders)
// all keep their real shape; the leftover space shows the card behind them.
draw_texture_contain :: proc(tex: rl.Texture2D, dest: rl.Rectangle, tint := rl.WHITE) -> rl.Rectangle {
	tw := f32(tex.width)
	th := f32(tex.height)
	if tw <= 0 || th <= 0 || dest.width <= 0 || dest.height <= 0 do return {}
	s := min(dest.width / tw, dest.height / th)
	w, h := tw * s, th * s
	r := rl.Rectangle{dest.x + (dest.width - w) * 0.5, dest.y + (dest.height - h) * 0.5, w, h}
	rl.DrawTexturePro(tex, {0, 0, tw, th}, r, {}, 0, tint)
	return r
}

draw_texture_fit :: proc(tex: rl.Texture2D, x, y, max_w, max_h: f32) -> f32 {
	tw := f32(tex.width)
	th := f32(tex.height)
	if tw <= 0 || th <= 0 do return 0
	s := min(max_w / tw, max_h / th)
	rl.DrawTexturePro(tex, {0, 0, tw, th}, {x, y, tw * s, th * s}, {}, 0, rl.WHITE)
	return th * s
}

draw_triangle_dir :: proc(cx, cy, size: f32, dir: Nav_Dir, col: rl.Color) {
	s := size * 0.5
	switch dir {
	case .Left: rl.DrawTriangle({cx + s * 0.6, cy - s}, {cx - s * 0.6, cy}, {cx + s * 0.6, cy + s}, col)
	case .Right: rl.DrawTriangle({cx - s * 0.6, cy - s}, {cx - s * 0.6, cy + s}, {cx + s * 0.6, cy}, col)
	case .Down: rl.DrawTriangle({cx - s, cy - s * 0.5}, {cx, cy + s * 0.5}, {cx + s, cy - s * 0.5}, col)
	case .Up, .None: rl.DrawTriangle({cx - s, cy + s * 0.5}, {cx + s, cy + s * 0.5}, {cx, cy - s * 0.5}, col)
	}
}

// ---------------------------------------------------------------------------
// Modals and lists

// Eases a modal's fade in / out; false once it's fully gone (nothing to draw).
modal_fade :: proc(t: ^f32, open: bool, speed: f32 = 16) -> bool {
	t^ = smooth_to(t^, open ? 1 : 0, speed)
	return open || t^ >= 0.02
}

// "Press again" rows: the first press only arms the row (click sound); true once it was armed.
confirm_twice :: proc(armed: ^bool) -> bool {
	if armed^ do return true
	armed^ = true
	sfx_click()
	return false
}

// open, or still fading out
modal_visible :: #force_inline proc(open: bool, t: f32) -> bool {
	return open || t >= 0.02
}

// ---------------------------------------------------------------------------
// Toast cards (drive scans, installs, downloads): glass cards sliding in at the bottom right, clear
// of the Home title and the hint bar. They stack in draw order: each scene clears toast_lift and
// every card drawn raises the next one by its height.

toast_lift: f32

toast_card :: proc(w, h, cw, ch, t: f32, warn: bool) -> rl.Rectangle {
	s := 0.92 + 0.08 * t
	r := rl.Rectangle{w - PAD - cw * s + (1 - t) * 60, h - FOOTER_H - 20 - ch * s - toast_lift, cw * s, ch * s}
	toast_lift += (ch + 12) * t
	draw_soft_shadow(r, RADIUS, t * 1.4)
	draw_glass(r, RADIUS, COL_PANEL_SOLID, 0.5, warn ? COL_WARN : COL_ACCENT, 0.25, t)
	return r
}

// Transfer speed over ~1 s windows, smoothed.
Speed_Meter :: struct {
	speed:    f64,
	last_got: i64,
	last_at:  f64,
}

speed_reset :: proc(m: ^Speed_Meter) {
	m^ = {last_at = rl.GetTime()}
}

speed_step :: proc(m: ^Speed_Meter, got: i64) -> f64 {
	now := rl.GetTime()
	if now - m.last_at >= 1 {
		if m.last_got > 0 && got >= m.last_got {
			s := f64(got - m.last_got) / (now - m.last_at)
			m.speed = m.speed == 0 ? s : m.speed * 0.6 + s * 0.4
		}
		m.last_got, m.last_at = got, now
	}
	return m.speed
}

// "42%  ·  1.2 GB of 4.3 GB  ·  12 MB/s  ·  4:10 left" (`unknown` until the total is known) and the
// bar's fill.
progress_line :: proc(got, total: i64, speed: f64, unknown: string) -> (line: string, frac: f32) {
	frac = total > 0 ? clamp(f32(f64(got) / f64(total)), 0, 1) : 0
	line = total > 0 ? fmt.tprintf("%d%%  ·  %s of %s", int(frac * 100), fmt_bytes(got), fmt_bytes(total)) : unknown
	if speed > 0 {
		line = fmt.tprintf("%s  ·  %s/s", line, fmt_bytes(i64(speed)))
		if total > got {
			left := int(f64(total - got) / speed)
			line = fmt.tprintf("%s  ·  %d:%02d left", line, left / 60, left % 60)
		}
	}
	return
}

// Rounded progress bar (theme progress.glsl); frac < 0 = unknown (a sliding segment).
draw_progress_bar :: proc(r: rl.Rectangle, frac: f32, fill := COL_ACCENT, track := COL_FAINT, segs: i32 = 8) {
	if r.width > 0 && r.height > 0 && fx_begin(.Progress, r, color_vec4(fill, f32(fill.a) / 255), color_vec4(track, f32(track.a) / 255), {r.height * 0.5, 1, fx_light(), frac}) {
		rl.DrawRectangleRec({r.x - 1, r.y - 1, r.width + 2, r.height + 2}, rl.WHITE)
		rl.EndShaderMode()
		return
	}
	rl.DrawRectangleRounded(r, 1, segs, track)
	if frac < 0 {
		s := f32(rl.GetTime()) * 1.2
		f := s - f32(int(s))
		rl.DrawRectangleRounded({r.x + (r.width - r.width * 0.3) * f, r.y, r.width * 0.3, r.height}, 1, segs, fill)
	} else if frac > 0.001 {
		rl.DrawRectangleRounded({r.x, r.y, max(r.height, r.width * min(frac, 1)), r.height}, 1, segs, fill)
	}
}

dim_screen :: proc(w, h, alpha: f32) {
	rl.DrawRectangle(0, 0, i32(w), i32(h), with_alpha(COL_SHADE, u8(alpha)))
}

// Dims `area` and draws a centred pw x ph panel that grows in with t; returns the panel.
modal_panel :: proc(area: rl.Rectangle, pw, ph, t: f32) -> rl.Rectangle {
	rl.DrawRectangleRec(area, with_alpha(COL_SHADE, u8(150 * t)))
	s := 0.94 + 0.06 * t
	r := rl.Rectangle{area.x + (area.width - pw * s) * 0.5, area.y + (area.height - ph * s) * 0.5, pw * s, ph * s}
	draw_panel(r, false, with_alpha(COL_PANEL_SOLID, u8(244 * t)))
	return r
}

// Keeps row `sel` of n inside the `visible` rows that start at first^.
scroll_follow :: proc(first: ^int, sel, visible, n: int) {
	if sel < first^ do first^ = sel
	if sel >= first^ + visible do first^ = sel - visible + 1
	first^ = clamp(first^, 0, max(n - visible, 0))
}

// Thumb of a list showing `visible` of n rows from row `first` (nothing when all fit).
draw_scrollbar :: proc(track: rl.Rectangle, first: f32, visible, n: int, col: rl.Color, bg := rl.Color{}) {
	if n <= visible do return
	rl.DrawRectangleRounded(track, 1, 4, bg.a == 0 ? COL_FAINT : bg)
	th := track.height * f32(visible) / f32(n)
	ty := track.y + (track.height - th) * first / f32(n - visible)
	rl.DrawRectangleRounded({track.x, ty, track.width, th}, 1, 4, col)
}

// The mouse on row i of a list: focuses it (with the hover sound); true on a left click.
list_row_mouse :: proc(id: string, i: int, r: rl.Rectangle, sel: ^int, modal := true) -> bool {
	if !mouse_over(r, modal) do return false
	sel^ = i
	hover_enter(fmt.tprintf("%s-%d", id, i))
	return rl.IsMouseButtonPressed(.LEFT)
}

// ---------------------------------------------------------------------------
// Controller glyphs + hint bar

Hint :: struct {
	button: string,
	label:  string,
}

glyph_color :: proc(b: string) -> rl.Color {
	switch b {
	case "A": return {104, 200, 120, 255}
	case "B": return {232, 100, 100, 255}
	case "X": return {96, 150, 240, 255}
	case "Y": return {232, 192, 76, 255}
	}
	return {255, 255, 255, 40}
}

// Draws a pad glyph; returns its width.
draw_glyph :: proc(b: string, x, cy: f32) -> f32 {
	if len(b) == 1 {
		r: f32 = 12
		rl.DrawCircleV({x + r, cy}, r, glyph_color(b))
		draw_t_center(b, x + r, cy - 8, 16, rl.Color{16, 18, 24, 255})
		return r * 2
	}
	tw := measure_t(b, 12)
	pill := rl.Rectangle{x, cy - 11, tw + 16, 22}
	rl.DrawRectangleRounded(pill, 1, 8, with_alpha(COL_TINT, 34))
	draw_t(b, x + 8, cy - 6, 12, COL_TEXT)
	return pill.width
}

hint_width :: proc(h: Hint) -> f32 {
	gw := len(h.button) == 1 ? f32(24) : measure_t(h.button, 12) + 16
	return gw + 8 + measure_t(h.label, 16)
}

draw_hints :: proc(w, h: f32, hints: []Hint) {
	cy := h - FOOTER_H * 0.5
	x := w - PAD
	for i := len(hints) - 1; i >= 0; i -= 1 {
		hint := hints[i]
		x -= hint_width(hint)
		gw := draw_glyph(hint.button, x, cy)
		draw_t(hint.label, x + gw + 8, cy - 9, 16, COL_MUTED)
		x -= 28
	}
}

// ---------------------------------------------------------------------------
// Header / footer

TAB_LABELS := [Screen]string {
	.Main     = "HOME",
	.Library  = "GAMES",
	.Movies   = "MOVIES",
	.Apps     = "APPS",
	.Channels = "CHANNELS",
	.Plugins  = "PLUGINS",
	.Settings = "SETTINGS",
}

draw_header :: proc(w: f32) {
	// glass strip running off the top and sides, so only its lower rim shows
	draw_soft_shadow({0, 0, w, HEADER_H}, 0, 0.8)
	draw_glass({-60, -60, w + 120, HEADER_H + 60}, 0, COL_PANEL_SOLID, ui_theme_light ? 0.40 : 0.28, refract = 10, fx = .Bar)

	rl.DrawRectangleRounded({PAD, 28, 4, 28}, 1, 4, COL_ACCENT)
	draw_t("SABER", PAD + 16, 24, 32, COL_TEXT)

	labels := make([dynamic]string, context.temp_allocator)
	screens := make([dynamic]Screen, context.temp_allocator)
	active := -1
	for label, s in TAB_LABELS do if tab_visible(s) {
		if s == app.screen do active = len(labels)
		append(&labels, label)
		append(&screens, s)
	}
	if hit := draw_tab_row(labels[:], active, w * 0.5, 33, &app.tab_x, &app.tab_w); hit >= 0 do go_screen(screens[hit])

	draw_t_right(clock_label(), w - PAD, 26, 26, COL_TEXT)
}

// The header's tab row: labels centred on cx, a liquid glass lens sliding under the active one
// (lens_x / lens_w keep its animation; 0 = not placed yet), LB / RB glyphs at the ends.
// Returns the label clicked this frame, else -1.
draw_tab_row :: proc(labels: []string, active: int, cx, ty: f32, lens_x, lens_w: ^f32) -> int {
	size: f32 = 17
	gap: f32 = 36
	total: f32 = 0
	for label in labels do total += measure_t(label, size)
	total += gap * f32(max(len(labels) - 1, 0))
	x := cx - total * 0.5
	if lens_w^ > 0 {
		lens := rl.Rectangle{lens_x^ - 18, ty - 10, lens_w^ + 36, size + 20}
		draw_glass(lens, lens.height * 0.5, mix_color(COL_PANEL_HI, COL_ACCENT, 0.2), 0.25, COL_ACCENT, 0.45, refract = 10, fx = .Button)
	}
	draw_glyph("LB", x - 64, ty + 9)
	hit := -1
	for label, i in labels {
		tw := measure_t(label, size)
		r := rl.Rectangle{x - 10, ty - 17, tw + 20, HEADER_H - 24}
		hovered := mouse_over(r)
		if i == active {
			lens_x^ = lens_w^ == 0 ? x : smooth_to(lens_x^, x, 16)
			lens_w^ = lens_w^ == 0 ? tw : smooth_to(lens_w^, tw, 16)
		}
		draw_t(label, x, ty, size, i == active || hovered ? COL_TEXT : COL_MUTED)
		if hovered {
			hover_enter(label)
			if rl.IsMouseButtonPressed(.LEFT) do hit = i
		}
		x += tw + gap
	}
	draw_glyph("RB", x - gap + 28, ty + 9)
	return hit
}

// The label of a draw_tab_row (same cx / ty) under the mouse, -1 = none. For tab rows inside a
// modal: draw_tab_row's own clicks ignore the mouse while a modal has it.
tab_row_hover :: proc(labels: []string, cx, ty: f32) -> int {
	size: f32 = 17
	gap: f32 = 36
	total: f32 = 0
	for label in labels do total += measure_t(label, size)
	total += gap * f32(max(len(labels) - 1, 0))
	x := cx - total * 0.5
	for label, i in labels {
		tw := measure_t(label, size)
		if mouse_over({x - 10, ty - 17, tw + 20, HEADER_H - 24}, true) do return i
		x += tw + gap
	}
	return -1
}

clock_label :: proc() -> string {
	h, m, _ := time.clock_from_time(time.now())
	return fmt.tprintf("%02d:%02d", h, m)
}

draw_footer :: proc(w, h: f32) {
	y := h - FOOTER_H
	draw_glass({-60, y, w + 120, FOOTER_H + 60}, 0, COL_PANEL_SOLID, ui_theme_light ? 0.40 : 0.28, refract = 10, fx = .Bar)

	age := rl.GetTime() - app.status_at
	if app.status != "" && age < STATUS_SECONDS {
		a := u8(255 * clamp(f32(STATUS_SECONDS - age), 0, 1))
		draw_t(app.status, PAD, y + 19, 17, rl.Color{COL_TEXT.r, COL_TEXT.g, COL_TEXT.b, a})
	} else {
		draw_t(app.scan_message, PAD, y + 19, 16, COL_MUTED)
	}

	switch {
	case plugin_dialog_open():
		// the dialog draws its own hints
	case pview.open: // so does a plugin view
	case explorer.open: explorer_hints(w, h)
	case app.power_open, game_menu.open, home_menu.open, bios_menu.open, app_menu.open: draw_hints(w, h, []Hint{{"A", "Select"}, {"B", "Back"}})
	case chan.preview: draw_hints(w, h, []Hint{{"A", chan.preview_btn == 1 ? "Start" : "Back"}, {"B", "Back"}})
	case bkg_picker.open: draw_hints(w, h, []Hint{{"A", "Set Background"}, {"B", "Back"}})
	case device_menu.open: draw_hints(w, h, []Hint{{"LEFT / RIGHT", "Change"}, {"A", "Select"}, {"B", "Back"}})
	case mods_menu.open: draw_hints(w, h, []Hint{{"A", mods_menu.tab == 0 ? "Toggle" : "Use Preset"}, {"LB / RB", "Tabs"}, {"B", "Back"}})
	case drives_menu.open, tabs_menu.open: draw_hints(w, h, []Hint{{"A", "Toggle"}, {"B", "Done"}})
	case app.dropdown_open: draw_hints(w, h, []Hint{{"A", "Choose"}, {"B", "Close"}})
	case app.screen == .Plugins && app.plugin_page == 1:
		draw_hints(w, h, []Hint{{"A", store.sel[.Plugin] == 0 ? "Refresh" : "Download"}, {"B", "Plugins"}, {"Y", "Installed"}, {"LB / RB", "Menus"}})
		return
	case app.screen == .Apps && app.apps_page == 1:
		sp := app_store_selected()
		a_label := sp == nil ? "Refresh" : app_store_action_label(sp)
		if sp != nil && app_store_installed(sp) {
			draw_hints(w, h, []Hint{{"A", a_label}, {"X", "Remove"}, {"B", "Apps"}, {"Y", "Installed"}, {"LB / RB", "Menus"}})
		} else {
			draw_hints(w, h, []Hint{{"A", a_label}, {"B", "Apps"}, {"Y", "Installed"}, {"LB / RB", "Menus"}})
		}
		return
	case app.screen == .Plugins:
		if app.plugin_focus == 1 {
			sp := len(plugins) > 0 ? &plugins[clamp(app.plugin_sel, 0, len(plugins) - 1)] : nil
			on_delete := sp != nil && app.plugin_action == plugin_delete_row(sp)
			on_setting := sp != nil && !on_delete && (app.plugin_action == 0 || app.plugin_action > len(sp.actions))
			draw_hints(w, h, []Hint{{"A", on_delete ? "Delete" : app.plugin_action == 0 ? "Toggle" : on_setting ? "Change" : "Run"}, {"B", "Plugins"}, {"LB / RB", "Menus"}})
		} else {
			draw_hints(w, h, []Hint{{"A", "Actions"}, {"B", "Home"}, {"Y", "Get Plugins"}, {"LB / RB", "Menus"}})
		}
	case app.screen == .Channels:
		draw_hints(w, h, []Hint{{"A", "Open"}, {"B", "Home"}, {"Y", "Rescan"}, {"LB / RB", "Menus"}})
	case app.screen == .Settings: draw_hints(w, h, []Hint{{"A", "Select"}, {"B", "Home"}, {"LB / RB", "Menus"}, {"SELECT", "Power"}})
	case app.screen == .Main:
		draw_hints(w, h, []Hint{{"A", "Play"}, {"X", "Actions"}, {"Y", "Rescan"}, {"SELECT", "Options"}, {"LB / RB", "Menus"}, {"START", "Power"}})
	case app.screen == .Library && lib_rail.focus:
		draw_hints(w, h, []Hint{{"A", "Games"}, {"B", "Back"}, {"Y", "Close"}, {"LB / RB", "Menus"}})
	case app.screen == .Library:
		draw_hints(w, h, []Hint{{"A", "Play"}, {"X", "Actions"}, {"B", "Home"}, {"Y", len(app.library_games) > 0 ? "Platforms" : "Rescan"}, {"LB / RB", "Menus"}})
	case app.screen == .Apps:
		draw_hints(w, h, []Hint{{"A", "Open"}, {"X", "Actions"}, {"B", "Home"}, {"Y", "Get Apps"}, {"LB / RB", "Menus"}})
	case:
		draw_hints(w, h, []Hint{{"A", app.screen == .Apps ? "Open" : "Play"}, {"B", "Home"}, {"Y", "Rescan"}, {"LB / RB", "Menus"}})
	}
}

draw_heading :: proc(text: string, count: int, y: f32) {
	draw_t(text, PAD, y, 15, COL_ACCENT)
	if count >= 0 do draw_t(fmt.tprintf("%d", count), PAD + measure_t(text, 15) + 12, y, 15, COL_MUTED)
}

// ---------------------------------------------------------------------------
// Cards

Card :: struct {
	tex:         rl.Texture2D,
	has_tex:     bool,
	title:       string,
	placeholder: string,
	contain:     bool, // show the whole image (covers, icons) instead of filling and cropping
	badge:       string, // small bubble in the art's top-right corner
	badge2:      string, // a second bubble under it ("Suspended")
	kind:        Card_Kind, // games: the glass is tinted by type (CARD_KIND_COL)
	tag:         string,    // e.g. "PC", "PS2", "NES"
	disc:        string,    // small tag in the art's top-left corner ("Disc 2", "Disc 1/3")
	ribbon:      bool,      // GAMES: a diagonal platform band across a corner of the art (Settings > Platform banner)
	platform:    Retro_Platform,
}

Card_Kind :: enum {
	Other,
	Pc,       // a self-contained PC game (_Saber folder + its exe)
	Native,   // a ROM / disc the built-in libretro host plays
	External, // a ROM that needs a separate emulator app
}

CARD_KIND_COL := [Card_Kind]rl.Color {
	.Other    = {},
	.Pc       = {72, 204, 110, 255}, // green
	.Native   = {74, 150, 240, 255}, // blue
	.External = {232, 84, 84, 255},  // red
}

// A platform with no libretro core candidates is played by an external emulator app.
platform_external :: proc(p: Retro_Platform) -> bool {
	return p != .None && len(RETRO_CORES[p]) == 0
}

game_kind :: proc(g: ^Game) -> (Card_Kind, string) {
	if g.bios_dir != "" do return .Other, "BIOS"
	if g.platform == .None do return .Pc, "PC"
	return platform_external(g.platform) ? .External : .Native, ascii_upper(RETRO_PLATFORM_DIR[g.platform], context.temp_allocator)
}

card_for :: proc(s: Screen, i: int) -> Card {
	#partial switch s {
	case .Main: return game_card(&app.drive_games[i])
	case .Library:
		g := &app.library_games[i]
		kind, tag := game_kind(g)
		c := Card{g.box, g.has_box, g.title, "NO ART", true, "", game_suspended(g) ? "Suspended" : "", kind, tag, g.disc_tag, false, g.platform}
		c.ribbon = !lib_rail.filtered && g.bios_dir == "" && app.settings.platform_banner != .Off // one platform shown: the band says nothing
		return c
	case .Movies:
		m := &app.movies[i]
		return {m.thumb, m.has_thumb, m.title, "VIDEO", false, "", "", .Other, "", "", false, .None}
	case .Apps:
		a := &app.shell_apps[i]
		return {a.icon, a.has_icon, a.title, "APP", true, app_is_autostart(a) ? "Autostart" : "", "", .Other, "", "", false, .None}
	}
	return {}
}

game_card :: proc(g: ^Game) -> Card {
	kind, tag := game_kind(g)
	if g.bios_dir != "" do return {tex = bios_art, has_tex = bios_art_ok, title = g.title, placeholder = "BIOS", contain = true, badge = g.drive_label, kind = kind, tag = tag}
	return {g.box, g.has_box, g.title, "NO ART", true, g.mod_name != "" ? fmt.tprintf("Modded : %s", g.mod_name) : "", game_suspended(g) ? "Suspended" : "", kind, tag, g.disc_tag, false, g.platform}
}

fade_color :: proc(c: rl.Color, a: f32) -> rl.Color {
	return with_alpha(c, u8(f32(c.a) * clamp(a, 0, 1)))
}

// `alpha` < 1 fades the whole card (Home cards appearing / vanishing).
draw_card :: proc(c: Card, r: rl.Rectangle, hi: bool, title_size: f32 = 17, alpha: f32 = 1) {
	box := r
	if hi do box.y -= 6
	// game type: the glass is tinted (green PC, blue libretro, red external emulator) with a matching rim
	kind_col := CARD_KIND_COL[c.kind]
	if alpha < 1 {
		draw_panel(box, hi, fade_color(hi ? COL_PANEL_HI : COL_PANEL, alpha), .Card, kind_col)
	} else {
		draw_panel(box, hi, fx = .Card, tint = kind_col)
	}
	if c.kind != .Other {
		rl.DrawRectangleRoundedLinesEx(box, roundness(box, RADIUS), 10, hi ? 2 : 1.5, fade_color(with_alpha(kind_col, hi ? 190 : 130), alpha))
	}
	art := rl.Rectangle{box.x + 8, box.y + 8, box.width - 16, box.height - 16 - TITLE_STRIP}
	if hi do splash_focus_art = art
	tint := fade_color(rl.WHITE, alpha)
	img := art // the picture as drawn
	if c.has_tex && c.contain {
		rl.DrawRectangleRounded(art, roundness(art, RADIUS - 4), 6, fade_color(with_alpha(COL_SHADE, 70), alpha))
		img = draw_texture_contain(c.tex, art, tint)
	} else if c.has_tex {
		draw_texture_cover(c.tex, art, tint)
	} else {
		rl.DrawRectangleRounded(art, roundness(art, RADIUS - 4), 6, fade_color(with_alpha(COL_TINT, 8), alpha))
		draw_t_center(c.placeholder, art.x + art.width * 0.5, art.y + art.height * 0.5 - 8, 15, fade_color(COL_MUTED, alpha))
	}
	if c.ribbon do draw_platform_ribbon(c.platform, img, alpha, app.settings.platform_banner)
	if c.disc != "" {
		// disc number: a small dark chip in the top-left corner (bottom-left under a top-left banner)
		size: f32 = 11
		tw := min(measure_t(c.disc, size), art.width * 0.5)
		chip := rl.Rectangle{art.x + 6, art.y + 6, tw + 12, 19}
		if c.ribbon && app.settings.platform_banner == .Top do chip.y = art.y + art.height - 6 - chip.height
		rl.DrawRectangleRounded(chip, 1, 8, fade_color(rl.Color{16, 18, 24, 210}, alpha))
		rl.DrawRectangleRoundedLinesEx(chip, 1, 8, 1, fade_color(with_alpha(COL_ACCENT, 200), alpha))
		draw_t_fit(c.disc, chip.x + 6, chip.y + 4, tw, size, fade_color(COL_TEXT, alpha), false)
	}
	badge_y := art.y + 6
	for text, i in ([2]string{c.badge, c.badge2}) {
		if text == "" do continue
		size: f32 = 12
		tw := min(measure_t(text, size), art.width - 28)
		pill := rl.Rectangle{art.x + art.width - tw - 22, badge_y, tw + 16, 22}
		col := i == 0 ? COL_ACCENT : rl.Color{232, 192, 76, 255}
		rl.DrawRectangleRounded(pill, 1, 8, fade_color(with_alpha(col, 230), alpha))
		draw_t_fit(text, pill.x + 8, pill.y + 5, tw, size, fade_color(rl.Color{16, 18, 24, 255}, alpha), false)
		badge_y += 28
	}
	draw_t_fit(c.title, box.x + 14, box.y + box.height - TITLE_STRIP + 8, box.width - 28, title_size, fade_color(hi ? COL_TEXT : COL_MUTED, alpha), hi)
	if hi && alpha > 0.98 do draw_focus_ring(box)
}

card_mouse :: proc(s: Screen, i: int, r: rl.Rectangle) {
	if !mouse_over(r) do return
	hover_enter(fmt.tprintf("card-%d-%d", int(s), i))
	if (s == .Main || s == .Library) && rl.IsMouseButtonPressed(.RIGHT) {
		grid_selection(s)^ = i
		game_menu_open(s, i)
		return
	}
	if s == .Apps && rl.IsMouseButtonPressed(.RIGHT) {
		grid_selection(s)^ = i
		app_menu_open(i)
		return
	}
	if rl.IsMouseButtonPressed(.LEFT) {
		sel := grid_selection(s)
		if sel^ == i {
			queue_activate(s, i)
		} else {
			sel^ = i
			sfx_click()
		}
	}
}

// ---------------------------------------------------------------------------
// Home: carousel of games on inserted drives

// Overshoots a little past 1 before settling: a soft "pop".
ease_out_back :: proc(t: f32) -> f32 {
	c1 :: 1.70158
	u := t - 1
	return 1 + (c1 + 1) * u * u * u + c1 * u * u
}

draw_main :: proc(w, h: f32) {
	top := f32(HEADER_H + 28)
	draw_heading("INSERTED", len(app.drive_games), top)
	bottom := h - FOOTER_H - 24

	if len(app.drive_games) == 0 {
		// let the last cards finish vanishing before the hint comes up
		if len(drive_ghosts) > 0 {
			draw_drive_ghosts()
			return
		}
		pw := min(w - PAD * 2, 760)
		r := rl.Rectangle{(w - pw) * 0.5, (top + bottom) * 0.5 - 110, pw, 220}
		draw_panel(r, false)
		bob := 3 * math.sin(f32(rl.GetTime()) * 1.4)
		draw_t_center("Insert a disc or drive", w * 0.5, r.y + 66 + bob, 30, COL_TEXT)
		draw_t_center("Saber looks for a _Saber folder at the drive root or one folder down.", w * 0.5, r.y + 118, 17, COL_MUTED)
		draw_t_center("Your library lives under GAMES.", w * 0.5, r.y + 146, 17, COL_MUTED)
		return
	}

	info_h: f32 = 130
	area_top := top + 40
	area_h := bottom - area_top - info_h
	if cols := home_grid_cols(); cols > 0 {
		draw_main_grid(cols, w, area_top, area_h)
		draw_main_info(w, area_top + area_h + 24)
		return
	}
	card_h := area_h
	card_w := (card_h - TITLE_STRIP) / 1.4
	gap: f32 = 40
	step := card_w * 0.82 + gap
	sel := clamp(app.selected_drive, 0, len(app.drive_games) - 1)

	// each card's glass hugs its box art; cards without art keep the default shape
	n := len(app.drive_games)
	widths := make([]f32, n, context.temp_allocator)
	offsets := make([]f32, n, context.temp_allocator)
	art_h := card_h - 16 - TITLE_STRIP
	for i in 0 ..< n {
		g := &app.drive_games[i]
		widths[i] = card_w
		if g.has_box && g.box.height > 0 {
			aspect := f32(g.box.width) / f32(g.box.height)
			widths[i] = clamp(art_h * aspect, art_h * 0.5, art_h * 1.6) + 16
		}
		if i > 0 do offsets[i] = offsets[i - 1] + (widths[i - 1] + widths[i]) * 0.5 * 0.9 + gap
	}
	target := w * 0.5 - offsets[sel]
	if !app.carousel_ready {
		app.carousel_x = target
		app.carousel_ready = true
	}
	app.carousel_x = smooth_to(app.carousel_x, target, 12)

	// draw far cards first so the focused one sits on top
	order := make([]int, len(app.drive_games), context.temp_allocator)
	for i in 0 ..< len(order) do order[i] = i
	dist :: proc(i: int, sel: int) -> int { return abs(i - sel) }
	for i in 0 ..< len(order) {
		for j in i + 1 ..< len(order) {
			if dist(order[j], sel) > dist(order[i], sel) do order[i], order[j] = order[j], order[i]
		}
	}
	draw_drive_ghosts()
	for i in order {
		g := &app.drive_games[i]
		// cards slide into the gaps left by removed ones, and pop in when inserted
		if !g.has_slot {
			g.slot_x = offsets[i]
			g.has_slot = true
		}
		g.slot_x = smooth_to(g.slot_x, offsets[i], 12)
		g.anim_t = min(1, g.anim_t + rl.GetFrameTime() * 2.4)
		pop := ease_out_back(g.anim_t)
		alpha := min(1, g.anim_t * 1.6)

		cx := app.carousel_x + g.slot_x
		k := clamp(abs(cx - w * 0.5) / step, 0, 1)
		scale := (1 - 0.18 * k) * (0.6 + 0.4 * pop)
		cw := widths[i] * scale
		ch := card_h * scale
		r := rl.Rectangle{cx - cw * 0.5, area_top + (card_h - ch) * 0.5 + (1 - g.anim_t) * 40, cw, ch}
		g.last_rect = r
		if r.x > w || r.x + r.width < 0 do continue
		card_mouse(.Main, i, r)
		live: f32 = g.platform == .N3DS ? consoles.n3ds_banner_fade(g.rom_path) : 0
		if live > 0 {
			if i == sel do splash_focus_art = r // the banner replaces the card: no glass, art or border
		} else {
			draw_card(card_for(.Main, i), r, i == sel, 18, alpha)
		}
		// side cards' banners dim with distance instead of getting the shade box
		if g.platform == .N3DS do consoles.n3ds_banner_draw(g.rom_path, r, alpha * (1 - 0.55 * k), vignette = f32(app.settings.banner_backdrop) / BANNER_BACKDROP_MAX, hot = i == sel || mouse_over(r))
		if k > 0.02 && live == 0 do rl.DrawRectangleRounded(r, roundness(r, RADIUS), 8, with_alpha(COL_SHADE, u8(110 * k * alpha)))
	}

	if mouse_over({0, area_top, w, card_h}) && rl.IsMouseButtonPressed(.RIGHT) && !input.mouse_eaten && !home_cards_hovered() do home_menu_open()
	draw_main_info(w, area_top + card_h + 24)
}

home_cards_hovered :: proc() -> bool {
	for &g in app.drive_games do if mouse_over(g.last_rect) do return true
	return false
}

// The focused Home game's title and facts, under the cards.
draw_main_info :: proc(w, iy: f32) {
	g := &app.drive_games[clamp(app.selected_drive, 0, len(app.drive_games) - 1)]
	draw_t_center(g.title, w * 0.5, iy, 30, COL_TEXT)
	meta := fmt.tprintf("%s  ·  played %s", g.drive_label, format_playtime(g.playtime_seconds))
	if g.tags != "" do meta = fmt.tprintf("%s  ·  %s", g.tags, meta)
	draw_t_center(meta, w * 0.5, iy + 42, 16, COL_MUTED)
	if len(g.info) > 0 {
		parts := make([dynamic]string, context.temp_allocator)
		for line in g.info {
			if line.label == "Serial" || line.label == "System" || line.label == "Released" do continue
			append(&parts, line.value)
		}
		draw_t_center(strings.join(parts[:], "  ·  ", context.temp_allocator), w * 0.5, iy + 68, 16, COL_MUTED)
	}
}

// Columns of Home's grid; 0 = the one-row carousel (setting Unlimited). Card size depends
// only on the setting, never on how many games are inserted.
home_grid_cols :: proc() -> int {
	return max(app.settings.home_per_row, 0)
}

// Home with "Max Games per Row" set: rows of `cols` cards, each card's glass hugging its box
// art, packed with a fixed gap; the grid is centred, rows fill from its left edge. One card height for the whole grid: the
// widest cover still lets `cols` cards fit the width, and it stays well under the area's
// height so the rows above / below the focused (vertically centred) one peek in, faded.
draw_main_grid :: proc(cols: int, w, area_top, area_h: f32) {
	n := len(app.drive_games)
	sel := clamp(app.selected_drive, 0, n - 1)
	gap: f32 = 22
	view_h := area_h - 10 // room for the focus ring under a row

	aspect_of :: proc(g: ^Game) -> f32 {
		if g.has_box && g.box.height > 0 do return clamp(f32(g.box.width) / f32(g.box.height), 0.5, 1.6)
		return 1 / 1.4 // no art: the usual box shape
	}
	max_aspect: f32 = 1 / 1.4
	for &g in app.drive_games do max_aspect = max(max_aspect, aspect_of(&g))
	// fewer games than a row holds: size for the games there are, so they scale up; a single
	// row has no neighbours to peek, so it may use the full height
	used := min(n, cols)
	total_rows := (n + cols - 1) / cols
	slot_w := (w - PAD * 2 - gap * f32(used - 1)) / f32(used)
	max_h: f32 = total_rows > 1 ? HOME_GRID_MAX_H : 1
	art_h := min((slot_w - 16) / max_aspect, view_h * max_h - 16 - TITLE_STRIP)
	card_h := art_h + 16 + TITLE_STRIP
	row_h := card_h + gap

	// focused row centred, clamped so the first / last row sit at the edges
	content_h := f32(total_rows) * row_h - gap
	target := f32(sel / cols) * row_h - (view_h - card_h) * 0.5
	target = content_h <= view_h ? (content_h - view_h) * 0.5 : clamp(target, 0, content_h - view_h)
	app.scroll[.Main] = smooth_to(app.scroll[.Main], target, 14)

	// the grid as a whole is centred on its widest row; each row fills from that left edge
	grid_w: f32 = 0
	for row in 0 ..< total_rows {
		row_w := -gap
		for i in row * cols ..< min(row * cols + cols, n) do row_w += art_h * aspect_of(&app.drive_games[i]) + 16 + gap
		grid_w = max(grid_w, row_w)
	}
	grid_left := (w - grid_w) * 0.5

	draw_drive_ghosts()
	push_clip({0, area_top - 12, w, area_h + 12})
	hit := false
	for row in 0 ..< total_rows {
		a, b := row * cols, min(row * cols + cols, n)
		x := grid_left
		y := area_top + f32(row) * row_h - app.scroll[.Main]
		// rows fade with how much of them is in view; follows the smooth scroll, so it eases too
		vis_top, vis_bot := max(y, area_top), min(y + card_h, area_top + view_h)
		frac := clamp((vis_bot - vis_top) / card_h, 0, 1)
		frac = frac * frac * (3 - 2 * frac) // smoothstep
		row_alpha := 0.35 + 0.65 * frac
		for i in a ..< b {
			g := &app.drive_games[i]
			cw := art_h * aspect_of(g) + 16
			g.anim_t = min(1, g.anim_t + rl.GetFrameTime() * 2.4)
			pop := ease_out_back(g.anim_t)
			alpha := min(1, g.anim_t * 1.6) * row_alpha
			scale := 0.6 + 0.4 * pop
			r := rl.Rectangle{x + cw * (1 - scale) * 0.5, y + card_h * (1 - scale) * 0.5 + (1 - g.anim_t) * 40, cw * scale, card_h * scale}
			x += cw + gap
			g.last_rect = r
			g.has_slot = false // back in the carousel, cards start from their slot again
			if r.y + r.height < area_top - 12 || r.y > area_top + area_h do continue
			if mouse_over(r) do hit = true
			card_mouse(.Main, i, r)
			live: f32 = g.platform == .N3DS ? consoles.n3ds_banner_fade(g.rom_path) : 0
			if live > 0 {
				if i == sel do splash_focus_art = r // the banner replaces the card: no glass, art or border
			} else {
				draw_card(card_for(.Main, i), r, i == sel, cw < 200 ? 15 : 18, alpha)
			}
			if g.platform == .N3DS do consoles.n3ds_banner_draw(g.rom_path, r, alpha, vignette = f32(app.settings.banner_backdrop) / BANNER_BACKDROP_MAX, hot = i == sel || mouse_over(r))
		}
	}
	pop_clip()
	if !hit && !input.mouse_eaten && mouse_over({0, area_top, w, area_h}) && rl.IsMouseButtonPressed(.RIGHT) do home_menu_open()
}

HOME_GRID_MAX_H :: 0.7

// A stepped slider panel of the Home menu; returns the stop dragged to.
home_slider :: proc(sr: rl.Rectangle, row: Home_Menu_Row, drag_id: int, title, value: string, labels: []string, cur: int) -> (int, bool) {
	focused := home_menu.sel == int(row)
	draw_glass(sr, 16, focused ? COL_PANEL_HI : COL_PANEL, 0.2, COL_ACCENT, focused ? 0.35 : 0, refract = 6)
	draw_t(title, sr.x + 18, sr.y + 14, 18, focused ? COL_TEXT : COL_MUTED)
	draw_t_right(value, sr.x + sr.width - 18, sr.y + 14, 18, focused ? COL_ACCENT : COL_MUTED)
	track := rl.Rectangle{sr.x + 30, sr.y + 64, sr.width - 60, 6}
	stops := len(labels)
	step := track.width / f32(stops - 1)
	hit := rl.Rectangle{track.x - 16, track.y - 22, track.width + 32, 44}
	if home_menu.open && mouse_over(hit, true) && rl.IsMouseButtonPressed(.LEFT) {
		home_menu.drag = drag_id
		home_menu.sel = int(row)
	}
	out, changed := cur, false
	if home_menu.drag == drag_id {
		if rl.IsMouseButtonDown(.LEFT) {
			x := rl.GetMousePosition().x - draw_dx - track.x
			out, changed = clamp(int(x / step + 0.5), 0, stops - 1), true
		} else {
			home_menu.drag = 0
		}
	}
	rl.DrawRectangleRounded(track, 1, 6, with_alpha(COL_SHADE, 90))
	rl.DrawRectangleRounded({track.x, track.y, step * f32(cur), track.height}, 1, 6, focused ? COL_ACCENT : COL_MUTED)
	for i in 0 ..< stops {
		x := track.x + step * f32(i)
		rl.DrawCircleV({x, track.y + 3}, 3, i <= cur ? COL_TEXT : COL_FAINT)
		draw_t_center(labels[i], x, track.y + 12, 12, i == cur ? COL_TEXT : COL_MUTED)
	}
	kr: f32 = focused ? 13 : 11
	kx := track.x + step * f32(cur)
	knob := rl.Rectangle{kx - kr * 1.4, track.y + 3 - kr, kr * 2.8, kr * 2}
	draw_soft_shadow(knob, kr, 0.6)
	draw_glass(knob, kr, rl.WHITE, ui_theme_light ? 0.5 : 0.28, COL_ACCENT, focused ? 0.5 : 0, refract = 6, fx = .Button)
	return out, changed && out != cur
} // a card's share of the grid's height at most: neighbour rows peek in

// ---------------------------------------------------------------------------
// Grid pages (games / movies / apps)

Grid_Layout :: struct {
	cols:   int,
	aspect: f32, // art height / width
}

grid_layout :: proc(s: Screen) -> Grid_Layout {
	#partial switch s {
	case .Movies: return {3, 0.5625}
	case .Apps: return {4, 1}
	}
	return {4, 1.4}
}

draw_grid_page :: proc(s: Screen, heading, empty: string, w, h: f32) {
	top := f32(HEADER_H + 28)
	// GAMES: the platform rail on the left, the grid over its filtered view (games_rail.odin)
	lib := s == .Library && len(app.library_games) > 0
	view: []int
	n := grid_count(s)
	if lib {
		view = lib_view()
		n = len(view)
	}
	if s == .Apps {
		draw_apps_tabs(top)
	} else if lib && lib_rail.filtered {
		draw_heading(fmt.tprintf("%s  ·  %s", heading, ascii_upper(platform_name(lib_rail.platform), context.temp_allocator)), n, top)
	} else {
		draw_heading(heading, n, top)
	}
	grid_top := top + 36
	bottom := h - FOOTER_H - 20
	// the rail takes its room from the info panel; widened, it pushes the grid over by more
	rail := rl.Rectangle{PAD, grid_top, LIB_RAIL_W, bottom - grid_top}
	push: f32
	if lib {
		lib_rail_update(rail)
		push = lib_rail_extra()
	}
	left_w := math.round(w * (lib ? 0.64 : 0.6) + push)
	gx := lib ? PAD + LIB_RAIL_W + 18 + push : PAD
	area := rl.Rectangle{gx, grid_top, left_w - gx - 16, bottom - grid_top}

	detail := rl.Rectangle{left_w + 8, grid_top, w - left_w - 8 - PAD, area.height}
	if n == 0 {
		draw_t(empty, gx, grid_top + 8, 18, COL_MUTED)
		draw_panel(detail, false)
		if lib do draw_lib_rail(rail)
		return
	}

	lay := grid_layout(s)
	gap: f32 = 18
	cell_w := (area.width - gap * f32(lay.cols - 1)) / f32(lay.cols)
	cell_h := cell_w * lay.aspect + TITLE_STRIP + 16
	row_h := cell_h + gap
	sel := lib ? lib_view_pos(view) : clamp(grid_selection(s)^, 0, n - 1)

	// keep the focused row in view
	row_y := f32(sel / lay.cols) * row_h
	target := app.scroll[s]
	if row_y < target do target = row_y
	if row_y + cell_h + 10 > target + area.height do target = row_y + cell_h + 10 - area.height
	app.scroll[s] = smooth_to(app.scroll[s], max(target, 0), 14)

	// room above the first row for the lifted focus card and its ring
	push_clip({gx - 12, area.y - 12, left_w - gx + 12, area.height + 12})
	for vi in 0 ..< n {
		i := lib ? view[vi] : vi
		r := rl.Rectangle{
			area.x + f32(vi % lay.cols) * (cell_w + gap),
			area.y + f32(vi / lay.cols) * row_h - app.scroll[s],
			cell_w,
			cell_h,
		}
		if r.y + r.height < area.y - 12 || r.y > area.y + area.height do continue
		card_mouse(s, i, r)
		draw_card(card_for(s, i), r, vi == sel)
	}
	pop_clip()

	draw_detail(s, lib ? view[sel] : sel, detail)
	if lib do draw_lib_rail(rail)
}

// Right-hand info panel.
draw_detail :: proc(s: Screen, i: int, r: rl.Rectangle) {
	draw_panel(r, false, with_alpha(COL_PANEL_SOLID, 214))
	x := r.x + 28
	y := r.y + 28
	iw := r.width - 56
	action := "PLAY"

	kv :: proc(label, value: string, x: f32, y: ^f32, w: f32) {
		if value == "" do return
		draw_t(label, x, y^, 15, COL_MUTED)
		draw_t_fit(value, x + 110, y^ - 1, w - 110, 17, COL_TEXT, false)
		y^ += 30
	}

	#partial switch s {
	case .Library:
		g := &app.library_games[i]
		if g.platform == .N3DS && g.rom_path != "" {
			// the 3DS banner, live; the icon tile until it's loaded
			br := rl.Rectangle{x, y, iw, math.round(iw * 0.6)}
			if !consoles.n3ds_banner_draw(g.rom_path, br, radius = RADIUS - 4) && g.has_box do draw_texture_cover(g.box, br, rl.WHITE)
			y += br.height + 20
		} else if g.has_logo do y += draw_texture_fit(g.logo, x, y, iw, 96) + 20
		draw_t_fit(g.title, x, y, iw, 30, COL_TEXT, true)
		y += 42
		if g.bios_dir == "" {
			tw := platform_tile_w(g.platform, 30)
			draw_platform_tile(g.platform, {x, y - 2, tw, 30})
			draw_t_fit(platform_name(g.platform), x + tw + 12, y + 4, iw - tw - 12, 17, COL_TEXT, false)
			y += 42
		}
		if g.tags != "" && !eq_fold(g.tags, platform_name(g.platform)) { // installs write tags = the platform name
			draw_t_fit(g.tags, x, y, iw, 16, COL_ACCENT, false)
			y += 34
		}
		kv("Played", format_playtime(g.playtime_seconds), x, &y, iw)
		kv("Last", g.date_last, x, &y, iw)
		kv("First", g.date_first, x, &y, iw)
		kv("Source", g.from_drive ? g.drive_label : "Library", x, &y, iw)
		for line in g.info do kv(line.label, line.value, x, &y, iw)
	case .Movies:
		m := &app.movies[i]
		if m.has_thumb do y += draw_texture_fit(m.thumb, x, y, iw, min(iw * 0.5625, r.height * 0.4)) + 20
		draw_t_fit(m.title, x, y, iw, 30, COL_TEXT, true)
		y += 46
		kv("File", filepath.base(m.path), x, &y, iw)
		if movie_player_label != "" {
			kv("Player", movie_player_label, x, &y, iw)
		} else {
			draw_t("No player found — install VLC", x, y, 16, COL_WARN)
		}
	case .Apps:
		a := &app.shell_apps[i]
		action = "OPEN"
		if a.has_icon do y += draw_texture_fit(a.icon, x, y, iw, 110) + 20
		draw_t_fit(a.title, x, y, iw, 30, COL_TEXT, true)
		y += 46
		if strings.trim_space(a.exe) == "" {
			draw_t("No exe set in the .toml", x, y, 16, COL_WARN)
		} else {
			kv("Program", filepath.base(a.exe), x, &y, iw)
			kv("Args", strings.trim_space(a.args), x, &y, iw)
		}
		if app_is_autostart(a) {
			kv("Autostart", app.settings.launch_mode == .Standalone ? "On (needs Autorun or Shellrun)" : "On sign-in", x, &y, iw)
		}
	}

	btn := rl.Rectangle{x, r.y + r.height - 28 - 52, min(iw, 240), 52}
	if s == .Library {
		if on, total := game_mods(&app.library_games[i]); total > 0 do draw_mods_notice({x, btn.y - 16 - 64, iw, 64}, on, total)
	}
	if ui_button(fmt.tprintf("detail-%d", int(s)), btn, "", true) do queue_activate(s, i)
	gw := draw_glyph("A", btn.x + 18, btn.y + btn.height * 0.5)
	draw_t(action, btn.x + 18 + gw + 12, btn.y + 16, 20, COL_TEXT)
}

// ---------------------------------------------------------------------------
// Settings

SETTINGS_LABELS := [Settings_Row]string {
	.Ui_Theme    = "UI theme",
	.Ui_Shaders  = "UI shaders",
	.Wallpaper   = "Wallpaper",
	.Wallpaper_Auto = "Wallpaper autochange",
	.Music       = "Theme music",
	.Music_Auto  = "Music autochange",
	.Volume      = "Music volume",
	.Wallpaper_Opacity = "Wallpaper opacity",
	.Font        = "Font",
	.Online_Mode = "Online Mode",
	.Xbox_Button = "Xbox button opens",
	.Ignored_Drives = "Ignored drives",
	.Visible_Tabs = "Visible Tabs",
	.Platform_Banner = "Platform banner",
	.Emulation   = "Emulation",
	.Save_States = "Save states",
	.Launch_Mode = "Launch mode",
	.Updates     = "Check for updates",
	.Desktop     = "Desktop",
	.Restart     = "Restart Saber",
}

// Returns the index of a clicked option, or -1.
// Title, subtitle and a column of buttons; returns the one clicked (-1 = none). With `hover`, the
// mouse also moves that selection.
// `icons` (optional, one per label) draws a Menu_Icon at each button's left.
draw_modal_menu :: proc(title, sub: string, labels: []string, sel: int, t: f32, w, h: f32, interactive: bool, pw: f32 = 460, hover: ^int = nil, marquee := true, icons: []Menu_Icon = nil) -> int {
	bh: f32 = 54
	gap: f32 = 10
	r := modal_panel({0, 0, w, h}, pw, 104 + f32(len(labels)) * (bh + gap) + 14, t)
	if t < 0.5 do return -1
	draw_t_fit(title, r.x + 28, r.y + 26, r.width - 56, 26, COL_TEXT, marquee)
	draw_t(sub, r.x + 28, r.y + 62, 15, COL_MUTED)
	clicked := -1
	for label, i in labels {
		br := rl.Rectangle{r.x + 24, r.y + 104 + f32(i) * (bh + gap), r.width - 48, bh}
		icon := i < len(icons) ? icons[i] : .None
		if interactive {
			if hover != nil && mouse_over(br, true) do hover^ = i
			if ui_button(fmt.tprintf("modal-%d", i), br, label, i == (hover != nil ? hover^ : sel), true, icon) do clicked = i
		} else {
			ui_button("", br, label, false, true, icon)
		}
	}
	return clicked
}

// ---------------------------------------------------------------------------
// Menu icons: small line drawings (raylib shapes, no atlas) for menu rows, `r` = half size.

MENU_ICON_R :: 11

Menu_Icon :: enum u8 {
	None,
	Play,
	Pause,
	Install,  // arrow into a tray
	Device,   // USB stick
	Cancel,   // stop in a circle
	Folder,
	Mods,     // sliders
	Plugin,   // plug
	Delete,   // bin
	Close,    // X
	Save,     // floppy
	Load,     // arrow out of a tray
	Settings, // gear
	Power,
	Restart,  // circular arrow
	Log_Out,
	Desktop,
	Home,
	Star,
	Image,
	Disc,
	Check,
	Pointer,  // mouse arrow (virtual cursor)
}

// raylib culls clockwise triangles: wind them the way it wants.
icon_tri :: proc(a, b, c: rl.Vector2, col: rl.Color) {
	if (b.x - a.x) * (c.y - a.y) - (b.y - a.y) * (c.x - a.x) > 0 {
		rl.DrawTriangle(a, c, b, col)
	} else {
		rl.DrawTriangle(a, b, c, col)
	}
}

// Angle in degrees, 0 = right, growing clockwise (raylib's DrawRing convention).
icon_polar :: proc(c: rl.Vector2, rad, deg: f32) -> rl.Vector2 {
	a := deg * math.PI / 180
	return {c.x + math.cos(a) * rad, c.y + math.sin(a) * rad}
}

draw_menu_icon :: proc(icon: Menu_Icon, c: rl.Vector2, r: f32, col: rl.Color) {
	th := max(r * 0.17, 1.6) // stroke
	line :: proc(c: rl.Vector2, r: f32, x0, y0, x1, y1: f32, th: f32, col: rl.Color) {
		rl.DrawLineEx({c.x + x0 * r, c.y + y0 * r}, {c.x + x1 * r, c.y + y1 * r}, th, col)
	}
	box :: proc(c: rl.Vector2, r: f32, x, y, w, h: f32, th: f32, col: rl.Color, round: f32 = 0.25) {
		rl.DrawRectangleRoundedLinesEx({c.x + x * r, c.y + y * r, w * r, h * r}, round, 6, th, col)
	}
	fill :: proc(c: rl.Vector2, r: f32, x, y, w, h: f32, col: rl.Color) {
		rl.DrawRectangleRec({c.x + x * r, c.y + y * r, w * r, h * r}, col)
	}
	p :: proc(c: rl.Vector2, r, x, y: f32) -> rl.Vector2 { return {c.x + x * r, c.y + y * r} }
	switch icon {
	case .None:
	case .Play:
		icon_tri(p(c, r, -0.55, -0.8), p(c, r, -0.55, 0.8), p(c, r, 0.85, 0), col)
	case .Pause:
		fill(c, r, -0.6, -0.75, 0.4, 1.5, col)
		fill(c, r, 0.2, -0.75, 0.4, 1.5, col)
	case .Install, .Load:
		up := icon == .Load
		line(c, r, 0, up ? 0.35 : -0.95, 0, up ? -0.55 : 0.1, th, col)
		if up {
			icon_tri(p(c, r, 0, -0.95), p(c, r, -0.45, -0.4), p(c, r, 0.45, -0.4), col)
		} else {
			icon_tri(p(c, r, 0, 0.5), p(c, r, -0.45, -0.05), p(c, r, 0.45, -0.05), col)
		}
		line(c, r, -0.9, 0.35, -0.9, 0.9, th, col)
		line(c, r, -0.9 - th * 0.5 / r, 0.9, 0.9 + th * 0.5 / r, 0.9, th, col)
		line(c, r, 0.9, 0.9, 0.9, 0.35, th, col)
	case .Device:
		box(c, r, -0.5, -0.3, 1.0, 1.25, th, col, 0.35)
		box(c, r, -0.32, -0.95, 0.64, 0.65, th, col, 0.1)
		fill(c, r, -0.17, -0.75, 0.12, 0.2, col)
		fill(c, r, 0.05, -0.75, 0.12, 0.2, col)
	case .Cancel:
		rl.DrawRing(c, r * 0.95 - th, r * 0.95, 0, 360, 32, col)
		fill(c, r, -0.32, -0.32, 0.64, 0.64, col)
	case .Folder:
		box(c, r, -0.95, -0.5, 1.9, 1.3, th, col, 0.15)
		rl.DrawRectangleRounded({c.x - r * 0.95, c.y - r * 0.8, r * 0.85, r * 0.45}, 0.4, 4, col)
	case .Mods:
		knobs := [3]f32{0.35, -0.4, 0.1}
		for kx, k in knobs {
			y := -0.6 + f32(k) * 0.6
			line(c, r, -0.9, y, 0.9, y, th, col)
			rl.DrawCircleV(p(c, r, kx, y), r * 0.24, col)
		}
	case .Plugin:
		rl.DrawRectangleRounded({c.x - r * 0.6, c.y - r * 0.35, r * 1.2, r * 0.8}, 0.45, 6, col)
		line(c, r, -0.28, -0.35, -0.28, -0.95, th, col)
		line(c, r, 0.28, -0.35, 0.28, -0.95, th, col)
		line(c, r, 0, 0.45, 0, 0.95, th, col)
	case .Delete:
		line(c, r, -0.85, -0.6, 0.85, -0.6, th, col)
		box(c, r, -0.25, -0.95, 0.5, 0.4, th * 0.8, col, 0.3)
		line(c, r, -0.62, -0.6, -0.5, 0.92, th, col)
		line(c, r, -0.5, 0.92, 0.5, 0.92, th, col)
		line(c, r, 0.5, 0.92, 0.62, -0.6, th, col)
		line(c, r, -0.18, -0.3, -0.15, 0.62, th * 0.8, col)
		line(c, r, 0.18, -0.3, 0.15, 0.62, th * 0.8, col)
	case .Close:
		line(c, r, -0.7, -0.7, 0.7, 0.7, th * 1.2, col)
		line(c, r, -0.7, 0.7, 0.7, -0.7, th * 1.2, col)
	case .Save:
		box(c, r, -0.85, -0.85, 1.7, 1.7, th, col, 0.15)
		fill(c, r, -0.45, -0.85, 0.85, 0.55, col)
		fill(c, r, -0.5, 0.2, 1.0, 0.6, col)
	case .Settings:
		for k in 0 ..< 8 {
			a := f32(k) * 45
			rl.DrawLineEx(icon_polar(c, r * 0.5, a), icon_polar(c, r * 0.98, a), th * 1.7, col)
		}
		rl.DrawRing(c, r * 0.3, r * 0.72, 0, 360, 24, col)
	case .Power:
		rl.DrawRing(c, r * 0.85 - th, r * 0.85, -50, 230, 28, col)
		line(c, r, 0, -1, 0, -0.1, th, col)
	case .Restart:
		rl.DrawRing(c, r * 0.8 - th, r * 0.8, 20, 300, 28, col)
		// arrow head at the ring's end, pointing on along the circle
		a: f32 = 300 * math.PI / 180
		e := icon_polar(c, r * 0.8 - th * 0.5, 300)
		t := rl.Vector2{-math.sin(a), math.cos(a)}
		n := rl.Vector2{math.cos(a), math.sin(a)}
		icon_tri(e + t * r * 0.5, e + n * r * 0.38, e - n * r * 0.38, col)
	case .Log_Out:
		line(c, r, -0.1, -0.9, -0.85, -0.9, th, col)
		line(c, r, -0.85, -0.9, -0.85, 0.9, th, col)
		line(c, r, -0.85, 0.9, -0.1, 0.9, th, col)
		line(c, r, -0.35, 0, 0.55, 0, th, col)
		icon_tri(p(c, r, 0.95, 0), p(c, r, 0.45, -0.42), p(c, r, 0.45, 0.42), col)
	case .Desktop:
		box(c, r, -0.95, -0.8, 1.9, 1.25, th, col, 0.15)
		line(c, r, 0, 0.45, 0, 0.85, th, col)
		line(c, r, -0.45, 0.88, 0.45, 0.88, th, col)
	case .Home:
		icon_tri(p(c, r, 0, -0.95), p(c, r, -0.95, -0.05), p(c, r, 0.95, -0.05), col)
		box(c, r, -0.6, -0.1, 1.2, 1.0, th, col, 0.1)
		fill(c, r, -0.18, 0.35, 0.36, 0.55, col)
	case .Star:
		for k in 0 ..< 5 {
			a := f32(k) * 72 - 90
			icon_tri(c, icon_polar(c, r, a), icon_polar(c, r * 0.42, a + 36), col)
			icon_tri(c, icon_polar(c, r * 0.42, a - 36), icon_polar(c, r, a), col)
		}
	case .Image:
		box(c, r, -0.95, -0.8, 1.9, 1.6, th, col, 0.15)
		icon_tri(p(c, r, -0.7, 0.6), p(c, r, -0.15, -0.15), p(c, r, 0.35, 0.6), col)
		icon_tri(p(c, r, 0.05, 0.6), p(c, r, 0.4, 0.1), p(c, r, 0.75, 0.6), col)
		rl.DrawCircleV(p(c, r, 0.45, -0.35), r * 0.18, col)
	case .Disc:
		rl.DrawRing(c, r * 0.95 - th, r * 0.95, 0, 360, 32, col)
		rl.DrawRing(c, r * 0.22, r * 0.22 + th, 0, 360, 16, col)
		rl.DrawRing(c, r * 0.58, r * 0.58 + th * 0.6, 200, 260, 8, col)
	case .Check:
		line(c, r, -0.8, 0.05, -0.25, 0.6, th * 1.2, col)
		line(c, r, -0.25, 0.6, 0.8, -0.6, th * 1.2, col)
	case .Pointer:
		// arrow head pointing up-left, with its tail
		icon_tri(p(c, r, -0.6, -0.95), p(c, r, -0.6, 0.55), p(c, r, 0.55, 0.2), col)
		line(c, r, -0.05, 0.3, 0.4, 0.95, th * 1.3, col)
	}
}

// ---------------------------------------------------------------------------
// Checkbox list modal (Visible Tabs, Ignored drives): A / Left / Right / click toggles the row,
// B or a click outside closes.

CHECK_ROW_H :: 58

// A mouse click (not on a pad) outside r: closes a modal.
clicked_outside :: proc(r: rl.Rectangle) -> bool {
	return !input.using_pad && rl.IsMouseButtonPressed(.LEFT) && !rl.CheckCollisionPointRec(rl.GetMousePosition(), r)
}

Check_Row :: struct {
	label:   string,
	checked: bool,
	locked:  bool, // stays muted when focused
}

check_modal_input :: proc(sel: ^int, n: int) -> (toggle, close: bool) {
	if input.cancel || input.power do return false, true
	if n == 0 do return false, input.confirm
	nav_list(sel, n)
	return input.confirm || input.left || input.right, false
}

// The row clicked (-1 = none); `close` = a click outside the panel.
draw_check_modal :: proc(id, title, sub, empty: string, rows: []Check_Row, sel: ^int, t: f32, open: bool, w, h: f32) -> (toggle: int, close: bool) {
	toggle = -1
	r := modal_panel({0, 0, w, h}, min(w - PAD * 2, 620), 104 + f32(max(len(rows), 1)) * (CHECK_ROW_H + 8) + 20, t)
	if t < 0.5 do return
	draw_t(title, r.x + 28, r.y + 26, 26, COL_TEXT)
	draw_t(sub, r.x + 28, r.y + 62, 15, COL_MUTED)
	if len(rows) == 0 do draw_t(empty, r.x + 28, r.y + 110, 18, COL_MUTED)
	inside := false
	for row, i in rows {
		rr := rl.Rectangle{r.x + 24, r.y + 104 + f32(i) * (CHECK_ROW_H + 8), r.width - 48, CHECK_ROW_H}
		if open && mouse_over(rr, true) {
			inside = true
			if list_row_mouse(id, i, rr, sel) do toggle = i
		}
		focused := i == sel^
		draw_panel(rr, focused)
		draw_t_fit(row.label, rr.x + 20, rr.y + (CHECK_ROW_H - 20) * 0.5, rr.width - 160, 20, focused && !row.locked ? COL_TEXT : COL_MUTED, focused)
		draw_checkbox(rr, row.checked, focused)
	}
	close = open && !inside && clicked_outside(r)
	return
}

draw_power_dialog :: proc(w, h: f32) {
	if !modal_fade(&app.power_t, app.power_open) do return
	title := "Power"
	sub := app.in_shell ? "Saber is this account's shell" : app.settings.launch_mode == .Standalone ? "Quit Saber?" : "Quit Saber or power off the PC"
	if app.power_confirm != .Cancel {
		title = fmt.tprintf("%s?", POWER_LABELS[app.power_confirm])
		sub = "Unsaved progress in running games will be lost"
	}
	if clicked := draw_modal_menu(title, sub, power_labels(), app.power_sel, app.power_t, w, h, app.power_open, icons = power_icons()); clicked >= 0 {
		app.power_sel = clicked
		apply_power_choice()
	}
}

// ======== input ========

// Every pad is read: controllers often reconnect under a new index after a game
// or Steam Input has had them, which used to leave the launcher deaf.
MAX_PADS :: 4
STICK_DEAD :: 0.52
NAV_FIRST :: 0.28
NAV_REPEAT :: 0.11

Nav_Dir :: enum {
	None,
	Left,
	Right,
	Up,
	Down,
}

Input :: struct {
	up, down, left, right: bool,
	confirm:               bool, // A
	cancel:                bool, // B
	menu_l:                bool, // LB
	menu_r:                bool, // RB
	power:                 bool, // Select / Back
	extra:                 bool, // Y
	action:                bool, // X: a game's actions menu (install.odin)
	menu:                  bool, // Start / Backspace (Start also sets power)
	select:                bool, // Select / Back (also sets power): Home's options menu
	using_pad:             bool,
	mouse_eaten:           bool, // a modal took this frame's mouse: screens below ignore hover/clicks
	repeat_dir:            Nav_Dir,
	repeat_at:             f64,
}

input: Input

eat_input :: proc() {
	input.up, input.down, input.left, input.right = false, false, false, false
	input.confirm, input.cancel, input.menu_l, input.menu_r = false, false, false, false
	input.power, input.extra, input.action, input.menu, input.select = false, false, false, false, false
}

input_poll :: proc() {
	eat_input()
	input.mouse_eaten = false
	vcursor_update() // while it's on, the pad is the mouse (vcursor.odin): Saber's menus skip it below

	if rl.GetMouseDelta() != {} || rl.IsMouseButtonPressed(.LEFT) do input.using_pad = false

	// Digital directions (d-pad, keys) win over the stick, so a drifting or resting
	// stick can't cancel or hijack a deliberate press.
	dx, dy: f32
	ax, ay: f32
	for p in 0 ..< i32(MAX_PADS) {
		if vcursor.on || !rl.IsGamepadAvailable(p) do continue
		if rl.IsGamepadButtonDown(p, .LEFT_FACE_LEFT) { dx -= 1 }
		if rl.IsGamepadButtonDown(p, .LEFT_FACE_RIGHT) { dx += 1 }
		if rl.IsGamepadButtonDown(p, .LEFT_FACE_UP) { dy -= 1 }
		if rl.IsGamepadButtonDown(p, .LEFT_FACE_DOWN) { dy += 1 }
		sx := rl.GetGamepadAxisMovement(p, .LEFT_X)
		sy := rl.GetGamepadAxisMovement(p, .LEFT_Y)
		if abs(sx) > abs(ax) { ax = sx }
		if abs(sy) > abs(ay) { ay = sy }
		if rl.IsGamepadButtonPressed(p, .RIGHT_FACE_DOWN) { input.confirm = true }
		if rl.IsGamepadButtonPressed(p, .RIGHT_FACE_RIGHT) { input.cancel = true }
		if rl.IsGamepadButtonPressed(p, .LEFT_TRIGGER_1) { input.menu_l = true }
		if rl.IsGamepadButtonPressed(p, .RIGHT_TRIGGER_1) { input.menu_r = true }
		if rl.IsGamepadButtonPressed(p, .MIDDLE_LEFT) || rl.IsGamepadButtonPressed(p, .MIDDLE_RIGHT) { input.power = true }
		if rl.IsGamepadButtonPressed(p, .MIDDLE_RIGHT) { input.menu = true }
		if rl.IsGamepadButtonPressed(p, .MIDDLE_LEFT) { input.select = true }
		if rl.IsGamepadButtonPressed(p, .RIGHT_FACE_UP) { input.extra = true }
		if rl.IsGamepadButtonPressed(p, .RIGHT_FACE_LEFT) { input.action = true }
	}

	if rl.IsKeyDown(.LEFT) || rl.IsKeyDown(.A) { dx -= 1 }
	if rl.IsKeyDown(.RIGHT) || rl.IsKeyDown(.D) { dx += 1 }
	if rl.IsKeyDown(.UP) || rl.IsKeyDown(.W) { dy -= 1 }
	if rl.IsKeyDown(.DOWN) || rl.IsKeyDown(.S) { dy += 1 }
	if rl.IsKeyPressed(.ENTER) || rl.IsKeyPressed(.SPACE) { input.confirm = true }
	if rl.IsKeyPressed(.BACKSPACE) { input.cancel = true }
	if rl.IsKeyPressed(.Q) || rl.IsKeyPressed(.LEFT_BRACKET) { input.menu_l = true }
	if rl.IsKeyPressed(.E) || rl.IsKeyPressed(.RIGHT_BRACKET) { input.menu_r = true }
	if rl.IsKeyPressed(.ESCAPE) || rl.IsKeyPressed(.TAB) { input.power = true }
	if rl.IsKeyPressed(.F5) || rl.IsKeyPressed(.Y) { input.extra = true }
	if rl.IsKeyPressed(.X) { input.action = true }
	if rl.IsKeyPressed(.BACKSPACE) { input.menu = true } // also cancel; Home has nothing to go back to

	dir := Nav_Dir.None
	if dy != 0 {
		dir = dy < 0 ? .Up : .Down
	} else if dx != 0 {
		dir = dx < 0 ? .Left : .Right
	} else if max(abs(ax), abs(ay)) >= STICK_DEAD {
		if abs(ax) > abs(ay) {
			dir = ax < 0 ? .Left : .Right
		} else {
			dir = ay < 0 ? .Up : .Down
		}
	}

	now := rl.GetTime()
	fire := false
	if dir == .None {
		input.repeat_dir = .None
	} else if dir != input.repeat_dir {
		input.repeat_dir = dir
		input.repeat_at = now + NAV_FIRST
		fire = true
	} else if now >= input.repeat_at {
		input.repeat_at = now + NAV_REPEAT
		fire = true
	}
	if fire {
		input.using_pad = true
		switch dir {
		case .Left: input.left = true
		case .Right: input.right = true
		case .Up: input.up = true
		case .Down: input.down = true
		case .None:
		}
	}
	if input.confirm || input.cancel || input.menu_l || input.menu_r || input.power || input.action do input.using_pad = true
}

// Up / Down through n rows with wrap-around; true (and a click) when it moved.
nav_list :: proc(sel: ^int, n: int) -> bool {
	if n <= 0 || input.up == input.down do return false
	sel^ = cycle(sel^, input.up ? -1 : 1, n)
	sfx_click()
	return true
}

// Moves a grid/list selection; returns true when it changed.
nav_grid :: proc(sel: ^int, count, cols: int) -> bool {
	if count <= 0 do return false
	old := sel^
	i := clamp(sel^, 0, count - 1)
	if input.left { i = cycle(i, -1, count) }
	if input.right { i = cycle(i, 1, count) }
	if input.up && i - cols >= 0 { i -= cols }
	if input.down {
		if i + cols < count {
			i += cols
		} else if i / cols < (count - 1) / cols {
			i = count - 1 // jump to the last item of a shorter final row
		}
	}
	sel^ = i
	if i != old {
		sfx_click()
		return true
	}
	return false
}

SCREEN_ORDER :: [SCREEN_COUNT]Screen{.Main, .Library, .Channels, .Movies, .Apps, .Plugins, .Settings}

go_screen :: proc(next: Screen) {
	if next == app.screen || !tab_visible(next) do return
	dir := int(next) - int(app.screen)
	if dir > SCREEN_COUNT / 2 { dir -= SCREEN_COUNT }
	if dir < -SCREEN_COUNT / 2 { dir += SCREEN_COUNT }
	app.swipe_from = app.screen
	app.screen = next
	app.swipe_dir = f32(dir)
	app.swipe_t = 0
	app.dropdown_open = false
	drives_menu.open = false
	sfx_click()
}

cycle_screen :: proc(delta: int) {
	order := SCREEN_ORDER
	i := int(app.screen)
	for _ in 0 ..< SCREEN_COUNT {
		i = cycle(i, delta, SCREEN_COUNT)
		if tab_visible(order[i]) do break
	}
	go_screen(order[i])
}

update_swipe :: proc() {
	app.swipe_t = min(1, app.swipe_t + rl.GetFrameTime() * 4)
}

draw_screen_body :: proc(s: Screen, w, h: f32) {
	switch s {
	case .Main:     draw_main(w, h)
	case .Library:  draw_grid_page(.Library, "GAMES", "No games yet. Add a folder with a _Saber subfolder to APP/games.", w, h)
	case .Movies:   draw_grid_page(.Movies, "MOVIES", "No movies yet. Drop .mp4 / .mkv / .avi files into APP/movies.", w, h)
	case .Apps:     draw_apps(w, h)
	case .Channels: draw_channels(w, h)
	case .Plugins:  draw_plugins(w, h)
	case .Settings: draw_settings(w, h)
	}
}

// Only the page content slides; header and footer are drawn on top afterwards.
draw_screens :: proc(w, h: f32) {
	if app.swipe_t >= 1 {
		draw_screen_body(app.screen, w, h)
		return
	}
	e := ease_out(app.swipe_t)
	draw_offset(app.swipe_from, -e * w * app.swipe_dir, w, h)
	draw_offset(app.screen, (1 - e) * w * app.swipe_dir, w, h)
	draw_dx = 0
}

draw_offset :: proc(s: Screen, dx, w, h: f32) {
	draw_dx = dx // lets push_clip translate scissor rects with the camera
	rl.BeginMode2D({offset = {dx, 0}, zoom = 1})
	draw_screen_body(s, w, h)
	rl.EndMode2D()
}

ease_out :: proc(t: f32) -> f32 {
	u := 1 - t
	return 1 - u * u * u
}

// ======== font ========

Font_Choice :: struct {
	name: string,
	path: string,
}

SYSTEM_FONTS := [?][2]string {
	{"Segoe UI", "segoeui.ttf"},
	{"Arial", "arial.ttf"},
	{"Bahnschrift", "bahnschrift.ttf"},
	{"Tahoma", "tahoma.ttf"},
	{"Verdana", "verdana.ttf"},
	{"Trebuchet", "trebuc.ttf"},
	{"Georgia", "georgia.ttf"},
	{"Calibri", "calibri.ttf"},
	{"Consolas", "consola.ttf"},
	{"Impact", "impact.ttf"},
}

// Two atlases: small text sampled from a large atlas looks soft, large text from a
// small one looks blocky.
FONT_SMALL_PX :: 32
FONT_LARGE_PX :: 80
FONT_SPLIT :: 26

font_choices: [dynamic]Font_Choice
ui_font_sm: rl.Font
ui_font_lg: rl.Font
ui_font_ok: bool
ui_font_name: string
font_codepoints: [dynamic]rune

font_init :: proc() {
	// ASCII + Latin-1 (accented titles) + the punctuation the UI uses.
	for r in rune(32) ..= 126 do append(&font_codepoints, r)
	for r in rune(0xA0) ..= 0xFF do append(&font_codepoints, r)
	append(&font_codepoints, '—', '–', '…', '•', '’', '“', '”', '™')

	bundled := path_join({app.exe_dir, "assets", "fonts"})
	if fis, err := os.read_all_directory_by_path(bundled, context.temp_allocator); err == nil {
		slice.sort_by(fis, proc(a, b: os.File_Info) -> bool { return a.name < b.name })
		for fi in fis {
			ext := ascii_lower(filepath.ext(fi.name), context.temp_allocator)
			if fi.type != .Directory && (ext == ".ttf" || ext == ".otf") {
				append(&font_choices, Font_Choice{strings.clone(filepath.stem(fi.name)), strings.clone(fi.fullpath)})
			}
		}
	}
	for f in SYSTEM_FONTS {
		p := path_join({"C:\\Windows\\Fonts", f[1]})
		if os.exists(p) && index_of_font(f[0]) < 0 do append(&font_choices, Font_Choice{f[0], p})
	}
	apply_font(app.settings.font)
}

font_shutdown :: proc() {
	unload_fonts()
}

unload_fonts :: proc() {
	if ui_font_ok {
		rl.UnloadFont(ui_font_sm)
		rl.UnloadFont(ui_font_lg)
		ui_font_ok = false
	}
}

index_of_font :: proc(name: string) -> int {
	for f, i in font_choices {
		if eq_fold(f.name, name) do return i
	}
	return -1
}

load_font_px :: proc(path: string, px: i32) -> rl.Font {
	f := rl.LoadFontEx(text_cs(path), px, raw_data(font_codepoints), i32(len(font_codepoints)))
	if f.glyphCount > 0 {
		rl.GenTextureMipmaps(&f.texture)
		rl.SetTextureFilter(f.texture, .TRILINEAR)
	}
	return f
}

apply_font :: proc(name: string) {
	unload_fonts()
	idx := max(index_of_font(name), 0)
	if idx < len(font_choices) {
		c := font_choices[idx]
		ui_font_sm = load_font_px(c.path, FONT_SMALL_PX)
		ui_font_lg = load_font_px(c.path, FONT_LARGE_PX)
		ui_font_ok = ui_font_sm.glyphCount > 0 && ui_font_lg.glyphCount > 0
		ui_font_name = c.name
		if !ui_font_ok {
			if ui_font_sm.glyphCount > 0 { rl.UnloadFont(ui_font_sm) }
			if ui_font_lg.glyphCount > 0 { rl.UnloadFont(ui_font_lg) }
		}
	}
	if !ui_font_ok {
		ui_font_sm = rl.GetFontDefault()
		ui_font_lg = ui_font_sm
		ui_font_name = "raylib"
	}
	app.settings.font = ui_font_name
	for &a, k in font_atlas {
		a.font = k == 0 ? ui_font_sm : ui_font_lg
		for cp in 0 ..< 256 do a.glyph[cp] = rl.GetGlyphIndex(a.font, rune(cp))
	}
}

cycle_font :: proc(delta: int) {
	n := len(font_choices)
	if n == 0 do return
	i := (max(index_of_font(app.settings.font), 0) + delta + n) % n
	apply_font(font_choices[i].name)
	save_settings()
	sfx_click()
}

text_cs :: proc(s: string) -> cstring {
	return strings.clone_to_cstring(s, context.temp_allocator)
}

// measure_t / draw_t are raylib 6.0's MeasureTextEx / DrawTextEx (same results, spacing size / 16)
// without their per-letter GetGlyphIndex, a linear search of the atlas (twice per drawn letter):
// glyph indices of codepoints < 256 are looked up once per atlas in apply_font. No cstring copy.
Font_Atlas :: struct {
	font:  rl.Font,
	glyph: [256]i32, // glyph index by codepoint (Latin-1)
}

font_atlas: [2]Font_Atlas // small, large

atlas_for :: #force_inline proc(size: f32) -> ^Font_Atlas {
	return &font_atlas[size <= FONT_SPLIT ? 0 : 1]
}

// raylib decodes a broken UTF-8 sequence as one '?' byte; U+FFFD isn't in the atlas either.
atlas_glyph :: #force_inline proc(a: ^Font_Atlas, r: rune) -> i32 {
	cp := r == utf8.RUNE_ERROR ? '?' : r
	return cp >= 0 && cp < 256 ? a.glyph[cp] : rl.GetGlyphIndex(a.font, cp)
}

measure_t :: proc(s: string, size: f32) -> f32 {
	a := atlas_for(size)
	if s == "" || a.font.texture.id == 0 do return 0
	width, widest: f32
	count, most := 0, 0 // letters per line
	for r in s {
		count += 1
		if r != '\n' {
			g := atlas_glyph(a, r)
			adv := a.font.glyphs[g].advanceX
			width += adv > 0 ? f32(adv) : a.font.recs[g].width + f32(a.font.glyphs[g].offsetX)
		} else {
			widest = max(widest, width)
			count, width = 0, 0
		}
		most = max(most, count)
	}
	widest = max(widest, width)
	return widest * (size / f32(a.font.baseSize)) + f32(most - 1) * (size / 16)
}

// Light text gets a soft dark drop shadow so it stays readable over busy wallpapers / art.
// Dark text (on accent pills, light buttons) is drawn plain.
TEXT_SHADOW := true

draw_t :: proc(s: string, x, y: f32, size: f32, col: rl.Color) {
	a := atlas_for(size)
	if s == "" || a.font.texture.id == 0 do return
	lum := (int(col.r) * 3 + int(col.g) * 6 + int(col.b)) / 10
	if TEXT_SHADOW && lum > 110 && col.a > 0 {
		off := max(1, math.round(size / 16))
		sh := u8(f32(col.a) * 0.55)
		draw_t_pass(a, s, x + off, y + off, size, {0, 0, 0, sh})
		draw_t_pass(a, s, x, y + off * 0.5, size, {0, 0, 0, sh / 2}) // a touch of spread below
	}
	draw_t_pass(a, s, x, y, size, col)
}

@(private = "file")
draw_t_pass :: proc(a: ^Font_Atlas, s: string, x, y: f32, size: f32, col: rl.Color) {
	f := &a.font
	scale := size / f32(f.baseSize)
	pad := f32(f.glyphPadding)
	// snap to whole pixels so small text stays sharp
	pos := [2]f32{math.round(x), math.round(y)}
	for r in s {
		if r == '\n' {
			pos = {math.round(x), pos.y + size + 2} // raylib's default line spacing
			continue
		}
		g := atlas_glyph(a, r)
		rec, gi := f.recs[g], f.glyphs[g]
		if r != ' ' && r != '\t' {
			src := rl.Rectangle{rec.x - pad, rec.y - pad, rec.width + 2 * pad, rec.height + 2 * pad}
			dst := rl.Rectangle{pos.x + f32(gi.offsetX) * scale - pad * scale, pos.y + f32(gi.offsetY) * scale - pad * scale, (rec.width + 2 * pad) * scale, (rec.height + 2 * pad) * scale}
			rl.DrawTexturePro(f.texture, src, dst, {}, 0, col)
		}
		pos.x += (gi.advanceX == 0 ? rec.width : f32(gi.advanceX)) * scale + size / 16
	}
}

draw_t_center :: proc(s: string, cx, y: f32, size: f32, col: rl.Color) {
	draw_t(s, cx - measure_t(s, size) * 0.5, y, size, col)
}

draw_t_right :: proc(s: string, right, y: f32, size: f32, col: rl.Color) {
	draw_t(s, right - measure_t(s, size), y, size, col)
}

// Fits text into max_w: scrolls it (marquee) when focused, otherwise ellipsizes.
draw_t_fit :: proc(s: string, x, y, max_w, size: f32, col: rl.Color, marquee: bool) {
	if s == "" do return
	w := measure_t(s, size)
	if w <= max_w {
		draw_t(s, x, y, size, col)
		return
	}
	if marquee {
		push_clip({x, y - 4, max_w, size + 10})
		span := w + 56
		// hold at the start for a moment each cycle
		t := math.mod(f32(rl.GetTime()) * 40, span + 60)
		off := max(t - 60, 0)
		draw_t(s, x - off, y, size, col)
		draw_t(s, x - off + span, y, size, col)
		pop_clip()
		return
	}
	ellipsis := "…"
	ew := measure_t(ellipsis, size)
	// binary search the longest prefix that fits (was a per-byte linear scan)
	lo, hi := 0, len(s)
	for lo < hi {
		mid := (lo + hi + 1) / 2
		if measure_t(s[:mid], size) + ew <= max_w {
			lo = mid
		} else {
			hi = mid - 1
		}
	}
	for lo > 0 && lo < len(s) && (s[lo] & 0xc0) == 0x80 do lo -= 1
	draw_t(strings.concatenate({strings.trim_right_space(s[:lo]), ellipsis}, context.temp_allocator), x, y, size, col)
}

smooth_to :: proc(cur, target, speed: f32) -> f32 {
	t := 1 - math.exp(-speed * rl.GetFrameTime())
	return cur + (target - cur) * t
}

// ======== glass ========

// Liquid glass: what sits behind the UI is captured into `scene` each frame and
// blurred at quarter size. Panels then draw with a shader that samples that blur
// through a rounded-rect lens (bent at the rim), tints it, and lights the edge.

Glass_Layer :: enum {
	Wall, // wallpaper only (or the game frame in-game)
	Over, // wallpaper + the menus under an open dialog
}

Glass :: struct {
	ok:         bool, // the panel and blur shaders compiled (set by ui_fx_load in theme.odin)
	w, h:       i32,
	scene:      rl.RenderTexture2D,
	half:       rl.RenderTexture2D,
	ping, pong: rl.RenderTexture2D,
	layers:     [Glass_Layer]rl.RenderTexture2D,
	source:     Glass_Layer,
}

glass: Glass

// The shaders themselves are theme files: themes/<name>/blur.glsl, panel.glsl, ... (ui_fx_load).

glass_unload_targets :: proc() {
	if glass.w == 0 do return
	rl.UnloadRenderTexture(glass.scene)
	rl.UnloadRenderTexture(glass.half)
	rl.UnloadRenderTexture(glass.ping)
	rl.UnloadRenderTexture(glass.pong)
	for l in glass.layers do rl.UnloadRenderTexture(l)
	glass.w, glass.h = 0, 0
}

glass_shutdown :: proc() {
	glass_unload_targets()
	ui_fx_unload()
}

glass_target :: proc(w, h: i32) -> rl.RenderTexture2D {
	rt := rl.LoadRenderTexture(max(w, 1), max(h, 1))
	rl.SetTextureFilter(rt.texture, .BILINEAR)
	rl.SetTextureWrap(rt.texture, .CLAMP)
	return rt
}

// Loads the shaders once and (re)sizes the targets to the window.
glass_ready :: proc(w, h: f32) -> bool {
	if !ui_fx_loaded do ui_fx_load()
	iw, ih := i32(w), i32(h)
	if !glass.ok || iw <= 0 || ih <= 0 do return false
	if iw != glass.w || ih != glass.h {
		glass_unload_targets()
		glass.scene = glass_target(iw, ih)
		glass.half = glass_target(iw / 2, ih / 2)
		glass.ping = glass_target(iw / 4, ih / 4)
		glass.pong = glass_target(iw / 4, ih / 4)
		for &l in glass.layers do l = glass_target(iw / 4, ih / 4)
		glass.w, glass.h = iw, ih
	}
	return true
}

// Everything drawn between begin and end becomes the backdrop for `layer`.
glass_capture_begin :: proc(w, h: f32) -> bool {
	if !glass_ready(w, h) do return false
	rl.BeginTextureMode(glass.scene)
	return true
}

glass_capture_end :: proc(layer: Glass_Layer) {
	rl.EndTextureMode()
	glass_pass(glass.scene, glass.half, {})
	glass_pass(glass.half, glass.ping, {})
	tw := 1 / f32(glass.ping.texture.width)
	th := 1 / f32(glass.ping.texture.height)
	glass_pass(glass.ping, glass.pong, {tw, 0})
	glass_pass(glass.pong, glass.ping, {0, th})
	glass_pass(glass.ping, glass.pong, {tw * 2, 0})
	glass_pass(glass.pong, glass.layers[layer], {0, th * 2})
}

// Copy (dir = 0) or one blur direction; always writes opaque pixels.
glass_pass :: proc(src, dst: rl.RenderTexture2D, dir: [2]f32) {
	rl.BeginTextureMode(dst)
	fx_begin(.Blur, {}, {}, {}, {dir.x, dir.y, 0, 0})
	sw, sh := f32(src.texture.width), f32(src.texture.height)
	rl.DrawTexturePro(src.texture, {0, 0, sw, -sh}, {0, 0, f32(dst.texture.width), f32(dst.texture.height)}, {}, 0, rl.WHITE)
	rl.EndShaderMode()
	rl.EndTextureMode()
}

// Puts the last capture on screen as-is.
glass_draw_scene :: proc() {
	glass_pass_to_screen(glass.scene)
}

glass_pass_to_screen :: proc(src: rl.RenderTexture2D) {
	fx_begin(.Blur, {}, {}, {}, {})
	sw, sh := f32(src.texture.width), f32(src.texture.height)
	rl.DrawTexturePro(src.texture, {0, 0, sw, -sh}, {0, 0, sw, sh}, {}, 0, rl.WHITE)
	rl.EndShaderMode()
}

color_vec4 :: proc(c: rl.Color, a: f32) -> [4]f32 {
	return {f32(c.r) / 255, f32(c.g) / 255, f32(c.b) / 255, a}
}

// Draws the quad of a shadow / focus element: its rect grown by FX_MARGIN.
fx_quad :: proc(r: rl.Rectangle) {
	rl.DrawRectangleRec({r.x - FX_MARGIN, r.y - FX_MARGIN, r.width + FX_MARGIN * 2, r.height + FX_MARGIN * 2}, rl.WHITE)
	rl.EndShaderMode()
}

// Soft shadow (theme shadow.glsl); without it, a few widening, faint rounded rects.
draw_soft_shadow :: proc(r: rl.Rectangle, radius: f32, alpha: f32) {
	if r.width <= 0 || r.height <= 0 || alpha <= 0.004 do return
	if fx_begin(.Shadow, r, {}, {}, {min(radius, min(r.width, r.height) * 0.5), alpha, fx_light(), 0}) {
		fx_quad(r)
		return
	}
	base := ui_theme_light ? f32(16) : f32(34)
	for i in 0 ..< 4 {
		g := f32(i) * 3
		s := rl.Rectangle{r.x - g, r.y + 6 - g + f32(i) * 1.5, r.width + g * 2, r.height + g * 2}
		rl.DrawRectangleRounded(s, roundness(s, radius + g), 8, rl.Color{0, 0, 0, u8(base * alpha * (1 - f32(i) * 0.2))})
	}
}

// One glass pane, drawn by the theme's `fx` element (panel.glsl, card.glsl, button.glsl, bar.glsl).
// `tint_amt` is how much of `tint` covers the backdrop (frost), `glow_amt` lights the rim and
// bezel with `glow` (focus).
draw_glass :: proc(r: rl.Rectangle, radius: f32, tint: rl.Color, tint_amt: f32, glow := rl.Color{}, glow_amt: f32 = 0, alpha: f32 = 1, refract: f32 = 14, fx := Ui_Fx.Panel) {
	if r.width <= 0 || r.height <= 0 || alpha <= 0.004 do return
	radius := min(radius, min(r.width, r.height) * 0.5)
	if glass.ok && glass.w > 0 && fx_begin(fx, r, color_vec4(tint, tint_amt), color_vec4(glow, glow_amt), {radius, alpha, fx_light(), refract}) {
		rl.DrawRectangleRec({r.x - 1, r.y - 1, r.width + 2, r.height + 2}, rl.WHITE)
		rl.EndShaderMode()
		return
	}
	rr := roundness(r, radius)
	rl.DrawRectangleRounded(r, rr, 8, with_alpha(tint, u8(255 * alpha * clamp(0.55 + tint_amt, 0, 1))))
	rl.DrawRectangleRoundedLinesEx(r, rr, 8, 1, glow_amt > 0 ? with_alpha(glow, u8(255 * glow_amt * alpha)) : COL_FAINT)
}

// The backdrop when there is no wallpaper (theme background.glsl); without it, large, slow
// colour blobs so the glass has something to bend.
draw_ambient_orbs :: proc(w, h: f32) {
	if fx_begin(.Background, {0, 0, w, h}, color_vec4(COL_BG, 1), {}, {0, 1, fx_light(), 0}) {
		rl.DrawRectangleRec({0, 0, w, h}, rl.WHITE)
		rl.EndShaderMode()
		return
	}
	t := f32(rl.GetTime())
	size := max(w, h)
	orbs := [3]struct {
		col:       rl.Color,
		x, y, rad: f32,
		sp:        f32,
	} {
		{COL_ACCENT, 0.22, 0.30, 0.55, 0.07},
		{COL_WARN, 0.80, 0.70, 0.50, 0.05},
		{mix_color(COL_ACCENT, COL_WARN, 0.5), 0.60, 0.15, 0.40, 0.09},
	}
	for o, i in orbs {
		ph := f32(i) * 2.1
		c := rl.Vector2{
			w * (o.x + 0.08 * math.sin(t * o.sp + ph)),
			h * (o.y + 0.10 * math.cos(t * o.sp * 0.8 + ph)),
		}
		rl.DrawCircleGradient(c, size * o.rad, with_alpha(o.col, ui_theme_light ? 70 : 95), with_alpha(o.col, 0))
	}
}

mix_color :: proc(a, b: rl.Color, t: f32) -> rl.Color {
	return {
		u8(f32(a.r) + (f32(b.r) - f32(a.r)) * t),
		u8(f32(a.g) + (f32(b.g) - f32(a.g)) * t),
		u8(f32(a.b) + (f32(b.b) - f32(a.b)) * t),
		u8(f32(a.a) + (f32(b.a) - f32(a.a)) * t),
	}
}

// ======== home_menu ========

// Home's options menu (Start / Backspace / right-click on empty space): settings for the drive
// screen as a whole, as opposed to a card's actions menu (X).

HOME_PER_ROW_MAX :: 8
HOME_PER_ROW_MIN :: 2 // 1 per row would just be a tall list of huge cards
// slider notches: 2, 3 ... 8, Unlimited
HOME_PER_ROW_STOPS :: HOME_PER_ROW_MAX - HOME_PER_ROW_MIN + 2

Home_Menu_Row :: enum {
	Per_Row,
	Backdrop,
	Rescan,
	Close,
}

Home_Menu :: struct {
	open: bool,
	t:    f32,
	sel:  int,
	drag: int, // slider being dragged: 0 none, 1 games per row, 2 banner backdrop
}

home_menu: Home_Menu

home_menu_open :: proc() {
	if input_locked() do return
	home_menu.open = true
	home_menu.sel = 0
	home_menu.drag = 0
	sfx_click()
}

home_per_row_label :: proc() -> string {
	n := app.settings.home_per_row
	return n == 0 ? "Unlimited" : fmt.tprintf("%d", n)
}

home_per_row_stop :: proc() -> int {
	n := app.settings.home_per_row
	return n == 0 ? HOME_PER_ROW_STOPS - 1 : clamp(n, HOME_PER_ROW_MIN, HOME_PER_ROW_MAX) - HOME_PER_ROW_MIN
}

home_per_row_set_stop :: proc(stop: int) {
	stop := clamp(stop, 0, HOME_PER_ROW_STOPS - 1)
	if stop == home_per_row_stop() do return
	app.settings.home_per_row = stop == HOME_PER_ROW_STOPS - 1 ? 0 : HOME_PER_ROW_MIN + stop
	app.scroll[.Main] = 0
	save_settings()
	sfx_click()
}

BANNER_BACKDROP_MAX :: 4
BANNER_BACKDROP_LABELS := [BANNER_BACKDROP_MAX + 1]string{"Off", "Faint", "Soft", "Medium", "Strong"}

banner_backdrop_set :: proc(v: int) {
	v := clamp(v, 0, BANNER_BACKDROP_MAX)
	if v == app.settings.banner_backdrop do return
	app.settings.banner_backdrop = v
	save_settings()
	sfx_click()
}

home_menu_choose :: proc(row: Home_Menu_Row) {
	switch row {
	case .Backdrop:
		v := app.settings.banner_backdrop + 1
		banner_backdrop_set(v > BANNER_BACKDROP_MAX ? 0 : v)
	case .Per_Row: // A steps right, wrapping back to 2 after Unlimited
		s := home_per_row_stop() + 1
		home_per_row_set_stop(s >= HOME_PER_ROW_STOPS ? 0 : s)
	case .Rescan:
		home_menu.open = false
		rescan_all(drives_async = true)
		set_status("Rescanned drives, library, movies and apps")
		sfx_click()
	case .Close:
		home_menu.open = false
		sfx_back()
	}
}

home_menu_input :: proc() {
	rows := len(Home_Menu_Row)
	home_menu.sel = clamp(home_menu.sel, 0, rows - 1)
	nav_list(&home_menu.sel, rows)
	row := Home_Menu_Row(home_menu.sel)
	if row == .Per_Row && (input.left || input.right) {
		home_per_row_set_stop(home_per_row_stop() + (input.right ? 1 : -1))
		return
	}
	if row == .Backdrop && (input.left || input.right) {
		banner_backdrop_set(app.settings.banner_backdrop + (input.right ? 1 : -1))
		return
	}
	if input.cancel || input.menu || input.power {
		home_menu.open = false
		sfx_back()
		return
	}
	if input.confirm do home_menu_choose(row)
}

draw_home_menu :: proc(w, h: f32) {
	if !modal_fade(&home_menu.t, home_menu.open) do return
	bh: f32 = 54
	gap: f32 = 10
	slider_h: f32 = 96
	rows := len(Home_Menu_Row)
	r := modal_panel({0, 0, w, h}, 520, 104 + (slider_h + gap) * 2 + f32(rows - 2) * (bh + gap) + 14, home_menu.t)
	if home_menu.t < 0.5 do return
	draw_t("Home Options", r.x + 28, r.y + 26, 26, COL_TEXT)
	draw_t("Settings for this screen", r.x + 28, r.y + 62, 15, COL_MUTED)

	sr := rl.Rectangle{r.x + 24, r.y + 104, r.width - 48, slider_h}
	per_labels := make([]string, HOME_PER_ROW_STOPS, context.temp_allocator)
	for i in 0 ..< HOME_PER_ROW_STOPS do per_labels[i] = i == HOME_PER_ROW_STOPS - 1 ? "All" : fmt.tprintf("%d", HOME_PER_ROW_MIN + i)
	if v, ok := home_slider(sr, .Per_Row, 1, "Max Games per Row", home_per_row_label(), per_labels, home_per_row_stop()); ok do home_per_row_set_stop(v)
	sr.y += slider_h + gap
	if v, ok := home_slider(sr, .Backdrop, 2, "3DS Banner Backdrop", BANNER_BACKDROP_LABELS[app.settings.banner_backdrop], BANNER_BACKDROP_LABELS[:], app.settings.banner_backdrop); ok do banner_backdrop_set(v)

	// the plain rows
	y := sr.y + slider_h + gap
	for row in Home_Menu_Row {
		if row == .Per_Row || row == .Backdrop do continue
		label := row == .Rescan ? "Rescan Drives" : "Close"
		br := rl.Rectangle{r.x + 24, y, r.width - 48, bh}
		if home_menu.open {
			if ui_button(fmt.tprintf("home-menu-%d", int(row)), br, label, int(row) == home_menu.sel, true) {
				home_menu.sel = int(row)
				home_menu_choose(row)
			}
		} else {
			ui_button("", br, label, false, true)
		}
		y += bh + gap
	}
}
