package burner

import "core:fmt"
import "core:strings"
import rl "vendor:raylib"

// Browse tab: the stores (Steam, GOG) and the consoles your ROM sources have games for on the
// left with the filters under them, their games on the right. Games that aren't on this PC can be
// installed from here.

browse_store: string    // a store source's id, or "" when a console is picked
browse_platform: string // the console
browse_search: Field
browse_filter: Browse_Filter
browse_scroll: Scroll
browse_nav_scroll: Scroll
browse_panel_scroll: Scroll
browse_sel: Selection

Browse_Show :: enum {
	All,
	Missing,
	Here,
}
Browse_Filter :: struct {
	show: Browse_Show,
	pad:  Pad_Filter,
}
browse_counts: struct {
	show: [Browse_Show]int,
	pad:  [Pad_Filter]int,
}

catalog_gen: int // bumped when a source's games / results / details change
browse_last_query: string

// The visible list is rebuilt only when something it depends on changes.
Browse_Sig :: struct {
	gen, marks, sizes, drives: int,
	filter:                 Browse_Filter,
	sort:                   Sort,
	enabled:                u64,
	store, platform, query: string,
}
browse_sig: Browse_Sig
browse_list: [dynamic]Entry
browse_total: int

Console_Count :: struct {
	platform: int,
	games:    int,
}

browse_consoles :: proc() -> []Console_Count {
	counts: [len(PLATFORM_IDS)]int
	for s in sources {
		if !s.enabled || s.store || s.mods do continue
		for g in s.games do if g.platform != "" do counts[platform_index(g.platform)] += 1
	}
	out := make([dynamic]Console_Count, context.temp_allocator)
	for n, i in counts do if i >= FIRST_CONSOLE && n > 0 do append(&out, Console_Count{i, n})
	return out[:]
}

browse_go :: proc(store, platform: string) {
	// both may alias the current values
	s, p := strings.clone(store), strings.clone(platform)
	delete(browse_store); delete(browse_platform)
	browse_store, browse_platform = s, p
	browse_scroll = {}
	selection_clear(&browse_sel)
}

browse_games :: proc() -> []Entry {
	q := strings.to_lower(field_str(&browse_search), context.temp_allocator)
	sig := Browse_Sig{catalog_gen, marks_gen, sizes_gen, drives_gen, browse_filter, prefs.sort, enabled_mask(), browse_store, browse_platform, q}
	if sig == browse_sig do return browse_list[:]
	delete(browse_sig.store); delete(browse_sig.platform); delete(browse_sig.query)
	browse_sig = sig
	browse_sig.store, browse_sig.platform, browse_sig.query = strings.clone(sig.store), strings.clone(sig.platform), strings.clone(q)
	clear(&browse_list)
	browse_total = 0
	browse_counts = {}
	take :: proc(g: ^Game, q: string, hit: bool) {
		browse_total += 1
		e := Entry{game = g, platform = g.platform}
		if !hit && !entry_matches(e, q) do return
		entry_fill(&e)
		f := browse_filter
		show: Browse_Show = game_installed(g) ? .Here : .Missing
		in_show, in_pad := f.show == .All || f.show == show, pad_passes(f.pad, e.pad)
		if in_pad do browse_counts.show[show] += 1
		if in_show do browse_counts.pad[pad_class(e.pad)] += 1
		if in_show && in_pad do append(&browse_list, e)
	}
	for s in sources {
		if !s.enabled do continue
		if browse_store != "" {
			if s.id != browse_store do continue
		} else if s.store || s.mods {
			continue
		}
		for g in s.games do if browse_store != "" || g.platform == browse_platform do take(g, q, false)
		if q == "" || q != browse_last_query do continue
		outer: for g in s.results {
			if browse_store == "" && g.platform != browse_platform do continue
			for o in s.games do if o.id == g.id do continue outer
			take(g, q, true)
		}
	}
	sort_entries(browse_list[:], prefs.sort)
	return browse_list[:]
}

// Enter in the search box: sources that can also look things up online do.
browse_run_search :: proc() {
	q := field_str(&browse_search)
	delete(browse_last_query)
	browse_last_query = strings.to_lower(q)
	if q == "" do return
	for s in sources do if s.enabled && s.has_search && (browse_store == "" || s.id == browse_store) do start_task(s, .Search, query = q)
}

