package flasher

import "core:fmt"
import "core:slice"
import "core:strings"
import rl "vendor:raylib"

// Games tab: everything the enabled sources list (plus search results), as a cover grid.
// Picking a game shows its details; "Add to My Configs" marks it as mine.

games_search: Field
games_filter: int // 0 = all sources, i = i-th enabled source
games_scroll: Scroll
games_sel_source, games_sel_id: string
games_detail_scroll: Scroll
games_last_query: string

// filters (second toolbar row)
games_platform: string // platform id, "" = all, "?" = unknown
games_plat_idx: int // dropdown index into plat_opt_ids
games_avail: int // 0 all, 1 on this PC, 2 not on this PC
games_sort: int // Sort_Mode
games_hide_mine: bool
AVAIL_OPTIONS := [?]string{"Any availability", "On this PC", "Not on this PC"}
SORT_OPTIONS := [?]string{"Sort: Title", "Sort: Platform", "Sort: Source", "Sort: Year"}

// The visible list is rebuilt only when something it depends on changes.
catalog_gen: int // bumped when a source's games / results / details change
Visible_Sig :: struct {
	gen, mine, filter, avail, sort: int,
	hide:                           bool,
	enabled:                        u64,
	query, last_query, platform:    string,
}
visible_sig: Visible_Sig
visible_list: [dynamic]^Game
plat_opt_ids: [dynamic]string // "" = all, then the platforms present
plat_opt_labels: [dynamic]string

CARD_W :: 164
CARD_COVER_H :: 218
CARD_H :: CARD_COVER_H + 54
CARD_GAP :: 18
DETAIL_W :: 370

enabled_sources :: proc() -> []^Source {
	out: [dynamic]^Source
	out.allocator = context.temp_allocator
	for s in sources do if s.enabled do append(&out, s)
	return out[:]
}

// The grid's games: search hits first, then the library, filtered and sorted.
visible_games :: proc() -> []^Game {
	en := enabled_sources()
	mask: u64
	for src, i in sources do if src.enabled do mask |= 1 << u64(i & 63)
	sig := Visible_Sig {
		gen        = catalog_gen,
		mine       = len(my_games),
		filter     = games_filter,
		avail      = games_avail,
		sort       = games_sort,
		hide       = games_hide_mine,
		enabled    = mask,
		query      = strings.to_lower(field_str(&games_search), context.temp_allocator),
		last_query = games_last_query,
		platform   = games_platform,
	}
	if sig == visible_sig do return visible_list[:]
	delete(visible_sig.query); delete(visible_sig.last_query); delete(visible_sig.platform)
	visible_sig = sig
	visible_sig.query = strings.clone(sig.query)
	visible_sig.last_query = strings.clone(sig.last_query)
	visible_sig.platform = strings.clone(sig.platform)
	q := sig.query

	// everything the source chip + search text let through
	base: [dynamic]^Game
	base.allocator = context.temp_allocator
	for s, i in en {
		if games_filter != 0 && games_filter != i + 1 do continue
		if q != "" && q == games_last_query {
			outer: for g in s.results {
				for o in s.games do if o.id == g.id do continue outer
				append(&base, g)
			}
		}
		for g in s.games {
			if q != "" && !strings.contains(strings.to_lower(g.title, context.temp_allocator), q) do continue
			append(&base, g)
		}
	}

	// platform options with counts
	counts: map[string]int
	counts.allocator = context.temp_allocator
	for g in base do counts[g.platform == "" ? "?" : g.platform] += 1
	for l in plat_opt_labels do delete(l)
	for id in plat_opt_ids do delete(id)
	clear(&plat_opt_labels); clear(&plat_opt_ids)
	append(&plat_opt_ids, strings.clone(""))
	append(&plat_opt_labels, fmt.aprintf("All platforms  %d", len(base)))
	for id in PLATFORM_IDS {
		if n := counts[id]; n > 0 {
			append(&plat_opt_ids, strings.clone(id))
			append(&plat_opt_labels, fmt.aprintf("%s  %d", platform_name(id), n))
		}
	}
	if n := counts["?"]; n > 0 {
		append(&plat_opt_ids, strings.clone("?"))
		append(&plat_opt_labels, fmt.aprintf("Unknown  %d", n))
	}
	games_plat_idx = 0
	for id, i in plat_opt_ids do if id == games_platform do games_plat_idx = i

	clear(&visible_list)
	for g in base {
		if games_platform != "" {
			p := g.platform == "" ? "?" : g.platform
			if p != games_platform do continue
		}
		if games_avail != 0 {
			on_pc := g.path != "" || len(g.roms) > 0
			if on_pc != (games_avail == 1) do continue
		}
		if games_hide_mine && game_is_mine(g) != nil do continue
		append(&visible_list, g)
	}
	sort_visible(visible_list[:], games_sort)
	return visible_list[:]
}

