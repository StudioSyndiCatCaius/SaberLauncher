package flasher

import "core:fmt"
import "core:os"
import "core:strings"
import "core:unicode/utf8"
import rl "vendor:raylib"

// Immediate-mode widgets on raylib: palette, fonts, buttons, text fields, scroll regions,
// dropdowns, image helpers. Everything is drawn and hit-tested in the same call.

// ======== palette (Saber theme) ========

COL_BG :: rl.Color{11, 13, 20, 255}
COL_SIDEBAR :: rl.Color{15, 18, 28, 255}
COL_CARD :: rl.Color{20, 24, 36, 255}
COL_CARD_HI :: rl.Color{30, 36, 54, 255}
COL_INPUT :: rl.Color{13, 16, 25, 255}
COL_BORDER :: rl.Color{255, 255, 255, 20}
COL_BORDER_HI :: rl.Color{255, 255, 255, 48}
COL_ACCENT :: rl.Color{92, 204, 255, 255}
COL_ACCENT_HI :: rl.Color{140, 220, 255, 255}
COL_ON_ACCENT :: rl.Color{6, 18, 30, 255}
COL_TEXT :: rl.Color{236, 240, 248, 255}
COL_MUTED :: rl.Color{140, 150, 172, 255}
COL_FAINT :: rl.Color{90, 98, 120, 255}
COL_OK :: rl.Color{86, 214, 146, 255}
COL_WARN :: rl.Color{255, 178, 76, 255}
COL_DANGER :: rl.Color{255, 98, 112, 255}
COL_GOLD :: rl.Color{255, 205, 90, 255}

// Segoe MDL2 Assets glyphs
IC_GAME :: rune(0xE7FC)
IC_PICTURE :: rune(0xE8B9)
IC_DRIVE :: rune(0xEDA2)
IC_USB :: rune(0xE88E)
IC_FOLDER :: rune(0xED25)
IC_GLOBE :: rune(0xE774)
IC_CHECK :: rune(0xE73E)
IC_WARN :: rune(0xE7BA)
IC_REFRESH :: rune(0xE72C)
IC_CLOSE :: rune(0xE711)
IC_FLASH :: rune(0xE945)
IC_OPEN :: rune(0xE8A7)
IC_SEARCH :: rune(0xE721)
IC_DOWNLOAD :: rune(0xE896)
IC_SETTINGS :: rune(0xE713)
IC_ADD :: rune(0xE710)
IC_DELETE :: rune(0xE74D)
IC_PRINT :: rune(0xE749)
IC_STAR :: rune(0xE734)
IC_STAR_FILL :: rune(0xE735)
IC_PLUG :: rune(0xE703)
IC_CUBE :: rune(0xE7B8)
IC_DOWN :: rune(0xE70D)
IC_COPY :: rune(0xE8C8)
IC_SAVE :: rune(0xE74E)
IC_PLAY :: rune(0xE768)
IC_LIBRARY :: rune(0xE8F1)
IC_PATCH :: rune(0xE90F)
IC_KEY :: rune(0xE8D7)
IC_FILE :: rune(0xE8A5)
IC_UP :: rune(0xE70E)
IC_MINUS :: rune(0xE738)

ICON_CODEPOINTS := [?]rune {
	IC_GAME, IC_PICTURE, IC_DRIVE, IC_USB, IC_FOLDER, IC_GLOBE, IC_CHECK, IC_WARN, IC_REFRESH, IC_CLOSE,
	IC_FLASH, IC_OPEN, IC_SEARCH, IC_DOWNLOAD, IC_SETTINGS, IC_ADD, IC_DELETE, IC_PRINT, IC_STAR,
	IC_STAR_FILL, IC_PLUG, IC_CUBE, IC_DOWN, IC_COPY, IC_SAVE, IC_PLAY, IC_LIBRARY, IC_PATCH, IC_KEY, IC_FILE, IC_UP, IC_MINUS,
}

FONT_REGULAR :: `C:\Windows\Fonts\segoeui.ttf`
FONT_BOLD :: `C:\Windows\Fonts\seguisb.ttf`
FONT_ICONS :: `C:\Windows\Fonts\segmdl2.ttf`

// ======== fonts & text ========

