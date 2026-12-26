package burner

import "core:fmt"
import "core:strings"
import rl "vendor:raylib"

// Installed tab: every game on this PC that can be burned. The sources find them (Steam, GOG,
// Saber's library, ROM folders...); a game burned or customized once also has a saved setup, shown
// as the same card. Setups made by hand or by a drop stand on their own.
// Filters are the list on the left; ticked games (picks) are burned together.

Inst_View :: enum {
	All,
	Ready,
	Problem,
	Burned,     // on a drive that's plugged in
	Not_Burned,
	Hidden,
}

ANY :: -1

Inst_Filter :: struct {
	view:     Inst_View,
	pad:      Pad_Filter,
	source:   int, // index in `sources`, len(sources) = added by hand
	platform: int, // PLATFORM_IDS index, len(PLATFORM_IDS) = not known
}
NO_FILTER :: Inst_Filter{.All, .Any, ANY, ANY}

inst_search: Field
inst_filter := NO_FILTER
inst_scroll: Scroll
inst_side_scroll: Scroll
inst_panel_scroll: Scroll
inst_sel: Selection
inst_menu_key: string // the card its right-click menu is about
installed_total: int  // ready to burn, all groups

inst_all: [dynamic]Entry   // every entry
inst_shown: [dynamic]Entry // after the filters, sorted
inst_texts: [dynamic]string // the entries' problems
inst_counts: struct {
	view:     [Inst_View]int,
	pad:      [Pad_Filter]int,
	source:   [dynamic]int,
	platform: [len(PLATFORM_IDS) + 1]int,
}

picks: map[string]bool // entry_key of the ticked games

Inst_Sig :: struct {
	catalog, configs, marks, sizes, drives: int,
	filter:                                 Inst_Filter,
	sort:                                   Sort,
	enabled:                                u64,
	query:                                  string,
}
inst_sig: Inst_Sig
inst_ready: bool

// What a setup burns as: its selected config decides.
my_platform :: proc(m: ^My_Game) -> string {
	c := my_config(m)
	switch c.kind {
	case .Steam: return "steam"
	case .Roms: return c.platform < FIRST_CONSOLE ? "" : PLATFORM_IDS[c.platform]
	case .Folder:
	}
	return "pc"
}

enabled_mask :: proc() -> (mask: u64) {
	for s, i in sources do if s.enabled do mask |= 1 << u64(i & 63)
	return
}

entry_platform_index :: proc(e: Entry) -> int {
	return e.platform == "" ? len(PLATFORM_IDS) : platform_index(e.platform)
}

entry_source_index :: proc(e: Entry) -> int {
	id := entry_source_id(e)
	for s, i in sources do if s.id == id do return i
	return len(sources)
}

view_passes :: proc(v: Inst_View, e: Entry) -> bool {
	if e.hidden != (v == .Hidden) do return false
	switch v {
	case .All, .Hidden: return true
	case .Ready: return e.problem == ""
	case .Problem: return e.problem != ""
	case .Burned: return e.letters != 0
	case .Not_Burned: return e.letters == 0 && e.problem == ""
	}
	return true
}