sort_visible :: proc(gs: []^Game, mode: int) {
	Key :: struct {
		g:     ^Game,
		title: string,
	}
	keys := make([]Key, len(gs), context.temp_allocator)
	for g, i in gs do keys[i] = {g, strings.to_lower(g.title, context.temp_allocator)}
	@(static) sort_mode: int
	sort_mode = mode
	slice.stable_sort_by(keys, proc(a, b: Key) -> bool {
		if a.g.search_hit != b.g.search_hit do return a.g.search_hit
		switch sort_mode {
		case 1:
			pa, pb := platform_index(a.g.platform), platform_index(b.g.platform)
			if pa < 0 do pa = 1 << 20
			if pb < 0 do pb = 1 << 20
			if pa != pb do return pa < pb
		case 2:
			if a.g.source != b.g.source do return a.g.source < b.g.source
		case 3:
			if a.g.year != b.g.year {
				if a.g.year == "" || b.g.year == "" do return a.g.year != ""
				return a.g.year > b.g.year
			}
		}
		return a.title < b.title
	})
	for k, i in keys do gs[i] = k.g
}

selected_game :: proc() -> ^Game {
	if games_sel_id == "" do return nil
	s := source_by_id(games_sel_source)
	if s == nil do return nil
	for g in s.games do if g.id == games_sel_id do return g
	for g in s.results do if g.id == games_sel_id do return g
	return nil
}

select_game :: proc(g: ^Game) {
	delete(games_sel_source)
	delete(games_sel_id)
	games_sel_source = g != nil ? strings.clone(g.source) : ""
	games_sel_id = g != nil ? strings.clone(g.id) : ""
	games_detail_scroll = {}
}

run_search :: proc() {
	q := field_str(&games_search)
	delete(games_last_query)
	games_last_query = strings.to_lower(q)
	if q == "" do return
	n := 0
	for s in enabled_sources() {
		if s.has_search && start_task(s, .Search, query = q) do n += 1
	}
	if n > 0 do set_status(fmt.tprintf("Searching %d source%s for \"%s\"…", n, n == 1 ? "" : "s", q))
}

draw_games_tab :: proc(r: rl.Rectangle) {
	// toolbar
	x := r.x + 28
	y := r.y + 18
	if text_input(&games_search, {x, y, 340, 40}, "      Search (Enter also searches online)") do run_search()
	draw_icon(IC_SEARCH, x + 18, y + 20, 15, COL_MUTED)
	x += 356
	en := enabled_sources()
	names := make([]string, len(en) + 1, context.temp_allocator)
	names[0] = "All"
	for s, i in en do names[i + 1] = s.name
	if games_filter > len(en) do games_filter = 0
	cx := x
	for name, i in names {
		count := 0
		if i == 0 {
			count = catalog_count()
		} else {
			count = len(en[i - 1].games)
		}
		label := fmt.tprintf("%s  %d", name, count)
		if i > 0 && !en[i - 1].has_list do label = name // search-only: nothing listed to count
		w, hit := chip(cx, y + 4, label, games_filter == i)
		if hit {
			games_filter = i
			games_scroll = {}
		}
		cx += w + 8
	}
	any_list := false
	for s in en do if s.has_list do any_list = true
	if any_list && button({r.x + r.width - 150, y, 122, 40}, "Refresh", .Secondary, IC_REFRESH) {
		for s in en do if s.has_list do start_task(s, .List)
	}

	// filters
	y += 52
	fx := r.x + 28
	visible_games() // refreshes the platform options
	if dropdown({fx, y, 210, 36}, plat_opt_labels[:], &games_plat_idx) {
		delete(games_platform)
		games_platform = strings.clone(games_plat_idx < len(plat_opt_ids) ? plat_opt_ids[games_plat_idx] : "")
		games_scroll = {}
	}
	fx += 222
	if dropdown({fx, y, 170, 36}, AVAIL_OPTIONS[:], &games_avail) do games_scroll = {}
	fx += 182
	if dropdown({fx, y, 160, 36}, SORT_OPTIONS[:], &games_sort) do games_scroll = {}
	fx += 180
	if toggle(fx, y + 6, &games_hide_mine, "Hide games in My Configs") do games_scroll = {}
	n := len(visible_games())
	count := fmt.tprintf("%d game%s", n, n == 1 ? "" : "s")
	draw_text(count, r.x + r.width - 28 - text_w(count, 14), y + 10, 14, COL_MUTED)

	// grid + detail
	body := rl.Rectangle{r.x, r.y + 122, r.width, r.height - 122}
	sel := selected_game()
	grid := body
	if sel != nil do grid.width -= DETAIL_W
	draw_game_grid(grid)
	if sel != nil do draw_game_detail({grid.x + grid.width, body.y, DETAIL_W, body.height}, sel)
}

