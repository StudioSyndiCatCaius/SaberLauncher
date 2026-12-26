package burner

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import rl "vendor:raylib"

// The cover grid and the side panel Installed, Browse and Drives share.

CARD_MIN_W :: 156 // cards stretch to fill the row
CARD_TEXT_H :: 74
CARD_GAP :: 18
PANEL_W :: 372

// What a grid shows for one game: a source's game, a saved setup, or both (the same game); or a
// game found on a drive. The rest is worked out once, by entry_fill.
Entry :: struct {
	game:     ^Game,
	my:       ^My_Game,
	disc:     ^Drive_Game,
	platform: string,
	problem:  string, // Installed: why it can't be burned yet
	pad:      Pad,
	bytes:    i64,    // MEASURING while unknown, 0 = nothing to measure
	discs:    Discs,
	letters:  u32,    // drives it was burned to, bit 0 = A:
	hidden:   bool,
}

entry_title :: proc(e: Entry) -> string {
	if e.disc != nil do return e.disc.title
	return e.my != nil ? my_title(e.my) : game_title(e.game)
}

entry_cover :: proc(e: Entry) -> string {
	if e.disc != nil do return e.disc.box
	if e.my != nil {
		if c := my_cover(e.my); c != "" do return c
	}
	return e.game != nil ? e.game.cover : ""
}

entry_source_id :: proc(e: Entry) -> string {
	if e.disc != nil do return e.disc.source
	return e.game != nil ? e.game.source : e.my.source
}

entry_source :: proc(e: Entry) -> (name: string, col: rl.Color) {
	id := entry_source_id(e)
	if s := source_by_id(id); s != nil do return s.name, s.color
	if e.disc != nil do return e.disc.loose ? "ROM file" : "Saber", e.disc.loose ? COL_MUTED : COL_ACCENT
	return id == "" ? "Added by hand" : id, COL_MUTED
}

entry_year :: proc(e: Entry) -> string {
	if e.disc != nil do return ""
	return e.game != nil && e.game.year != "" ? e.game.year : (e.my != nil ? e.my.year : "")
}

entry_tags :: proc(e: Entry) -> string {
	if e.disc != nil do return e.disc.tags
	return e.game != nil ? e.game.tags : field_str(&my_config(e.my).tags)
}

// Where it is on this PC (or the drive); "" = nowhere.
entry_path :: proc(e: Entry) -> string {
	if e.disc != nil do return e.disc.dir
	if e.game != nil {
		if e.game.path != "" do return e.game.path
		if len(e.game.roms) > 0 do return e.game.roms[0]
		return ""
	}
	c := my_config(e.my)
	if c.kind == .Roms do return len(c.roms) > 0 ? abs_path(c.roms[0], e.my.dir) : ""
	return cfg_path(e.my, &c.folder)
}

entry_open_folder :: proc(e: Entry) {
	p := entry_path(e)
	if p != "" do shell_open(os.is_dir(p) ? p : parent_dir(p))
}

// Temp. The same game keeps its key across refreshes.
entry_key :: proc(e: Entry) -> string {
	return e.disc != nil ? e.disc.dir : mark_key(e.game, e.my)
}

entry_ok :: proc(e: Entry) -> bool {
	return e.game != nil || e.my != nil || e.disc != nil
}

// Marks, controller support, size and the drives that have it.
entry_fill :: proc(e: ^Entry) {
	m := marks[mark_key(e.game, e.my)]
	e.hidden = m.hidden
	e.pad = m.pad_set ? m.pad : entry_auto_pad(e^)
	e.bytes = entry_bytes(e^)
	e.discs = entry_discs(e^)
	e.letters = 0
	title := squash(entry_title(e^))
	for d in drives {
		for g in d.list do if !g.loose && burned_from(g, e^, title) do e.letters |= 1 << u32(d.letter - 'A')
	}
}

// Without the user's own correction.
entry_auto_pad :: proc(e: Entry) -> Pad {
	if e.game != nil && e.game.pad != .Unknown do return e.game.pad
	if e.my != nil && e.my.pad != .Unknown do return e.my.pad
	return platform_pad(e.platform)
}