// Fonts are rasterised at the exact pixel size they're drawn at, so text stays crisp.
font_cache: map[i32]rl.Font

get_font :: proc(size: f32, bold := false, icons := false) -> rl.Font {
	px := i32(size + 0.5)
	key := px + (bold ? 1000 : 0) + (icons ? 2000 : 0)
	if f, ok := font_cache[key]; ok do return f
	f: rl.Font
	if icons {
		if os.exists(FONT_ICONS) do f = rl.LoadFontEx(FONT_ICONS, px, &ICON_CODEPOINTS[0], len(ICON_CODEPOINTS))
	} else {
		path := bold ? FONT_BOLD : FONT_REGULAR
		if os.exists(path) {
			cps: [dynamic]rune
			defer delete(cps)
			for r in 32 ..= 126 do append(&cps, rune(r))
			for r in 160 ..= 255 do append(&cps, rune(r))
			append(&cps, '…', '•', '→', '—', '·', '×', '✓')
			f = rl.LoadFontEx(cs(path), px, raw_data(cps), i32(len(cps)))
		}
	}
	if f.texture.id == 0 {
		f = rl.GetFontDefault()
	} else {
		rl.SetTextureFilter(f.texture, .BILINEAR)
	}
	font_cache[key] = f
	return f
}

cs :: proc(s: string) -> cstring {
	return strings.clone_to_cstring(s, context.temp_allocator)
}

text_w :: proc(s: string, size: f32, bold := false) -> f32 {
	return rl.MeasureTextEx(get_font(size, bold), cs(s), size, 0).x
}

draw_text :: proc(s: string, x, y, size: f32, col: rl.Color, bold := false) {
	rl.DrawTextEx(get_font(size, bold), cs(s), {f32(i32(x)), f32(i32(y))}, size, 0, col)
}

fit_text :: proc(s: string, size: f32, max_w: f32, bold := false) -> string {
	if text_w(s, size, bold) <= max_w do return s
	n := len(s)
	for n > 0 && text_w(fmt.tprintf("%s…", s[:n]), size, bold) > max_w {
		n -= 1
		for n > 0 && s[n] & 0xC0 == 0x80 do n -= 1
	}
	return fmt.tprintf("%s…", s[:n])
}

// Truncates with an ellipsis so it fits max_w.
draw_text_fit :: proc(s: string, x, y, size: f32, col: rl.Color, max_w: f32, bold := false) {
	draw_text(fit_text(s, size, max_w, bold), x, y, size, col, bold)
}

// Word-wraps into at most max_lines (the last one ellipsised).
wrap_text :: proc(s: string, size: f32, max_w: f32, max_lines: int, bold := false) -> []string {
	lines: [dynamic]string
	lines.allocator = context.temp_allocator
	for para in strings.split_lines(s, context.temp_allocator) {
		cur := ""
		for word in strings.fields(para, context.temp_allocator) {
			try := cur == "" ? word : fmt.tprintf("%s %s", cur, word)
			if cur != "" && text_w(try, size, bold) > max_w {
				append(&lines, cur)
				cur = word
			} else {
				cur = try
			}
		}
		append(&lines, cur)
	}
	if len(lines) > max_lines {
		resize(&lines, max_lines)
		lines[max_lines - 1] = fit_text(fmt.tprintf("%s …", lines[max_lines - 1]), size, max_w, bold)
	}
	return lines[:]
}

draw_wrapped :: proc(s: string, x, y, w, size: f32, col: rl.Color, max_lines := 99, line_h: f32 = 0) -> f32 {
	lh := line_h > 0 ? line_h : size * 1.4
	yy := y
	for l in wrap_text(s, size, w, max_lines) {
		draw_text(l, x, yy, size, col)
		yy += lh
	}
	return yy - y
}

draw_icon :: proc(ic: rune, cx, cy, size: f32, col: rl.Color) {
	f := get_font(size, icons = true)
	if f.texture.id == rl.GetFontDefault().texture.id do return
	rl.DrawTextCodepoint(f, ic, {f32(i32(cx - size / 2)), f32(i32(cy - size / 2))}, size, col)
}

// ======== shapes ========

rounded :: proc(r: rl.Rectangle, radius: f32, col: rl.Color) {
	m := min(r.width, r.height)
	if m <= 0 do return
	rl.DrawRectangleRounded(r, min(1, radius * 2 / m), 16, col)
}

