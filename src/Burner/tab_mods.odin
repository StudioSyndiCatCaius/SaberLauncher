package burner

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import rl "vendor:raylib"
import plat "../saber/platforms"

// Ports & Mods tab: what a source of mods lists (sources/modhack.lua): ports, ROM hacks and PC mods.
// Each installs as a game of its own, next to the original, and can then be burned like any other.

mods_search: Field
mods_scroll: Scroll
mods_nav_scroll: Scroll
mods_panel_scroll: Scroll
mods_sel: Selection
mods_list: [dynamic]Entry

Mods_Show :: enum {
	All,
	Here,
	Ready,   // everything it needs is on this PC
	Missing, // needs a game that isn't
	Updates,
}
mods_filter: struct {
	kind:     int, // KIND_NAMES index, ANY
	show:     Mods_Show,
	platform: int, // PLATFORM_IDS index, ANY
} = {ANY, .All, ANY}
mods_counts: struct {
	kind:     [3]int,
	show:     [Mods_Show]int,
	platform: [len(PLATFORM_IDS)]int,
	total:    int,
}

// The games it takes that aren't on this PC: "Star Wars - KOTOR".
needs_missing :: proc(g: ^Game) -> string {
	out := make([dynamic]string, context.temp_allocator)
	for n in strings.split(g.needs, ";", context.temp_allocator) do if strings.has_prefix(n, "-") do append(&out, n[1:])
	return strings.join(out[:], " and ", context.temp_allocator)
}

mods_shows :: proc(s: Mods_Show, g: ^Game) -> bool {
	switch s {
	case .All: return true
	case .Here: return game_installed(g)
	case .Ready: return !game_installed(g) && needs_missing(g) == ""
	case .Missing: return !game_installed(g) && needs_missing(g) != ""
	case .Updates: return g.update
	}
	return true
}

mods_games :: proc() {
	clear(&mods_list)
	mods_counts = {}
	f := mods_filter
	q := strings.to_lower(field_str(&mods_search), context.temp_allocator)
	for s in sources do if s.mods && s.enabled do for g in s.games {
		mods_counts.total += 1
		e := Entry{game = g, platform = g.platform}
		if !entry_matches(e, q) && !strings.contains(strings.to_lower(g.needs, context.temp_allocator), q) do continue
		k, p := kind_index(g.kind), platform_index(g.platform)
		in_kind, in_show, in_plat := f.kind == ANY || f.kind == k, mods_shows(f.show, g), f.platform == ANY || f.platform == p
		if in_show && in_plat && k >= 0 do mods_counts.kind[k] += 1
		if in_kind && in_plat do for v in Mods_Show do if mods_shows(v, g) do mods_counts.show[v] += 1
		if in_kind && in_show do mods_counts.platform[p] += 1
		if in_kind && in_show && in_plat {
			entry_fill(&e)
			append(&mods_list, e)
		}
	}
	sort_entries(mods_list[:], prefs.sort)
}

mods_refresh :: proc() {
	if s := mods_source(); s != nil do start_task(s, .List, query = "refresh")
}

mods_clear_filters :: proc() {
	mods_filter = {ANY, .All, ANY}
	field_set(&mods_search, "")
	mods_scroll = {}
}