my_pad :: proc(m: ^My_Game) -> Pad {
	if k := marks[mark_key(nil, m)]; k.pad_set do return k.pad
	return m.pad != .Unknown ? m.pad : platform_pad(my_platform(m))
}

entry_bytes :: proc(e: Entry) -> i64 {
	if e.disc != nil do return 0
	if e.game != nil {
		if e.game.bytes > 0 do return e.game.bytes
		if e.game.path != "" do return size_of_paths(e.game.path, {e.game.path})
		if len(e.game.roms) > 0 do return size_of_paths(strings.join(e.game.roms[:], "|", context.temp_allocator), e.game.roms[:])
		return 0
	}
	return config_bytes(e.my, my_config(e.my))
}

config_bytes :: proc(m: ^My_Game, c: ^Burn_Config) -> i64 {
	paths := make([dynamic]string, context.temp_allocator)
	if c.kind == .Roms do for r in c.roms do append(&paths, abs_path(r, m.dir))
	else if f := cfg_path(m, &c.folder); f != "" do append(&paths, f)
	return size_of_paths(strings.join(paths[:], "|", context.temp_allocator), paths[:])
}

// Is this burned game e? By source and id, or by title for burns that don't say (and ROMs).
burned_from :: proc(g: ^Drive_Game, e: Entry, squashed: string) -> bool {
	if g.source != "" && g.source_id != "" {
		if e.game != nil do return g.source == e.game.source && g.source_id == e.game.id
		return e.my != nil && g.source == e.my.source && g.source_id == e.my.source_id
	}
	return squashed != "" && g.match == squashed && g.platform == (e.platform == "" ? "pc" : e.platform)
}

// "E: F:"
letters_text :: proc(mask: u32) -> string {
	sb := strings.builder_make(context.temp_allocator)
	for i in 0 ..< 26 do if mask & (1 << u32(i)) != 0 {
		if strings.builder_len(sb) > 0 do strings.write_byte(&sb, ' ')
		fmt.sbprintf(&sb, "%c:", 'A' + i)
	}
	return strings.to_string(sb)
}

// Remembered by key: refreshes replace the games themselves.
Selection :: struct {
	key: string,
}

entry_is :: proc(e: Entry, k: ^Selection) -> bool {
	return k.key != "" && entry_key(e) == k.key
}

selection_set :: proc(k: ^Selection, e: Entry) {
	key := strings.clone(entry_key(e))
	delete(k.key)
	k.key = key
}

selection_clear :: proc(k: ^Selection) {
	delete(k.key)
	k^ = {}
}

// ======== sorting ========

Sort :: enum {
	Name,
	Largest,
	Smallest,
	Newest,
}
SORT_NAMES := []string{"Name", "Largest first", "Smallest first", "Newest first"}

sort_entries :: proc(es: []Entry, by: Sort) {
	Keyed :: struct {
		e:    Entry,
		name: string,
		key:  i64,
	}
	ks := make([]Keyed, len(es), context.temp_allocator)
	for e, i in es {
		ks[i] = {e, strings.to_lower(entry_title(e), context.temp_allocator), 0}
		switch by {
		case .Name:
		case .Largest: ks[i].key = -max(e.bytes, 0)
		case .Smallest: ks[i].key = e.bytes > 0 ? e.bytes : max(i64)
		case .Newest:
			y: i64
			for c in entry_year(e) do if c >= '0' && c <= '9' do y = y * 10 + i64(c - '0')
			ks[i].key = -y
		}
	}
	slice.stable_sort_by(ks, proc(a, b: Keyed) -> bool {
		return a.key != b.key ? a.key < b.key : a.name < b.name
	})
	for k, i in ks do es[i] = k.e
}

