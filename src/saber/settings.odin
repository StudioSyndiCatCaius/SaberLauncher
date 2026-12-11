package saber

import "core:fmt"
import "core:math/rand"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import rl "vendor:raylib"
import "platforms"

Launch_Mode :: platforms.Launch_Mode

LAUNCH_MODE_NAMES := [Launch_Mode]string {
	.Standalone = "Standalone",
	.Autorun    = "Autorun on Login",
	.Shell      = "Shellrun on Login",
}

LAUNCH_MODE_KEYS := [Launch_Mode]string {
	.Standalone = "standalone",
	.Autorun    = "autorun",
	.Shell      = "shell",
}

// What the emulation pause menu offers for save states. Read once per game (retro.save_mode),
// so it can only change between games, from the Settings tab.
Save_Mode :: enum {
	None,    // no states at all
	Suspend, // "Suspend": save + quit, resumed (once) on the next start
	Quick,   // one quicksave slot + Suspend
	Free,    // SAVE_SLOTS slots + Suspend
}

SAVE_MODE_NAMES := [Save_Mode]string {
	.None    = "None",
	.Suspend = "Suspend Only",
	.Quick   = "Quicksave",
	.Free    = "Free Save",
}

SAVE_MODE_KEYS := [Save_Mode]string {
	.None    = "none",
	.Suspend = "suspend",
	.Quick   = "quick",
	.Free    = "free",
}

Settings :: struct {
	launch_mode: Launch_Mode,
	ui_theme:    string,
	ui_shaders:  string, // themes/<name>/ the GUI element shaders come from ("" = default)
	bkg:         string,
	bgm:         string,
	font:        string,
	volume:      f32,
	bkg_opacity: f32, // 0.5 = default shading; higher shows more wallpaper
	online_mode: bool, // plugins may use the internet; off = killswitch
	plugins_off: string, // disabled plugin folder names, ';'-separated; takes effect on restart
	ignore_drives: u32, // bit per letter (A = bit 0): fixed drives skipped by the game scan
	plugin_dirs: string, // extra plugin folders, ';'-separated, relative to the exe; APP/plugins always loads
	save_mode:   Save_Mode,
	autostart_app: string, // apps .toml file name launched once per sign-in (Autorun / Shell modes)
	guide_gamebar: bool, // the Xbox button may open Windows' Game Bar (off: Saber turns that off while it runs)
	shell_startup: bool, // as the account shell, start the sign-in programs Explorer would (Run keys, Startup folders)
	banner_backdrop: int, // Home: vignette behind a live 3DS banner, 0 (off) .. BANNER_BACKDROP_MAX
	home_per_row: int, // Home: games per row before wrapping into a grid (0 = unlimited: one carousel row)
	hidden_tabs: bit_set[Screen], // header tabs turned off in Settings > Visible Tabs (never .Settings)
	platform_banner: Platform_Banner, // GAMES cards: where the platform strip sits (games_rail.odin)
	bkg_auto:    Auto_State, // wallpaper autochange (autochange.odin)
	bgm_auto:    Auto_State, // music autochange
}

settings_load :: proc(path: string) -> Settings {
	s := Settings{volume = 0.7, bkg_opacity = 0.5, font = "Arial", save_mode = .Suspend, shell_startup = true}
	if data, err := os.read_entire_file(path, context.allocator); err == nil {
		defer delete(data)
		text := string(data)
		ini_str(text, "ui_theme", &s.ui_theme)
		ini_str(text, "ui_shaders", &s.ui_shaders)
		ini_str(text, "bkg", &s.bkg)
		ini_str(text, "bgm", &s.bgm)
		ini_str(text, "font", &s.font, nonempty = true)
		ini_str(text, "plugin_dirs", &s.plugin_dirs)
		ini_str(text, "autostart_app", &s.autostart_app)
		ini_str(text, "plugins_off", &s.plugins_off)
		s.online_mode = ini_bool(text, "online", false)
		s.shell_startup = ini_bool(text, "shell_startup", true)
		s.guide_gamebar = ini_bool(text, "guide_gamebar", false)
		if v, found := ini_get(text, "ignore_drives"); found {
			for ch in transmute([]u8)v do if c := upper_byte(ch); c >= 'A' && c <= 'Z' do s.ignore_drives |= 1 << u32(c - 'A')
		}
		if v, found := ini_get(text, "save_states"); found {
			for key, m in SAVE_MODE_KEYS do if eq_fold(v, key) do s.save_mode = m
		}
		s.banner_backdrop = 2
		if v, found := ini_get(text, "banner_backdrop"); found {
			if n, ok := strconv.parse_int(v); ok do s.banner_backdrop = clamp(n, 0, BANNER_BACKDROP_MAX)
		}
		if v, found := ini_get(text, "home_per_row"); found {
			if n, ok := strconv.parse_int(v); ok do s.home_per_row = clamp(n, 0, HOME_PER_ROW_MAX)
		}
		if v, found := ini_get(text, "hidden_tabs"); found {
			for part in strings.split_iterator(&v, ";") {
				for key, sc in SCREEN_KEYS do if sc != .Settings && eq_fold(strings.trim_space(part), key) do s.hidden_tabs += {sc}
			}
		}
		if v, found := ini_get(text, "platform_banner"); found {
			for key, b in PLATFORM_BANNER_KEYS do if eq_fold(v, key) do s.platform_banner = b
		}
		if v, found := ini_get(text, "bkg_auto"); found do s.bkg_auto.mode = auto_parse(v)
		ini_str(text, "bkg_auto_period", &s.bkg_auto.period)
		ini_str(text, "bkg_auto_seen", &s.bkg_auto.seen)
		if v, found := ini_get(text, "bgm_auto"); found do s.bgm_auto.mode = auto_parse(v)
		ini_str(text, "bgm_auto_period", &s.bgm_auto.period)
		ini_str(text, "bgm_auto_seen", &s.bgm_auto.seen)
		if v, found := ini_get(text, "bkg_opacity"); found {
			if n, ok := strconv.parse_f32(v); ok do s.bkg_opacity = clamp(n, 0, 1)
		}
		if v, found := ini_get(text, "volume"); found {
			if n, ok := strconv.parse_f32(v); ok do s.volume = clamp(n, 0, 1)
		}
	}
	// The system (registry / autostart entry) is the source of truth; the ini value is informational.
	s.launch_mode = platforms.detect_launch_mode()
	return s
}