draw_mods_tab :: proc(r: rl.Rectangle) {
	src: ^Source
	for s in sources do if s.mods do src = s
	if src == nil || !src.enabled {
		grid_message(r, "Ports & Mods is off", "Turn ModHack on in Settings.")
		bw := button_w("Open its settings", IC_SETTINGS, 40)
		if src != nil && button({r.x + (r.width - bw) / 2, r.y + r.height / 2 + 30, bw, 40}, "Open its settings", .Secondary, IC_SETTINGS) do open_source_settings(src)
		return
	}
	mods_games()
	if draw_mods_nav({r.x, r.y, SIDE_W, r.height}) do mods_games()
	right := rl.Rectangle{r.x + SIDE_W, r.y, r.width - SIDE_W, r.height}
	sel: Entry
	for e in mods_list do if entry_is(e, &mods_sel) do sel = e
	gw := right.width - (sel.game != nil ? PANEL_W : 0)

	// toolbar
	x, y := right.x + 24, right.y + 18
	end := right.x + gw - 24
	narrow := gw < 760
	bw: f32 = narrow ? 40 : button_w("Patch a ROM…", IC_PATCH, 40)
	br := rl.Rectangle{end - bw, y, bw, 40}
	if button(br, narrow ? "" : "Patch a ROM…", .Secondary, IC_PATCH) do hack_open("")
	if hovered(br) do tooltip("Make a ROM hack from a patch you have (.ips, .bps, .ups)")
	end -= bw + 8
	if icon_button({end - 36, y + 2, 36, 36}, IC_REFRESH, COL_MUTED, "Read the catalog again (F5)") do mods_refresh()
	end -= 44
	SORT_W :: 150
	sort_dropdown({end - SORT_W, y, SORT_W, 40})
	end -= SORT_W + 12
	search_box(&mods_search, {x, y, clamp(end - x, 120, 340), 40}, "Find a port, hack or game")

	grid := rl.Rectangle{right.x, right.y + 74, gw, right.height - 74}
	if len(mods_list) == 0 {
		switch {
		case mods_counts.total > 0:
			grid_message(grid, "Nothing matches", "Nothing here fits the search and filters.")
			cw := button_w("Clear the filters", IC_CLOSE, 40)
			if button({grid.x + (grid.width - cw) / 2, grid.y + grid.height / 2 + 30, cw, 40}, "Clear the filters", .Secondary, IC_CLOSE) do mods_clear_filters()
		case source_busy(src) || !src.listed && src.error == "": grid_message(grid, "Reading the catalog…", "")
		case src.error != "": grid_message(grid, "Couldn't read the catalog", script_error(src.error))
		case: grid_message(grid, "Nothing here yet", "")
		}
	} else if hit := entry_grid(grid, mods_list[:], &mods_sel, &mods_scroll, true); hit.act != .None {
		e := mods_list[hit.i]
		if hit.act == .Open && game_installed(e.game) {
			selection_set(&mods_sel, e)
			burn_open(setup_for(e.game))
		} else if hit.act == .Select && !hit.moved && sel.game == e.game {
			selection_clear(&mods_sel)
		} else {
			selection_set(&mods_sel, e)
		}
		mods_panel_scroll = {}
		return
	}
	if sel.game != nil do draw_mods_panel({right.x + right.width - PANEL_W, right.y, PANEL_W, right.height}, sel)
}

// True when a filter changed: the list has to be made again before it's drawn.
draw_mods_nav :: proc(r: rl.Rectangle) -> bool {
	s := side_begin(r, &mods_nav_scroll)
	defer side_end(&s)
	f, c := &mods_filter, &mods_counts
	before := f^
	if side_row(&s, "Everything", c.total, f^ == {ANY, .All, ANY} && mods_search.n == 0, IC_LIST) {
		mods_clear_filters()
		return true
	}
	for k, i in ([]string{"Ports", "ROM hacks", "PC mods"}) {
		if side_row(&s, k, c.kind[i], f.kind == i, KIND_COLORS[i]) do f.kind = f.kind == i ? ANY : i
	}
	side_head(&s, "SHOW")
	for row in ([]struct {
			v:     Mods_Show,
			label: string,
			ic:    rune,
		}{{.Here, "Installed", IC_CHECK}, {.Updates, "Has an update", IC_REFRESH}, {.Ready, "Ready to install", IC_DOWNLOAD}, {.Missing, "Needs a game", IC_WARN}}) {
		if row.v == .Updates && c.show[.Updates] == 0 && f.show != .Updates do continue
		if side_row(&s, row.label, c.show[row.v], f.show == row.v, row.ic) do f.show = f.show == row.v ? .All : row.v
	}
	side_head(&s, "PLATFORM")
	for n, i in c.platform do if n > 0 || f.platform == i {
		if side_row(&s, PLATFORM_NAMES[i], n, f.platform == i, PLATFORM_COLORS[i]) do f.platform = f.platform == i ? ANY : i
	}
	if f^ == before do return false
	mods_scroll = {}
	return true
}

// The games it takes, and whether they're here. Returns the y after them.
draw_needs :: proc(x, y0, w: f32, g: ^Game) -> f32 {
	y := y0
	field_label(x, y, g.kind == "port" ? "USES YOUR COPY OF" : "MADE FROM YOUR COPY OF")
	y += 22
	for n in strings.split(g.needs, ";", context.temp_allocator) {
		if len(n) < 2 do continue
		ic, col := IC_CHECK, COL_OK
		switch n[0] {
		case '-': ic, col = IC_CLOSE, COL_WARN
		case '?': ic, col = IC_LINK, COL_MUTED
		}
		draw_icon(ic, x + 8, y + 9, 12, col)
		h := draw_wrapped(n[1:], x + 24, y, w - 24, 14, n[0] == '-' ? COL_WARN : COL_TEXT, 2)
		y += max(h, 20) + 3
	}
	return y + 10
}

