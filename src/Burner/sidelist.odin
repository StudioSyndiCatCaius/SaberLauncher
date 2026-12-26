package burner

import "core:fmt"
import rl "vendor:raylib"

// The list on the left of Installed, Browse and Drives: headed groups of rows with counts, used as
// filters (or to pick a store, a console, a drive).

SIDE_W :: 232
SIDE_ROW :: 34

Side :: struct {
	r, rows: rl.Rectangle,
	scroll:  ^Scroll,
	off, y:  f32,
}

side_begin :: proc(r: rl.Rectangle, scroll: ^Scroll, foot: f32 = 0) -> Side {
	rl.DrawRectangleRec(r, COL_SIDEBAR)
	rl.DrawRectangleRec({r.x + r.width - 1, r.y, 1, r.height}, COL_BORDER)
	s := Side {
		r      = r,
		rows   = {r.x + 10, r.y + 8, r.width - 16, r.height - 12 - foot},
		scroll = scroll,
	}
	s.off = scroll_begin(scroll, s.rows)
	s.y = s.rows.y + 6 - s.off
	return s
}

side_end :: proc(s: ^Side) {
	scroll_end(s.scroll, s.rows, s.y + s.off - s.rows.y + 8)
}

side_head :: proc(s: ^Side, title: string) {
	if s.y + s.off > s.rows.y + 10 do s.y += 12
	draw_text(title, s.rows.x + 12, s.y, 11, COL_FAINT, true)
	s.y += 20
}

// What a row starts with.
Side_Lead :: union {
	rune,     // an icon
	rl.Color, // a platform's or source's colour
	Pad,
}

side_row :: proc(s: ^Side, label: string, count: int, sel: bool, lead: Side_Lead, busy := false) -> bool {
	r := rl.Rectangle{s.rows.x, s.y, s.rows.width - 8, SIDE_ROW}
	s.y += SIDE_ROW + 2
	h := hovered(r)
	if h do cursor = .POINTING_HAND
	a := anim(str_id(label, u64(i32(r.x)) + 51), h || sel)
	if sel do rounded(r, 8, alpha(COL_ACCENT, 32))
	else if a > 0.01 do rounded(r, 8, alpha(COL_TEXT, u8(a * 12)))
	cy := r.y + r.height / 2
	switch l in lead {
	case rune: draw_icon(l, r.x + 20, cy, 14, sel ? COL_ACCENT_HI : COL_MUTED)
	case Pad: draw_pad(r.x + 20, cy, 16, l)
	case rl.Color:
		tile := rl.Rectangle{r.x + 13, cy - 7, 14, 14}
		rounded(tile, 4, l)
		rounded_line(tile, 4, 1, {255, 255, 255, 60}) // dark ones keep a visible edge
	}
	n := fmt.tprintf("%d", count)
	nw := text_w(n, 12)
	draw_text_fit(label, r.x + 40, r.y + 8, 14, sel ? COL_TEXT : mix(COL_MUTED, COL_TEXT, a), r.width - 40 - nw - 20, sel)
	if busy do spinner(r.x + r.width - 16, cy, 6, COL_ACCENT)
	else if count >= 0 do draw_text(n, r.x + r.width - nw - 11, r.y + 10, 12, COL_FAINT)
	return clicked(r)
}

// ======== controller filter (Installed and Browse) ========

Pad_Filter :: enum {
	Any,
	Full,
	Partial,
	Rest, // none, or not known
}

pad_class :: proc(p: Pad) -> Pad_Filter {
	switch p {
	case .Full: return .Full
	case .Partial: return .Partial
	case .None, .Unknown:
	}
	return .Rest
}

pad_passes :: proc(f: Pad_Filter, p: Pad) -> bool {
	return f == .Any || pad_class(p) == f
}

// The rows; clicking the active one turns it off again. True when it changed.
side_pads :: proc(s: ^Side, f: ^Pad_Filter, counts: [Pad_Filter]int) -> bool {
	side_head(s, "CONTROLLER")
	for row in ([]struct {
			f:     Pad_Filter,
			label: string,
			lead:  Pad,
		}{{.Full, "Full support", .Full}, {.Partial, "Partial support", .Partial}, {.Rest, "None or not known", .Unknown}}) {
		if side_row(s, row.label, counts[row.f], f^ == row.f, row.lead) {
			f^ = f^ == row.f ? .Any : row.f
			return true
		}
	}
	return false
}