// Title or tags contain it. q is lower case.
entry_matches :: proc(e: Entry, q: string) -> bool {
	if q == "" do return true
	return strings.contains(strings.to_lower(entry_title(e), context.temp_allocator), q) || strings.contains(strings.to_lower(entry_tags(e), context.temp_allocator), q)
}

// ======== grid ========

// A cover this wide: the banner plus 2:3 art.
cover_h :: proc(w: f32) -> f32 {
	return banner_h(w) + f32(i32(w * 1.5))
}

Grid_Act :: enum {
	None,
	Select, // clicked, or reached with the arrow keys (moved)
	Pick,   // its checkbox, or Ctrl+click
	Open,   // double-click or Enter
	Menu,   // right click
}

Grid_Hit :: struct {
	act:   Grid_Act,
	i:     int,
	moved: bool,
}

last_click: struct {
	time: f64,
	at:   rl.Vector2,
	key:  string,
}

// picks: the games ticked for burning together; nil = no checkboxes.
entry_grid :: proc(r: rl.Rectangle, entries: []Entry, sel: ^Selection, scroll: ^Scroll, show_installed := false, picks: ^map[string]bool = nil) -> (hit: Grid_Hit) {
	inner := rl.Rectangle{r.x + 20, r.y, r.width - 28, r.height}
	avail := r.width - 48
	cols := max(1, int((avail + CARD_GAP) / (CARD_MIN_W + CARD_GAP)))
	cw := f32(i32((avail + CARD_GAP) / f32(cols))) - CARD_GAP
	ch := cover_h(cw) + CARD_TEXT_H
	left := r.x + 24
	rows := (len(entries) + cols - 1) / cols

	if i, moved := grid_keys(entries, sel, cols); moved {
		hit = {.Select, i, true}
		top := f32(i / cols) * (ch + CARD_GAP)
		if top < scroll.target do scroll.target = top
		if top + ch + 12 > scroll.target + inner.height do scroll.target = top + ch + 12 - inner.height
	}

	off := scroll_begin(scroll, inner)
	first := max(0, int(off / (ch + CARD_GAP)))
	last := min(rows - 1, int((off + inner.height) / (ch + CARD_GAP)))
	for row in first ..= last {
		for col in 0 ..< cols {
			i := row * cols + col
			if i >= len(entries) do break
			cr := rl.Rectangle{left + f32(col) * (cw + CARD_GAP), inner.y + 6 + f32(row) * (ch + CARD_GAP) - off, cw, ch}
			if act := entry_card(cr, entries[i], entry_is(entries[i], sel), show_installed, picks); act != .None do hit = {act, i, false}
		}
	}
	scroll_end(scroll, inner, f32(rows) * (ch + CARD_GAP) + 24)

	if hit.act == .Select && !hit.moved {
		// the second click of a double one opens the first one's game, even if the panel that came
		// with it moved another card under the mouse
		now := rl.GetTime()
		if now - last_click.time < 0.35 && rl.Vector2Distance(mouse, last_click.at) < 6 {
			for e, i in entries do if entry_key(e) == last_click.key do hit = {.Open, i, false}
			last_click.time = 0
		} else {
			delete(last_click.key)
			last_click = {now, mouse, strings.clone(entry_key(entries[hit.i]))}
		}
	}
	if hit.act == .None && grid_has_keys() && rl.IsKeyPressed(.ENTER) {
		for e, i in entries do if entry_is(e, sel) do return {.Open, i, false}
	}
	return
}

grid_has_keys :: proc() -> bool {
	return focused == nil && interactive() && !ctrl_down()
}

grid_keys :: proc(entries: []Entry, sel: ^Selection, cols: int) -> (to: int, moved: bool) {
	if !grid_has_keys() || len(entries) == 0 do return
	step := 0
	if key_rep(.RIGHT) do step = 1
	if key_rep(.LEFT) do step = -1
	if key_rep(.DOWN) do step = cols
	if key_rep(.UP) do step = -cols
	if step == 0 do return
	for e, i in entries do if entry_is(e, sel) {
		to = i + step
		if to >= len(entries) && step == cols && i / cols < (len(entries) - 1) / cols do to = len(entries) - 1
		if to < 0 || to >= len(entries) do return i, false
		return to, true
	}
	return 0, true
}