draw_mods_panel :: proc(r: rl.Rectangle, e: Entry) {
	FOOT :: 126
	g := e.game
	if !entry_panel(r, e, &mods_panel_scroll, FOOT) {
		selection_clear(&mods_sel)
		return
	}
	x, w := r.x + 24, r.width - 48
	y := r.y + r.height - FOOT + 14
	web :: proc(g: ^Game, r: rl.Rectangle, label: string) {
		if strings.has_prefix(g.homepage, "https://") {
			if button(r, label, .Secondary, IC_GLOBE) do plat.open_url(g.homepage)
			if label == "" && hovered(r) do tooltip("Web page")
		}
	}
	missing := needs_missing(g)
	switch {
	case installing(g):
		text, frac := install_progress()
		draw_text_fit(text, x, y, 14, COL_TEXT, w)
		progress_bar({x, y + 26, w, 8}, frac)
		stopping := install.cancel
		if button({x, y + 58, w, 38}, stopping ? "Stopping…" : "Cancel", .Secondary, IC_CLOSE, stopping || !install.cancellable) do install.cancel = true
	case game_installed(g):
		if button({x, y, w, 48}, "Burn…", .Burn, IC_BURN) do burn_open(setup_for(g))
		own := strings.has_prefix(g.id, "own/")
		has_web := g.homepage != ""
		bw := (w - (has_web ? 48 : 0) - (own ? 0 : 10)) / (own ? 1 : 2)
		bx := x
		if !own {
			if button({bx, y + 58, bw, 38}, g.update ? "Update" : "Reinstall", g.update ? .Primary : .Secondary, IC_REFRESH, install.active || missing != "") do start_install(g)
			bx += bw + 10
		}
		if button({bx, y + 58, bw, 38}, "Remove…", .Secondary, IC_DELETE, install.active) {
			delete(remove_mod_key)
			remove_mod_key = strings.clone(entry_key(e))
			modal = .Remove_Mod
		}
		web(g, {x + w - 38, y + 58, 38, 38}, "")
	case missing != "" && g.kind == "hack":
		if button({x, y, w, 48}, "Choose the ROM…", .Primary, IC_FILE, install.active) do install_with_rom(g)
		if hovered({x, y, w, 48}) do tooltip(fmt.tprintf("%s wasn't found: show the Burner where it is", missing))
		web(g, {x, y + 58, w, 38}, "Web page")
	case:
		if button({x, y, w, 48}, "Install", .Primary, IC_DOWNLOAD, install.active || missing != "") do start_install(g)
		switch {
		case install.active: draw_wrapped(fmt.tprintf("%s is installing. One at a time.", install.title), x, y + 62, w, 13, COL_FAINT, 2)
		case missing != "": draw_wrapped(fmt.tprintf("Install %s first.", missing), x, y + 58, w - 48, 13, COL_WARN, 2)
		case g.kind == "port": draw_wrapped("Installs as a game of its own.", x, y + 68, w - 48, 13, COL_FAINT, 1)
		case: draw_wrapped("Goes into a copy: your game isn't changed.", x, y + 68, w - 48, 13, COL_FAINT, 1)
		}
		if !install.active do web(g, {x + w - 38, y + 58, 38, 38}, "")
	}
}

install_with_rom :: proc(g: ^Game) {
	if f, ok := pick_file(ROM_FILTER); ok {
		n := game_clone(g)
		defer game_free(n)
		delete(n.path)
		n.path = strings.clone(f)
		start_install(n)
	}
}

// ======== removing ========

remove_mod_key: string