rounded_line :: proc(r: rl.Rectangle, radius: f32, thick: f32, col: rl.Color) {
	m := min(r.width, r.height)
	if m <= 0 do return
	rl.DrawRectangleRoundedLinesEx(r, min(1, radius * 2 / m), 16, thick, col)
}

mix :: proc(a, b: rl.Color, t: f32) -> rl.Color {
	return rl.ColorLerp(a, b, clamp(t, 0, 1))
}

alpha :: proc(c: rl.Color, a: u8) -> rl.Color {
	return {c.r, c.g, c.b, a}
}

inset :: proc(r: rl.Rectangle, d: f32) -> rl.Rectangle {
	return {r.x + d, r.y + d, r.width - 2 * d, r.height - 2 * d}
}

card :: proc(r: rl.Rectangle) {
	rounded({r.x, r.y + 3, r.width, r.height}, 14, {0, 0, 0, 70})
	rounded(r, 14, COL_CARD)
	rounded_line(r, 14, 1, COL_BORDER)
}

spinner :: proc(cx, cy, rad: f32, col: rl.Color) {
	a := f32(rl.GetTime()) * 360
	rl.DrawRing({cx, cy}, rad - 2, rad, a, a + 270, 24, col)
}

// ======== input state ========

mouse: rl.Vector2
dt: f32
wheel: f32
cursor: rl.MouseCursor
modal_active: bool // a modal is up: only widgets drawn while drawing_modal react
drawing_modal: bool
anims: map[u64]f32

clip_stack: [dynamic]rl.Rectangle

interactive :: proc() -> bool {
	return (!modal_active || drawing_modal) && (!popup_blocking || drawing_popup)
}

in_clip :: proc(p: rl.Vector2) -> bool {
	if len(clip_stack) == 0 do return true
	return rl.CheckCollisionPointRec(p, clip_stack[len(clip_stack) - 1])
}

hovered :: proc(r: rl.Rectangle) -> bool {
	return interactive() && rl.CheckCollisionPointRec(mouse, r) && in_clip(mouse)
}

clicked :: proc(r: rl.Rectangle) -> bool {
	return hovered(r) && rl.IsMouseButtonPressed(.LEFT)
}

right_clicked :: proc(r: rl.Rectangle) -> bool {
	return hovered(r) && rl.IsMouseButtonPressed(.RIGHT)
}

rect_intersect :: proc(a, b: rl.Rectangle) -> rl.Rectangle {
	x0, y0 := max(a.x, b.x), max(a.y, b.y)
	x1, y1 := min(a.x + a.width, b.x + b.width), min(a.y + a.height, b.y + b.height)
	return {x0, y0, max(0, x1 - x0), max(0, y1 - y0)}
}

push_clip :: proc(r: rl.Rectangle) {
	c := r
	if len(clip_stack) > 0 do c = rect_intersect(r, clip_stack[len(clip_stack) - 1])
	append(&clip_stack, c)
	rl.BeginScissorMode(i32(c.x), i32(c.y), i32(c.width), i32(c.height))
}

pop_clip :: proc() {
	pop(&clip_stack)
	if len(clip_stack) > 0 {
		c := clip_stack[len(clip_stack) - 1]
		rl.BeginScissorMode(i32(c.x), i32(c.y), i32(c.width), i32(c.height))
	} else {
		rl.EndScissorMode()
	}
}

rect_id :: proc(r: rl.Rectangle, salt: u64 = 0) -> u64 {
	return (u64(u32(i32(r.x))) << 32 | u64(u32(i32(r.y)))) ~ (salt * 0x9E3779B97F4A7C15)
}

str_id :: proc(s: string, salt: u64 = 0) -> u64 {
	h: u64 = 0xcbf29ce484222325 ~ salt
	for b in transmute([]u8)s do h = (h ~ u64(b)) * 0x100000001b3
	return h
}

// Smoothly eases towards 0/1 for hover & selection transitions.
anim :: proc(id: u64, on: bool, speed: f32 = 16) -> f32 {
	v := anims[id]
	v += ((on ? 1 : 0) - v) * min(1, speed * dt)
	anims[id] = v
	return v
}