settings_save :: proc(path: string, s: Settings) {
	text := fmt.tprintf(
		"[saber]\nlaunch_mode=%s\nui_theme=%s\nui_shaders=%s\nbkg=%s\nbgm=%s\nfont=%s\nvolume=%.2f\nbkg_opacity=%.2f\nonline=%d\nplugins_off=%s\nplugin_dirs=%s\nignore_drives=%s\nsave_states=%s\nshell_startup=%d\nguide_gamebar=%d\nautostart_app=%s\nhome_per_row=%d\nbanner_backdrop=%d\nhidden_tabs=%s\nplatform_banner=%s\nbkg_auto=%s\nbkg_auto_period=%s\nbkg_auto_seen=%s\nbgm_auto=%s\nbgm_auto_period=%s\nbgm_auto_seen=%s\n",
		LAUNCH_MODE_KEYS[s.launch_mode],
		s.ui_theme,
		s.ui_shaders,
		s.bkg,
		s.bgm,
		s.font,
		s.volume,
		s.bkg_opacity,
		int(s.online_mode),
		s.plugins_off,
		s.plugin_dirs,
		drive_letters(s.ignore_drives),
		SAVE_MODE_KEYS[s.save_mode],
		int(s.shell_startup),
		int(s.guide_gamebar),
		s.autostart_app,
		s.home_per_row,
		s.banner_backdrop,
		hidden_tabs_string(s.hidden_tabs),
		PLATFORM_BANNER_KEYS[s.platform_banner],
		AUTO_CHANGE_KEYS[s.bkg_auto.mode], s.bkg_auto.period, s.bkg_auto.seen,
		AUTO_CHANGE_KEYS[s.bgm_auto.mode], s.bgm_auto.period, s.bgm_auto.seen,
	)
	_ = os.write_entire_file(path, text)
}

save_settings :: proc() {
	settings_save(app.settings_path, app.settings)
}

paths_equal :: platforms.paths_equal

SCREEN_KEYS := [Screen]string {
	.Main     = "home",
	.Library  = "games",
	.Movies   = "movies",
	.Apps     = "apps",
	.Channels = "channels",
	.Plugins  = "plugins",
	.Settings = "settings",
}

// "games;movies" (temp)
hidden_tabs_string :: proc(hidden: bit_set[Screen]) -> string {
	b := strings.builder_make(context.temp_allocator)
	for sc in hidden {
		if strings.builder_len(b) > 0 do strings.write_string(&b, ";")
		strings.write_string(&b, SCREEN_KEYS[sc])
	}
	return strings.to_string(b)
}

// Settings can never be hidden, so there is always somewhere to turn tabs back on.
tab_visible :: proc(s: Screen) -> bool {
	return s == .Settings || s not_in app.settings.hidden_tabs
}

// Home, or the first visible tab when Home is hidden.
home_tab :: proc() -> Screen {
	for sc in SCREEN_ORDER do if tab_visible(sc) do return sc
	return .Settings
}

// ======== tabs_menu ========

// Settings > Visible Tabs: checkbox list of header tabs. Settings is locked on.

tabs_menu: struct {
	open: bool,
	sel:  int,
	t:    f32,
}

tabs_menu_open :: proc() {
	tabs_menu.open = true
	tabs_menu.sel = 0
	tabs_menu.t = 0
	app.settings_focus = int(Settings_Row.Visible_Tabs)
	sfx_click()
}

tabs_menu_close :: proc() {
	tabs_menu.open = false
	sfx_back()
}

tabs_menu_toggle :: proc(i: int) {
	order := SCREEN_ORDER
	if i < 0 || i >= SCREEN_COUNT do return
	sc := order[i]
	if sc == .Settings {
		set_status("Settings is always visible")
		return
	}
	app.settings.hidden_tabs ~= {sc}
	save_settings()
	sfx_click()
}

tabs_menu_input :: proc() {
	toggle, close := check_modal_input(&tabs_menu.sel, SCREEN_COUNT)
	if close do tabs_menu_close()
	else if toggle do tabs_menu_toggle(tabs_menu.sel)
}

tabs_menu_draw :: proc(w, h: f32) {
	if !modal_fade(&tabs_menu.t, tabs_menu.open, 18) do return
	rows: [SCREEN_COUNT]Check_Row
	for sc, i in SCREEN_ORDER do rows[i] = {sc == .Settings ? "SETTINGS  (always visible)" : TAB_LABELS[sc], tab_visible(sc), sc == .Settings}
	toggle, close := draw_check_modal("vistab", "Visible Tabs", "Checked tabs show in the header. Settings is always visible.", "",
		rows[:], &tabs_menu.sel, tabs_menu.t, tabs_menu.open, w, h)
	if toggle >= 0 do tabs_menu_toggle(toggle)
	if close do tabs_menu_close()
}

