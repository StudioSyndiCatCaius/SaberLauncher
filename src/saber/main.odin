package saber

import "base:runtime"
import "core:fmt"
import "core:math"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import rl "vendor:raylib"
import "platforms"
import "consoles"

Screen :: enum {
	Main,
	Library,
	Channels,
	Movies,
	Apps,
	Plugins,
	Settings,
}

SCREEN_COUNT :: len(Screen)

App :: struct {
	screen:          Screen,
	exe_dir:         string,
	games_dir:       string,
	roms_dir:        string, // games_roms: installed discs and ROMs (install.odin)
	apps_dir:        string,
	movies_dir:      string,
	settings_path:   string,
	settings:        Settings,
	in_shell:        bool, // started by Winlogon in place of Explorer
	supervised:      bool, // child of the shell supervisor (shell_supervise)
	drive_games:     [dynamic]Game,
	library_games:   [dynamic]Game,
	shell_apps:      [dynamic]Shell_App,
	movies:          [dynamic]Movie,
	selected_drive:  int,
	selected_lib:    int,
	selected_app:    int,
	selected_movie:  int,
	plugin_sel:      int,
	plugin_action:   int,
	plugin_focus:    int, // 0 = plugin list, 1 = actions
	plugin_page:     int, // 0 = installed, 1 = GET PLUGINS (store)
	apps_page:       int, // 0 = app grid, 1 = GET APPS (store)
	channels_page:   int, // 0 = channel grid, 1 = GET CHANNELS (store)
	plugin_delete_armed: bool, // "Delete Plugin" pressed once
	scroll:          [Screen]f32,
	status_buf:      [256]u8,
	status:          string, // view into status_buf; survives the per-frame temp reset
	status_at:       f64,
	scan_buf:        [128]u8,
	scan_message:    string,
	quit:            bool,
	restart:         bool, // start a new Saber after shutting down
	drive_mask:      u32,
	drive_rescan_at: f64,
	drive_scan_kind: Drive_Scan_Kind, // what the next scan reads: a disc change wins
	portable_mask:   u32, // insertable drives present at the last poll
	disc_mask:       u32, // optical drives holding a disc at the last poll
	jump_mask:       u32, // newly inserted letters: focus their first game once scanned
	media_sig:       u64,
	settings_focus:  int,
	dropdown_open:   bool,
	dropdown_sel:    int,
	dropdown_kind:   Settings_Row, // the Settings row whose value picker is open
	pending_open:    Maybe([2]int), // {screen, item} clicked while drawing; opened by handle_app_input
	dropdown_t:      f32,
	slider_drag:     int, // id of the settings slider being dragged, 0 = none
	power_open:      bool,
	power_sel:       int,
	power_confirm:   Power_Action, // .Cancel = none pending; otherwise awaiting Yes/No
	power_t:         f32,
	pause_sel:       int,
	pause_t:         f32,
	carousel_x:      f32,
	carousel_ready:  bool,
	tab_x, tab_w:    f32,
	swipe_t:         f32,
	swipe_dir:       f32,
	swipe_from:      Screen,
}

app: App

WINDOW_TITLE :: "SABER"
TARGET_FPS :: 60
STATUS_SECONDS :: 6.0

main :: proc() {
	if shell_supervise() do return // this process was the shell supervisor; the real Saber ran as its child
	if !app.supervised && !platforms.single_instance() { // a supervised child: the supervisor holds the mutex
		return
	}
	platforms.crash_init(app.supervised)
	app.exe_dir = platforms.exe_directory()
	if app.exe_dir != "" do _ = os.set_working_directory(app.exe_dir)
	app.games_dir = path_join({app.exe_dir, "games"})
	app.roms_dir = path_join({app.exe_dir, "games_roms"})
	app.apps_dir = path_join({app.exe_dir, "apps"})
	app.movies_dir = path_join({app.exe_dir, "movies"})
	app.settings_path = path_join({app.exe_dir, "Saber.ini"})
	app.settings = settings_load(app.settings_path)
	app.screen = home_tab()
	app.selected_drive = 0
	app.swipe_t = 1

	app.in_shell = platforms.is_acting_as_shell()
	if app.in_shell {
		// at login the display stack may still be settling
		time.sleep(800 * time.Millisecond)
	}
	rl.SetTraceLogLevel(.WARNING)
	// hidden until the splash is drawn, otherwise Windows shows a blank white window while loading
	platforms.hw_gl_prepare_driver() // before any GL context: see platforms/windows.odin
	rl.SetConfigFlags({.VSYNC_HINT, .WINDOW_ALWAYS_RUN, .MSAA_4X_HINT, .WINDOW_HIDDEN})
	rl.InitWindow(1280, 720, WINDOW_TITLE)
	rl.SetExitKey(.KEY_NULL)
	rl.SetTargetFPS(TARGET_FPS)
	rl.ToggleBorderlessWindowed()
	apply_ui_theme(app.settings.ui_theme)
	font_init()
	draw_splash("Starting")
	rl.ClearWindowState({.WINDOW_HIDDEN})
	platforms.restore_after_child()
	draw_splash("Starting")
	rl.InitAudioDevice()
	draw_splash("Loading theme")
	theme_init()
	platforms.xinput_init()
	platforms.gamebar_guide_block(!app.settings.guide_gamebar) // the Xbox button is Saber's Home

	draw_splash("Loading plugins")
	plugins_init()
	media_watch_start()
	draw_splash("Scanning drives and library")
	rescan_all()
	play_disc_from_args()
	autostart_app_on_login()
	gamedata_sync() // Games/ from the plugin repos, at most every GAMEDATA_SYNC_HOURS

	for !app.quit {
		if rl.WindowShouldClose() && !app.in_shell do break // Alt+F4; ignored as a shell so the session never ends on a black screen
		// global: runs in every scene
		platforms.keep_fullscreen()
		poll_drive_changes() // detection; scans wait for the Menu scene
		drive_scan_update()
		install_update()
		vault_update()
		vault_art_update()
		downloads_update()
		batches_update()
		bios_job_poll()
		scene_fade_update()
		channels_update() // starts / stops channels (switches the scene), feeds channel music
		style_update() // Style_Set requests (wallpaper / music / UI shaders / palette)
		fx_watch_update() // UI shader reloads: requested, or theme files edited
		scene_update()
		if rl.IsKeyPressed(.F11) do rl.ToggleBorderlessWindowed()
		input_poll()
		online_update()
		app_store_update()
		channel_store_update()
		update_poll()
		handle_app_input()

		scene_draw(f32(rl.GetScreenWidth()), f32(rl.GetScreenHeight()))
		free_all(context.temp_allocator)
	}

	install_shutdown()
	vault_shutdown()
	downloads_shutdown()
	batches_shutdown()
	bios_job_cancel()
	drive_scan_shutdown()
	bios_art_unload()
	drive_ghosts_clear()
	unload_all_games()
	unload_all_apps()
	unload_all_movies()
	app_store_shutdown()
	channels_shutdown()
	online_shutdown()
	plugins_shutdown()
	font_shutdown()
	explorer_shutdown()
	theme_shutdown()
	rl.CloseAudioDevice()
	rl.CloseWindow()
	platforms.gamebar_guide_block(false) // the user's Game Bar setting back
	if app.restart do platforms.restart_self(app.supervised)
}

