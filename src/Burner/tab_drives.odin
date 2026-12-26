package burner

import "core:fmt"
import "core:strings"
import "core:time"
import rl "vendor:raylib"

// Drives tab: the drives on this PC and what's on them. Burned games (and loose ROMs, which Saber
// plays too) come from the drive itself (drives.odin); "Other games here" are games of the
// Installed tab that live on that drive without having been burned.

drv_letter: u8
drv_side_scroll: Scroll
drv_scroll: Scroll
drv_panel_scroll: Scroll
drv_sel: Selection
drv_view: int // 0 = Saber games, 1 = other games here
drv_menu_key: string

remove: struct { // the game the "take it off" dialog is about
	dir, title, appid: string,
	letter:            u8,
	steam:             bool, // its files are in the drive's SteamLibrary
	steam_files:       bool, // ...and go too
}

show_drive :: proc(letter: u8) {
	drv_letter = letter
	drv_view = 0
	drv_scroll = {}
	selection_clear(&drv_sel)
	tab = .Drives
}

date_text :: proc(unix: i64) -> string {
	MONTHS := [?]string{"", "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"}
	y, m, d := time.date(time.unix(unix, 0))
	return fmt.tprintf("%d %s %d", d, MONTHS[int(m)], y)
}

// Size of a game on a drive: kept until it's burned again.
disc_bytes :: proc(g: ^Drive_Game) -> i64 {
	key := fmt.tprintf("%s|%d", g.dir, g.when_)
	if g.steam {
		if folder, _, ok := steam_copy_on(g.dir[:2], g.appid); ok do return size_of_paths(key, {g.dir, folder})
	}
	return size_of_paths(key, {g.dir})
}

disc_entry :: proc(g: ^Drive_Game) -> Entry {
	return {disc = g, platform = g.platform, problem = g.problem, pad = g.pad, bytes = disc_bytes(g)}
}

// The game on this PC a burned one was made from, if it's still here.
disc_original :: proc(g: ^Drive_Game) -> Entry {
	if g.loose do return {}
	for e in inst_all do if e.problem == "" && burned_from(g, e, squash(entry_title(e))) do return e
	return {}
}