key_rep :: proc(k: rl.KeyboardKey) -> bool {
	return rl.IsKeyPressed(k) || rl.IsKeyPressedRepeat(k)
}

ctrl_down :: proc() -> bool {
	return rl.IsKeyDown(.LEFT_CONTROL) || rl.IsKeyDown(.RIGHT_CONTROL)
}

// ======== buttons & small widgets ========

Btn :: enum {
	Primary,
	Secondary,
	Ghost,
	Danger,
}

button :: proc(r: rl.Rectangle, label: string, kind := Btn.Secondary, ic: rune = 0, disabled := false) -> bool {
	h := !disabled && hovered(r)
	a := anim(rect_id(r, 1), h)
	if h do cursor = .POINTING_HAND

	bg, fg, border: rl.Color
	switch kind {
	case .Primary:
		bg, fg = mix(COL_ACCENT, COL_ACCENT_HI, a), COL_ON_ACCENT
	case .Secondary:
		bg, fg, border = mix(COL_CARD_HI, rl.Color{42, 50, 72, 255}, a), COL_TEXT, COL_BORDER
	case .Ghost:
		bg, fg = alpha(COL_TEXT, u8(a * 18)), mix(COL_MUTED, COL_TEXT, a)
	case .Danger:
		bg, fg, border = mix(alpha(COL_DANGER, 26), alpha(COL_DANGER, 60), a), COL_DANGER, alpha(COL_DANGER, 70)
	}
	if disabled {
		bg = alpha(bg, 70)
		fg = alpha(fg, 110)
	}
	rr := r
	if h && rl.IsMouseButtonDown(.LEFT) do rr = inset(r, 1)
	rounded(rr, 9, bg)
	if border.a > 0 do rounded_line(rr, 9, 1, border)

	size := r.height >= 44 ? f32(16) : f32(14)
	tw := text_w(label, size, true)
	isz := size + 1
	total := tw + (ic != 0 ? isz + 9 : 0)
	if label == "" do total = isz
	x := r.x + (r.width - total) / 2
	if ic != 0 {
		draw_icon(ic, x + isz / 2, r.y + r.height / 2, isz, fg)
		x += isz + 9
	}
	if label != "" do draw_text(label, x, r.y + (r.height - size) / 2 - 1, size, fg, true)
	return h && rl.IsMouseButtonPressed(.LEFT)
}

// Button sized to its label.
button_w :: proc(label: string, ic: rune = 0, h: f32 = 36) -> f32 {
	size := h >= 44 ? f32(16) : f32(14)
	return text_w(label, size, true) + (ic != 0 ? size + 10 : 0) + 30
}

icon_button :: proc(r: rl.Rectangle, ic: rune, col := COL_MUTED, tip := "") -> bool {
	h := hovered(r)
	if h {
		cursor = .POINTING_HAND
		rounded(r, 7, alpha(COL_TEXT, 18))
		if tip != "" do tooltip(tip)
	}
	draw_icon(ic, r.x + r.width / 2, r.y + r.height / 2, min(r.height * 0.5, 16), h ? COL_TEXT : col)
	return h && rl.IsMouseButtonPressed(.LEFT)
}

toggle :: proc(x, y: f32, on: ^bool, label: string) -> bool {
	track := rl.Rectangle{x, y, 40, 22}
	hit := rl.Rectangle{x, y - 4, 52 + text_w(label, 14), 30}
	changed := false
	if hovered(hit) do cursor = .POINTING_HAND
	if clicked(hit) {
		on^ = !on^
		changed = true
	}
	a := anim(rect_id(track, 2), on^)
	rounded(track, 11, mix(COL_CARD_HI, COL_ACCENT, a))
	rl.DrawCircleV({x + 11 + a * 18, y + 11}, 8, mix(COL_MUTED, COL_ON_ACCENT, a))
	if label != "" do draw_text(label, x + 50, y + 2, 14, COL_TEXT)
	return changed
}