// ======== bkg_picker ========

// Settings > Background: A / click opens a tile grid of every image in bkg_dir.
// Thumbnails load a few per frame and are freed when the picker closes.

BKG_COLS :: 4

bkg_picker: struct {
	open:   bool,
	sel:    int,
	t:      f32,
	scroll: f32,
	thumbs: [dynamic]rl.Texture2D,
	tried:  [dynamic]bool,
	loaded: [dynamic]bool,
	shaders: [dynamic]Thumb_Shader,
}

bkg_picker_open :: proc() {
	if len(theme.bkg_files) == 0 {
		set_status("No images in APP/assets/bkg")
		return
	}
	bkg_picker_free()
	n := len(theme.bkg_files)
	resize(&bkg_picker.thumbs, n)
	resize(&bkg_picker.tried, n)
	resize(&bkg_picker.loaded, n)
	resize(&bkg_picker.shaders, n)
	bkg_picker.open = true
	bkg_picker.sel = index_of_name(theme.bkg_files[:], app.settings.bkg)
	bkg_picker.t = 0
	bkg_picker.scroll = -1
	app.settings_focus = int(Settings_Row.Wallpaper)
	sfx_click()
}

bkg_picker_close :: proc() {
	bkg_picker.open = false
	sfx_back()
}

bkg_picker_free :: proc() {
	for &tex, i in bkg_picker.thumbs do unload_tex(&tex, &bkg_picker.loaded[i])
	for &b in bkg_picker.shaders do thumb_shader_unload(&b)
	clear(&bkg_picker.shaders)
	clear(&bkg_picker.thumbs)
	clear(&bkg_picker.tried)
	clear(&bkg_picker.loaded)
}

bkg_picker_pick :: proc(i: int) {
	if i < 0 || i >= len(theme.bkg_files) do return
	theme_apply_bkg(theme.bkg_files[i])
	save_settings()
	sfx_click()
	bkg_picker.open = false
}

bkg_picker_input :: proc() {
	if input.cancel || input.power {
		bkg_picker_close()
		return
	}
	nav_grid(&bkg_picker.sel, len(theme.bkg_files), BKG_COLS)
	if input.confirm do bkg_picker_pick(bkg_picker.sel)
}

bkg_picker_draw :: proc(w, h: f32) {
	if !modal_fade(&bkg_picker.t, bkg_picker.open, 18) {
		if len(bkg_picker.thumbs) > 0 do bkg_picker_free()
		return
	}
	t := bkg_picker.t
	r := modal_panel({0, 0, w, h}, min(w - PAD * 2, 1200), h - HEADER_H - FOOTER_H - 20, t)
	if t < 0.5 do return

	draw_t("Background", r.x + 28, r.y + 22, 26, COL_TEXT)
	draw_t(fmt.tprintf("%d images in APP/assets/bkg", len(theme.bkg_files)), r.x + 28, r.y + 56, 15, COL_MUTED)

	n := len(theme.bkg_files)
	if len(bkg_picker.thumbs) != n do return // list changed under us; reopen to refresh
	gap: f32 = 16
	grid := rl.Rectangle{r.x + 24, r.y + 92, r.width - 48, r.height - 92 - 20}
	tw := (grid.width - gap * f32(BKG_COLS - 1)) / BKG_COLS
	th := tw * 9 / 16
	label_h: f32 = 26
	step := th + label_h + gap
	rows := (n + BKG_COLS - 1) / BKG_COLS
	content := f32(rows) * step - gap

	// keep the selected row visible; the mouse wheel scrolls too
	sel_y := f32(bkg_picker.sel / BKG_COLS) * step
	target := bkg_picker.scroll < 0 ? sel_y - (grid.height - step) * 0.5 : bkg_picker.scroll
	if bkg_picker.open && mouse_over(grid, true) {
		if wheel := rl.GetMouseWheelMove(); wheel != 0 do target -= wheel * step * 0.5
	}
	if input.using_pad || bkg_picker.scroll < 0 {
		if sel_y < target do target = sel_y
		if sel_y + step - gap > target + grid.height do target = sel_y + step - gap - grid.height
	}
	target = clamp(target, 0, max(content - grid.height, 0))
	bkg_picker.scroll = bkg_picker.scroll < 0 ? target : smooth_to(bkg_picker.scroll, target, 14)

	push_clip(grid)
	loads := 0
	clicked_inside := false
	for name, i in theme.bkg_files {
		col, row := i % BKG_COLS, i / BKG_COLS
		tile := rl.Rectangle{grid.x + f32(col) * (tw + gap), grid.y + f32(row) * step - bkg_picker.scroll, tw, th}
		if tile.y + th + label_h < grid.y || tile.y > grid.y + grid.height do continue
		if !bkg_picker.tried[i] && loads < 2 {
			bkg_picker.tried[i] = true
			path := tjoin({theme.bkg_dir, name})
			if has_ext(name, ..SHADER_EXTS) {
				bkg_picker.shaders[i] = thumb_shader_load(path, wallpaper = true)
			} else {
				bkg_picker.thumbs[i], bkg_picker.loaded[i] = load_texture_smooth(path, 480)
			}
			loads += 1
		}
		hit := rl.Rectangle{tile.x, tile.y, tw, th + label_h}
		if bkg_picker.open && mouse_over(grid, true) && mouse_over(hit, true) {
			clicked_inside = true
			if list_row_mouse("bkgpick", i, hit, &bkg_picker.sel) do bkg_picker_pick(i)
		}
		focused := i == bkg_picker.sel
		current := eq_fold(name, app.settings.bkg)
		draw_panel(tile, focused)
		if bkg_picker.shaders[i].ok {
			thumb_shader_draw(&bkg_picker.shaders[i], {tile.x + 4, tile.y + 4, tw - 8, th - 8})
		} else if bkg_picker.loaded[i] {
			draw_texture_cover(bkg_picker.thumbs[i], {tile.x + 4, tile.y + 4, tw - 8, th - 8})
		} else {
			draw_t_center("...", tile.x + tw * 0.5, tile.y + th * 0.5 - 10, 18, COL_MUTED)
		}
		if focused do rl.DrawRectangleRoundedLinesEx(tile, 0.08, 6, 3, COL_ACCENT)
		if current {
			rl.DrawCircleV({tile.x + tw - 20, tile.y + 20}, 11, COL_ACCENT)
			c := rl.Vector2{tile.x + tw - 20, tile.y + 20}
			rl.DrawLineEx({c.x - 5, c.y}, {c.x - 1, c.y + 4}, 2.5, rl.WHITE)
			rl.DrawLineEx({c.x - 1, c.y + 4}, {c.x + 5, c.y - 4}, 2.5, rl.WHITE)
		}
		draw_t_fit(name, tile.x + 4, tile.y + th + 4, tw - 8, 16, focused ? COL_TEXT : COL_MUTED, focused)
	}
	pop_clip()
	draw_scrollbar({r.x + r.width - 12, grid.y, 4, grid.height}, bkg_picker.scroll / max(step, 1), int(grid.height / step), rows, COL_ACCENT)

	if bkg_picker.open && !clicked_inside && clicked_outside(r) {
		bkg_picker_close()
	}
}