// A small label on dark glass, for on top of the art. Returns its width.
art_label :: proc(x, y: f32, text: string, col: rl.Color, ic: rune = 0) -> f32 {
	w := text_w(text, 12, true) + 14 + (ic != 0 ? 16 : 0)
	rounded({x, y, w, 21}, 7, {8, 10, 18, 215})
	tx := x + 7
	if ic != 0 {
		draw_icon(ic, tx + 6, y + 10.5, 12, col)
		tx += 16
	}
	draw_text(text, tx, y + 3, 12, col, true)
	return w
}

// Which source it's from: its name in its colour. Ports and mods say which of these they are.
source_label :: proc(x, y: f32, e: Entry, max_w: f32) -> f32 {
	name, col := entry_source(e)
	if e.game != nil do if k := kind_index(e.game.kind); k >= 0 do name, col = KIND_NAMES[k][1], KIND_COLORS[k]
	name = fit_text(name, 12, max_w - 14, true)
	w := text_w(name, 12, true) + 14
	rounded({x, y, w, 20}, 6, alpha(col, 34))
	draw_text(name, x + 7, y + 3, 12, col, true)
	return w
}

KIND_NAMES := [][2]string{{"port", "Port"}, {"hack", "ROM hack"}, {"mod", "PC mod"}}
KIND_COLORS := []rl.Color{{110, 206, 150, 255}, {242, 162, 92, 255}, {124, 168, 250, 255}}

kind_index :: proc(kind: string) -> int {
	for k, i in KIND_NAMES do if k[0] == kind do return i
	return -1
}