segmented :: proc(r: rl.Rectangle, options: []string, active: ^int, icons: []rune = nil) -> bool {
	rounded(r, 10, COL_INPUT)
	rounded_line(r, 10, 1, COL_BORDER)
	w := (r.width - 8) / f32(len(options))
	id := rect_id(r, 3)
	pos := anims[id]
	pos += (f32(active^) - pos) * min(1, 18 * dt)
	anims[id] = pos
	rounded({r.x + 4 + pos * w, r.y + 4, w, r.height - 8}, 8, COL_CARD_HI)
	changed := false
	for opt, i in options {
		cell := rl.Rectangle{r.x + 4 + f32(i) * w, r.y + 4, w, r.height - 8}
		if hovered(cell) do cursor = .POINTING_HAND
		if clicked(cell) && active^ != i {
			active^ = i
			changed = true
		}
		col := i == active^ ? COL_TEXT : COL_MUTED
		tw := text_w(opt, 14, true)
		has_ic := icons != nil && i < len(icons) && icons[i] != 0
		tx := cell.x + (cell.width - tw - (has_ic ? 24 : 0)) / 2
		if has_ic {
			draw_icon(icons[i], tx + 8, cell.y + cell.height / 2, 15, i == active^ ? COL_ACCENT : COL_MUTED)
			tx += 24
		}
		draw_text(opt, tx, cell.y + (cell.height - 14) / 2 - 1, 14, col, true)
	}
	return changed
}

pill :: proc(x, y: f32, label: string, col: rl.Color, ic: rune = 0) -> f32 {
	tw := text_w(label, 12, true)
	w := tw + 18 + (ic != 0 ? 16 : 0)
	rounded({x, y, w, 20}, 10, alpha(col, 34))
	tx := x + 9
	if ic != 0 {
		draw_icon(ic, tx + 5, y + 10, 11, col)
		tx += 16
	}
	draw_text(label, tx, y + 3, 12, col, true)
	return w
}

// Selectable chip (config tabs, filters). Returns true when clicked.
chip :: proc(x, y: f32, label: string, active: bool, ic: rune = 0, h: f32 = 32) -> (w: f32, hit: bool) {
	tw := text_w(label, 14, true)
	w = tw + 28 + (ic != 0 ? 22 : 0)
	r := rl.Rectangle{x, y, w, h}
	hv := hovered(r)
	if hv do cursor = .POINTING_HAND
	a := anim(rect_id(r, 7), hv || active)
	rounded(r, h / 2, active ? alpha(COL_ACCENT, 40) : mix(COL_INPUT, COL_CARD_HI, a))
	rounded_line(r, h / 2, 1, active ? alpha(COL_ACCENT, 140) : COL_BORDER)
	tx := x + 14
	col := active ? COL_ACCENT_HI : mix(COL_MUTED, COL_TEXT, a)
	if ic != 0 {
		draw_icon(ic, tx + 7, y + h / 2, 14, col)
		tx += 22
	}
	draw_text(label, tx, y + (h - 14) / 2 - 1, 14, col, true)
	return w, hv && rl.IsMouseButtonPressed(.LEFT)
}

section_title :: proc(x, y: f32, title: string, ic: rune = 0) {
	tx := x
	if ic != 0 {
		draw_icon(ic, x + 9, y + 10, 17, COL_ACCENT)
		tx += 28
	}
	draw_text(title, tx, y, 18, COL_TEXT, true)
}

field_label :: proc(x, y: f32, label: string) {
	draw_text(label, x, y, 13, COL_MUTED, true)
}

// ======== tooltip ========

tip_text: string

tooltip :: proc(s: string) {
	tip_text = s
}

flush_tooltip :: proc() {
	if tip_text == "" do return
	defer tip_text = ""
	w := text_w(tip_text, 13) + 20
	x := min(mouse.x + 14, W - w - 6)
	y := mouse.y + 20
	if y + 28 > H do y = mouse.y - 32
	rounded({x, y, w, 26}, 6, {6, 8, 14, 240})
	rounded_line({x, y, w, 26}, 6, 1, COL_BORDER_HI)
	draw_text(tip_text, x + 10, y + 5, 13, COL_TEXT)
}

// ======== text input ========

FIELD_CAP :: 2048

Field :: struct {
	buf:     [FIELD_CAP]u8,
	n:       int,
	caret:   int,
	scroll:  f32,
	changed: bool, // set by edits; cleared by whoever saves
	secret:  bool, // drawn as dots
}