// `Saber.exe --play-disc F` boots the console disc in F: right away;
// `Saber.exe --play-rom F:\game.nes` the ROM game at that path (drive or library);
// `Saber.exe --play-game "APP\games\<Game>"` a GAMES tab game by its folder or title.
play_disc_from_args :: proc() {
	args := os.args
	// --channel <folder>: open that channel (APP/channels/<folder>) right away
	for i in 1 ..< len(args) - 1 {
		if args[i] != "--channel" do continue
		for ch, ci in chan.list do if eq_fold(ch.folder, args[i + 1]) do chan.start_req = ci
		if chan.start_req < 0 do set_status("No channel %s", args[i + 1])
	}
	for i in 1 ..< len(args) - 1 {
		// --play-game <folder | folder name | title>: a GAMES tab game (APP\games\<Game>)
		if args[i] == "--play-game" && args[i + 1] != "" {
			key :: proc(p: string) -> string {
				full, _ := filepath.abs(p, context.temp_allocator)
				full, _ = strings.replace_all(full, "/", "\\", context.temp_allocator)
				return strings.trim_right(full, "\\")
			}
			want := key(args[i + 1])
			for &g, gi in app.library_games {
				if eq_fold(key(g.root), want) || eq_fold(filepath.base(key(g.root)), args[i + 1]) || eq_fold(g.title, args[i + 1]) {
					app.selected_lib = gi
					activate_item(.Library, gi)
					return
				}
			}
			set_status("No game %s in the library", args[i + 1])
			continue
		}
		if args[i] == "--play-rom" && args[i + 1] != "" {
			for &g, gi in app.drive_games {
				if g.rom_path != "" && eq_fold(g.rom_path, args[i + 1]) {
					app.selected_drive = gi
					activate_item(.Main, gi)
					return
				}
			}
			for &g, gi in app.library_games {
				if g.rom_path != "" && eq_fold(g.rom_path, args[i + 1]) {
					app.selected_lib = gi
					activate_item(.Library, gi)
					return
				}
			}
			set_status("No ROM game at %s", args[i + 1])
			continue
		}
		if args[i] != "--play-disc" || args[i + 1] == "" do continue
		letter := args[i + 1][0] &~ 0x20
		for &g, gi in app.drive_games {
			if g.platform != .None && g.disc_letter == letter {
				app.selected_drive = gi
				activate_item(.Main, gi)
				return
			}
		}
		set_status("No playable disc in %c:", letter)
	}
}

// ---------------------------------------------------------------------------
// Shell supervisor: crash safety for the account shell, where a dead Saber leaves a black screen
// with nothing behind it. When Saber starts as the shell, that first process stays tiny (no
// window, no raylib) and runs the real Saber as a child with SUPERVISED_ARG. A child that dies
// abnormally is started again; three quick deaths in a row start the desktop instead.
// Exit code 0 = quit (the supervisor ends too), SUPERVISED_RESTART = "Restart Saber".

QUICK_CRASH_SEC :: 30
QUICK_CRASH_LIMIT :: 3

has_arg :: proc(name: string) -> bool {
	for a in os.args[1:] do if a == name do return true
	return false
}

// Runs the supervisor when Saber was started as the account shell. Returns true when
// this process was the supervisor (main should return), false to carry on as Saber.
shell_supervise :: proc() -> bool {
	if has_arg(platforms.SUPERVISED_ARG) {
		app.supervised = true
		return false
	}
	if !platforms.is_acting_as_shell() do return false
	if !platforms.single_instance() do return true

	// heap copies: the loop frees the temp allocator after every run
	exe := strings.clone(platforms.exe_full_path())
	dir := platforms.exe_directory()
	settings := settings_load(path_join({dir, "Saber.ini"}))
	if settings.shell_startup do platforms.run_startup_programs(exe)

	// pass the first start's arguments on (e.g. --play-disc), never after a crash
	extra := strings.builder_make()
	for a in os.args[1:] do fmt.sbprintf(&extra, " %s", platforms.quote_arg(a))
	first_args := strings.to_string(extra)

	quick_crashes := 0
	first := true
	for {
		cmd := fmt.tprintf("\"%s\" %s%s", exe, platforms.SUPERVISED_ARG, first ? first_args : "")
		first = false
		started := time.tick_now()
		pi, ok := platforms.spawn_process(exe, cmd, dir)
		if !ok {
			platforms.crash_log_line("Supervisor: couldn't start Saber (error %d); starting Explorer", platforms.last_error())
			platforms.open_desktop()
			return true
		}
		code := platforms.proc_wait(platforms.proc_handle(pi))
		platforms.proc_release(pi)
		free_all(context.temp_allocator)

		if code == 0 || platforms.shutting_down() do return true
		if code == platforms.SUPERVISED_RESTART {
			quick_crashes = 0
			continue
		}
		lived := time.duration_seconds(time.tick_since(started))
		quick_crashes = lived < QUICK_CRASH_SEC ? quick_crashes + 1 : 1
		platforms.crash_log_line("Supervisor: Saber ended with code 0x%08X after %.0f s", code, lived)
		if quick_crashes >= QUICK_CRASH_LIMIT {
			platforms.crash_log_line("Supervisor: Saber keeps crashing; starting Explorer instead")
			platforms.open_desktop()
			return true
		}
		platforms.sleep_ms(500)
	}
}

set_status :: proc(format: string, args: ..any) {
	app.status = fmt.bprintf(app.status_buf[:], format, ..args)
	app.status_at = rl.GetTime()
}

DRIVE_SETTLE_SEC :: 0.6

