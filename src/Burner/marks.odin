package burner

import "core:fmt"
import "core:strings"
import rl "vendor:raylib"

// Controller support, and what the user says about single games (APP\burner\marks.ini): hidden, or a
// corrected controller support. Kept apart from the setups: marking a game doesn't create one.

// ======== controller support ========

Pad :: enum {
	Unknown,
	None,
	Partial,
	Full,
}
PAD_KEYS := [Pad]string{.Unknown = "", .None = "none", .Partial = "partial", .Full = "full"}
PAD_SHORT := [Pad]string{.Unknown = "Not known", .None = "None", .Partial = "Partial", .Full = "Full"}
PAD_NAMES := [Pad]string {
	.Unknown = "Controller support not known",
	.None    = "No controller support",
	.Partial = "Partial controller support",
	.Full    = "Full controller support",
}

pad_from_key :: proc(s: string) -> Pad {
	for k, p in PAD_KEYS do if k == s do return p
	return .Unknown
}

// Console games are made for one; the DS family also needs its touch screen.
platform_pad :: proc(platform: string) -> Pad {
	switch platform {
	case "", "pc", "steam": return .Unknown
	case "nds", "3ds": return .Partial
	}
	return .Full
}

// Whole and green, half and amber, or faint: struck through (none) / with a "?" (not known).
draw_pad :: proc(cx, cy, size: f32, p: Pad) {
	off := alpha(COL_MUTED, 90)
	switch p {
	case .Full: draw_icon(IC_GAME, cx, cy, size, COL_OK)
	case .Partial:
		draw_icon(IC_GAME, cx, cy, size, off)
		push_clip({cx - size / 2 - 1, cy - size / 2 - 1, f32(i32(size / 2)) + 1, size + 2})
		draw_icon(IC_GAME, cx, cy, size, COL_WARN)
		pop_clip()
	case .None:
		draw_icon(IC_GAME, cx, cy, size, off)
		rl.DrawLineEx({cx - size * 0.45, cy + size * 0.42}, {cx + size * 0.45, cy - size * 0.42}, 1.6, COL_MUTED)
	case .Unknown:
		draw_icon(IC_GAME, cx, cy, size, off)
		draw_text("?", cx + size * 0.5 + 1, cy - size * 0.62, 11, COL_MUTED, true)
	}
}

// ======== marks ========

Mark :: struct {
	hidden:  bool,
	pad_set: bool,
	pad:     Pad,
}

marks: map[string]Mark // mark_key -> what the user set
marks_gen: int

// A game keeps its marks across refreshes: by source + id, or by its setup's folder.
mark_key :: proc(g: ^Game, m: ^My_Game) -> string {
	if g != nil do return fmt.tprintf("%s|%s", g.source, g.id)
	if m.source != "" && m.source_id != "" do return fmt.tprintf("%s|%s", m.source, m.source_id)
	return fmt.tprintf("|%s", m.slug)
}

mark_set :: proc(key: string, m: Mark) {
	if m == {} {
		k, _ := delete_key(&marks, key)
		delete(k)
	} else if key in marks {
		marks[key] = m
	} else {
		marks[strings.clone(key)] = m
	}
	marks_gen += 1
	save_marks()
}

load_marks :: proc() {
	secs, ok := ini_load(data_path("marks.ini"))
	if !ok do return
	for &s in secs {
		if s.name != "game" do continue
		key := ini_get(&s, "key")
		m := Mark {
			hidden = ini_get(&s, "hidden") == "1",
		}
		if c := ini_get(&s, "controller"); c != "" do m.pad_set, m.pad = true, pad_from_key(c)
		if key != "" && m != {} do marks[strings.clone(key)] = m
	}
}

save_marks :: proc() {
	sb := strings.builder_make(context.temp_allocator)
	for key, m in marks {
		strings.write_string(&sb, "[game]\n")
		ini_kv(&sb, "key", key)
		if m.hidden do ini_kv(&sb, "hidden", "1")
		if m.pad_set do ini_kv(&sb, "controller", PAD_KEYS[m.pad])
	}
	write_file(data_path("marks.ini"), transmute([]u8)strings.to_string(sb))
}