draw_remove_mod_modal :: proc() {
	g: ^Game
	for s in sources do if s.mods do for o in s.games do if entry_key(Entry{game = o}) == remove_mod_key do g = o
	if g == nil || !game_installed(g) || install.active {
		modal = .None
		return
	}
	dir := g.path != "" ? g.path : parent_dir(g.roms[0])
	r := modal_panel(520, 236, fmt.tprintf("Remove %s?", g.title), IC_DELETE)
	x, w := r.x + 28, r.width - 56
	draw_wrapped(fmt.tprintf("Deletes %s with everything in it, saves kept there included, and its burn setup. %s", dir, g.kind == "port" ? "The games it uses stay." : "The original game stays."), x, r.y + 66, w, 14, COL_MUTED, 5)
	by := r.y + r.height - 66
	if button({r.x + r.width - 28 - 130, by, 130, 42}, "Remove", .Danger, IC_DELETE) {
		modal = .None
		start_install(g, .Remove)
		return
	}
	if button({r.x + r.width - 28 - 130 - 10 - 110, by, 110, 42}, "Cancel", .Ghost) || rl.IsKeyPressed(.ESCAPE) do modal = .None
}

// ======== a question of the running install ========

ask_scroll: Scroll

draw_ask_modal :: proc() {
	ROW :: 58
	PW :: 580
	lines := wrap_text(ask.text, 15, PW - 56, 12)
	th := f32(len(lines)) * 22
	list_h := f32(len(ask.options)) * ROW
	view := min(list_h, max(H - 260 - th, 2 * ROW))
	r := modal_panel(PW, 66 + th + 18 + view + 20, install.title, IC_PUZZLE)
	y := r.y + 66
	for l in lines {
		draw_text(l, r.x + 28, y, 15, COL_TEXT)
		y += 22
	}
	y += 18
	// a little higher than the first row, for its border
	rows := rl.Rectangle{r.x + 24, y - 3, r.width - 40, view + 3}
	off := scroll_begin(&ask_scroll, rows)
	pick := -1
	for o, i in ask.options {
		name, _, about := strings.partition(o, "\t")
		b := rl.Rectangle{r.x + 28, rows.y + 3 + f32(i) * ROW - off, r.width - 56, ROW - 10}
		over := hovered(b)
		if over do cursor = .POINTING_HAND
		rounded(b, 10, over ? COL_CARD_HI : COL_INPUT)
		rounded_line(b, 10, 1, over || i == 0 ? COL_ACCENT : COL_BORDER)
		draw_text_fit(name, b.x + 16, b.y + (about != "" ? 6 : 14), 15, COL_TEXT, b.width - 32, true)
		if about != "" do draw_text_fit(about, b.x + 16, b.y + 27, 12, COL_MUTED, b.width - 32)
		if clicked(b) do pick = i + 1
	}
	scroll_end(&ask_scroll, rows, list_h + 3)
	if rl.IsKeyPressed(.ESCAPE) do pick = 0
	if pick >= 0 {
		ask_scroll = {}
		ask_answer(pick)
	}
}

// ======== a ROM hack from your own patch ========

hack: struct {
	patch, rom, name: Field,
	platform:         int, // PLATFORM_IDS index, ANY
	auto_name:        string,
}

hack_open :: proc(patch: string) {
	field_set(&hack.patch, patch)
	field_set(&hack.rom, "")
	field_set(&hack.name, "")
	hack.platform = ANY
	modal = .Make_Hack
	if patch != "" do hack_name_from(patch)
}

// The patch's name until something else is typed.
hack_name_from :: proc(patch: string) {
	if n := field_str(&hack.name); n != "" && n != hack.auto_name do return
	delete(hack.auto_name)
	hack.auto_name = strings.clone(filepath.stem(filepath.base(patch)))
	field_set(&hack.name, hack.auto_name)
}

mods_drop :: proc(paths: []string) {
	for p in paths do switch ext_lower(p) {
	case ".ips", ".bps", ".ups":
		hack_open(p)
		return
	}
	set_status("Drop a patch here (.ips, .bps or .ups) to make a ROM hack from it.", COL_WARN)
}

// Consoles whose games are one ROM file a patch fits.
PATCH_CONSOLES := []string{"nes", "snes", "n64", "gb", "gbc", "gba", "nds", "md", "sms", "gg", "pce", "a2600", "ps1", "ps2", "psp", "gc", "wii"}