draw_game_grid :: proc(r: rl.Rectangle) {
	games := visible_games()
	if len(games) == 0 {
		msg := "No games yet."
		hint := "Set up a source in the Sources tab (GOG login, RetroArch, ROM folders...), then Refresh."
		busy := false
		for s in sources do if source_busy(s) do busy = true
		if busy {
			msg = "Loading games…"
			hint = "Sources are fetching their libraries."
		} else if games_platform != "" || games_avail != 0 || games_hide_mine {
			msg = "Nothing matches the filters."
			hint = "Change the platform / availability filters above."
		} else if field_str(&games_search) != "" {
			msg = "Nothing matches."
			hint = "Press Enter to search online sources (IGDB…) too."
		}
		draw_text(msg, r.x + (r.width - text_w(msg, 20, true)) / 2, r.y + r.height / 2 - 40, 20, COL_TEXT, true)
		draw_text(hint, r.x + (r.width - text_w(hint, 14)) / 2, r.y + r.height / 2 - 8, 14, COL_MUTED)
		return
	}
	inner := rl.Rectangle{r.x + 28, r.y, r.width - 40, r.height}
	cols := max(1, int((inner.width - 16 + CARD_GAP) / (CARD_W + CARD_GAP)))
	// center the columns
	used := f32(cols) * (CARD_W + CARD_GAP) - CARD_GAP
	inner.x += (inner.width - 16 - used) / 2
	inner.width = used + 16
	rows := (len(games) + cols - 1) / cols
	content := f32(rows) * (CARD_H + CARD_GAP) + 20
	off := scroll_begin(&games_scroll, inner)
	first := max(0, int(off / (CARD_H + CARD_GAP)))
	last := min(rows - 1, int((off + inner.height) / (CARD_H + CARD_GAP)))
	for row in first ..= last {
		for col in 0 ..< cols {
			i := row * cols + col
			if i >= len(games) do break
			cr := rl.Rectangle{inner.x + f32(col) * (CARD_W + CARD_GAP), inner.y + 4 + f32(row) * (CARD_H + CARD_GAP) - off, CARD_W, CARD_H}
			game_card(cr, games[i])
		}
	}
	scroll_end(&games_scroll, inner, content)
}

game_card :: proc(r: rl.Rectangle, g: ^Game) {
	is_sel := g.source == games_sel_source && g.id == games_sel_id
	h := hovered(r)
	if h do cursor = .POINTING_HAND
	a := anim(rect_id(r, 21) ~ str_id(g.id), h || is_sel)
	cover := rl.Rectangle{r.x, r.y - a * 3, r.width, CARD_COVER_H}
	request_details(g) // on screen: fetch its art / info if the source can
	rounded({cover.x, cover.y + 4, cover.width, cover.height}, 10, {0, 0, 0, 90})
	if tex, ok := image_tex(g.cover); ok {
		rounded(cover, 10, COL_CARD_HI)
		draw_image(tex, inset(cover, 1), true)
	} else {
		pending := details_pending(g)
		art_placeholder(cover, IC_GAME, g.cover != "" || pending ? "" : "No cover")
		if pending do spinner(cover.x + cover.width - 20, cover.y + 20, 8, COL_MUTED)
		// title on the placeholder, so the grid stays readable
		draw_wrapped(g.title, cover.x + 12, cover.y + cover.height - 64, cover.width - 24, 14, COL_MUTED, 3)
	}
	if is_sel {
		rounded_line(inset(cover, -2), 12, 2, COL_ACCENT)
	} else if h {
		rounded_line(cover, 10, 1, COL_BORDER_HI)
	}
	if game_is_mine(g) != nil {
		rl.DrawCircleV({cover.x + cover.width - 18, cover.y + 18}, 13, {0, 0, 0, 170})
		draw_icon(IC_STAR_FILL, cover.x + cover.width - 18, cover.y + 18, 13, COL_GOLD)
	}
	if g.search_hit do pill(cover.x + 8, cover.y + 8, "search", COL_ACCENT)
	lines := wrap_text(g.title, 14, r.width - 4, 2, true)
	for l, i in lines do draw_text(l, r.x + 2, cover.y + cover.height + 8 + f32(i) * 18, 14, COL_TEXT, true)
	sub := source_by_id(g.source)
	meta := sub != nil ? sub.name : g.source
	if p := platform_name(g.platform); p != "" do meta = fmt.tprintf("%s · %s", meta, p)
	if len(lines) < 2 do draw_text_fit(meta, r.x + 2, cover.y + cover.height + 28, 12, COL_FAINT, r.width - 4)
	if clicked(r) do select_game(is_sel ? nil : g)
}