// ======== autochange ========

// Wallpaper / music autochange: when the local day / week (Sunday) / month (the 1st) rolls over,
// a random file is picked, never repeating until every file was shown once (shuffle bag).
// Saber.ini: bkg_auto= / bgm_auto= (never|day|week|month), *_auto_period= (last period key),
// *_auto_seen= (';'-separated names used this cycle).

Auto_Change :: enum {
	Never,
	Day,
	Week,
	Month,
}

AUTO_CHANGE_NAMES := [Auto_Change]string {
	.Never = "Never",
	.Day   = "Every Day (at midnight)",
	.Week  = "Every Week (on Sunday)",
	.Month = "Every Month (on the 1st)",
}

AUTO_CHANGE_KEYS := [Auto_Change]string {
	.Never = "never",
	.Day   = "day",
	.Week  = "week",
	.Month = "month",
}

Auto_State :: struct {
	mode:   Auto_Change,
	period: string, // heap
	seen:   string, // heap, ';'-separated
}

auto_next_check: f64

auto_parse :: proc(v: string) -> Auto_Change {
	for key, m in AUTO_CHANGE_KEYS do if eq_fold(v, key) do return m
	return .Never
}

// Key of the current local period ("" for Never); a change of key = time to switch.
auto_period_key :: proc(mode: Auto_Change) -> string {
	y, m, d, weekday := platforms.local_date()
	switch mode {
	case .Never: return ""
	case .Day:   return fmt.tprintf("%04d-%02d-%02d", y, m, d)
	case .Month: return fmt.tprintf("%04d-%02d", y, m)
	case .Week:
		// step back to Sunday (weekday 0)
		for _ in 0 ..< weekday {
			d -= 1
			if d == 0 {
				m -= 1
				if m == 0 { m = 12; y -= 1 }
				d = days_in_month(y, m)
			}
		}
		return fmt.tprintf("%04d-%02d-%02d", y, m, d)
	}
	return ""
}

days_in_month :: proc(y, m: int) -> int {
	switch m {
	case 4, 6, 9, 11: return 30
	case 2: return (y % 4 == 0 && y % 100 != 0) || y % 400 == 0 ? 29 : 28
	}
	return 31
}

auto_set_str :: proc(dst: ^string, v: string) {
	delete(dst^)
	dst^ = strings.clone(v)
}

// Changing the mode starts counting from now (no immediate switch).
auto_set_mode :: proc(st: ^Auto_State, mode: Auto_Change) {
	st.mode = mode
	auto_set_str(&st.period, auto_period_key(mode))
	save_settings()
}

// Random file not shown yet this cycle (bag refills when all were used); "" when there's nothing.
auto_pick :: proc(st: ^Auto_State, files: []string, current: string) -> string {
	if len(files) == 0 do return ""
	in_seen :: proc(seen, name: string) -> bool {
		s := seen
		for part in strings.split_iterator(&s, ";") do if eq_fold(part, name) do return true
		return false
	}
	pool := make([dynamic]string, context.temp_allocator)
	for f in files do if !in_seen(st.seen, f) && !eq_fold(f, current) do append(&pool, f)
	if len(pool) == 0 {
		// full cycle done: start over, still avoiding an immediate repeat
		auto_set_str(&st.seen, current)
		for f in files do if !eq_fold(f, current) do append(&pool, f)
		if len(pool) == 0 do return ""
	}
	pick := pool[rand.int_max(len(pool))]
	auto_set_str(&st.seen, st.seen == "" ? pick : fmt.tprintf("%s;%s", st.seen, pick))
	return pick
}

// One stream: switch if the period rolled over. True when settings changed.
auto_tick_one :: proc(st: ^Auto_State, files: []string, current: string, apply: proc(name: string)) -> bool {
	if st.mode == .Never do return false
	key := auto_period_key(st.mode)
	if key == st.period do return false
	first := st.period == ""
	auto_set_str(&st.period, key)
	if !first {
		if pick := auto_pick(st, files, current); pick != "" do apply(pick)
	}
	return true
}