draw_drives_tab :: proc(r: rl.Rectangle) {
	if drive_at(drv_letter) == nil {
		drv_letter = 0
		for d in drives do if drv_letter == 0 && d.external do drv_letter = d.letter
		for d in drives do if drv_letter == 0 && d.games > 0 do drv_letter = d.letter
		if drv_letter == 0 && len(drives) > 0 do drv_letter = drives[0].letter
		selection_clear(&drv_sel)
	}
	draw_drives_side({r.x, r.y, SIDE_W + 28, r.height})
	right := rl.Rectangle{r.x + SIDE_W + 28, r.y, r.width - SIDE_W - 28, r.height}
	d := drive_at(drv_letter)
	if d == nil {
		if drives_ready do grid_message(right, "No drives", "Plug in a USB drive or SSD. It shows up here by itself, with the games on it.")
		else do grid_message(right, "Looking for drives…", "")
		return
	}

	burned := make([dynamic]Entry, context.temp_allocator)
	for g in d.list do append(&burned, disc_entry(g))
	others := make([dynamic]Entry, context.temp_allocator)
	for e in inst_all {
		p := entry_path(e)
		if len(p) < 3 || p[1] != ':' || p[0] &~ 0x20 != d.letter do continue
		mine := false
		for g in d.list do if path_within(p, g.dir) do mine = true
		if !mine do append(&others, e)
	}
	if len(others) == 0 do drv_view = 0
	list := drv_view == 1 ? others[:] : burned[:]
	sort_entries(list, prefs.sort)

	sel: Entry
	for e in list do if entry_is(e, &drv_sel) do sel = e
	gw := right.width - (entry_ok(sel) ? PANEL_W : 0)

	y := draw_drive_head({right.x + 24, right.y + 18, gw - 48, 0}, d, burned[:], others[:])

	// toolbar
	x := right.x + 24
	if len(others) > 0 {
		opts := []string{fmt.tprintf("For Saber  %d", len(burned)), fmt.tprintf("Other games here  %d", len(others))}
		if segmented({x, y, min(gw - 48 - 162, 380), 40}, opts, &drv_view) {
			drv_scroll = {}
			selection_clear(&drv_sel)
			return
		}
	} else {
		draw_text(len(burned) == 0 ? "Nothing on it for Saber yet" : count_of(len(burned), "game"), x, y + 10, 16, COL_TEXT, true)
	}
	if len(list) > 1 do sort_dropdown({right.x + gw - 24 - 150, y, 150, 40})
	y += 54

	grid := rl.Rectangle{right.x, y, gw, right.y + right.height - y}
	if len(list) == 0 {
		grid_message({grid.x, grid.y, grid.width, grid.height - 40}, "This drive is ready for games", "Pick one or more in Installed and burn them here.")
		bw := button_w("Pick games", IC_BURN, 44) + 10
		if button({grid.x + (grid.width - bw) / 2, grid.y + grid.height / 2 + 16, bw, 44}, "Pick games", .Burn, IC_BURN) do pick_for_drive(d.letter)
		return
	}
	hit := entry_grid(grid, list, &drv_sel, &drv_scroll)
	draw_drives_menu(list, d)
	if hit.act != .None {
		e := list[hit.i]
		#partial switch hit.act {
		case .Select:
			if entry_is(e, &drv_sel) && !hit.moved do selection_clear(&drv_sel)
			else do selection_set(&drv_sel, e)
			drv_panel_scroll = {}
		case .Open: entry_open_folder(e)
		case .Menu:
			delete(drv_menu_key)
			drv_menu_key = strings.clone(entry_key(e))
			menu_open(DRIVE_MENU)
		}
		return
	}
	if entry_ok(sel) do draw_drive_panel({right.x + right.width - PANEL_W, right.y, PANEL_W, right.height}, sel, d)
}

pick_for_drive :: proc(letter: u8) {
	burn_prefer = letter
	inst_clear_filters()
	inst_filter.view = .Ready
	editing = false
	tab = .Installed
	set_status(fmt.tprintf("Tick the games to put on %c:, then burn them together.", letter), COL_ACCENT_HI)
}

draw_drives_side :: proc(r: rl.Rectangle) {
	s := side_begin(r, &drv_side_scroll)
	defer side_end(&s)
	for external in ([]bool{true, false}) {
		n := 0
		for d in drives do if d.external == external do n += 1
		if n == 0 {
			if external {
				side_head(&s, "PLUGGED IN")
				s.y += draw_wrapped(drives_ready ? "No USB drive or card. Plug one in and it shows up here." : "Looking…", s.rows.x + 12, s.y + 2, s.rows.width - 30, 13, COL_FAINT, 3) + 8
			}
			continue
		}
		side_head(&s, external ? "PLUGGED IN" : "BUILT IN")
		for d in drives {
			if d.external != external do continue
			dr := rl.Rectangle{s.rows.x, s.y, s.rows.width - 8, 74}
			s.y += 80
			sel := d.letter == drv_letter
			h := hovered(dr)
			if h do cursor = .POINTING_HAND
			rounded(dr, 10, sel ? alpha(COL_ACCENT, 32) : (h ? alpha(COL_TEXT, 14) : alpha(COL_TEXT, 6)))
			if sel do rounded_line(dr, 10, 1, alpha(COL_ACCENT, 120))
			draw_icon(external ? IC_USB : IC_DRIVE, dr.x + 24, dr.y + 26, 18, sel ? COL_ACCENT_HI : COL_MUTED)
			draw_text_fit(drive_name(d), dr.x + 46, dr.y + 10, 15, COL_TEXT, dr.width - 58, true)
			line := fmt.tprintf("%s free", fmt_size(d.free))
			if n := len(d.list); n > 0 do line = fmt.tprintf("%s · %s", count_of(n, "game"), line)
			draw_text_fit(line, dr.x + 46, dr.y + 32, 12, COL_MUTED, dr.width - 58)
			used := d.total > 0 ? f32(f64(d.total - min(d.free, d.total)) / f64(d.total)) : 0
			bar := rl.Rectangle{dr.x + 14, dr.y + 57, dr.width - 28, 5}
			rounded(bar, 2.5, alpha(COL_TEXT, 24))
			rounded({bar.x, bar.y, max(5, bar.width * used), 5}, 2.5, used > 0.92 ? COL_WARN : COL_ACCENT)
			if clicked(dr) && !sel do show_drive(d.letter)
		}
	}
}