poll_drive_changes :: proc() {
	mask := platforms.current_drive_mask()
	now := rl.GetTime()
	if mask != app.drive_mask {
		portable := portable_drive_mask(mask)
		app.jump_mask |= portable &~ app.portable_mask
		if gone := app.portable_mask &~ mask; gone != 0 do drive_notice_removed(.Drive, gone)
		app.portable_mask = portable
		app.drive_mask = mask
		app.drive_rescan_at = now + DRIVE_SETTLE_SEC
		set_status("Drive change detected…")
	}
	{
		if sig := optical_media_signature(); sig != app.media_sig {
			app.media_sig = sig
			discs := disc_presence_mask()
			app.jump_mask |= discs &~ app.disc_mask
			if gone := app.disc_mask &~ discs; gone != 0 do drive_notice_removed(.Disc, gone)
			app.disc_mask = discs
			app.drive_scan_kind = .Disc
			app.drive_rescan_at = now + DRIVE_SETTLE_SEC
			set_status("Disc change detected…")
		}
	}
	if app.drive_rescan_at != 0 && now >= app.drive_rescan_at && scene == .Menu { // a channel defers scans (and their plugin hooks)
		app.drive_rescan_at = 0
		drive_scan_start(app.drive_scan_kind)
		app.drive_scan_kind = .Drive
	}
}

// One startup frame between blocking load steps: title, accent bar, current step.
draw_splash :: proc(step: string) {
	w := f32(rl.GetScreenWidth())
	h := f32(rl.GetScreenHeight())
	cy := h * 0.5
	title_size: f32 = 96
	tw := measure_t("SABER", title_size)
	x := (w - tw) * 0.5

	rl.BeginDrawing()
	rl.ClearBackground(COL_BG)
	rl.DrawRectangleGradientV(0, 0, i32(w), i32(h), with_alpha(COL_SHADE, 0), with_alpha(COL_SHADE, 120))
	rl.DrawRectangleRounded({x - 30, cy - 52, 8, 84}, 1, 4, COL_ACCENT)
	draw_t("SABER", x, cy - 58, title_size, COL_TEXT)
	draw_t_center(step, w * 0.5, cy + 60, 22, COL_MUTED)
	rl.EndDrawing()
	free_all(context.temp_allocator)
}

// Startup scans drives inline (behind the splash); a Y rescan uses the drive-scan worker.
rescan_all :: proc(drives_async := false) {
	unload_all_apps()
	unload_all_movies()
	clear(&app.shell_apps)
	clear(&app.movies)
	rescan_library()
	if !drives_async {
		for &g in app.drive_games do game_unload_art(&g)
		clear(&app.drive_games)
		scan_portable_drives(&app.drive_games)
		group_discs(&app.drive_games)
	}
	scan_apps(&app.shell_apps, app.apps_dir)
	scan_movies(&app.movies, app.movies_dir)
	channels_scan()
	for s in Screen.Main ..= Screen.Apps do clamp_selection(s)
	app.drive_mask = platforms.current_drive_mask()
	app.portable_mask = portable_drive_mask(app.drive_mask)
	app.disc_mask = disc_presence_mask()
	app.media_sig = optical_media_signature()
	app.drive_rescan_at = 0
	update_scan_message()
	if drives_async {
		drive_scan_start(.Drive)
	} else {
		plugins_discs_changed()
	}
}

// PC games (games/) and installed discs / ROMs (games_roms/), keeping the selection on the same game.
rescan_library :: proc() {
	emu_scan_cores() // whether Xbox games are the core's or the xemu app's (platform_external)
	keep := ""
	if sel := app.selected_lib; sel >= 0 && sel < len(app.library_games) do keep = fmt.tprint(app.library_games[sel].root)
	for &g in app.library_games do game_unload_art(&g)
	clear(&app.library_games)
	scan_library(&app.library_games, app.games_dir)
	scan_library_roms(&app.library_games, app.roms_dir)
	group_discs(&app.library_games)
	for g, i in app.library_games do if keep != "" && g.root == keep do app.selected_lib = i
	clamp_selection(.Library)
}

// Keeps a grid's selection on one of its items after the list changed.
clamp_selection :: proc(s: Screen) {
	sel := grid_selection(s)
	sel^ = clamp(sel^, 0, max(0, grid_count(s) - 1))
}

update_scan_message :: proc() {
	app.scan_message = fmt.bprintf(app.scan_buf[:], "%d inserted  ·  %d games  ·  %d movies  ·  %d apps",
		len(app.drive_games), len(app.library_games), len(app.movies), len(app.shell_apps))
}

unload_all_games :: proc() {
	for &g in app.drive_games do game_unload_art(&g)
	for &g in app.library_games do game_unload_art(&g)
}

power_blocking :: proc() -> bool {
	return app.power_open || app.power_t > 0.08
}

draw_menus :: proc(w, h: f32) {
	draw_screens(w, h)
	draw_header(w)
	draw_footer(w, h)
}

// A modal is on screen (fading in or out included).
dialog_visible :: proc() -> bool {
	return plugin_dialog_open() || modal_visible(app.power_open, app.power_t) || modal_visible(emu_menu.open, emu_menu.t) ||
		modal_visible(game_menu.open, game_menu.t) || modal_visible(device_menu.open, device_menu.t) || modal_visible(mods_menu.open, mods_menu.t) || modal_visible(home_menu.open, home_menu.t) || modal_visible(app_menu.open, app_menu.t) ||
		modal_visible(bios_menu.open, bios_menu.t) || modal_visible(explorer.open, explorer.t) || modal_visible(pview.open, pview.t) ||
		modal_visible(chan.preview, chan.preview_t)
}

input_locked :: proc() -> bool {
	return power_blocking() || app.swipe_t < 1 || input.mouse_eaten
}

open_power_dialog :: proc() {
	app.power_open = true
	app.power_sel = 0
	app.power_confirm = .Cancel
	sfx_click()
}

