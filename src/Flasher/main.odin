package flasher

import "core:fmt"
import "core:strings"
import plat "../saber/platforms"
import rl "vendor:raylib"

// Saber Flasher: builds flashable game configs and puts them on drives.
//   My Configs  games marked as mine, each with several flash configs (tab_my.odin)
//   Games       catalog from the source scripts, sources/*.lua (tab_games.odin)
//   Sources     source list + property editor (logins, folders...) (tab_sources.odin)

Tab :: enum {
	My,
	Games,
	Sources,
}

TAB_NAMES := [Tab]string{.My = "My Configs", .Games = "Games", .Sources = "Sources"}
TAB_ICONS := [Tab]rune{.My = IC_STAR_FILL, .Games = IC_LIBRARY, .Sources = IC_PLUG}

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
	Flash,
	Print,
	Delete_Game,
	Delete_Config,
}

modal: Modal

// Dimmed backdrop + panel; returns the panel rect.
modal_panel :: proc(w, h: f32, title: string, ic: rune = 0) -> rl.Rectangle {
	rl.DrawRectangleRec({0, 0, W, H}, {0, 0, 0, 160})
	r := rl.Rectangle{f32(i32((W - w) / 2)), f32(i32((H - h) / 2)), w, h}
	rounded({r.x, r.y + 8, r.width, r.height}, 16, {0, 0, 0, 120})
	rounded(r, 16, COL_CARD)
	rounded_line(r, 16, 1, COL_BORDER_HI)
	section_title(r.x + 28, r.y + 26, title, ic)
	return r
}

// ======== header / status bar ========

draw_header :: proc() {
	rl.DrawRectangleRec({0, 0, W, HEADER_H}, COL_SIDEBAR)
	rl.DrawRectangleRec({0, HEADER_H - 1, W, 1}, COL_BORDER)
	draw_icon(IC_FLASH, 32, HEADER_H / 2, 22, COL_ACCENT)
	draw_text("SABER", 52, HEADER_H / 2 - 11, 20, COL_TEXT, true)
	draw_text("FLASHER", 52 + text_w("SABER ", 20, true), HEADER_H / 2 - 11, 20, COL_ACCENT, true)

	x: f32 = 250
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
		if clicked(r) do tab = t
		x += w + 6
	}

	// busy sources, right side
	busy := 0
	for s in sources do if source_busy(s) do busy += 1
	if busy > 0 {
		label := busy == 1 ? "1 source working" : fmt.tprintf("%d sources working", busy)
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
	right := fmt.tprintf("%d my configs · %d games · %d sources", len(my_games), catalog_count(), len(sources))
	draw_text(right, W - text_w(right, 13) - 18, y + 8, 13, COL_FAINT)
}

catalog_count :: proc() -> int {
	n := 0
	for s in sources do if s.enabled do n += len(s.games)
	return n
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

drop_rects: [Drop_Zone]rl.Rectangle // last frame's zones (My Configs)

handle_drops :: proc() {
	if !rl.IsFileDropped() do return
	list := rl.LoadDroppedFiles()
	defer rl.UnloadDroppedFiles(list)
	paths: [dynamic]string
	paths.allocator = context.temp_allocator
	for i in 0 ..< int(list.count) do append(&paths, strings.clone(string(list.paths[i]), context.temp_allocator))
	if tab == .My do my_tab_drop(paths[:])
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
	data_dir = strings.clone(fmt.tprintf("%s\\flasher", app_dir))
	make_dirs(data_path("sources"))
	make_dirs(data_path("my"))

	rl.SetConfigFlags({.WINDOW_RESIZABLE, .MSAA_4X_HINT, .VSYNC_HINT})
	rl.SetTraceLogLevel(.WARNING)
	rl.InitWindow(1280, 800, "Saber Flasher")
	defer rl.CloseWindow()
	rl.SetWindowMinSize(1080, 680)
	rl.SetExitKey(.KEY_NULL)
	rl.SetTargetFPS(120)

	load_sticker_templates()
	load_sources()
	load_my_games()
	refresh_drives()
	images_start()
	tab = len(my_games) > 0 ? .My : .Games
	for s in sources do if s.enabled && s.has_list do start_task(s, .List)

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

		poll_sources()
		poll_job()
		images_pump()
		handle_drops()

		rl.BeginDrawing()
		rl.ClearBackground(COL_BG)
		prev_tab := tab
		drop_rects = {}
		switch tab {
		case .My: draw_my_tab(content_rect())
		case .Games: draw_games_tab(content_rect())
		case .Sources: draw_sources_tab(content_rect())
		}
		draw_header()
		draw_status_bar()
		draw_popups()
		flush_tooltip()
		draw_my_modals()
		draw_flash_overlay()
		rl.EndDrawing()

		if tab != prev_tab do focused = nil
		if rl.IsMouseButtonPressed(.LEFT) && !click_hit_input do focused = nil
		cycle_focus()
		autosave()
		rl.SetMouseCursor(cursor)
	}
	autosave(force = true)
	for s in sources do if s.cache_dirty do save_games_cache(s)
	img_quit = true
	details_quit = true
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