// Name, buttons and what fills the drive. Returns the y below it.
draw_drive_head :: proc(r: rl.Rectangle, d: ^Drive, burned, others: []Entry) -> f32 {
	y := r.y
	right := r.x + r.width
	if d.external {
		busy := drive_job != nil && drive_job.eject
		if button({right - 100, y, 100, 40}, busy ? "Ejecting…" : "Eject", .Secondary, busy ? 0 : IC_EJECT, drive_job != nil || job_thread != nil) {
			start_drive_job({eject = true, letter = d.letter, name = drive_name(d^)})
		}
		right -= 108
	}
	if button({right - 130, y, 130, 40}, "Add games", .Burn, IC_BURN) do pick_for_drive(d.letter)
	right -= 138
	if button({right - 40, y, 40, 40}, "", .Secondary, IC_OPEN) do shell_open(fmt.tprintf("%c:\\", d.letter))
	if hovered({right - 40, y, 40, 40}) do tooltip("Open the drive in Explorer")
	right -= 56
	draw_text_fit(drive_name(d^), r.x, y - 2, 26, COL_TEXT, right - r.x, true)
	kind := d.external ? "Can be unplugged" : "Built in"
	line := d.model != "" ? fmt.tprintf("%s · %s · %s", d.model, d.fs, kind) : fmt.tprintf("%s · %s", d.fs, kind)
	draw_text_fit(line, r.x, y + 30, 13, COL_MUTED, right - r.x)
	y += 62

	// what fills it
	games: i64
	measuring := false
	for list in ([][]Entry{burned, others}) do for e in list {
		if e.bytes == MEASURING do measuring = true
		else do games += e.bytes
	}
	total := f64(max(d.total, 1))
	used := i64(d.total - min(d.free, d.total))
	games = min(games, used)
	bar := rl.Rectangle{r.x, y, r.width, 12}
	rounded(bar, 6, alpha(COL_TEXT, 24))
	used_w := max(used > 0 ? 12 : 0, bar.width * f32(f64(used) / total))
	rounded({bar.x, bar.y, used_w, 12}, 6, COL_FAINT)
	if games > 0 do rounded({bar.x, bar.y, clamp(bar.width * f32(f64(games) / total), 12, max(used_w, 12)), 12}, 6, COL_EMBER)
	y += 22
	x := r.x
	for part in ([]struct {
			label: string,
			bytes: u64,
			col:   rl.Color,
		}{{measuring ? "Games (measuring)" : "Games", u64(games), COL_EMBER}, {"Other files", u64(used - games), COL_FAINT}, {"Free", d.free, alpha(COL_TEXT, 60)}}) {
		rl.DrawCircleV({x + 5, y + 8}, 4.5, part.col)
		t := fmt.tprintf("%s  %s", part.label, fmt_size(part.bytes))
		draw_text(t, x + 16, y, 13, COL_MUTED)
		x += text_w(t, 13) + 40
	}
	if d.fs == "FAT32" do draw_text("FAT32: no files over 4 GB", x, y, 13, COL_WARN)
	return y + 34
}

DRIVE_MENU :: u64(0x5ade0003)