handle_app_input :: proc() {
	if scene_fading() { // nothing reacts mid-transition
		eat_input()
		input.mouse_eaten = true
		return
	}
	if game_menu_update() {
		eat_input()
		return
	}
	if p, ok := app.pending_open.?; ok {
		app.pending_open = nil
		activate_item(Screen(p[0]), p[1])
		eat_input()
		return
	}
	if plugin_view_play_pending() || vault_play_pending() {
		eat_input()
		return
	}
	// The front modal takes the frame's input, and (except the power dialog and the dropdown,
	// which share the screen's mouse) the mouse too, so a click can't reach a card below.
	modal: proc()
	mouse := true
	switch {
	case emu_menu.open:        modal = emu_menu_input
	case plugin_dialog_open(): modal = handle_plugin_dialog_input
	case pview.open:           modal = plugin_view_input
	case power_blocking():     modal, mouse = handle_power_input, false
	case channel_running() && device_menu.open: modal = device_menu_input // Vault_Device
	case channel_running():    modal, mouse = channel_input, false
	case app.swipe_t < 1:      return
	case chan.preview:         modal = channel_preview_input
	case game_menu.open:       modal = game_menu_input
	case device_menu.open:     modal = device_menu_input
	case mods_menu.open:       modal = mods_menu_input
	case home_menu.open:       modal = home_menu_input
	case app_menu.open:        modal = app_menu_input
	case explorer.open:        modal = explorer_input
	case bios_menu.open:       modal = bios_menu_input
	case drives_menu.open:     modal = drives_menu_input
	case tabs_menu.open:       modal = tabs_menu_input
	case bkg_picker.open:      modal = bkg_picker_input
	case fxm.open:             modal = fx_menu_input
	case app.dropdown_open:    modal, mouse = handle_dropdown_input, false
	}
	if modal != nil {
		modal()
		eat_input()
		if mouse do input.mouse_eaten = true // also on the frame it closes
		return
	}
	handled := true
	switch {
	case app.screen == .Main && (input.select || rl.IsKeyPressed(.BACKSPACE)): home_menu_open() // Select / Backspace on Home: options; Start = power
	case input.power: open_power_dialog()
	case input.menu_l || input.menu_r: cycle_screen(input.menu_l ? -1 : 1)
	case input.cancel && app.screen == .Plugins && (app.plugin_focus == 1 || app.plugin_page == 1):
		if app.plugin_page == 1 do app.plugin_page = 0
		else do app.plugin_focus = 0
		sfx_back()
	case input.cancel && app.screen == .Apps && app.apps_page == 1: apps_toggle_page()
	case input.cancel && app.screen == .Channels && app.channels_page == 1: channels_toggle_page()
	case input.cancel && app.screen == .Library && lib_rail.focus:
		lib_rail.focus = false // back to the grid
		sfx_back()
	case input.cancel && app.screen == .Settings && !settings_on_rail(): settings_rail_enter() // B: rows -> sections -> Home
	case input.cancel:
		if app.screen != home_tab() {
			sfx_back()
			go_screen(home_tab())
		}
	case:
		handled = false
	}
	if handled {
		eat_input()
		return
	}
	if input.extra && app.screen == .Plugins {
		plugins_toggle_page()
	} else if input.extra && app.screen == .Apps {
		apps_toggle_page()
	} else if input.extra && app.screen == .Channels {
		channels_toggle_page()
	} else if input.extra && app.screen == .Library && len(app.library_games) > 0 {
		lib_rail_toggle() // Y = platform filter rail; Rescan lives in the actions menu
	} else if input.extra && app.screen != .Settings { // Settings: Y = next section
		rescan_all(drives_async = true)
		set_status("Rescanned drives, library, movies and apps")
		sfx_click()
	}
	switch app.screen {
	case .Main:
		if len(app.drive_games) > 0 {
			if cols := home_grid_cols(); cols > 0 {
				nav_grid(&app.selected_drive, len(app.drive_games), cols)
			} else {
				if input.left && app.selected_drive > 0 {
					app.selected_drive -= 1
					sfx_click()
				}
				if input.right && app.selected_drive < len(app.drive_games) - 1 {
					app.selected_drive += 1
					sfx_click()
				}
			}
			if input.confirm {
				activate_item(.Main, app.selected_drive)
			} else if input.action {
				game_menu_open(.Main, app.selected_drive)
			}
		}
	case .Library: handle_library_input()
	case .Movies, .Apps:
		if app.screen == .Apps && app.apps_page == 1 {
			handle_app_store_input()
			break
		}
		sel := grid_selection(app.screen)
		nav_grid(sel, grid_count(app.screen), grid_layout(app.screen).cols)
		if input.confirm {
			activate_item(app.screen, sel^)
		} else if input.action && app.screen == .Apps && len(app.shell_apps) > 0 {
			app_menu_open(sel^)
		}
	case .Channels: handle_channels_input()
	case .Plugins: handle_plugins_input()
	case .Settings: handle_settings_input()
	}
}

Power_Action :: enum {
	Cancel,
	Quit,
	Quit_To_Desktop,
	Log_Out,
	Restart,
	Shut_Down,
}

POWER_LABELS := [Power_Action]string {
	.Cancel          = "Cancel",
	.Quit            = "Quit Saber",
	.Quit_To_Desktop = "Quit to Desktop",
	.Log_Out         = "Log Out",
	.Restart         = "Restart",
	.Shut_Down       = "Shut Down",
}

// As the account shell there is no desktop to fall back to, so "quit" starts Explorer.
// Log out / restart / shut down are only offered when Saber runs on login (autorun or shell).
power_actions :: proc() -> []Power_Action {
	@(static) shell := [?]Power_Action{.Quit_To_Desktop, .Log_Out, .Restart, .Shut_Down}
	@(static) autorun := [?]Power_Action{.Cancel, .Quit, .Log_Out, .Restart, .Shut_Down}
	@(static) standalone := [?]Power_Action{.Cancel, .Quit}
	if app.in_shell do return shell[:]
	return app.settings.launch_mode == .Standalone ? standalone[:] : autorun[:]
}

POWER_ICONS := [Power_Action]Menu_Icon {
	.Cancel          = .Close,
	.Quit            = .Power,
	.Quit_To_Desktop = .Desktop,
	.Log_Out         = .Log_Out,
	.Restart         = .Restart,
	.Shut_Down       = .Power,
}

// One per power_labels row.
power_icons :: proc() -> []Menu_Icon {
	@(static) icons: [len(Power_Action)]Menu_Icon
	if app.power_confirm != .Cancel {
		icons[0] = .Close
		icons[1] = POWER_ICONS[app.power_confirm]
		return icons[:2]
	}
	actions := power_actions()
	for a, i in actions do icons[i] = POWER_ICONS[a]
	return icons[:len(actions)]
}

power_labels :: proc() -> []string {
	@(static) labels: [len(Power_Action)]string
	if app.power_confirm != .Cancel {
		labels[0] = "Cancel"
		labels[1] = POWER_LABELS[app.power_confirm]
		return labels[:2]
	}
	actions := power_actions()
	for a, i in actions do labels[i] = POWER_LABELS[a]
	return labels[:len(actions)]
}