// Called every frame from the main loop; checks the clock every 30 s (and right away at startup).
autochange_update :: proc() {
	now := rl.GetTime()
	if now < auto_next_check do return
	auto_next_check = now + 30
	changed := auto_tick_one(&app.settings.bkg_auto, theme.bkg_files[:], app.settings.bkg, theme_apply_bkg)
	// music stays put while the explorer or a game holds the audio
	if !explorer.has_music do changed |= auto_tick_one(&app.settings.bgm_auto, theme.bgm_files[:], app.settings.bgm, theme_apply_bgm)
	if changed do save_settings()
}

// ===========================================================================
// Settings tab: rows, input, drawing
// ===========================================================================

Settings_Row :: enum {
	Ui_Theme,
	Ui_Shaders,
	Wallpaper,
	Wallpaper_Auto,
	Music,
	Music_Auto,
	Volume,
	Wallpaper_Opacity,
	Font,
	Online_Mode,
	Xbox_Button,
	Ignored_Drives,
	Visible_Tabs,
	Platform_Banner,
	Emulation,
	Save_States,
	Launch_Mode,
	Updates,
	Desktop,
	Restart,
}

SETTINGS_ROWS :: len(Settings_Row)

handle_settings_input :: proc() {
	nav_list(&app.settings_focus, SETTINGS_ROWS)
	step := input.left ? -1 : input.right ? 1 : 0
	if step != 0 || input.confirm do settings_change(Settings_Row(app.settings_focus), step)
}

// A settings row stepped left / right (step -1 / 1), or activated with A or a click (step 0).
settings_change :: proc(row: Settings_Row, step: int) {
	fwd := step == 0 ? 1 : step
	switch row {
	case .Ui_Theme:    cycle_ui_theme(fwd)
	case .Ui_Shaders:  cycle_ui_shaders(fwd)
	case .Wallpaper:
		if step == 0 do bkg_picker_open()
		else do cycle_bkg(step)
	case .Music:       cycle_bgm(fwd)
	case .Wallpaper_Auto, .Music_Auto:
		st := row == .Wallpaper_Auto ? &app.settings.bkg_auto : &app.settings.bgm_auto
		auto_set_mode(st, Auto_Change(cycle(int(st.mode), fwd, len(Auto_Change))))
		sfx_click()
	case .Font:        cycle_font(fwd)
	case .Platform_Banner:
		app.settings.platform_banner = Platform_Banner(cycle(int(app.settings.platform_banner), fwd, len(Platform_Banner)))
		save_settings()
		sfx_click()
	case .Online_Mode: set_online_mode(!app.settings.online_mode)
	case .Xbox_Button:
		app.settings.guide_gamebar = !app.settings.guide_gamebar
		platforms.gamebar_guide_block(!app.settings.guide_gamebar)
		save_settings()
		sfx_click()
	case .Volume:
		if step == 0 do return
		set_volume(app.settings.volume + f32(step) * 0.05)
		sfx_click()
	case .Wallpaper_Opacity:
		if step == 0 do return
		set_bkg_opacity(app.settings.bkg_opacity + f32(step) * 0.05)
		sfx_click()
	case .Ignored_Drives, .Visible_Tabs, .Emulation, .Save_States, .Launch_Mode, .Updates, .Desktop, .Restart:
		if step != 0 do return // these only open / run something
		#partial switch row {
		case .Ignored_Drives: drives_menu_open()
		case .Visible_Tabs:   tabs_menu_open()
		case .Emulation:      emu_open(false)
		case .Save_States:    open_dropdown(.Save_Mode)
		case .Launch_Mode:    open_dropdown()
		case .Restart:        restart_saber()
		case .Updates:
			update_check_start()
			sfx_click()
		case .Desktop:
			platforms.open_desktop()
			set_status("Started Explorer")
			sfx_click()
		}
	}
}

restart_saber :: proc() {
	sfx_click()
	app.restart = true
	app.quit = true
}

set_bkg_opacity :: proc(v: f32) {
	app.settings.bkg_opacity = clamp(f32(int(v * 100 + 0.5)) / 100, 0, 1)
	save_settings()
}

set_volume :: proc(v: f32) {
	app.settings.volume = clamp(f32(int(v * 100 + 0.5)) / 100, 0, 1)
	if theme.has_music do rl.SetMusicVolume(theme.music, app.settings.volume)
	save_settings()
}

// The Settings tab's dropdown lists (one open at a time).
Dropdown_Kind :: enum {
	Launch_Mode,
	Save_Mode,
}

open_dropdown :: proc(kind := Dropdown_Kind.Launch_Mode) {
	app.dropdown_open = true
	app.dropdown_kind = kind
	app.dropdown_t = 0
	switch kind {
	case .Launch_Mode:
		app.dropdown_sel = int(app.settings.launch_mode)
		app.settings_focus = int(Settings_Row.Launch_Mode)
	case .Save_Mode:
		app.dropdown_sel = int(app.settings.save_mode)
		app.settings_focus = int(Settings_Row.Save_States)
	}
	sfx_click()
}

dropdown_count :: proc() -> int {
	return app.dropdown_kind == .Save_Mode ? len(Save_Mode) : len(Launch_Mode)
}

dropdown_item :: proc(i: int) -> (name, help: string, current: bool) {
	if app.dropdown_kind == .Save_Mode {
		m := Save_Mode(i)
		return SAVE_MODE_NAMES[m], SAVE_MODE_SHORT[m], m == app.settings.save_mode
	}
	m := Launch_Mode(i)
	return LAUNCH_MODE_NAMES[m], platforms.LAUNCH_MODE_HELP[m], m == app.settings.launch_mode
}