draw_browse_tab :: proc(r: rl.Rectangle) {
	consoles := browse_consoles()
	// nothing (or something gone) picked: the first store, else the first console
	valid := false
	if s := source_by_id(browse_store); browse_store != "" do valid = s != nil && s.enabled
	else do for c in consoles do if PLATFORM_IDS[c.platform] == browse_platform do valid = true
	if !valid {
		store := ""
		for id in ([]string{"steam", "gog"}) do if s := source_by_id(id); store == "" && s != nil && s.enabled do store = id
		for s in sources do if store == "" && s.enabled && s.store do store = s.id
		browse_go(store, store == "" && len(consoles) > 0 ? PLATFORM_IDS[consoles[0].platform] : "")
	}

	games := browse_games()
	if draw_browse_nav({r.x, r.y, SIDE_W, r.height}, consoles) do games = browse_games()
	right := rl.Rectangle{r.x + SIDE_W, r.y, r.width - SIDE_W, r.height}
	if browse_store == "" && browse_platform == "" {
		grid_message(right, "Nothing to browse", "Turn a source on in Settings.")
		return
	}
	src := browse_store != "" ? source_by_id(browse_store) : nil

	sel: Entry
	for e in games do if entry_is(e, &browse_sel) do sel = e
	gw := right.width - (sel.game != nil ? PANEL_W : 0)

	// toolbar
	x, y := right.x + 24, right.y + 18
	end := right.x + gw - 24
	if icon_button({end - 36, y + 2, 36, 36}, IC_REFRESH, COL_MUTED, "Read this library again (F5)") do browse_refresh()
	end -= 44
	SORT_W :: 150
	sort_dropdown({end - SORT_W, y, SORT_W, 40})
	end -= SORT_W + 12
	if search_box(&browse_search, {x, y, clamp(end - x, 120, 340), 40}, fmt.tprintf("Find in %s", src != nil ? src.name : platform_name(browse_platform))) do browse_run_search()
	top := right.y + 74

	// not set up yet: say what connecting brings
	if src != nil && src.connect_prop != "" {
		if p := source_prop(src, src.connect_prop); p != nil && prop_value(p) == "" {
			bar := rl.Rectangle{right.x + 24, top, gw - 48, 52}
			rounded(bar, 10, alpha(COL_ACCENT, 22))
			rounded_line(bar, 10, 1, alpha(COL_ACCENT, 70))
			bw := button_w(src.connect_label, 0, 34)
			lines := wrap_text(src.connect_text, 14, bar.width - bw - 44, 2)
			for l, i in lines do draw_text(l, bar.x + 16, bar.y + (len(lines) == 1 ? 17 : 8) + f32(i) * 18, 14, COL_TEXT)
			if button({bar.x + bar.width - bw - 9, bar.y + 9, bw, 34}, src.connect_label, .Primary) do open_source_settings(src)
			top += 66
		}
	}

	grid := rl.Rectangle{right.x, top, gw, right.y + right.height - top}
	if len(games) == 0 {
		busy := false
		for s in sources do if source_busy(s) && (src == nil || s == src) do busy = true
		switch {
		case busy: grid_message(grid, "Loading games…", "")
		case browse_total > 0:
			grid_message(grid, "Nothing matches", "No game here fits the search and filters.")
			bw := button_w("Clear the filters", IC_CLOSE, 40)
			if button({grid.x + (grid.width - bw) / 2, grid.y + grid.height / 2 + 30, bw, 40}, "Clear the filters", .Secondary, IC_CLOSE) {
				browse_filter = {}
				field_set(&browse_search, "")
			}
		case src != nil && src.error != "": grid_message(grid, "Couldn't load this library", script_error(src.error))
		case: grid_message(grid, "No games here yet", "")
		}
	} else if hit := entry_grid(grid, games, &browse_sel, &browse_scroll, true); hit.act != .None {
		e := games[hit.i]
		if hit.act == .Open && game_installed(e.game) {
			selection_set(&browse_sel, e)
			burn_open(setup_for(e.game))
		} else if hit.act == .Select && !hit.moved && sel.game == e.game {
			selection_clear(&browse_sel)
		} else {
			selection_set(&browse_sel, e)
		}
		browse_panel_scroll = {}
		return
	}
	if sel.game != nil do draw_browse_panel({right.x + right.width - PANEL_W, right.y, PANEL_W, right.height}, sel)
}