// Rebuilt when the sources, the setups, the drives or the filters change. Runs before anything is
// drawn: a source refresh frees the games the old lists point at.
installed_refresh :: proc() {
	sig := Inst_Sig{catalog_gen, configs_gen, marks_gen, sizes_gen, drives_gen, inst_filter, prefs.sort, enabled_mask(), strings.to_lower(field_str(&inst_search), context.temp_allocator)}
	if inst_ready && sig == inst_sig do return
	delete(inst_sig.query)
	inst_sig = sig
	inst_sig.query = strings.clone(sig.query)
	inst_ready = true

	clear(&inst_all)
	for t in inst_texts do delete(t)
	clear(&inst_texts)
	used: map[^My_Game]bool
	used.allocator = context.temp_allocator
	modded := mods_paths()
	for s in sources {
		if !s.enabled do continue
		for g in s.games {
			if !game_installed(g) do continue
			if !s.mods && is_mods_path(modded, g) && game_is_mine(g) == nil do continue // listed as the mod it is
			e := Entry{game = g, platform = g.platform}
			if len(g.roms) > 0 && platform_index(g.platform) < FIRST_CONSOLE do e.platform, e.problem = "", NO_CONSOLE
			else if g.platform == "" do e.platform = "pc"
			if m := game_is_mine(g); m != nil {
				used[m] = true
				e.my = m
				e.platform = my_platform(m)
				if !m.adding do refresh_from_game(m, g)
				e.problem = burn_problem(m, my_config(m))
			}
			append(&inst_all, e)
		}
	}
	for m in my_games {
		if used[m] do continue
		append(&inst_all, Entry{my = m, platform = my_platform(m), problem = burn_problem(m, my_config(m))})
	}

	// each group's counts leave out its own filter: they say what picking a row would show
	inst_counts.view, inst_counts.pad, inst_counts.platform = {}, {}, {}
	resize(&inst_counts.source, len(sources) + 1)
	for &n in inst_counts.source do n = 0
	installed_total = 0
	clear(&inst_shown)
	f := inst_filter
	for &e in inst_all {
		if e.problem != "" { // often made for this frame only
			e.problem = strings.clone(e.problem)
			append(&inst_texts, e.problem)
		}
		entry_fill(&e)
		if e.problem == "" && !e.hidden do installed_total += 1
		if !entry_matches(e, sig.query) do continue
		si, pi := entry_source_index(e), entry_platform_index(e)
		in_view, in_pad := view_passes(f.view, e), pad_passes(f.pad, e.pad)
		in_source, in_platform := f.source == ANY || f.source == si, f.platform == ANY || f.platform == pi
		if in_pad && in_source && in_platform do for v in Inst_View do if view_passes(v, e) do inst_counts.view[v] += 1
		if in_view && in_source && in_platform do inst_counts.pad[pad_class(e.pad)] += 1
		if in_view && in_pad && in_platform do inst_counts.source[si] += 1
		if in_view && in_pad && in_source do inst_counts.platform[pi] += 1
		if in_view && in_pad && in_source && in_platform do append(&inst_shown, e)
	}
	sort_entries(inst_shown[:], prefs.sort)

	// ticked games that are gone
	stale := make([dynamic]string, context.temp_allocator)
	next: for k in picks {
		for e in inst_all do if e.problem == "" && !e.hidden && entry_key(e) == k do continue next
		append(&stale, k)
	}
	for k in stale do pick_toggle(k)
}

pick_toggle :: proc(key: string) {
	if key in picks {
		k, _ := delete_key(&picks, key)
		delete(k)
	} else {
		picks[strings.clone(key)] = true
	}
}

picks_clear :: proc() {
	for k in picks do delete(k)
	clear(&picks)
}

inst_entry :: proc(key: string) -> Entry {
	if key != "" do for e in inst_all do if entry_key(e) == key do return e
	return {}
}

draw_installed_tab :: proc(r: rl.Rectangle) {
	if editing && my_cur != nil && my_index(my_cur) >= 0 {
		draw_editor(r, my_cur)
		return
	}
	editing = false
	draw_installed_side({r.x, r.y, SIDE_W, r.height})

	sel := inst_entry(inst_sel.key)
	has_sel := entry_ok(sel)
	gx := r.x + SIDE_W
	gw := r.width - SIDE_W - (has_sel ? PANEL_W : 0)

	// toolbar
	x, y := gx + 24, r.y + 18
	right := gx + gw - 24
	narrow := gw < 620
	add_w: f32 = narrow ? 40 : 126
	if button({right - add_w, y, add_w, 40}, narrow ? "" : "Add game", .Secondary, IC_ADD) {
		open_editor(my_game_new("New game"))
		save_my_game(my_cur)
		focused = &my_cur.title
		focused.caret = focused.n
		click_hit_input = true
		return
	}
	right -= add_w + 8
	if icon_button({right - 36, y + 2, 36, 36}, IC_REFRESH, COL_MUTED, "Look for games again (F5)") do refresh_lists()
	right -= 44
	SORT_W :: 150
	sort_dropdown({right - SORT_W, y, SORT_W, 40})
	right -= SORT_W + 12
	search_box(&inst_search, {x, y, clamp(right - x, 120, 340), 40}, "Find a game or genre")

	bar_h: f32 = len(picks) > 0 ? 68 : 0
	grid := rl.Rectangle{gx, r.y + 74, gw, r.height - 74 - bar_h}
	hit: Grid_Hit
	if len(inst_shown) == 0 {
		busy := false
		for s in sources do if source_busy(s) do busy = true
		switch {
		case inst_filter != NO_FILTER || inst_search.n > 0:
			grid_message(grid, "Nothing matches", "No game fits these filters.")
			bw := button_w("Clear the filters", IC_CLOSE, 40)
			if button({grid.x + (grid.width - bw) / 2, grid.y + grid.height / 2 + 30, bw, 40}, "Clear the filters", .Secondary, IC_CLOSE) do inst_clear_filters()
		case busy: grid_message(grid, "Looking for your games…", "")
		case: grid_message(grid, "No games found on this PC", "Install one from Browse, set up a source in Settings, or drop a game folder or ROM here.")
		}
	} else {
		hit = entry_grid(grid, inst_shown[:], &inst_sel, &inst_scroll, picks = &picks)
	}
	if bar_h > 0 do draw_picks_bar({gx, r.y + r.height - bar_h, gw, bar_h})
	draw_installed_menu()

	if hit.act != .None {
		e := inst_shown[hit.i]
		switch hit.act {
		case .None:
		case .Select:
			if has_sel && !hit.moved && entry_is(e, &inst_sel) do selection_clear(&inst_sel)
			else do selection_set(&inst_sel, e)
			inst_panel_scroll = {}
		case .Pick: pick_toggle(entry_key(e))
		case .Open:
			selection_set(&inst_sel, e)
			if e.problem == "" do burn_open(entry_setup(e))
			else do open_editor(entry_setup(e))
		case .Menu:
			delete(inst_menu_key)
			inst_menu_key = strings.clone(entry_key(e))
			menu_open(INST_MENU)
		}
		return // sel is stale now
	}
	if !has_sel do return

	FOOT :: 126
	panel := rl.Rectangle{r.x + r.width - PANEL_W, r.y, PANEL_W, r.height}
	if !entry_panel(panel, sel, &inst_panel_scroll, FOOT) {
		selection_clear(&inst_sel)
		return
	}
	by := panel.y + panel.height - FOOT + 14
	if button({panel.x + 24, by, PANEL_W - 48, 48}, sel.letters != 0 ? "Burn again…" : "Burn…", .Burn, IC_BURN, sel.problem != "") do burn_open(entry_setup(sel))
	if button({panel.x + 24, by + 58, PANEL_W - 48, 38}, sel.problem != "" ? "Fix it" : "Customize", .Secondary, IC_EDIT) do open_editor(entry_setup(sel))
}