draw_game_detail :: proc(r: rl.Rectangle, g: ^Game) {
	request_details(g)
	rl.DrawRectangleRec(r, COL_SIDEBAR)
	rl.DrawRectangleRec({r.x, r.y, 1, r.height}, COL_BORDER)
	if icon_button({r.x + r.width - 44, r.y + 12, 30, 30}, IC_CLOSE) {
		select_game(nil)
		return
	}
	inner := rl.Rectangle{r.x + 24, r.y + 12, r.width - 48, r.height - 92}
	off := scroll_begin(&games_detail_scroll, inner)
	y := inner.y + 34 - off
	cw := inner.width
	ch := cw * 4 / 3
	cover := rl.Rectangle{inner.x, y, cw, ch}
	if tex, ok := image_tex(g.cover); ok {
		s := min(cw / f32(tex.width), ch / f32(tex.height))
		cover.height = f32(tex.height) * s
		rounded(cover, 10, COL_CARD_HI)
		draw_image(tex, cover)
	} else {
		cover.height = cw * 0.6
		art_placeholder(cover, IC_GAME, "No cover")
	}
	y += cover.height + 18
	for l in wrap_text(g.title, 22, cw, 3, true) {
		draw_text(l, inner.x, y, 22, COL_TEXT, true)
		y += 28
	}
	y += 4
	px := inner.x
	if s := source_by_id(g.source); s != nil do px += pill(px, y, s.name, COL_ACCENT, IC_PLUG) + 6
	if p := platform_name(g.platform); p != "" do px += pill(px, y, p, COL_MUTED) + 6
	if g.year != "" do px += pill(px, y, g.year, COL_MUTED) + 6
	y += 32
	if g.path != "" {
		field_label(inner.x, y, "ON THIS PC")
		y += 18
		y += draw_wrapped(g.path, inner.x, y, cw, 13, COL_OK, 3) + 6
	} else if len(g.roms) > 0 {
		field_label(inner.x, y, fmt.tprintf("%d ROM FILES", len(g.roms)))
		y += 22
	}
	if g.tags != "" {
		field_label(inner.x, y, "TAGS")
		y += 18
		y += draw_wrapped(g.tags, inner.x, y, cw, 13, COL_MUTED, 3) + 6
	}
	if g.description != "" {
		field_label(inner.x, y, "ABOUT")
		y += 18
		y += draw_wrapped(g.description, inner.x, y, cw, 14, COL_MUTED, 40) + 6
	}
	scroll_end(&games_detail_scroll, inner, y + off - inner.y + 10)

	// actions
	by := r.y + r.height - 70
	rl.DrawRectangleRec({r.x, by - 10, r.width, 1}, COL_BORDER)
	if m := game_is_mine(g); m != nil {
		if button({r.x + 24, by, r.width - 48, 46}, m.adding ? "Adding…" : "Open in My Configs", .Secondary, IC_STAR_FILL) {
			open_my_game(m)
		}
	} else if button({r.x + 24, by, r.width - 48, 46}, "Add to My Configs", .Primary, IC_ADD) {
		add_to_my(g)
	}
}

add_to_my :: proc(g: ^Game) {
	m := my_game_from_game(g, "", "", "")
	if s := source_by_id(g.source); s != nil && start_task(s, .Add, game = g, dir = m.dir) {
		m.adding = true
	}
	set_status(fmt.tprintf("Added %s to My Configs", g.title), COL_OK)
	open_my_game(m)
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
		if dst^ == "" && v != "" do dst^ = strings.clone(v)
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
	if c.kind == .Folder {
		fill(&c.folder, g.path)
		fill(&c.exe, g.exe)
		fill(&c.args, g.args)
	}
	if field_str(&c.cover) == "" && field_str(&c.logo) != "" do c.sticker = .Flash
	m.dirty = true
	if t.err != "" do set_status(fmt.tprintf("%s: %s", my_title(m), first_line(t.err)), COL_WARN)
}
