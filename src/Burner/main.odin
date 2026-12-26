package burner

import "core:fmt"
import "core:strings"
import plat "../saber/platforms"
import rl "vendor:raylib"

// Saber Burner: puts your games on drives, ready for Saber.
//   Installed  every game on this PC that can be burned, from Saber, Steam, GOG, ROM folders...
//              (tab_installed.odin); a game's editor opens on top of it (editor.odin)
//   Drives     the drives on this PC and the games on them (tab_drives.odin)
//   Browse     what the stores and folders have, to install or burn (tab_browse.odin)
//   Ports & Mods  ports, ROM hacks and PC mods, installed as games of their own (tab_mods.odin)
//   Settings   the Burner's own settings and each source's: logins, folders (tab_settings.odin)

Tab :: enum {
	Installed,
	Drives,
	Browse,
	Mods,
	Settings,
}

TAB_NAMES := [Tab]string{.Installed = "Installed", .Drives = "Drives", .Browse = "Browse", .Mods = "Ports & Mods", .Settings = "Settings"}
TAB_ICONS := [Tab]rune{.Installed = IC_GAME, .Drives = IC_USB, .Browse = IC_LIBRARY, .Mods = IC_PUZZLE, .Settings = IC_SETTINGS}

tab: Tab

HEADER_H :: 60
STATUS_H :: 30

W, H: f32

// ======== status line ========

status_buf: [512]u8
status: string
status_col: rl.Color = COL_MUTED
status_time: f64

set_status :: proc(s: string, col := COL_MUTED) {
	status = fmt.bprint(status_buf[:], s)
	status_col = col
	status_time = rl.GetTime()
}

// ======== modals ========

Modal :: enum {
	None,
	Burn,
	Print,
	Delete_Game,
	Delete_Config,
	Remove_Burned,
	Ask,       // a question of the running install
	Remove_Mod,
	Make_Hack,
}

modal: Modal

// Dimmed backdrop + panel; returns the panel rect.
modal_panel :: proc(w, h: f32, title: string, ic: rune = 0) -> rl.Rectangle {
	rl.DrawRectangleRec({0, 0, W, H}, {0, 0, 0, 160})
	r := rl.Rectangle{f32(i32((W - w) / 2)), f32(i32((H - h) / 2)), w, h}
	rounded({r.x, r.y + 8, r.width, r.height}, 16, {0, 0, 0, 120})
	rounded(r, 16, COL_CARD)
	rounded_line(r, 16, 1, COL_BORDER_HI)
	section_title(r.x + 28, r.y + 26, fit_text(title, 18, w - 90, true), ic)
	return r
}

// ======== header / status bar ========

draw_header :: proc() {
	rl.DrawRectangleRec({0, 0, W, HEADER_H}, COL_SIDEBAR)
	rl.DrawRectangleRec({0, HEADER_H - 1, W, 1}, COL_BORDER)
	draw_icon(IC_BURN, 32, HEADER_H / 2, 24, COL_EMBER)
	draw_text("SABER", 54, HEADER_H / 2 - 11, 20, COL_TEXT, true)
	draw_text("BURNER", 54 + text_w("SABER ", 20, true), HEADER_H / 2 - 11, 20, COL_EMBER, true)

	x: f32 = 240
	for t in Tab {
		label := TAB_NAMES[t]
		w := text_w(label, 15, true) + 54
		r := rl.Rectangle{x, 10, w, HEADER_H - 20}
		h := hovered(r)
		if h do cursor = .POINTING_HAND
		a := anim(rect_id(r, 11), h || tab == t)
		if tab == t {
			rounded(r, 9, alpha(COL_ACCENT, 26))
		} else if h {
			rounded(r, 9, alpha(COL_TEXT, 12))
		}
		col := tab == t ? COL_ACCENT_HI : mix(COL_MUTED, COL_TEXT, a)
		draw_icon(TAB_ICONS[t], r.x + 22, r.y + r.height / 2, 16, col)
		draw_text(label, r.x + 38, r.y + (r.height - 15) / 2 - 1, 15, col, true)
		if tab == t do rounded({r.x + 14, r.y + r.height + 5, r.width - 28, 3}, 1.5, COL_ACCENT)
		if clicked(r) {
			if tab == t && t == .Installed do editing = false // the tab itself leads back to the grid
			tab = t
		}
		x += w + 6
	}

	// right side: the running install, else busy sources
	if install.active {
		text, frac := install_progress()
		label := fmt.tprintf("%s: %s", install.title, text)
		mw := min(W - x - 60, 420)
		draw_text_fit(label, W - mw - 20, 14, 13, COL_MUTED, mw)
		progress_bar({W - mw - 20, 36, mw, 5}, frac)
		return
	}
	busy: [dynamic]string
	busy.allocator = context.temp_allocator
	for s in sources do if source_busy(s) do append(&busy, s.name)
	if len(busy) > 0 {
		label := fmt.tprintf("Reading %s…", len(busy) == 1 ? busy[0] : fmt.tprintf("%d sources", len(busy)))
		tw := text_w(label, 13)
		spinner(W - tw - 44, HEADER_H / 2, 8, COL_ACCENT)
		draw_text(label, W - tw - 26, HEADER_H / 2 - 8, 13, COL_MUTED)
	}
}

draw_status_bar :: proc() {
	y := H - STATUS_H
	rl.DrawRectangleRec({0, y, W, STATUS_H}, COL_SIDEBAR)
	rl.DrawRectangleRec({0, y, W, 1}, COL_BORDER)
	age := rl.GetTime() - status_time
	if status != "" && age < 12 {
		a := u8(255 * clamp(12 - age, 0, 1))
		draw_text_fit(status, 18, y + 7, 14, alpha(status_col, a), W - 300)
	}
	right := fmt.tprintf("%d games ready to burn", installed_total)
	if installed_total == 1 do right = "1 game ready to burn"
	draw_text(right, W - text_w(right, 13) - 18, y + 8, 13, COL_FAINT)
}