sort_dropdown :: proc(r: rl.Rectangle) {
	by := int(prefs.sort)
	if dropdown(r, SORT_NAMES, &by) {
		prefs.sort = Sort(by)
		save_prefs()
	}
	if hovered(r) do tooltip("Sort by")
}

inst_clear_filters :: proc() {
	inst_filter = NO_FILTER
	field_set(&inst_search, "")
	inst_scroll = {}
}

draw_installed_side :: proc(r: rl.Rectangle) {
	s := side_begin(r, &inst_side_scroll)
	defer side_end(&s)
	f := &inst_filter
	before := f^
	c := &inst_counts
	view_row :: proc(s: ^Side, v: Inst_View, label: string, ic: rune) {
		if side_row(s, label, inst_counts.view[v], inst_filter.view == v, ic) do inst_filter.view = inst_filter.view == v ? .All : v
	}
	if side_row(&s, "All games", c.view[.All], f^ == NO_FILTER, IC_LIST) do inst_clear_filters()
	view_row(&s, .Ready, "Ready to burn", IC_BURN)
	view_row(&s, .Not_Burned, "Not on a drive", IC_GAME)
	view_row(&s, .Burned, "On a drive", IC_USB)
	if c.view[.Problem] > 0 || f.view == .Problem do view_row(&s, .Problem, "Needs a fix", IC_WARN)
	if c.view[.Hidden] > 0 || f.view == .Hidden do view_row(&s, .Hidden, "Hidden", IC_HIDE)

	side_pads(&s, &f.pad, c.pad)

	side_head(&s, "SOURCE")
	for n, i in c.source {
		has := f.source == i
		for e in inst_all do if entry_source_index(e) == i do has = true
		if !has do continue
		name, col := i < len(sources) ? sources[i].name : "Added by hand", i < len(sources) ? sources[i].color : COL_MUTED
		if side_row(&s, name, n, f.source == i, col, i < len(sources) && source_busy(sources[i])) do f.source = f.source == i ? ANY : i
	}

	platforms := f.platform != ANY
	for n in c.platform do if n > 0 do platforms = true
	if platforms do side_head(&s, "PLATFORM")
	for n, i in c.platform {
		if n == 0 && f.platform != i do continue
		known := i < len(PLATFORM_IDS)
		if side_row(&s, known ? PLATFORM_NAMES[i] : "Not known yet", n, f.platform == i, known ? PLATFORM_COLORS[i] : COL_FAINT) do f.platform = f.platform == i ? ANY : i
	}
	if f^ != before do inst_scroll = {}
}

INST_MENU :: u64(0x5ade0002)