focused: ^Field
focus_order: [dynamic]^Field
click_hit_input: bool

field_str :: proc(f: ^Field) -> string {
	return strings.trim_space(string(f.buf[:f.n]))
}

field_set :: proc(f: ^Field, s: string) {
	f.n = min(len(s), len(f.buf) - 1)
	copy(f.buf[:f.n], s[:f.n])
	f.caret = f.n
	f.scroll = 0
}

field_insert :: proc(f: ^Field, b: []u8) {
	if f.n + len(b) >= len(f.buf) do return
	copy(f.buf[f.caret + len(b):f.n + len(b)], f.buf[f.caret:f.n])
	copy(f.buf[f.caret:], b)
	f.n += len(b)
	f.caret += len(b)
	f.changed = true
}

field_remove :: proc(f: ^Field, a, b: int) {
	copy(f.buf[a:], f.buf[b:f.n])
	f.n -= b - a
	f.changed = true
}

rune_prev :: proc(f: ^Field, i: int) -> int {
	p := i - 1
	for p > 0 && f.buf[p] & 0xC0 == 0x80 do p -= 1
	return max(p, 0)
}

rune_next :: proc(f: ^Field, i: int) -> int {
	p := i + 1
	for p < f.n && f.buf[p] & 0xC0 == 0x80 do p += 1
	return min(p, f.n)
}

field_edit :: proc(f: ^Field) -> (submitted: bool) {
	ctrl := ctrl_down()
	for {
		ch := rl.GetCharPressed()
		if ch == 0 do break
		if ch < 32 do continue
		b, w := utf8.encode_rune(ch)
		field_insert(f, b[:w])
	}
	if key_rep(.BACKSPACE) && f.caret > 0 {
		p := ctrl ? 0 : rune_prev(f, f.caret)
		field_remove(f, p, f.caret)
		f.caret = p
	}
	if key_rep(.DELETE) && f.caret < f.n do field_remove(f, f.caret, rune_next(f, f.caret))
	if key_rep(.LEFT) && f.caret > 0 do f.caret = rune_prev(f, f.caret)
	if key_rep(.RIGHT) && f.caret < f.n do f.caret = rune_next(f, f.caret)
	if rl.IsKeyPressed(.HOME) do f.caret = 0
	if rl.IsKeyPressed(.END) do f.caret = f.n
	if ctrl && rl.IsKeyPressed(.V) {
		clip := string(rl.GetClipboardText())
		clip, _ = strings.replace_all(clip, "\r", "", context.temp_allocator)
		clip, _ = strings.replace_all(clip, "\n", " ", context.temp_allocator)
		field_insert(f, transmute([]u8)strings.trim_space(clip))
	}
	if ctrl && rl.IsKeyPressed(.C) && !f.secret do rl.SetClipboardText(cs(string(f.buf[:f.n])))
	if ctrl && rl.IsKeyPressed(.A) do f.caret = f.n
	if rl.IsKeyPressed(.ENTER) || rl.IsKeyPressed(.KP_ENTER) {
		focused = nil
		return true
	}
	if rl.IsKeyPressed(.ESCAPE) do focused = nil
	return false
}

// What the field shows (dots for secrets).
field_display :: proc(f: ^Field) -> string {
	text := string(f.buf[:f.n])
	if !f.secret do return text
	return strings.repeat("•", utf8.rune_count(text), context.temp_allocator)
}

// Byte offset in the display string for a caret position in the buffer.
display_caret :: proc(f: ^Field) -> int {
	if !f.secret do return f.caret
	return utf8.rune_count(string(f.buf[:f.caret])) * len("•")
}