entry_card :: proc(r: rl.Rectangle, e: Entry, is_sel, show_installed: bool, picks: ^map[string]bool) -> Grid_Act {
	title := e.discs.disc > 0 ? without_disc(entry_title(e)) : entry_title(e) // the art says which disc
	key := entry_key(e)
	picked := picks != nil && key in picks^
	h := hovered(r)
	if h do cursor = .POINTING_HAND
	a := anim(str_id(key, 21), h || is_sel)
	cover := rl.Rectangle{r.x, r.y - a * 3, r.width, cover_h(r.width)}
	if e.game != nil do request_details(e.game) // on screen: fetch its art / facts
	rounded({cover.x, cover.y + 4, cover.width, cover.height}, 10, {0, 0, 0, 90})
	if !draw_cover(cover, entry_cover(e), e.platform) {
		if e.game != nil && details_pending(e.game) do spinner(cover.x + cover.width / 2, cover.y + cover.height / 2 + 34, 8, COL_MUTED)
	}
	if picked {
		rounded(cover, 10, alpha(COL_EMBER, 40))
		rounded_line(inset(cover, -2), 12, 2, COL_EMBER)
	} else if is_sel {
		rounded_line(inset(cover, -2), 12, 2, COL_ACCENT)
	} else if h {
		rounded_line(cover, 10, 1, COL_BORDER_HI)
	}

	act := Grid_Act.None
	if clicked(r) do act = ctrl_down() && picks != nil && e.problem == "" ? .Pick : .Select
	if right_clicked(r) do act = .Menu

	// tick box: on hover, and on every card once something is ticked
	if picks != nil && e.problem == "" && (h || len(picks^) > 0) {
		b := rl.Rectangle{cover.x + 8, cover.y + banner_h(r.width) + 8, 26, 26}
		over := hovered(inset(b, -4))
		rounded(b, 8, picked ? COL_EMBER : {8, 10, 18, 215})
		rounded_line(b, 8, 1.5, picked || over ? COL_EMBER : rl.Color{255, 255, 255, 130})
		if picked do draw_icon(IC_CHECK, b.x + 13, b.y + 13, 14, {40, 14, 2, 255})
		if over {
			tooltip(picked ? "Don't burn this one" : "Pick several to burn together")
			if clicked(inset(b, -4)) do act = .Pick
		}
	}

	// bottom of the art: the drives that have it, and its state
	by := cover.y + cover.height - 29
	busy := e.game != nil && installing(e.game)
	if e.letters != 0 && !busy {
		w := art_label(cover.x + 8, by, letters_text(e.letters), COL_EMBER_HI, IC_BURN)
		if hovered({cover.x + 8, by, w, 21}) do tooltip(fmt.tprintf("Already burned to %s", letters_text(e.letters)))
	}
	if label := discs_label(e.discs); label != "" && !busy {
		tag := strings.to_upper(label, context.temp_allocator)
		dy := cover.y + banner_h(r.width) + 8
		dw := text_w(tag, 12, true) + 30
		art_label(cover.x + cover.width - dw - 8, dy, tag, COL_TEXT, IC_DISC)
		if e.discs.count > 1 && hovered({cover.x + cover.width - dw - 8, dy, dw, 21}) do tooltip("All its discs are burned together")
	}
	badge :: proc(cover: rl.Rectangle, ic: rune, col: rl.Color, tip: string) {
		c := rl.Vector2{cover.x + cover.width - 19, cover.y + cover.height - 19}
		rl.DrawCircleV(c, 12, {8, 10, 18, 215})
		draw_icon(ic, c.x, c.y, 13, col)
		if hovered({c.x - 12, c.y - 12, 24, 24}) do tooltip(tip)
	}
	switch {
	case busy:
		_, frac := install_progress()
		progress_bar({cover.x + 10, cover.y + cover.height - 16, cover.width - 20, 6}, frac)
	case e.problem != "": badge(cover, IC_WARN, COL_WARN, e.problem)
	case show_installed && e.game != nil && e.game.update: badge(cover, IC_REFRESH, COL_ACCENT_HI, "There's a newer version")
	case show_installed && e.game != nil && game_installed(e.game): badge(cover, IC_CHECK, COL_OK, "Installed on this PC")
	}

	// title, then controller, source and size
	y := cover.y + cover.height + 8
	for l in wrap_text(title, 14, r.width - 4, 2, true) {
		draw_text(l, r.x + 2, y, 14, COL_TEXT, true)
		y += 18
	}
	y += 5
	draw_pad(r.x + 11, y + 10, 16, e.pad)
	if hovered({r.x, y, 26, 20}) do tooltip(PAD_NAMES[e.pad])
	right := e.bytes > 0 ? fmt_size(u64(e.bytes)) : entry_year(e)
	if right == "" && e.game != nil && e.game.download > 0 do right = fmt_size(u64(e.game.download))
	rw := text_w(right, 12)
	if e.disc != nil && e.disc.source == "" && !e.disc.loose do draw_text_fit(right, r.x + 30, y + 3, 12, COL_FAINT, r.width - 34)
	else {
		source_label(r.x + 30, y, e, r.width - 30 - (right != "" ? rw + 10 : 0))
		draw_text(right, r.x + r.width - rw - 2, y + 3, 12, COL_FAINT)
	}
	return act
}

// Centred message instead of a grid.
grid_message :: proc(r: rl.Rectangle, title, hint: string) {
	draw_text(title, r.x + (r.width - text_w(title, 20, true)) / 2, r.y + r.height / 2 - 40, 20, COL_TEXT, true)
	y := r.y + r.height / 2 - 6
	for l in wrap_text(hint, 14, min(r.width - 80, 560), 3) {
		draw_text(l, r.x + (r.width - text_w(l, 14)) / 2, y, 14, COL_MUTED)
		y += 21
	}
}

// ======== side panel ========

// How it will burn, and why: "Burns as a PC game" / "Burns as a Steam game".
verdict_lines :: proc(w: f32, platform: string, drm: Drm, note: string) -> []string {
	line := note
	if line == "" && drm == .Free do line = "No DRM: it runs straight from the drive."
	if platform == "steam" do line = fmt.tprintf("%s It needs Steam and an account that owns it.", line)
	return wrap_text(line, 13, w - 28, 5)
}