browse_refresh :: proc() {
	src := browse_store != "" ? source_by_id(browse_store) : nil
	for s in sources do if s.enabled && s.has_list && !s.mods && (src == nil ? !s.store : s == src) do start_task(s, .List)
}

// The places on top, the filters always in view under them. True when something else was picked:
// the list has to be made again before it's drawn.
draw_browse_nav :: proc(r: rl.Rectangle, consoles: []Console_Count) -> bool {
	FILTERS_H :: 258
	changed := false
	s := side_begin(r, &browse_nav_scroll, FILTERS_H)
	side_head(&s, "STORES")
	for src in sources {
		if !src.store || !src.enabled do continue
		if side_row(&s, src.name, len(src.games), browse_store == src.id, PLATFORM_COLORS[platform_index(src.id)] if src.id == "steam" else src.color, source_busy(src)) {
			browse_go(src.id, "")
			changed = true
		}
	}
	if len(consoles) > 0 do side_head(&s, "CONSOLES")
	for c in consoles {
		id := PLATFORM_IDS[c.platform]
		if side_row(&s, PLATFORM_NAMES[c.platform], c.games, browse_store == "" && browse_platform == id, PLATFORM_COLORS[c.platform]) {
			browse_go("", id)
			changed = true
		}
	}
	side_end(&s)

	f := Side {
		r    = r,
		rows = {r.x + 10, r.y + r.height - FILTERS_H, r.width - 16, FILTERS_H},
	}
	rl.DrawRectangleRec({r.x, f.rows.y, r.width - 1, 1}, COL_BORDER)
	f.y = f.rows.y + 12
	draw_text("SHOW", f.rows.x + 12, f.y, 11, COL_FAINT, true)
	f.y += 20
	for row in ([]struct {
			v:     Browse_Show,
			label: string,
			ic:    rune,
		}{{.Here, "Installed", IC_CHECK}, {.Missing, "Not installed", IC_DOWNLOAD}}) {
		if side_row(&f, row.label, browse_counts.show[row.v], browse_filter.show == row.v, row.ic) {
			browse_filter.show = browse_filter.show == row.v ? .All : row.v
			changed = true
		}
	}
	if side_pads(&f, &browse_filter.pad, browse_counts.pad) do changed = true
	if changed do browse_scroll = {}
	return changed
}

draw_browse_panel :: proc(r: rl.Rectangle, e: Entry) {
	FOOT :: 126
	g := e.game
	if !entry_panel(r, e, &browse_panel_scroll, FOOT) {
		selection_clear(&browse_sel)
		return
	}
	x, w := r.x + 24, r.width - 48
	y := r.y + r.height - FOOT + 14
	s := source_by_id(g.source)
	switch {
	case installing(g):
		text, frac := install_progress()
		draw_text_fit(text, x, y, 14, COL_TEXT, w)
		progress_bar({x, y + 26, w, 8}, frac)
		stopping := install.cancel
		if button({x, y + 58, w, 38}, stopping ? "Stopping…" : "Cancel", .Secondary, IC_CLOSE, stopping || !install.cancellable) do install.cancel = true
	case game_installed(g):
		if button({x, y, w, 48}, "Burn…", .Burn, IC_BURN) do burn_open(setup_for(g))
		if button({x, y + 58, w, 38}, "Show in Installed", .Secondary, IC_DRIVE) {
			selection_set(&inst_sel, e)
			inst_clear_filters()
			editing = false
			tab = .Installed
		}
	case s != nil && s.has_install:
		if button({x, y, w, 48}, "Install", .Primary, IC_DOWNLOAD, install.active) do start_install(g)
		line := install.active ? fmt.tprintf("%s is installing. One at a time.", install.title) : "Install it, then burn it from here."
		draw_wrapped(line, x, y + 62, w, 13, COL_FAINT, 2)
	case:
		draw_wrapped("This source only lists games; it can't install them.", x, y + 8, w, 14, COL_MUTED, 2)
	}
}