draw_drives_menu :: proc(list: []Entry, d: ^Drive) {
	e: Entry
	if drv_menu_key == "" do return
	for o in list do if entry_key(o) == drv_menu_key do e = o
	if !entry_ok(e) do return
	if e.disc == nil {
		switch context_menu(DRIVE_MENU, {"Burn…", "Open its folder"}) {
		case 0: if e.problem == "" do burn_open(entry_setup(e))
		case 1: entry_open_folder(e)
		}
		return
	}
	src := disc_original(e.disc)
	opts := make([dynamic]string, context.temp_allocator)
	append(&opts, "Open its folder")
	if !e.disc.loose do append(&opts, "Take it off the drive…")
	if entry_ok(src) do append(&opts, "Burn it again…")
	switch context_menu(DRIVE_MENU, opts[:]) {
	case 0: entry_open_folder(e)
	case 1: remove_open(e.disc, d)
	case 2: burn_open(entry_setup(src), d.letter)
	}
}

draw_drive_panel :: proc(r: rl.Rectangle, e: Entry, d: ^Drive) {
	g := e.disc
	foot: f32 = g == nil ? 76 : (g.loose ? 76 : 126)
	if !entry_panel(r, e, &drv_panel_scroll, foot) {
		selection_clear(&drv_sel)
		return
	}
	x, w := r.x + 24, r.width - 48
	y := r.y + r.height - foot + 14
	if g == nil {
		if button({x, y, w, 48}, "Burn…", .Burn, IC_BURN, e.problem != "") do burn_open(entry_setup(e))
		return
	}
	if g.loose {
		if button({x, y, w, 48}, "Open its folder", .Secondary, IC_OPEN) do entry_open_folder(e)
		return
	}
	src := disc_original(g)
	if button({x, y, w, 48}, "Burn it again…", .Burn, IC_BURN, !entry_ok(src)) do burn_open(entry_setup(src), d.letter)
	if !entry_ok(src) && hovered({x, y, w, 48}) do tooltip("The game it was burned from isn't on this PC")
	half := (w - 10) / 2
	if button({x, y + 58, half, 38}, "Open folder", .Secondary, IC_OPEN) do entry_open_folder(e)
	busy := drive_job != nil && drive_job.dir == g.dir
	if button({x + half + 10, y + 58, half, 38}, busy ? "Removing…" : "Take it off…", .Danger, busy ? 0 : IC_DELETE, drive_job != nil || job_thread != nil) do remove_open(g, d)
}

remove_open :: proc(g: ^Drive_Game, d: ^Drive) {
	delete(remove.dir); delete(remove.title); delete(remove.appid)
	remove = {
		dir    = strings.clone(g.dir),
		title  = strings.clone(g.title),
		appid  = strings.clone(g.appid),
		letter = d.letter,
		steam  = g.steam,
	}
	modal = .Remove_Burned
}

draw_remove_modal :: proc() {
	r := modal_panel(520, remove.steam ? 290 : 230, fmt.tprintf("Take %s off %c:?", remove.title, remove.letter), IC_DELETE)
	x, w := r.x + 28, r.width - 56
	y := r.y + 66
	y += draw_wrapped(fmt.tprintf("Deletes %s with everything in it, saves kept there included. A copy on this PC isn't touched.", remove.dir), x, y, w, 14, COL_MUTED, 4) + 14
	if remove.steam do toggle(x, y, &remove.steam_files, "Delete its files in the drive's SteamLibrary too")
	by := r.y + r.height - 66
	if button({r.x + r.width - 28 - 130, by, 130, 42}, "Delete", .Danger, IC_DELETE, drive_job != nil) {
		start_drive_job({letter = remove.letter, name = remove.title, dir = remove.dir, appid = remove.appid, steam_files = remove.steam_files})
		selection_clear(&drv_sel)
		modal = .None
	}
	if button({r.x + r.width - 28 - 130 - 10 - 110, by, 110, 42}, "Cancel", .Ghost) || rl.IsKeyPressed(.ESCAPE) do modal = .None
}