dropdown_choose :: proc(i: int) {
	if app.dropdown_kind == .Launch_Mode {
		choose_launch_mode(Launch_Mode(i))
		return
	}
	app.dropdown_open = false
	if Save_Mode(i) == app.settings.save_mode {
		sfx_back()
		return
	}
	app.settings.save_mode = Save_Mode(i)
	save_settings()
	sfx_click()
}

handle_dropdown_input :: proc() {
	nav_list(&app.dropdown_sel, dropdown_count())
	if input.cancel || input.power {
		app.dropdown_open = false
		sfx_back()
		return
	}
	if input.confirm do dropdown_choose(app.dropdown_sel)
}

choose_launch_mode :: proc(mode: Launch_Mode) {
	app.dropdown_open = false
	if mode == app.settings.launch_mode {
		sfx_back()
		return
	}
	ok, err := platforms.apply_launch_mode(mode)
	if !ok {
		set_status("%s", err)
		sfx_back()
		return
	}
	app.settings.launch_mode = mode
	save_settings()
	switch mode {
	case .Standalone: set_status("Saber won't start on its own. Next sign-in uses the desktop.")
	case .Autorun: set_status("Saber will open after the next sign-in, on top of the desktop.")
	case .Shell: set_status("This account will boot straight into Saber after the next sign-in.")
	}
	sfx_click()
}

// What the rows that open something show on their right.
SETTINGS_ACTION_LABELS := #partial [Settings_Row]string {
	.Ignored_Drives = "None",
	.Visible_Tabs   = "All",
	.Emulation      = "Open settings",
	.Desktop        = "Open Explorer",
	.Restart        = "Restart",
}

SETTINGS_HELP := [Settings_Row]string {
	.Ui_Theme    = "Menu colors inspired by classic consoles.",
	.Ui_Shaders  = "Shaders that draw panels, cards, buttons and bars, from the themes folder. Missing ones come from default.",
	.Wallpaper   = "Images from APP/assets/bkg. A opens a picker; Left / Right cycles.",
	.Wallpaper_Auto = "Picks a random wallpaper each period, never repeating until all were shown.",
	.Music       = "Tracks from APP/assets/bgm.",
	.Music_Auto  = "Picks a random track each period, never repeating until all were played.",
	.Volume      = "Background music level.",
	.Wallpaper_Opacity = "How strongly the wallpaper shows through the dark shading. 50% is the default.",
	.Font        = "Bundled fonts from APP/assets/fonts, then Windows fonts.",
	.Xbox_Button = "Saber: the Xbox button only opens Saber's menu (Windows' Game Bar is kept off it while Saber runs). Game Bar: Windows opens Game Bar too.",
	.Online_Mode = "Lets plugins use the internet (e.g. cover downloads). Turning it off stops all online activity at once.",
	.Ignored_Drives = "Hard drives (besides the system drive) that are never scanned for games.",
	.Visible_Tabs = "Choose which tabs show in the header. Settings is always visible.",
	.Platform_Banner = "The platform strip across the top or bottom of GAMES cards, with the console's logo when a plugin provides one (EasyGameCovers).",
	.Emulation   = "Video, audio, controls and emulator cores for console games.",
	.Save_States = "",
	.Launch_Mode = "",
	.Updates    = "Downloads the latest release with SaberUpdater, then restarts Saber. Needs Online Mode.",
	.Desktop     = "Starts Explorer without closing Saber.",
	.Restart     = "Closes and reopens Saber, e.g. after turning a plugin on or off.",
}

ROW_H :: 62
ROW_GAP :: 8

SAVE_MODE_HELP := [Save_Mode]string {
	.None    = "No save states: games only keep their own saves. Applies to the next game you start.",
	.Suspend = "Suspend in the pause menu saves and closes the game; it picks up there next time. Applies to the next game you start.",
	.Quick   = "One Quick Save / Quick Load slot, plus Suspend. Applies to the next game you start.",
	.Free    = "20 save state slots with screenshots, plus Suspend. Applies to the next game you start.",
}

SAVE_MODE_SHORT := [Save_Mode]string {
	.None    = "No save states",
	.Suspend = "Suspend saves + closes the game, resumes next time",
	.Quick   = "One quicksave slot, plus Suspend",
	.Free    = "20 slots with screenshots, plus Suspend",
}