handle_power_input :: proc() {
	if !app.power_open do return
	nav_list(&app.power_sel, len(power_labels()))
	if input.cancel && app.power_confirm != .Cancel {
		cancel_power_confirm()
		return
	}
	if input.cancel || input.power {
		app.power_open = false
		sfx_back()
		return
	}
	if input.confirm do apply_power_choice()
}

cancel_power_confirm :: proc() {
	for a, i in power_actions() {
		if a == app.power_confirm do app.power_sel = i
	}
	app.power_confirm = .Cancel
	sfx_back()
}

apply_power_choice :: proc() {
	if pending := app.power_confirm; pending != .Cancel {
		if app.power_sel == 0 {
			cancel_power_confirm()
			return
		}
		app.power_confirm = .Cancel
		run_power_action(pending)
		return
	}
	actions := power_actions()
	if app.power_sel < 0 || app.power_sel >= len(actions) do return
	action := actions[app.power_sel]
	#partial switch action {
	case .Log_Out, .Restart, .Shut_Down:
		app.power_confirm = action
		app.power_sel = 0 // default to Cancel
		sfx_click()
		return
	}
	run_power_action(action)
}

run_power_action :: proc(action: Power_Action) {
	switch action {
	case .Cancel:
		app.power_open = false
		sfx_back()
	case .Quit: app.quit = true
	case .Quit_To_Desktop:
		platforms.open_desktop()
		app.quit = true
	case .Log_Out:
		if !platforms.system_logoff() {
			set_status("Could not log off")
			app.power_open = false
		}
	case .Restart:
		if !platforms.system_restart() {
			set_status("Could not restart")
			app.power_open = false
		}
	case .Shut_Down:
		if !platforms.system_shutdown() {
			set_status("Could not shut down")
			app.power_open = false
		}
	}
}

grid_count :: proc(s: Screen) -> int {
	#partial switch s {
	case .Main:    return len(app.drive_games)
	case .Library: return len(app.library_games)
	case .Movies:  return len(app.movies)
	case .Apps:    return len(app.shell_apps)
	}
	return 0
}

grid_selection :: proc(s: Screen) -> ^int {
	#partial switch s {
	case .Main:    return &app.selected_drive
	case .Library: return &app.selected_lib
	case .Movies:  return &app.selected_movie
	}
	return &app.selected_app
}

// Mouse clicks arrive while drawing (inside scissor clips, the swipe camera, or a glass
// capture's render texture); a game or player runs its own frame loop, so it must start
// from handle_app_input instead, with nothing of this frame's drawing still active.
queue_activate :: proc(s: Screen, i: int) {
	app.pending_open = [2]int{int(s), i}
}

activate_item :: proc(s: Screen, i: int) {
	if input_locked() || i < 0 || i >= grid_count(s) do return
	#partial switch s {
	case .Main, .Library:
		g := s == .Main ? &app.drive_games[i] : &app.library_games[i]
		if len(g.discs) > 0 {
			disc_pick_open(s, i) // a multi-disc game: which disc?
		} else {
			play_game(g)
		}
	case .Movies:
		m := &app.movies[i]
		if ok, err := movie_launch(m); !ok {
			set_status("%s", err)
		} else {
			set_status("Finished %s", m.title)
		}
	case .Apps:
		a := &app.shell_apps[i]
		ok, detached, err := shell_app_launch(a)
		if !ok {
			set_status("%s", err)
		} else if detached {
			set_status("%s is still running in the background", a.title)
		} else {
			set_status("Closed %s", a.title)
		}
	}
}

play_game :: proc(g: ^Game) {
	if g.bios_dir != "" {
		bios_menu_open(g)
		return
	}
	if install_busy_with(g) {
		set_status("Installing %s  ·  wait for it to finish, or cancel it from the actions menu (X)", g.title)
		sfx_back()
		return
	}
	consoles.n3ds_unload() // its jingle must not play over the game
	if ok, err := game_launch(g); !ok {
		// an external emulator's failure is often its own message the player never saw: an alert (the
		// Vita3K, RPCS3, Xenia, Eden and shadPS4 cores give their reasons the same way, too long for the status line)
		if platform_external(g.platform) || game_is_steam(g) || g.platform == .VITA || g.platform == .PS3 || g.platform == .X360 || g.platform == .SWITCH || g.platform == .PS4 do alert(fmt.tprintf("%s didn't start", g.title), err)
		else do set_status("%s", err)
	} else {
		set_status("Played %s  ·  %s total", g.title, format_playtime(g.playtime_seconds))
	}
}

// ======== scene ========

// Scenes: what the main loop runs besides the global systems.
//
//   GLOBAL (every scene): input, HTTP callbacks, install / BIOS / app store / update jobs,
//          drive *detection* (masks, removal notices), plugin dialogs, the install / drive cards.
//   Menu:    the tabs and their modals, glass wallpaper capture, theme music, wallpaper / music
//            autochange, drive *scans* and the plugin hooks they fire.
//   Channel: the running channel, its Home menu, its plugin views / dialogs, its music.
//
// While a channel runs, a disc or drive change is only noted: the scan (and on_disc / on_scan)
// starts once the Menu is back, and plugins' dialogs wait there too. The Menu keeps everything
// loaded, so coming back is instant.

Scene :: enum {
	Menu,
	Channel,
}

scene: Scene

scene_switch :: proc(next: Scene) {
	if next == scene do return
	// leave
	switch scene {
	case .Menu:
		if theme.has_music do rl.PauseMusicStream(theme.music)
		consoles.n3ds_unload()
	case .Channel:
	}
	scene = next
	// enter
	switch next {
	case .Menu:
		// theme music comes back through theme_update; deferred drive scans start in poll_drive_changes
		if theme.has_music && !chan.has_music && !explorer.has_music do rl.ResumeMusicStream(theme.music)
	case .Channel:
	}
	eat_input()
}

// The scene's per-frame updates (before input).
scene_update :: proc() {
	if scene == .Channel && !channel_running() {
		channel_music_stop()
		scene_switch(.Menu) // e.g. a restart whose channel failed to load
	}
	switch scene {
	case .Menu:
		theme_update()
		autochange_update()
		consoles.n3ds_update(n3ds_focused(), app.settings.volume)
	case .Channel:
	}
}

scene_draw :: proc(w, h: f32) {
	switch scene {
	case .Menu:    draw_menu_scene(w, h)
	case .Channel: draw_channel_scene(w, h)
	}
}