verdict_height :: proc(w: f32, platform: string, drm: Drm, note: string) -> f32 {
	return 42 + f32(len(verdict_lines(w, platform, drm, note))) * 18
}

verdict_box :: proc(x, y, w: f32, platform: string, drm: Drm, note: string) -> f32 {
	steam := platform == "steam"
	h := verdict_height(w, platform, drm, note)
	col := steam ? rl.Color{96, 144, 228, 255} : COL_OK
	rounded({x, y, w, h}, 10, steam ? alpha(PLATFORM_COLORS[1], 150) : alpha(COL_OK, 22))
	rounded_line({x, y, w, h}, 10, 1, alpha(col, 80))
	draw_icon(steam ? IC_LINK : IC_CHECK, x + 22, y + 19, 13, col)
	draw_text(steam ? "Burns as a Steam game" : "Burns as a PC game", x + 38, y + 11, 14, COL_TEXT, true)
	for l, i in verdict_lines(w, platform, drm, note) do draw_text(l, x + 14, y + 33 + f32(i) * 18, 13, COL_MUTED)
	return h
}

PAD_MENU :: u64(0x5ade0001)

// A line of facts beside the panel's cover; returns the y after it.
fact :: proc(x, y, w: f32, label, value: string, col := COL_TEXT) -> f32 {
	if value == "" do return y
	draw_text(label, x, y, 11, COL_FAINT, true)
	draw_text_fit(value, x, y + 14, 14, col, w, true)
	return y + 42
}