rom_console :: proc(path: string) -> int {
	id := ""
	switch ext_lower(path) {
	case ".nes", ".fds", ".unf": id = "nes"
	case ".sfc", ".smc": id = "snes"
	case ".n64", ".z64", ".v64": id = "n64"
	case ".gb": id = "gb"
	case ".gbc": id = "gbc"
	case ".gba": id = "gba"
	case ".nds": id = "nds"
	case ".md", ".gen", ".smd", ".32x": id = "md"
	case ".sms": id = "sms"
	case ".gg": id = "gg"
	case ".pce", ".sgx": id = "pce"
	case ".a26": id = "a2600"
	case ".gcm": id = "gc"
	}
	if id == "" { // a game the Burner knows
		for s in sources do for g in s.games do for r in g.roms do if strings.equal_fold(r, path) do id = g.platform
	}
	return id == "" ? ANY : platform_index(id)
}

draw_make_hack_modal :: proc() {
	r := modal_panel(620, 432, "Patch a ROM", IC_PATCH)
	x, w := r.x + 28, r.width - 56
	y := r.y + 62
	y += draw_wrapped("Makes a patched copy as a game of its own. Your ROM isn't changed.", x, y, w, 14, COL_MUTED, 2) + 16
	row :: proc(x: f32, y: ^f32, w: f32, label: string) -> rl.Rectangle {
		draw_text(label, x, y^ + 11, 14, COL_TEXT, true)
		f := rl.Rectangle{x + 110, y^, w - 110, 40}
		y^ += 52
		return f
	}
	if path_input(&hack.patch, row(x, &y, w, "Patch"), "An .ips, .bps or .ups file", IC_FILE) {
		if f, ok := pick_file("ROM patches|*.ips;*.bps;*.ups|"); ok {
			field_set(&hack.patch, f)
			hack_name_from(f)
		}
	}
	if path_input(&hack.rom, row(x, &y, w, "Original"), "The game's ROM", IC_FILE) {
		if f, ok := pick_file(ROM_FILTER); ok do field_set(&hack.rom, f)
	}
	rom := field_str(&hack.rom)
	known := rom != "" ? rom_console(rom) : ANY
	names := make([dynamic]string, context.temp_allocator)
	at := -1
	for id, i in PATCH_CONSOLES {
		p := platform_index(id)
		append(&names, PLATFORM_NAMES[p])
		if (hack.platform != ANY ? hack.platform : known) == p do at = i
	}
	cr := row(x, &y, w, "Console")
	if dropdown({cr.x, cr.y, 260, 40}, names[:], &at) do hack.platform = platform_index(PATCH_CONSOLES[at])
	text_input(&hack.name, row(x, &y, w, "Name"), "What to call it")

	name := strings.trim_space(field_str(&hack.name))
	patch := field_str(&hack.patch)
	problem := ""
	switch {
	case patch == "": problem = "Pick the patch."
	case !os.exists(patch) || os.is_dir(patch): problem = "The patch isn't there."
	case rom == "": problem = "Pick the game's ROM."
	case !os.exists(rom) || os.is_dir(rom): problem = "The ROM isn't there."
	case at < 0: problem = "Pick its console."
	case sanitize_name(name) == "": problem = "Give it a name."
	case install.active: problem = fmt.tprintf("%s is installing. One at a time.", install.title)
	}
	if problem == "" do for s in sources do if s.mods do for g in s.games do if strings.equal_fold(g.id, fmt.tprintf("own/%s", name)) do problem = "There's one with that name already."
	by := r.y + r.height - 66
	draw_text_fit(problem, x, by + 12, 13, COL_WARN, w - 280)
	if button({r.x + r.width - 28 - 140, by, 140, 42}, "Make it", .Primary, IC_PATCH, problem != "") {
		src := mods_source()
		g := new(Game)
		defer game_free(g)
		g.source = strings.clone(src.id)
		g.id, g.title = fmt.aprintf("own/%s", name), strings.clone(name)
		g.kind, g.platform, g.path = strings.clone("hack"), strings.clone(PATCH_CONSOLES[at]), strings.clone(rom)
		append(&g.patches, strings.clone(patch))
		// the original's cover, when it's a game the Burner knows
		find: for s in sources do for o in s.games do for p in o.roms do if strings.equal_fold(p, rom) && o.cover != "" {
			g.cover = strings.clone(o.cover)
			break find
		}
		modal = .None
		mods_clear_filters()
		start_install(g)
		return
	}
	if button({r.x + r.width - 28 - 140 - 10 - 100, by, 100, 42}, "Cancel", .Ghost) || rl.IsKeyPressed(.ESCAPE) do modal = .None
}