draw_menu_scene :: proc(w, h: f32) {
	// Glass backdrops: the wallpaper for menu panels, and under a dialog the menus too. Whatever
	// was captured is copied to the screen instead of being drawn a second time (a shader
	// wallpaper renders once per frame).
	update_swipe()
	captured, under_dialog := false, false
	if glass_capture_begin(w, h) {
		draw_wallpaper(w, h)
		glass_capture_end(.Wall)
		captured = true
		if dialog_visible() {
			glass_capture_begin(w, h)
			draw_menus(w, h)
			glass_capture_end(.Over)
			under_dialog = true
		}
	}

	rl.BeginDrawing()
	if captured {
		glass_draw_scene()
	} else {
		draw_wallpaper(w, h)
	}
	if !under_dialog do draw_menus(w, h)
	glass.source = under_dialog ? .Over : .Wall
	toast_lift = 0
	draw_drive_scan_card(w, h)
	draw_install_card(w, h)
	draw_download_card(w, h)
	draw_batch_card(w, h)
	draw_power_dialog(w, h)
	draw_game_menu(w, h)
	draw_device_menu(w, h)
	draw_mods_menu(w, h)
	draw_home_menu(w, h)
	draw_app_menu(w, h)
	draw_bios_menu(w, h)
	draw_file_explorer(w, h)
	draw_channel_preview(w, h)
	draw_plugin_view(w, h)
	draw_plugin_dialog(w, h)
	emu_menu_draw(w, h)
	draw_vcursor_hint(w)
	glass.source = .Wall
	draw_scene_fade(w, h)
	rl.EndDrawing()
}

// Something glassy is drawn over the channel: its frame is captured as their backdrop.
channel_overlay_visible :: proc() -> bool {
	return modal_visible(chan.menu_open, chan.menu_t) || modal_visible(pview.open, pview.t) || plugin_dialog_open() ||
		modal_visible(device_menu.open, device_menu.t) || modal_visible(install.running, install.card_t) || modal_visible(download_running() != nil, dl_card.t) || batch_card_visible() ||
		drive_scan.card_t >= 0.02 || drive_notice.at > 0 && rl.GetTime() - drive_notice.at < DRIVE_NOTICE_SEC
}

draw_channel_scene :: proc(w, h: f32) {
	// no wallpaper capture: the channel covers the whole window
	under := false
	if channel_overlay_visible() && glass_capture_begin(w, h) {
		draw_channel_frame(w, h)
		glass_capture_end(.Over)
		under = true
	}
	rl.BeginDrawing()
	if under do glass_draw_scene()
	else do draw_channel_frame(w, h)
	glass.source = .Over
	draw_scene_toast(w, h)
	toast_lift = 0
	draw_drive_scan_card(w, h)
	draw_install_card(w, h)
	draw_download_card(w, h)
	draw_batch_card(w, h)
	draw_device_menu(w, h)
	if device_menu.open do draw_hints(w, h, DEVICE_HINTS)
	draw_plugin_view(w, h)
	draw_plugin_dialog(w, h)
	draw_channel_menu(w, h)
	draw_vcursor_hint(w)
	glass.source = .Wall
	draw_scene_fade(w, h)
	rl.EndDrawing()
}

// The status line has no footer inside a channel: a small pill at the top instead.
draw_scene_toast :: proc(w, h: f32) {
	age := rl.GetTime() - app.status_at
	if app.status == "" || age >= STATUS_SECONDS do return
	a := clamp(f32(STATUS_SECONDS - age), 0, 1) * clamp(f32(age) * 6, 0, 1)
	tw := min(measure_t(app.status, 17), w - PAD * 4)
	r := rl.Rectangle{(w - tw) * 0.5 - 20, 18, tw + 40, 38}
	rl.DrawRectangleRounded(r, 1, 12, with_alpha(rl.BLACK, u8(170 * a)))
	draw_t_fit(app.status, r.x + 20, r.y + 10, tw, 17, with_alpha(rl.WHITE, u8(255 * a)), false)
}

// ---------------------------------------------------------------------------
// Fade: a very short fade to black; the load work (scripts, on_start / on_close) runs while the
// screen is fully black, then it fades back in. Input is held during the whole thing.

FADE_OUT_SEC :: 0.12
FADE_IN_SEC :: 0.2

scene_fade: struct {
	t:     f32, // 0 = clear, 1 = black
	out:   bool, // fading out toward running `run`
	shown: bool, // a fully black frame has been presented
	run:   proc(arg: int),
	arg:   int,
	hold:  f32, // seconds to stay black after run (before fading in)
}

// Fades out, runs run(arg) on black, fades in. false = a fade is already going (try again later).
scene_fade_run :: proc(run: proc(arg: int), arg: int, hold: f32 = 0) -> bool {
	if scene_fade.run != nil || scene_fade.hold > 0 do return false
	scene_fade.run, scene_fade.arg = run, arg
	scene_fade.hold = hold
	scene_fade.out, scene_fade.shown = true, false
	return true
}

scene_fading :: proc() -> bool {
	return scene_fade.run != nil || scene_fade.t > 0 || scene_fade.hold > 0
}

// Start of the frame, before channels_update.
scene_fade_update :: proc() {
	dt := min(rl.GetFrameTime(), 1.0 / 30) // a slow load mustn't swallow the fade-in
	if scene_fade.out {
		scene_fade.t = min(1, scene_fade.t + dt / FADE_OUT_SEC)
		if scene_fade.t >= 1 && scene_fade.shown {
			run, arg := scene_fade.run, scene_fade.arg
			scene_fade.out = false
			run(arg)
			scene_fade.run = nil
		}
	} else if scene_fade.hold > 0 {
		scene_fade.hold -= dt
	} else if scene_fade.t > 0 {
		scene_fade.t = max(0, scene_fade.t - dt / FADE_IN_SEC)
	}
}

// Last thing drawn in a frame.
draw_scene_fade :: proc(w, h: f32) {
	if scene_fade.t <= 0 do return
	rl.DrawRectangle(0, 0, i32(w), i32(h), with_alpha(rl.BLACK, u8(255 * scene_fade.t)))
	if scene_fade.t >= 1 do scene_fade.shown = true
}

// ---------------------------------------------------------------------------
// Watchdog: a channel's Lua that runs too long in one call is stopped instead of freezing Saber.

LUA_MASKCOUNT :: 1 << 3
LUA_WATCH_COUNT :: 100_000 // instructions between checks
LUA_WATCH_LIMIT :: 5 * time.Second