// Returns true when Enter was pressed in it.
text_input :: proc(f: ^Field, r: rl.Rectangle, placeholder: string, size: f32 = 15) -> bool {
	append(&focus_order, f)
	pad: f32 = 12
	inner := r.width - 2 * pad
	h := hovered(r)
	if h do cursor = .IBEAM
	if clicked(r) {
		focused = f
		click_hit_input = true
		target := mouse.x - (r.x + pad) + f.scroll
		best, best_d := f.n, f32(1e9)
		i := 0
		for {
			tmp := f^
			tmp.caret = i
			d := abs(text_w(field_display(&tmp)[:display_caret(&tmp)], size) - target)
			if d < best_d do best, best_d = i, d
			if i >= f.n do break
			i = rune_next(f, i)
		}
		f.caret = best
	}
	active := focused == f && interactive()
	submitted := false
	if active do submitted = field_edit(f)

	a := anim(rect_id(r, 4), active)
	rounded(r, 8, COL_INPUT)
	rounded_line(r, 8, 1 + a, mix(h ? COL_BORDER_HI : COL_BORDER, COL_ACCENT, a))

	text := field_display(f)
	caret_x := text_w(text[:display_caret(f)], size)
	if caret_x - f.scroll > inner do f.scroll = caret_x - inner
	if caret_x < f.scroll do f.scroll = caret_x
	if text_w(text, size) <= inner do f.scroll = 0

	ty := r.y + (r.height - size) / 2 - 1
	push_clip({r.x + pad - 2, r.y, inner + 4, r.height})
	if f.n == 0 {
		draw_text(placeholder, r.x + pad, ty, size, COL_FAINT)
	} else {
		draw_text(text, r.x + pad - f.scroll, ty, size, COL_TEXT)
	}
	if active && i32(rl.GetTime() * 2) % 2 == 0 {
		cx := r.x + pad + caret_x - f.scroll
		rl.DrawRectangleRec({cx, ty, 2, size + 3}, COL_ACCENT)
	}
	pop_clip()
	return submitted
}

// Input with a browse button on the right; returns true when browse is clicked.
path_input :: proc(f: ^Field, r: rl.Rectangle, placeholder: string, ic := IC_FOLDER) -> bool {
	text_input(f, {r.x, r.y, r.width - r.height - 8, r.height}, placeholder)
	return button({r.x + r.width - r.height, r.y, r.height, r.height}, "", .Secondary, ic)
}

// Tab / Shift+Tab between the fields drawn this frame.
cycle_focus :: proc() {
	if focused == nil || !rl.IsKeyPressed(.TAB) || len(focus_order) == 0 do return
	idx := 0
	for f, i in focus_order do if f == focused do idx = i
	step := rl.IsKeyDown(.LEFT_SHIFT) ? len(focus_order) - 1 : 1
	focused = focus_order[(idx + step) % len(focus_order)]
	focused.caret = focused.n
}

// ======== scroll regions ========

Scroll :: struct {
	y, target: f32,
	content:   f32, // last frame's content height
}

// Content drawn between begin/end is offset by -s.y and clipped to r.
scroll_begin :: proc(s: ^Scroll, r: rl.Rectangle) -> f32 {
	push_clip(r)
	return s.y
}

// Wheel goes to the innermost hovered region (inner regions end first).
scroll_end :: proc(s: ^Scroll, r: rl.Rectangle, content_h: f32) {
	pop_clip()
	s.content = content_h
	max_y := max(0, content_h - r.height)
	if wheel != 0 && interactive() && rl.CheckCollisionPointRec(mouse, r) && in_clip(mouse) {
		s.target -= wheel * 90
		wheel = 0
	}
	s.target = clamp(s.target, 0, max_y)
	s.y += (s.target - s.y) * min(1, 18 * dt)
	if abs(s.y - s.target) < 0.5 do s.y = s.target
	if max_y > 0 {
		track := r.height - 8
		th := max(30, track * r.height / content_h)
		ty := r.y + 4 + (track - th) * (s.y / max_y)
		rounded({r.x + r.width - 6, ty, 4, th}, 2, alpha(COL_TEXT, 40))
	}
}

// ======== dropdown ========

// The open dropdown's list is drawn last (draw_popups), above everything else.
popup_id: u64
popup_rect: rl.Rectangle
popup_options: []string
popup_value: ^int
popup_changed: bool
popup_scroll: Scroll
popup_blocking: bool // a popup is open: block the widgets underneath
popup_seen: bool     // its dropdown was drawn this frame (else it closes)
drawing_popup: bool