draw_settings :: proc(w, h: f32) {
	top := f32(HEADER_H + 28)
	draw_heading("SETTINGS", -1, top)
	pw := min(w - PAD * 2, 880)
	x := (w - pw) * 0.5
	y := top + 36

	// Rows past the screen scroll so the focused one (and the help line under the last) stays visible.
	step := f32(ROW_H + ROW_GAP)
	view := h - y - 80
	target := app.scroll[.Settings]
	fy := f32(app.settings_focus) * step
	if fy - target < 0 do target = fy
	if fy + step + 30 - target > view do target = fy + step + 30 - view
	target = clamp(target, 0, max(f32(SETTINGS_ROWS) * step + 30 - view, 0))
	app.scroll[.Settings] = smooth_to(app.scroll[.Settings], target, 14)
	list := rl.Rectangle{0, y - 4, w, view + 34}
	y -= app.scroll[.Settings]
	push_clip(list)

	launch_row, save_row: rl.Rectangle
	for row in Settings_Row {
		i := int(row)
		r := rl.Rectangle{x, y + f32(i) * step, pw, ROW_H}
		focused := app.settings_focus == i
		if r.y + r.height < list.y || r.y > list.y + list.height do continue
		if !app.dropdown_open && !drives_menu.open && !tabs_menu.open && !bkg_picker.open && mouse_over(r) && mouse_over(list) && app.settings_focus != i {
			app.settings_focus = i
			hover_enter(fmt.tprintf("set-%d", i))
		}
		draw_panel(r, focused)
		if focused do rl.DrawRectangleRounded({r.x + 8, r.y + 16, 3, r.height - 32}, 1, 4, COL_ACCENT)
		draw_t(SETTINGS_LABELS[row], r.x + 26, r.y + (ROW_H - 20) * 0.5, 20, focused ? COL_TEXT : COL_MUTED)

		val := rl.Rectangle{r.x + r.width * 0.4, r.y + 10, r.width * 0.6 - 16, ROW_H - 20}
		clicked := rl.IsMouseButtonPressed(.LEFT)
		d := 0
		switch row {
		case .Ui_Theme: d = draw_stepper(val, app.settings.ui_theme, index_of_ui_theme(app.settings.ui_theme), len(UI_THEMES), focused)
		case .Ui_Shaders:
			names := ui_fx_themes()
			cur := 0
			for n, i in names do if eq_fold(n, ui_fx_theme_name()) do cur = i
			d = draw_stepper(val, ui_fx_theme_name(), cur, len(names), focused)
		case .Wallpaper:
			d = draw_stepper(val, app.settings.bkg != "" ? app.settings.bkg : "None", index_of_name(theme.bkg_files[:], app.settings.bkg), len(theme.bkg_files), focused)
			if d == 0 && clicked && !app.dropdown_open && !drives_menu.open && !tabs_menu.open && !bkg_picker.open && mouse_over(val) do bkg_picker_open()
		case .Wallpaper_Auto, .Music_Auto:
			m := row == .Wallpaper_Auto ? app.settings.bkg_auto.mode : app.settings.bgm_auto.mode
			d = draw_stepper(val, AUTO_CHANGE_NAMES[m], int(m), len(Auto_Change), focused)
		case .Music:
			d = draw_stepper(val, app.settings.bgm != "" ? filepath.stem(app.settings.bgm) : "None", index_of_name(theme.bgm_files[:], app.settings.bgm), len(theme.bgm_files), focused)
		case .Font: d = draw_stepper(val, ui_font_name, max(index_of_font(app.settings.font), 0), len(font_choices), focused)
		case .Online_Mode: d = draw_stepper(val, app.settings.online_mode ? "On" : "Off", app.settings.online_mode ? 1 : 0, 2, focused)
		case .Platform_Banner: d = draw_stepper(val, PLATFORM_BANNER_NAMES[app.settings.platform_banner], int(app.settings.platform_banner), len(Platform_Banner), focused)
		case .Xbox_Button: d = draw_stepper(val, app.settings.guide_gamebar ? "Game Bar" : "Saber", app.settings.guide_gamebar ? 1 : 0, 2, focused)
		case .Volume:
			if draw_slider(val, &app.settings.volume, focused, 1) {
				if theme.has_music do rl.SetMusicVolume(theme.music, app.settings.volume)
			}
		case .Wallpaper_Opacity: draw_slider(val, &app.settings.bkg_opacity, focused, 2)
		case .Save_States, .Launch_Mode:
			save := row == .Save_States
			if save do save_row = r
			else do launch_row = r
			draw_select_box(val, save ? SAVE_MODE_NAMES[app.settings.save_mode] : LAUNCH_MODE_NAMES[app.settings.launch_mode], focused)
			if !app.dropdown_open && mouse_over(val) && clicked do settings_change(row, 0)
		case .Ignored_Drives, .Visible_Tabs, .Emulation, .Updates, .Desktop, .Restart:
			label := SETTINGS_ACTION_LABELS[row]
			if row == .Updates do label = UPDATE_STATUS[update_get_state()]
			if row == .Ignored_Drives && app.settings.ignore_drives != 0 do label = drive_letters(app.settings.ignore_drives, ", ")
			if row == .Visible_Tabs && app.settings.hidden_tabs != {} do label = fmt.tprintf("%d hidden", card(app.settings.hidden_tabs))
			draw_t_right(label, val.x + val.width - 40, val.y + 11, 18, focused ? COL_TEXT : COL_MUTED)
			draw_glyph("A", val.x + val.width - 26, val.y + val.height * 0.5)
			if !drives_menu.open && !tabs_menu.open && !bkg_picker.open && mouse_over(r) && clicked do settings_change(row, 0)
		}
		if d != 0 do settings_change(row, d)
	}

	help := SETTINGS_HELP[Settings_Row(app.settings_focus)]
	if Settings_Row(app.settings_focus) == .Launch_Mode do help = platforms.LAUNCH_MODE_HELP[app.settings.launch_mode]
	if Settings_Row(app.settings_focus) == .Save_States do help = SAVE_MODE_HELP[app.settings.save_mode]
	if !app.dropdown_open && !drives_menu.open && !tabs_menu.open && !bkg_picker.open do draw_t(help, x + 4, y + f32(SETTINGS_ROWS) * step + 8, 16, COL_MUTED)
	pop_clip()

	draw_dropdown(app.dropdown_kind == .Save_Mode ? save_row : launch_row)
	drives_menu_draw(w, h)
	tabs_menu_draw(w, h)
	bkg_picker_draw(w, h)
}