content_rect :: proc() -> rl.Rectangle {
	return {0, HEADER_H, W, H - HEADER_H - STATUS_H}
}

// ======== file drops ========

Drop_Zone :: enum {
	None,
	Cover,
	Logo,
	Icon,
	Folder,
	Roms,
	Patches,
}

drop_rects: [Drop_Zone]rl.Rectangle // last frame's zones (editor)

handle_drops :: proc() {
	if !rl.IsFileDropped() do return
	list := rl.LoadDroppedFiles()
	defer rl.UnloadDroppedFiles(list)
	paths: [dynamic]string
	paths.allocator = context.temp_allocator
	for i in 0 ..< int(list.count) do append(&paths, strings.clone(string(list.paths[i]), context.temp_allocator))
	if tab == .Mods && len(paths) > 0 && modal == .None && !job_overlay do mods_drop(paths[:])
	if tab == .Installed && len(paths) > 0 && modal == .None && !job_overlay do editor_drop(paths[:])
}

zone_under_mouse :: proc() -> Drop_Zone {
	for z in Drop_Zone {
		if z == .None do continue
		r := drop_rects[z]
		if r.width > 0 && rl.CheckCollisionPointRec(mouse, r) do return z
	}
	return .None
}

// ======== main ========

main :: proc() {
	app_dir = plat.exe_directory()
	data_dir = strings.clone(fmt.tprintf("%s\\burner", app_dir))
	migrate_flasher_data()
	make_dirs(data_path("sources"))
	make_dirs(data_path("configs"))

	rl.SetConfigFlags({.WINDOW_RESIZABLE, .MSAA_4X_HINT, .VSYNC_HINT})
	rl.SetTraceLogLevel(.WARNING)
	load_prefs()
	rl.InitWindow(1280, 800, "Saber Burner")
	defer rl.CloseWindow()
	rl.SetWindowMinSize(1080, 680)
	rl.SetExitKey(.KEY_NULL)
	rl.SetTargetFPS(120)
	restore_window()

	load_marks()
	load_sticker_templates()
	load_sources()
	load_my_games()
	refresh_drives()
	images_start()
	for s in sources do if s.enabled && s.has_list && !s.mods do start_task(s, .List) // the mods follow: poll_mods

	for !rl.WindowShouldClose() {
		free_all(context.temp_allocator)
		W, H = f32(rl.GetScreenWidth()), f32(rl.GetScreenHeight())
		mouse = rl.GetMousePosition()
		dt = rl.GetFrameTime()
		wheel = rl.GetMouseWheelMove()
		cursor = .DEFAULT
		modal_active = modal != .None || job_overlay
		popup_blocking = popup_id != 0
		popup_seen = false
		click_hit_input = false
		clear(&focus_order)
		clear(&clip_stack)
		fonts_pump()

		poll_sources()
		poll_external()
		poll_mods()
		poll_job()
		poll_drives()
		poll_drive_job()
		poll_sizes()
		details_idle(tab == .Browse && browse_filter.pad != .Any)
		images_pump()
		handle_drops()

		rl.BeginDrawing()
		rl.ClearBackground(COL_BG)
		prev_tab := tab
		drop_rects = {}
		installed_refresh()
		poll_queue()
		shortcuts()
		switch tab {
		case .Installed: draw_installed_tab(content_rect())
		case .Drives: draw_drives_tab(content_rect())
		case .Browse: draw_browse_tab(content_rect())
		case .Mods: draw_mods_tab(content_rect())
		case .Settings: draw_settings_tab(content_rect())
		}
		draw_header()
		draw_status_bar()
		draw_popups()
		flush_tooltip()
		draw_modals()
		draw_burn_overlay()
		rl.EndDrawing()

		if tab != prev_tab do focused = nil
		if rl.IsMouseButtonPressed(.LEFT) && !click_hit_input do focused = nil
		cycle_focus()
		autosave()
		rl.SetMouseCursor(cursor)
		remember_window()
	}
	save_prefs()
	autosave(force = true)
	for s in sources do if s.cache_dirty do save_games_cache(s)
	img_quit = true
	details_quit = true
}

// Ctrl+1..5 tabs, Ctrl+F search, Ctrl+A pick all, F5 refresh. The grids have their own keys (cards.odin).
shortcuts :: proc() {
	if !interactive() do return
	if ctrl_down() {
		for k, i in ([]rl.KeyboardKey{.ONE, .TWO, .THREE, .FOUR, .FIVE}) do if rl.IsKeyPressed(k) do tab = Tab(i)
		if rl.IsKeyPressed(.F) && (tab == .Installed && !editing || tab == .Browse || tab == .Mods) {
			focused = tab == .Browse ? &browse_search : tab == .Mods ? &mods_search : &inst_search
			focused.caret = focused.n
		}
		if rl.IsKeyPressed(.A) && focused == nil && tab == .Installed && !editing do pick_all_shown()
	}
	if rl.IsKeyPressed(.F5) {
		if tab == .Browse do browse_refresh()
		else if tab == .Mods do mods_refresh()
		else do refresh_lists()
	}
}

sources_dirty: bool

// Edits are saved once the field loses focus (or on exit).
autosave :: proc(force := false) {
	for m in my_games {
		if config_fields_changed(m) do m.dirty = true
		if m.dirty && (focused == nil || force) do save_my_game(m)
	}
	for s in sources do if source_fields_changed(s) do sources_dirty = true
	if sources_dirty && (focused == nil || force) {
		save_source_settings()
		sources_dirty = false
	}
}