dropdown :: proc(r: rl.Rectangle, options: []string, value: ^int) -> bool {
	id := rect_id(r, 9)
	h := hovered(r)
	if h do cursor = .POINTING_HAND
	open := popup_id == id
	rounded(r, 8, COL_INPUT)
	rounded_line(r, 8, 1, open ? COL_ACCENT : (h ? COL_BORDER_HI : COL_BORDER))
	label := value^ >= 0 && value^ < len(options) ? options[value^] : "—"
	draw_text_fit(label, r.x + 12, r.y + (r.height - 15) / 2 - 1, 15, COL_TEXT, r.width - 40)
	draw_icon(IC_DOWN, r.x + r.width - 18, r.y + r.height / 2, 11, COL_MUTED)
	if clicked(r) {
		popup_id = open ? 0 : id
		popup_scroll = {}
		click_hit_input = true
	}
	if popup_id == id {
		popup_seen = true
		popup_rect = r
		popup_options = options
		popup_value = value
	}
	if popup_changed && popup_id == 0 && popup_value == value {
		popup_changed = false
		popup_value = nil
		return true
	}
	return false
}

draw_popups :: proc() {
	if popup_id == 0 || popup_value == nil || !popup_seen {
		popup_id = 0
		return
	}
	drawing_popup = true
	defer drawing_popup = false
	row: f32 = 32
	n := len(popup_options)
	h := min(f32(n) * row, 12 * row) + 8
	r := rl.Rectangle{popup_rect.x, popup_rect.y + popup_rect.height + 4, popup_rect.width, h}
	if r.y + r.height > H - 8 do r.y = popup_rect.y - h - 4
	rounded({r.x, r.y + 6, r.width, r.height}, 10, {0, 0, 0, 120})
	rounded(r, 10, COL_CARD_HI)
	rounded_line(r, 10, 1, COL_BORDER_HI)
	inner := inset(r, 4)
	off := scroll_begin(&popup_scroll, inner)
	for opt, i in popup_options {
		rr := rl.Rectangle{inner.x, inner.y + f32(i) * row - off, inner.width, row}
		hv := hovered(rr)
		if hv || i == popup_value^ do rounded(rr, 7, hv ? alpha(COL_ACCENT, 50) : alpha(COL_TEXT, 14))
		draw_text_fit(opt, rr.x + 10, rr.y + 8, 15, i == popup_value^ ? COL_ACCENT_HI : COL_TEXT, rr.width - 20)
		if hv {
			cursor = .POINTING_HAND
			if rl.IsMouseButtonPressed(.LEFT) {
				popup_value^ = i
				popup_changed = true
				popup_id = 0
				click_hit_input = true
			}
		}
	}
	scroll_end(&popup_scroll, inner, f32(n) * row)
	if popup_id != 0 && (rl.IsKeyPressed(.ESCAPE) || (rl.IsMouseButtonPressed(.LEFT) && !rl.CheckCollisionPointRec(mouse, r) && !rl.CheckCollisionPointRec(mouse, popup_rect))) {
		popup_id = 0
	}
}

// ======== images ========

// Draws tex inside r: cover = fill and crop, else fit (letterbox).
draw_image :: proc(tex: rl.Texture2D, r: rl.Rectangle, cover := false, tint := rl.WHITE) {
	if tex.id == 0 do return
	tw, th := f32(tex.width), f32(tex.height)
	if cover {
		s := max(r.width / tw, r.height / th)
		sw, sh := r.width / s, r.height / s
		src := rl.Rectangle{(tw - sw) / 2, (th - sh) / 2, sw, sh}
		rl.DrawTexturePro(tex, src, r, {}, 0, tint)
	} else {
		s := min(r.width / tw, r.height / th)
		dw, dh := tw * s, th * s
		rl.DrawTexturePro(tex, {0, 0, tw, th}, {r.x + (r.width - dw) / 2, r.y + (r.height - dh) / 2, dw, dh}, {}, 0, tint)
	}
}

// Placeholder tile with an icon (no art yet).
art_placeholder :: proc(r: rl.Rectangle, ic: rune, label := "") {
	rounded(r, 8, COL_CARD_HI)
	draw_icon(ic, r.x + r.width / 2, r.y + r.height / 2 - (label != "" ? 8 : 0), min(r.width, r.height) * 0.3, COL_FAINT)
	if label != "" {
		tw := text_w(label, 12)
		draw_text(label, r.x + (r.width - tw) / 2, r.y + r.height / 2 + min(r.width, r.height) * 0.15, 12, COL_FAINT)
	}
}