// Everything known about the game; `foot` px at the bottom are left for the caller's buttons.
// Returns false when it was closed.
entry_panel :: proc(r: rl.Rectangle, e: Entry, scroll: ^Scroll, foot: f32) -> bool {
	g := e.game
	if g != nil do request_details(g)
	rl.DrawRectangleRec(r, COL_SIDEBAR)
	rl.DrawRectangleRec({r.x, r.y, 1, r.height}, COL_BORDER)
	open := !icon_button({r.x + r.width - 44, r.y + 12, 30, 30}, IC_CLOSE, COL_MUTED, "Close (Esc)")
	if focused == nil && interactive() && len(picks) == 0 && rl.IsKeyPressed(.ESCAPE) do open = false
	inner := rl.Rectangle{r.x + 24, r.y + 12, r.width - 36, r.height - 12 - foot}
	off := scroll_begin(scroll, inner)
	x, cw := inner.x, r.width - 48
	y := inner.y + 6 - off

	for l, i in wrap_text(entry_title(e), 22, cw - 32, 3, true) {
		draw_text(l, x, y + f32(i) * 28, 22, COL_TEXT, true)
	}
	y += f32(min(len(wrap_text(entry_title(e), 22, cw - 32, 3, true)), 3)) * 28 + 12

	COVER_W :: 154
	cover := rl.Rectangle{x, y, COVER_W, cover_h(COVER_W)}
	draw_cover(cover, entry_cover(e), e.platform)
	fx, fw := x + COVER_W + 18, cw - COVER_W - 18
	fy := y + 2
	name, col := entry_source(e)
	fy = fact(fx, fy, fw, e.disc != nil ? "BURNED FROM" : "SOURCE", e.disc != nil && e.disc.source == "" ? "" : name, col)
	// controller, which the user can correct
	draw_text("CONTROLLER", fx, fy, 11, COL_FAINT, true)
	draw_pad(fx + 9, fy + 23, 17, e.pad)
	draw_text_fit(PAD_SHORT[e.pad], fx + 28, fy + 14, 14, COL_TEXT, fw - 60, true)
	if e.disc == nil {
		if icon_button({fx + fw - 28, fy + 9, 28, 28}, IC_EDIT, COL_FAINT, "Correct it") do menu_open(PAD_MENU)
		opts := []string{fmt.tprintf("Automatic (%s)", PAD_SHORT[entry_auto_pad(e)]), "Full", "Partial", "None"}
		mk := marks[entry_key(e)]
		cur := !mk.pad_set ? 0 : mk.pad == .Full ? 1 : mk.pad == .Partial ? 2 : 3
		if pick := context_menu(PAD_MENU, opts, cur); pick >= 0 {
			mk.pad_set = pick > 0
			choices := [?]Pad{.Unknown, .Full, .Partial, .None}
			mk.pad = choices[pick]
			mark_set(entry_key(e), mk)
		}
	}
	fy += 42
	if label := discs_label(e.discs); label != "" do fy = fact(fx, fy, fw, e.discs.count > 1 ? "DISCS" : "DISC", e.discs.count > 1 ? fmt.tprintf("%d, burned together", e.discs.count) : fmt.tprintf("%d", e.discs.disc))
	if g != nil && g.kind != "" {
		fy = fact(fx, fy, fw, "BY", g.author)
		fy = fact(fx, fy, fw, "VERSION", g.version)
		if !game_installed(g) && g.download > 0 do fy = fact(fx, fy, fw, "DOWNLOAD", fmt_size(u64(g.download)))
	}
	if e.bytes != 0 do fy = fact(fx, fy, fw, "SIZE", fmt_bytes(e.bytes))
	fy = fact(fx, fy, fw, "YEAR", entry_year(e))
	if e.disc != nil && e.disc.when_ > 0 do fy = fact(fx, fy, fw, "BURNED", date_text(e.disc.when_))
	if e.letters != 0 do fy = fact(fx, fy, fw, "BURNED TO", letters_text(e.letters), COL_EMBER_HI)
	else if e.my != nil && len(e.my.configs) > 1 do fy = fact(fx, fy, fw, "SETUPS", fmt.tprintf("%d", len(e.my.configs)))
	y += cover.height + 20

	if e.problem != "" {
		y += draw_wrapped(e.problem, x, y, cw, 14, COL_WARN, 4) + 10
	} else if e.disc != nil {
		if e.platform == "steam" {
			y += draw_wrapped(e.disc.steam ? "The game's files are in this drive's SteamLibrary." : "Only the card is on this drive. Steam plays the copy on the PC.", x, y, cw, 14, COL_MUTED, 3) + 12
		}
	} else {
		here := e.my != nil || game_installed(g)
		drm := g != nil ? g.drm : e.my.drm
		note := g != nil ? g.note : e.my.note
		if here && (e.platform == "pc" || e.platform == "steam") {
			y += verdict_box(x, y, cw, e.platform, drm, note) + 16
		} else if note != "" && (!here || g != nil && g.kind != "") {
			y += draw_wrapped(note, x, y, cw, 14, COL_WARN, 4) + 10
		}
	}
	if g != nil && g.needs != "" do y = draw_needs(x, y, cw, g)
	if path := entry_path(e); path != "" {
		field_label(x, y, e.disc != nil ? "ON THE DRIVE" : "ON THIS PC")
		if icon_button({x + cw - 26, y - 6, 26, 26}, IC_OPEN, COL_MUTED, "Open the folder") do entry_open_folder(e)
		y += 20
		y += draw_wrapped(path, x, y, cw, 13, COL_MUTED, 3) + 10
	}
	if tags := entry_tags(e); tags != "" {
		field_label(x, y, "TAGS")
		y += 20
		y += draw_wrapped(tags, x, y, cw, 13, COL_MUTED, 3) + 10
	}
	about := e.disc != nil ? "" : (g != nil ? g.description : e.my.description)
	if about != "" {
		field_label(x, y, "ABOUT")
		y += 20
		y += draw_wrapped(about, x, y, cw, 14, COL_MUTED, 40) + 10
	}
	scroll_end(scroll, inner, y + off - inner.y + 10)
	rl.DrawRectangleRec({r.x, r.y + r.height - foot, r.width, 1}, COL_BORDER)
	return open
}

parent_dir :: proc(p: string) -> string {
	i := strings.last_index_any(p, "\\/")
	return i > 0 ? p[:i] : p
}