lua_watch: struct {
	L:     ^lua_State,
	start: time.Tick,
	on:    bool,
}

// Arms the watchdog for a call into L (the running channel's state, or any state with always).
lua_watch_begin :: proc(L: ^lua_State, always := false) {
	if L == nil || (L != chan.L && !always) do return
	lua_watch.L = L
	lua_watch.start = time.tick_now()
	lua_watch.on = true
}

lua_watch_end :: proc() {
	lua_watch.on = false
}

lua_watch_install :: proc(L: ^lua_State) {
	lua_sethook(L, lua_watch_hook, LUA_MASKCOUNT, LUA_WATCH_COUNT)
}

lua_watch_hook :: proc "c" (L: ^lua_State, ar: rawptr) {
	context = runtime.default_context()
	if !lua_watch.on || lua_watch.L != L do return
	if time.tick_since(lua_watch.start) < LUA_WATCH_LIMIT do return
	lua_watch.on = false
	lua_pushstring(L, "stopped: the script didn't respond for 5 seconds")
	lua_error(L)
}

// ======== launch_splash ========

// Console-style hand-off: the focused cover zooms to the middle over a backdrop
// blurred from its own art, then idles there until the game is ready. PC games
// hide Saber once they have a window (no desktop flash); emulated games fade the
// splash off their first frames.

SPLASH_IN_SEC :: 0.65
SPLASH_OUT_SEC :: 0.45
SPLASH_MAX_SEC :: 30.0 // a game that never shows a window: give up and hide like before

Launch_Splash :: struct {
	active:   bool,
	started:  f64,
	out_at:   f64, // != 0: fading away over the emulated game
	title:    string,
	box:      rl.Texture2D,
	has_box:  bool,
	from:     rl.Rectangle, // where the cover sat on screen when launched
	has_from: bool,
	ui:       rl.RenderTexture2D, // Saber as it looked at launch
	blur:     rl.RenderTexture2D, // tiny copy of the cover, stretched into the backdrop
	has_blur: bool,
}

splash: Launch_Splash
splash_focus_art: rl.Rectangle // art rect of the focused card, kept by draw_card

splash_begin :: proc(g: ^Game) {
	splash_end()
	w := f32(rl.GetScreenWidth())
	h := f32(rl.GetScreenHeight())
	splash = {
		active   = true,
		title    = g.title,
		box      = g.box,
		has_box  = g.has_box,
		from     = splash_focus_art,
		has_from = splash_focus_art.width > 0,
	}
	if splash.has_box && splash.has_from do splash.from = contain_rect(splash.box, splash.from)

	splash.ui = rl.LoadRenderTexture(i32(w), i32(h))
	eaten := input.mouse_eaten
	input.mouse_eaten = true // no hover or clicks while re-drawing the menu
	rl.BeginTextureMode(splash.ui)
	draw_wallpaper(w, h)
	draw_screens(w, h)
	draw_header(w)
	draw_footer(w, h)
	rl.EndTextureMode()
	input.mouse_eaten = eaten

	if splash.has_box do splash_make_blur()
	sfx_start()
	theme_pause_for_game()
	splash.started = rl.GetTime()
}

splash_end :: proc() {
	if !splash.active do return
	rl.UnloadRenderTexture(splash.ui)
	if splash.has_blur do rl.UnloadRenderTexture(splash.blur)
	splash = {}
}

splash_intro_done :: proc() -> bool {
	return rl.GetTime() - splash.started >= SPLASH_IN_SEC
}

// Blocks until the cover has landed; the idle frame stays up while the caller loads.
splash_play_intro :: proc() {
	for splash.active && !splash_intro_done() do splash_frame()
	splash_frame()
}

splash_frame :: proc() {
	w := f32(rl.GetScreenWidth())
	h := f32(rl.GetScreenHeight())
	rl.BeginDrawing()
	rl.ClearBackground(rl.BLACK)
	splash_draw(w, h, 1)
	rl.EndDrawing()
	free_all(context.temp_allocator)
}

// Drawn over an emulated game's first frames until it has faded away.
splash_draw_over_game :: proc(w, h: f32) {
	if !splash.active do return
	now := rl.GetTime()
	if splash.out_at == 0 do splash.out_at = now
	a := 1 - f32(now - splash.out_at) / SPLASH_OUT_SEC
	if a > 0 do splash_draw(w, h, a * a)
}

// Downscale in steps so the last one averages the whole cover instead of sampling a few texels.
splash_make_blur :: proc() {
	sizes := [?][2]i32{{128, 72}, {32, 18}, {12, 7}}
	prev: rl.RenderTexture2D
	for s, i in sizes {
		rt := rl.LoadRenderTexture(s[0], s[1])
		rl.SetTextureFilter(rt.texture, .BILINEAR)
		rl.BeginTextureMode(rt)
		rl.ClearBackground(rl.BLACK)
		dest := rl.Rectangle{0, 0, f32(s[0]), f32(s[1])}
		if i == 0 {
			rl.DrawTexturePro(splash.box, {0, 0, f32(splash.box.width), f32(splash.box.height)}, dest, {}, 0, rl.WHITE)
		} else {
			// render textures are stored upside down
			rl.DrawTexturePro(prev.texture, {0, 0, f32(prev.texture.width), -f32(prev.texture.height)}, dest, {}, 0, rl.WHITE)
		}
		rl.EndTextureMode()
		if i > 0 do rl.UnloadRenderTexture(prev)
		prev = rt
	}
	splash.blur = prev
	splash.has_blur = true
}

contain_rect :: proc(tex: rl.Texture2D, r: rl.Rectangle) -> rl.Rectangle {
	tw, th := f32(tex.width), f32(tex.height)
	if tw <= 0 || th <= 0 do return r
	s := min(r.width / tw, r.height / th)
	return {r.x + (r.width - tw * s) * 0.5, r.y + (r.height - th * s) * 0.5, tw * s, th * s}
}

lerp_rect :: proc(a, b: rl.Rectangle, t: f32) -> rl.Rectangle {
	return {
		a.x + (b.x - a.x) * t,
		a.y + (b.y - a.y) * t,
		a.width + (b.width - a.width) * t,
		a.height + (b.height - a.height) * t,
	}
}