// "< value  2/5 >" control (count 0: no counter); returns -1 / +1 when an arrow is clicked.
draw_stepper :: proc(r: rl.Rectangle, value: string, idx, count: int, focused: bool, modal := false) -> int {
	arrow := focused ? COL_ACCENT : COL_MUTED
	left := rl.Rectangle{r.x, r.y, 36, r.height}
	right := rl.Rectangle{r.x + r.width - 36, r.y, 36, r.height}
	draw_triangle_dir(left.x + 18, r.y + r.height * 0.5, 14, .Left, arrow)
	draw_triangle_dir(right.x + 18, r.y + r.height * 0.5, 14, .Right, arrow)
	counter := count > 0 ? fmt.tprintf("%d/%d", idx + 1, count) : ""
	cw := counter != "" ? measure_t(counter, 14) + 16 : 0
	draw_t_fit(value, left.x + 44, r.y + 11, r.width - 88 - cw, 18, focused ? COL_TEXT : COL_MUTED, focused)
	draw_t(counter, right.x - cw + 8, r.y + 13, 14, COL_MUTED)
	if count == 1 || !rl.IsMouseButtonPressed(.LEFT) do return 0
	if mouse_over(left, modal) do return -1
	if mouse_over(right, modal) do return 1
	return 0
}

// 0..1 settings slider; id tells drags apart. Returns true while dragging; saves on release.
draw_slider :: proc(r: rl.Rectangle, value: ^f32, focused: bool, id: int) -> (changed: bool) {
	track := rl.Rectangle{r.x + 12, r.y + r.height * 0.5 - 3, r.width - 90, 6}
	hit := rl.Rectangle{track.x - 8, r.y, track.width + 16, r.height}
	if mouse_over(hit) && rl.IsMouseButtonPressed(.LEFT) do app.slider_drag = id
	if app.slider_drag == id {
		if rl.IsMouseButtonDown(.LEFT) {
			value^ = clamp((rl.GetMousePosition().x - draw_dx - track.x) / track.width, 0, 1)
			changed = true
		} else {
			app.slider_drag = 0
			value^ = clamp(f32(int(value^ * 100 + 0.5)) / 100, 0, 1)
			save_settings() // once on release
		}
	}
	v := value^
	rl.DrawRectangleRounded(track, 1, 6, with_alpha(COL_SHADE, 90))
	rl.DrawRectangleRounded({track.x, track.y, track.width * v, track.height}, 1, 6, focused ? COL_ACCENT : COL_MUTED)
	kr: f32 = focused ? 13 : 11
	knob := rl.Rectangle{track.x + track.width * v - kr * 1.4, track.y + 3 - kr, kr * 2.8, kr * 2}
	draw_soft_shadow(knob, kr, 0.6)
	draw_glass(knob, kr, rl.WHITE, ui_theme_light ? 0.5 : 0.28, COL_ACCENT, focused ? 0.5 : 0, refract = 6, fx = .Button)
	draw_t_right(fmt.tprintf("%d%%", int(v * 100 + 0.5)), r.x + r.width - 8, r.y + 11, 18, focused ? COL_TEXT : COL_MUTED)
	return
}

draw_select_box :: proc(r: rl.Rectangle, value: string, focused: bool) {
	draw_glass(r, r.height * 0.5, COL_PANEL, 0.2, COL_ACCENT, focused ? 0.35 : 0, refract = 6)
	draw_t(value, r.x + 16, r.y + 11, 18, focused ? COL_TEXT : COL_MUTED)
	draw_triangle_dir(r.x + r.width - 22, r.y + r.height * 0.5 + 2, 14, .Down, focused ? COL_ACCENT : COL_MUTED)
}

DROP_ITEM_H :: 58

draw_dropdown :: proc(row: rl.Rectangle) {
	target: f32 = app.dropdown_open ? 1 : 0
	app.dropdown_t = smooth_to(app.dropdown_t, target, 18)
	if !app.dropdown_open && app.dropdown_t < 0.02 do return
	n := dropdown_count()
	box := rl.Rectangle{row.x + row.width * 0.4, row.y + 4, row.width * 0.6 - 6, f32(n) * DROP_ITEM_H + 12}
	box.height *= 0.85 + 0.15 * app.dropdown_t
	a := app.dropdown_t
	draw_soft_shadow(box, RADIUS, a * 1.6)
	draw_glass(box, RADIUS, COL_PANEL_SOLID, 0.6, COL_ACCENT, 0.25, a)
	if a < 0.6 do return

	clicked_inside := false
	for i in 0 ..< n {
		it := rl.Rectangle{box.x + 6, box.y + 6 + f32(i) * DROP_ITEM_H, box.width - 12, DROP_ITEM_H}
		if app.dropdown_open && list_row_mouse("mode", i, it, &app.dropdown_sel, modal = false) {
			clicked_inside = true
			dropdown_choose(i)
		}
		if i == app.dropdown_sel do draw_glass(it, RADIUS - 6, mix_color(COL_PANEL_HI, COL_ACCENT, 0.3), 0.45, COL_ACCENT, 0.4, refract = 6)
		name, help, current := dropdown_item(i)
		if current do rl.DrawCircleV({it.x + 16, it.y + 20}, 4, COL_ACCENT)
		draw_t(name, it.x + 30, it.y + 9, 18, i == app.dropdown_sel ? COL_TEXT : COL_MUTED)
		draw_t_fit(help, it.x + 30, it.y + 33, it.width - 40, 13, COL_MUTED, false)
	}
	if app.dropdown_open && !clicked_inside && clicked_outside(box) {
		app.dropdown_open = false
		sfx_back()
	}
}

// ---------------------------------------------------------------------------
// Modal menus: close/power dialog and the in-game overlay
