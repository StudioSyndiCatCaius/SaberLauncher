package burner

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import rl "vendor:raylib"
import "vendor:stb/truetype"

// Fonts are rasterised at the exact pixel size they're drawn at, so text stays crisp. Segoe UI has
// the Latin letters and signs; anything else (Japanese titles...) comes from a second font whose
// atlas only holds the characters met so far.

FONT_REGULAR :: `C:\Windows\Fonts\segoeui.ttf`
FONT_BOLD :: `C:\Windows\Fonts\seguisb.ttf`
FONT_ICONS :: `C:\Windows\Fonts\segmdl2.ttf`
FONT_WIDE :: `C:\Windows\Fonts\YuGothM.ttc`
FONT_WIDE_BOLD :: `C:\Windows\Fonts\YuGothB.ttc`
FONT_HANGUL :: `C:\Windows\Fonts\malgun.ttf`

font_cache: map[i32]rl.Font
font_files: map[string][]u8 // kept: every size is made from them

EXTRA_RUNES := [?]rune{'…', '•', '→', '×', '✓', '–', '—', '‘', '’', '‚', '“', '”', '„', '‹', '›', '™', '€', '−'}

base_rune :: proc(r: rune) -> bool {
	if r < 0x250 do return true // Latin with every accent
	if r >= 0x370 && r < 0x530 do return true // Greek, Cyrillic
	return slice.contains(EXTRA_RUNES[:], r)
}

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
			for r in 160 ..< 0x250 do append(&cps, rune(r))
			for r in 0x370 ..< 0x530 do append(&cps, rune(r))
			append(&cps, ..EXTRA_RUNES[:])
			data := font_data(path)
			f = rl.LoadFontFromMemory(".ttf", raw_data(data), i32(len(data)), px, raw_data(cps), i32(len(cps)))
			fix_advances(f, data, px)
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

// ======== the second font ========

Wide_Font :: struct {
	font:  rl.Font,
	count: int, // characters it was made with
}

wide_runes: [2][dynamic]rune // seen so far: [0] Japanese / Chinese, [1] Korean
wide_fonts: map[i32]Wide_Font
fonts_retired: [dynamic]rl.Font // replaced this frame, may still be in the draw batch

is_hangul :: proc(r: rune) -> bool {
	return (r >= 0xAC00 && r <= 0xD7A3) || (r >= 0x1100 && r <= 0x11FF) || (r >= 0x3130 && r <= 0x318F)
}

wide_font :: proc(size: f32, bold, hangul: bool) -> (rl.Font, bool) {
	set := hangul ? 1 : 0
	px := i32(size + 0.5)
	key := px + (bold && !hangul ? 1000 : 0) + (hangul ? 2000 : 0)
	w, had := wide_fonts[key]
	if had && w.count == len(wide_runes[set]) do return w.font, w.font.texture.id != 0
	if had && w.font.texture.id != 0 do append(&fonts_retired, w.font)
	path := hangul ? FONT_HANGUL : (bold ? FONT_WIDE_BOLD : FONT_WIDE)
	data := font_data(path)
	w = {count = len(wide_runes[set])}
	if len(data) > 0 {
		w.font = rl.LoadFontFromMemory(".ttf", raw_data(data), i32(len(data)), px, raw_data(wide_runes[set]), i32(len(wide_runes[set])))
		if w.font.texture.id == rl.GetFontDefault().texture.id do w.font = {}
		else do fix_advances(w.font, data, px)
		if w.font.texture.id != 0 do rl.SetTextureFilter(w.font.texture, .BILINEAR)
	}
	wide_fonts[key] = w
	return w.font, w.font.texture.id != 0
}

font_data :: proc(path: string) -> []u8 {
	if d, ok := font_files[path]; ok do return d
	d, err := os.read_entire_file(path, context.allocator)
	if err != nil do d = nil
	font_files[path] = d
	first_of_collection(d)
	return d
}

// raylib only reads single fonts. A .ttc holds several, each with a table directory whose offsets
// count from the start of the file: with the first one's directory moved to the start it's a .ttf.
first_of_collection :: proc(d: []u8) {
	if len(d) < 16 || string(d[:4]) != "ttcf" do return
	at := int(d[12]) << 24 | int(d[13]) << 16 | int(d[14]) << 8 | int(d[15])
	if at < 0 || at + 12 > len(d) do return
	size := 12 + 16 * (int(d[at + 4]) << 8 | int(d[at + 5]))
	if at + size <= len(d) do copy(d[:size], d[at:at + size])
}

// raylib cuts the width of every letter down to whole pixels, which squeezes small text until the
// dot in "7.3 GB" is gone. Round it instead.
fix_advances :: proc(f: rl.Font, data: []u8, px: i32) {
	if f.texture.id == rl.GetFontDefault().texture.id || len(data) == 0 do return
	info: truetype.fontinfo
	if !truetype.InitFont(&info, raw_data(data), 0) do return
	scale := truetype.ScaleForPixelHeight(&info, f32(px))
	for i in 0 ..< f.glyphCount {
		advance, bearing: i32
		truetype.GetCodepointHMetrics(&info, f.glyphs[i].value, &advance, &bearing)
		if advance > 0 do f.glyphs[i].advanceX = i32(f32(advance) * scale + 0.5)
	}
}

// Once per frame, before drawing.
fonts_pump :: proc() {
	for f in fonts_retired do rl.UnloadFont(f)
	clear(&fonts_retired)
}

// ======== text ========

cs :: proc(s: string) -> cstring {
	return strings.clone_to_cstring(s, context.temp_allocator)
}

// Does it need the second font? Notes the characters it hasn't seen.
needs_wide :: proc(s: string) -> bool {
	plain := true
	for b in transmute([]u8)s do if b >= 0x80 do plain = false
	if plain do return false
	need := false
	for r in s {
		if base_rune(r) do continue
		need = true
		set := &wide_runes[is_hangul(r) ? 1 : 0]
		if !slice.contains(set[:], r) do append(set, r)
	}
	return need
}

// Draws (or only measures) s run by run, each in the font that has it.
text_runs :: proc(s: string, x, y, size: f32, col: rl.Color, bold, draw: bool) -> f32 {
	kind :: proc(r: rune) -> int {
		return base_rune(r) ? 0 : (is_hangul(r) ? 2 : 1)
	}
	cx := x
	start, cur := 0, -1
	run :: proc(s: string, k: int, x, y, size: f32, col: rl.Color, bold, draw: bool) -> f32 {
		if s == "" do return 0
		f := get_font(size, bold)
		if k > 0 do if w, ok := wide_font(size, bold, k == 2); ok do f = w
		if draw do rl.DrawTextEx(f, cs(s), {f32(i32(x)), y}, size, 0, col)
		return rl.MeasureTextEx(f, cs(s), size, 0).x
	}
	for r, i in s {
		k := kind(r)
		if k == cur do continue
		if cur >= 0 do cx += run(s[start:i], cur, cx, y, size, col, bold, draw)
		start, cur = i, k
	}
	if cur >= 0 do cx += run(s[start:], cur, cx, y, size, col, bold, draw)
	return cx - x
}

text_w :: proc(s: string, size: f32, bold := false) -> f32 {
	if needs_wide(s) do return text_runs(s, 0, 0, size, {}, bold, false)
	return rl.MeasureTextEx(get_font(size, bold), cs(s), size, 0).x
}

draw_text :: proc(s: string, x, y, size: f32, col: rl.Color, bold := false) {
	if needs_wide(s) {
		text_runs(s, f32(i32(x)), f32(i32(y)), size, col, bold, true)
		return
	}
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