splash_draw :: proc(w, h, alpha: f32) {
	now := rl.GetTime()
	t := clamp(f32(now - splash.started) / SPLASH_IN_SEC, 0, 1)
	e := ease_out(t)
	fade :: proc(c: rl.Color, a: f32) -> rl.Color {
		return with_alpha(c, u8(f32(c.a) * clamp(a, 0, 1)))
	}

	// Saber as it was, under the backdrop fading in
	if t < 1 && alpha >= 1 {
		uw, uh := f32(splash.ui.texture.width), f32(splash.ui.texture.height)
		rl.DrawTexturePro(splash.ui.texture, {0, 0, uw, -uh}, {0, 0, w, h}, {}, 0, rl.WHITE)
	}
	bg_a := clamp(t * 1.6, 0, 1) * alpha
	if splash.has_blur {
		bw, bh := f32(splash.blur.texture.width), f32(splash.blur.texture.height)
		zoom := 1.15 + 0.03 * math.sin(f32(now) * 0.3)
		dw, dh := w * zoom, h * zoom
		rl.DrawTexturePro(splash.blur.texture, {0, 0, bw, -bh}, {(w - dw) * 0.5, (h - dh) * 0.5, dw, dh}, {}, 0, fade(rl.WHITE, bg_a))
		rl.DrawRectangle(0, 0, i32(w), i32(h), fade(with_alpha(COL_SHADE, 150), bg_a))
	} else {
		rl.DrawRectangle(0, 0, i32(w), i32(h), fade(COL_BG, bg_a))
	}
	band := i32(h * 0.4)
	rl.DrawRectangleGradientV(0, i32(h) - band, i32(w), band, with_alpha(COL_SHADE, 0), fade(with_alpha(COL_SHADE, 200), bg_a))

	// the cover flies from its card to the middle, then breathes
	max_h := h * 0.56
	max_w := w * 0.5
	slot := rl.Rectangle{(w - max_w) * 0.5, h * 0.42 - max_h * 0.5, max_w, max_h}
	dest: rl.Rectangle
	if splash.has_box {
		dest = contain_rect(splash.box, slot)
	} else {
		dw := max_h / 1.4
		dest = {(w - dw) * 0.5, slot.y, dw, max_h}
	}
	if t >= 1 {
		s := 1 + 0.01 * math.sin(f32(now - splash.started - SPLASH_IN_SEC) * 1.6)
		cx, cy := dest.x + dest.width * 0.5, dest.y + dest.height * 0.5
		dest = {cx - dest.width * s * 0.5, cy - dest.height * s * 0.5, dest.width * s, dest.height * s}
	}
	from := splash.from
	if !splash.has_from {
		cx, cy := dest.x + dest.width * 0.5, dest.y + dest.height * 0.5
		from = {cx - dest.width * 0.4, cy - dest.height * 0.4, dest.width * 0.8, dest.height * 0.8}
	}
	r := lerp_rect(from, dest, e)
	cover_a := splash.has_from ? alpha : clamp(t * 2, 0, 1) * alpha
	shadow := rl.Rectangle{r.x - 10, r.y + 6, r.width + 20, r.height + 20}
	rl.DrawRectangleRounded(shadow, roundness(shadow, 18), 8, fade(rl.Color{0, 0, 0, 110}, cover_a * e))
	if splash.has_box {
		rl.DrawTexturePro(splash.box, {0, 0, f32(splash.box.width), f32(splash.box.height)}, r, {}, 0, fade(rl.WHITE, cover_a))
	} else {
		rl.DrawRectangleRounded(r, roundness(r, RADIUS), 8, fade(with_alpha(COL_TINT, 20), cover_a))
		draw_t_center("NO ART", r.x + r.width * 0.5, r.y + r.height * 0.5 - 8, 15, fade(COL_MUTED, cover_a))
	}

	// title and a quiet loader once it has landed
	ta := clamp((t - 0.45) / 0.55, 0, 1) * alpha
	ty := dest.y + dest.height + 34
	draw_t_center(splash.title, w * 0.5, ty, 32, fade(COL_TEXT, ta))
	for i in 0 ..< 3 {
		p := 0.5 + 0.5 * math.sin(f32(now) * 4 - f32(i) * 0.9)
		x := w * 0.5 + f32(i - 1) * 18
		rl.DrawCircleV({x, ty + 70}, 4, fade(COL_ACCENT, ta * (0.3 + 0.7 * p)))
	}
}

// ======== update ========

// Settings > "Check for updates": runs `SaberUpdater.exe --check` hidden on a
// worker thread; if a newer release exists, starts the updater with
// `-y --wait --restart` (it waits for us to exit, swaps the exes and relaunches
// Saber) and quits.

// updater_path, run_hidden_wait and start_updater are in platforms.

Update_State :: enum i32 {
	Idle,
	Checking,
	Up_To_Date,
	Available,
	Failed,
}

update_state: Update_State // read/written atomically
update_worker: ^thread.Thread

UPDATE_STATUS := [Update_State]string {
	.Idle       = "Check now",
	.Checking   = "Checking...",
	.Up_To_Date = "Up to date",
	.Available  = "Updating...",
	.Failed     = "Check failed",
}

update_get_state :: proc() -> Update_State {
	return Update_State(sync.atomic_load(cast(^i32)&update_state))
}

update_check_start :: proc() {
	if update_get_state() == .Checking || update_get_state() == .Available do return
	if !app.settings.online_mode {
		set_status("Online Mode is off")
		return
	}
	if !os.exists(platforms.updater_path()) {
		set_status("%s not found", filepath.base(platforms.updater_path()))
		sync.atomic_store(cast(^i32)&update_state, i32(Update_State.Failed))
		return
	}
	thread_end(&update_worker)
	sync.atomic_store(cast(^i32)&update_state, i32(Update_State.Checking))
	update_worker = thread.create_and_start(update_check_worker)
}

@(private = "file")
update_check_worker :: proc() {
	code, ok := platforms.run_hidden_wait(platforms.updater_path(), "--check")
	result := Update_State.Failed
	if ok && code == 0 do result = .Up_To_Date
	if ok && code == 10 do result = .Available
	sync.atomic_store(cast(^i32)&update_state, i32(result))
}

// Called once per frame from the main loop.
update_poll :: proc() {
	@(static) last := Update_State.Idle
	s := update_get_state()
	if s == last do return
	last = s
	#partial switch s {
	case .Up_To_Date: set_status("Saber is up to date")
	case .Failed: set_status("Update check failed (offline?)")
	case .Available:
		if !platforms.start_updater("-y --wait --restart") {
			set_status("Could not start %s", filepath.base(platforms.updater_path()))
			sync.atomic_store(cast(^i32)&update_state, i32(Update_State.Failed))
			return
		}
		set_status("Installing update, Saber will restart...")
		app.quit = true
	}
}