draw_installed_menu :: proc() {
	e := inst_entry(inst_menu_key)
	if !entry_ok(e) do return
	picked := inst_menu_key in picks
	opts := []string{e.problem == "" ? "Burn…" : "Fix it", "Customize", "Open its folder", picked ? "Don't pick it" : "Pick it for burning", e.hidden ? "Stop hiding it" : "Hide it"}
	switch context_menu(INST_MENU, opts) {
	case 0:
		if e.problem == "" do burn_open(entry_setup(e))
		else do open_editor(entry_setup(e))
	case 1: open_editor(entry_setup(e))
	case 2: entry_open_folder(e)
	case 3: if e.problem == "" do pick_toggle(inst_menu_key)
	case 4:
		m := marks[inst_menu_key]
		m.hidden = !m.hidden
		mark_set(inst_menu_key, m)
		if m.hidden do set_status(fmt.tprintf("%s is hidden. Find it again under Hidden on the left.", entry_title(e)))
	}
}

// Ticked games: how much they are, and burning them all.
draw_picks_bar :: proc(r: rl.Rectangle) {
	rl.DrawRectangleRec(r, COL_SIDEBAR)
	rl.DrawRectangleRec({r.x, r.y, r.width, 1}, COL_BORDER)
	bytes: i64
	measuring := false
	for e in inst_all do if entry_key(e) in picks {
		if e.bytes == MEASURING do measuring = true
		else do bytes += e.bytes
	}
	n := len(picks)
	draw_text(count_of(n, "game"), r.x + 24, r.y + 14, 16, COL_TEXT, true)
	draw_text(fmt.tprintf("%s%s", fmt_size(u64(bytes)), measuring ? " so far" : ""), r.x + 24, r.y + 37, 12, COL_MUTED)
	label := n == 1 ? "Burn it…" : fmt.tprintf("Burn all %d…", n)
	bw := button_w(label, IC_BURN, 44) + 10
	x := r.x + r.width - 24 - bw
	if button({x, r.y + 12, bw, 44}, label, .Burn, IC_BURN) do burn_open_picks()
	x -= 84
	if button({x, r.y + 14, 76, 40}, "Clear", .Ghost) || (focused == nil && interactive() && rl.IsKeyPressed(.ESCAPE)) do picks_clear()
	x -= 140
	if x > r.x + 130 && button({x, r.y + 14, 132, 40}, "Pick all shown", .Ghost) do pick_all_shown()
}

pick_all_shown :: proc() {
	for e in inst_shown do if e.problem == "" && entry_key(e) not_in picks do pick_toggle(entry_key(e))
}

// Every source that keeps a list reads it again.
refresh_lists :: proc() {
	for s in sources do if s.enabled && s.has_list && !s.mods do start_task(s, .List)
	refresh_drives()
}

// The entry's saved setup, made now if it has none.
entry_setup :: proc(e: Entry) -> ^My_Game {
	if e.my != nil && e.game == nil do return e.my
	return setup_for(e.game)
}

setup_for :: proc(g: ^Game) -> ^My_Game {
	if m := game_is_mine(g); m != nil {
		// saved before the game had a cover: take it now
		if my_cover(m) == "" && g.cover != "" && !m.adding && !m.art_asked {
			m.art_asked = true
			if s := source_by_id(g.source); s != nil && start_task(s, .Add, game = g, dir = m.dir) do m.adding = true
		}
		return m
	}
	m := my_game_from_game(g, "", "", "")
	if s := source_by_id(g.source); s != nil && start_task(s, .Add, game = g, dir = m.dir) do m.adding = true
	return m
}

// The Add task finished: fill what's still empty from the details + downloaded art.
finish_add :: proc(t: ^Task) {
	m: ^My_Game
	for x in my_games do if x.dir == t.dir do m = x
	if m == nil do return
	m.adding = false
	g := t.game
	if len(m.configs) == 0 do return
	c := m.configs[0]
	fill :: proc(f: ^Field, v: string) {
		if field_str(f) == "" && v != "" do field_set(f, v)
	}
	keep :: proc(dst: ^string, v: string) {
		if dst^ == "" && v != "" {
			delete(dst^)
			dst^ = strings.clone(v)
		}
	}
	for art, i in t.art {
		if art == "" do continue
		image_forget(art)
		f := i == 0 ? &c.cover : (i == 1 ? &c.logo : &c.icon)
		fill(f, cfg_rel(m, art))
	}
	keep(&m.description, g.description)
	keep(&m.year, g.year)
	keep(&m.platform, g.platform)
	fill(&c.tags, g.tags)
	if m.pad == .Unknown do m.pad = g.pad
	if field_str(&c.cover) == "" && field_str(&c.logo) != "" do c.sticker = .Flash
	m.dirty = true
	if t.err != "" do set_status(fmt.tprintf("%s: %s", my_title(m), script_error(t.err)), COL_WARN)
}
