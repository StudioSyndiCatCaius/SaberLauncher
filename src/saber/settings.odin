package saber

import "core:fmt"
import "core:math"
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
// Settings tab: sections, rows, input, drawing
// ===========================================================================

// The left rail's groups; every row belongs to one (settings_section_of).
Settings_Section :: enum {
	Appearance,
	Home,
	Sound,
	Games,
	System,
}

SETTINGS_SECTION_NAMES := [Settings_Section]string {
	.Appearance = "Appearance",
	.Home       = "Home & Tabs",
	.Sound      = "Sound",
	.Games      = "Games",
	.System     = "System",
}

SETTINGS_SECTION_ICONS := [Settings_Section]Menu_Icon {
	.Appearance = .Image,
	.Home       = .Home,
	.Sound      = .Speaker,
	.Games      = .Gamepad,
	.System     = .Settings,
}

// In display order: a section's rows follow each other (see settings_section_of).
// app.settings_focus holds one of these (as an int), so menus opened from a row can point back at it.
Settings_Row :: enum {
	// Appearance
	Ui_Theme,
	Ui_Shaders,
	Shader_Options,
	Font,
	Wallpaper,
	Wallpaper_Opacity,
	Wallpaper_Auto,
	// Home & Tabs
	Visible_Tabs,
	Home_Per_Row,
	Banner_Backdrop,
	Platform_Banner,
	// Sound
	Music,
	Volume,
	Music_Auto,
	// Games
	Emulation,
	Save_States,
	Ignored_Drives,
	Xbox_Button,
	// System
	Online_Mode,
	Updates,
	Launch_Mode,
	Startup_Programs,
	Desktop,
	Restart,
}

settings_section_of :: proc(row: Settings_Row) -> Settings_Section {
	switch {
	case row <= .Wallpaper_Auto:  return .Appearance
	case row <= .Platform_Banner: return .Home
	case row <= .Music_Auto:      return .Sound
	case row <= .Xbox_Button:     return .Games
	}
	return .System
}

// How a row is shown and what A / Left / Right do on it.
Settings_Kind :: enum {
	Choice, // a value from a list: Left / Right step, A opens the picker
	Slider, // 0..100%: Left / Right step 5%
	Toggle, // on / off switch
	Open,   // opens a menu (chevron)
	Action, // runs something (A glyph)
}

settings_kind :: proc(row: Settings_Row) -> Settings_Kind {
	#partial switch row {
	case .Volume, .Wallpaper_Opacity:            return .Slider
	case .Online_Mode, .Startup_Programs:        return .Toggle
	case .Visible_Tabs, .Emulation, .Ignored_Drives, .Shader_Options: return .Open
	case .Updates, .Desktop, .Restart:           return .Action
	}
	return .Choice
}

// The rows shown right now, in order (temp-allocated). Sign-in programs only matter as the shell.
settings_rows :: proc() -> []Settings_Row {
	rows := make([dynamic]Settings_Row, 0, len(Settings_Row), context.temp_allocator)
	for row in Settings_Row {
		if row == .Startup_Programs && app.settings.launch_mode != .Shell do continue
		if row == .Shader_Options && len(fx_main().opts) == 0 do continue // the theme offers none
		append(&rows, row)
	}
	return rows[:]
}

settings_row_index :: proc(rows: []Settings_Row, row: Settings_Row) -> int {
	for r, i in rows do if r == row do return i
	return 0
}

// The focused row; a hidden or out-of-range focus moves to the nearest shown row before it.
settings_focused :: proc(rows: []Settings_Row) -> Settings_Row {
	f := Settings_Row(clamp(app.settings_focus, 0, len(Settings_Row) - 1))
	best := rows[0]
	for r in rows {
		if r > f do break
		best = r
	}
	app.settings_focus = int(best)
	return best
}

// Focus the first row of a section (the rail, Y).
settings_jump :: proc(sec: Settings_Section, rows: []Settings_Row) {
	for r in rows {
		if settings_section_of(r) != sec do continue
		app.settings_focus = int(r)
		sfx_click()
		return
	}
}

settings_on_rail :: proc() -> bool {
	return sui.rail
}

// The pad moves to the section rail (B / Left from the rows); B again goes Home.
settings_rail_enter :: proc() {
	sui.rail = true
	sfx_back()
}

// Leaving the tab: close the picker (undoing a theme preview), back on the rows.
settings_tab_reset :: proc() {
	settings_pick_dismiss()
	sui.rail = false
	fxm.open = false
}

handle_settings_input :: proc() {
	rows := settings_rows()
	focus := settings_focused(rows)
	if sui.rail {
		// on the rail: Up / Down pick a section (the list follows), Right / A go into its rows
		sec := int(settings_section_of(focus))
		if input.up != input.down {
			settings_jump(Settings_Section(cycle(sec, input.up ? -1 : 1, len(Settings_Section))), rows)
		} else if input.extra {
			settings_jump(Settings_Section(cycle(sec, 1, len(Settings_Section))), rows)
		} else if input.right || input.confirm {
			sui.rail = false
			sfx_click()
		}
		return
	}
	if input.left && !input.right {
		if k := settings_kind(focus); k == .Open || k == .Action { // nothing to step: Left goes to the rail
			settings_rail_enter()
			return
		}
	}
	if input.up != input.down {
		i := cycle(settings_row_index(rows, focus), input.up ? -1 : 1, len(rows))
		app.settings_focus = int(rows[i])
		sfx_click()
		return
	}
	if input.extra {
		settings_jump(Settings_Section(cycle(int(settings_section_of(focus)), 1, len(Settings_Section))), rows)
		return
	}
	step := input.left ? -1 : input.right ? 1 : 0
	if step != 0 || input.confirm do settings_change(focus, step)
}

// ---------------------------------------------------------------------------
// Values

// A Choice row's values: how many, and which one is in use.
settings_choice_count :: proc(row: Settings_Row) -> (n, cur: int) {
	#partial switch row {
	case .Ui_Theme:
		return len(UI_THEMES), index_of_ui_theme(app.settings.ui_theme)
	case .Ui_Shaders:
		names := ui_fx_themes()
		for name, i in names do if eq_fold(name, ui_fx_theme_name()) do cur = i
		return len(names), cur
	case .Font:            return len(font_choices), max(index_of_font(app.settings.font), 0)
	case .Wallpaper:       return len(theme.bkg_files), index_of_name(theme.bkg_files[:], app.settings.bkg)
	case .Wallpaper_Auto:  return len(Auto_Change), int(app.settings.bkg_auto.mode)
	case .Music:           return len(theme.bgm_files), index_of_name(theme.bgm_files[:], app.settings.bgm)
	case .Music_Auto:      return len(Auto_Change), int(app.settings.bgm_auto.mode)
	case .Home_Per_Row:    return HOME_PER_ROW_STOPS, home_per_row_stop()
	case .Banner_Backdrop: return BANNER_BACKDROP_MAX + 1, clamp(app.settings.banner_backdrop, 0, BANNER_BACKDROP_MAX)
	case .Platform_Banner: return len(Platform_Banner), int(app.settings.platform_banner)
	case .Save_States:     return len(Save_Mode), int(app.settings.save_mode)
	case .Launch_Mode:     return len(Launch_Mode), int(app.settings.launch_mode)
	case .Xbox_Button:     return 2, app.settings.guide_gamebar ? 1 : 0
	}
	return 0, 0
}

LAUNCH_MODE_SHORT := [Launch_Mode]string {
	.Standalone = "You start Saber; sign-in goes to the desktop",
	.Autorun    = "Opens after sign-in, on top of the desktop",
	.Shell      = "Replaces the desktop: boots straight into Saber",
}

XBOX_BUTTON_NAMES := [2]string{"Saber", "Game Bar"}
XBOX_BUTTON_SHORT := [2]string{"Only opens Saber's menu", "Windows opens Game Bar too"}

// Value i of a Choice row, and a one-line description ("" = none).
settings_choice :: proc(row: Settings_Row, i: int) -> (name, sub: string) {
	#partial switch row {
	case .Ui_Theme:        return UI_THEMES[i].name, ""
	case .Ui_Shaders:
		name := ui_fx_themes()[i]
		return name, fx_theme_desc(name)
	case .Font:            return font_choices[i].name, ""
	case .Wallpaper:       return filepath.stem(theme.bkg_files[i]), ""
	case .Music:           return filepath.stem(theme.bgm_files[i]), ""
	case .Wallpaper_Auto, .Music_Auto: return AUTO_CHANGE_NAMES[Auto_Change(i)], ""
	case .Home_Per_Row:
		if i == HOME_PER_ROW_STOPS - 1 do return "Unlimited", "One long carousel row"
		return fmt.tprintf("%d", HOME_PER_ROW_MIN + i), ""
	case .Banner_Backdrop: return BANNER_BACKDROP_LABELS[i], ""
	case .Platform_Banner: return PLATFORM_BANNER_NAMES[Platform_Banner(i)], ""
	case .Save_States:     return SAVE_MODE_NAMES[Save_Mode(i)], SAVE_MODE_SHORT[Save_Mode(i)]
	case .Launch_Mode:     return LAUNCH_MODE_NAMES[Launch_Mode(i)], LAUNCH_MODE_SHORT[Launch_Mode(i)]
	case .Xbox_Button:     return XBOX_BUTTON_NAMES[i], XBOX_BUTTON_SHORT[i]
	}
	return "", ""
}

// What a Choice row shows as its value.
settings_choice_value :: proc(row: Settings_Row) -> string {
	n, cur := settings_choice_count(row)
	if row == .Font do return ui_font_name // what actually loaded
	if n == 0 do return "None"
	name, _ := settings_choice(row, cur)
	return name
}

// Puts a Choice row on value i (applies and saves).
settings_set :: proc(row: Settings_Row, i: int) {
	n, cur := settings_choice_count(row)
	if n == 0 do return
	i := clamp(i, 0, n - 1)
	if i == cur do return
	d := i - cur // the cycle_* helpers step by a delta: cycle(cur, d, n) == i
	#partial switch row {
	case .Ui_Theme:   cycle_ui_theme(d)
	case .Ui_Shaders: cycle_ui_shaders(d)
	case .Font:       cycle_font(d)
	case .Wallpaper:
		cycle_bkg(d)
		sfx_click()
	case .Music:
		cycle_bgm(d)
		sfx_click()
	case .Wallpaper_Auto, .Music_Auto:
		auto_set_mode(row == .Wallpaper_Auto ? &app.settings.bkg_auto : &app.settings.bgm_auto, Auto_Change(i))
		sfx_click()
	case .Home_Per_Row:    home_per_row_set_stop(i)
	case .Banner_Backdrop: banner_backdrop_set(i)
	case .Platform_Banner:
		app.settings.platform_banner = Platform_Banner(i)
		save_settings()
		sfx_click()
	case .Save_States:
		app.settings.save_mode = Save_Mode(i)
		save_settings()
		sfx_click()
	case .Launch_Mode: choose_launch_mode(Launch_Mode(i))
	case .Xbox_Button:
		app.settings.guide_gamebar = i == 1
		platforms.gamebar_guide_block(!app.settings.guide_gamebar)
		save_settings()
		sfx_click()
	}
}

settings_toggle_on :: proc(row: Settings_Row) -> bool {
	#partial switch row {
	case .Online_Mode:      return app.settings.online_mode
	case .Startup_Programs: return app.settings.shell_startup
	}
	return false
}

// A row stepped left / right (step -1 / 1), or activated with A or a click (step 0).
settings_change :: proc(row: Settings_Row, step: int) {
	switch settings_kind(row) {
	case .Choice:
		if step == 0 {
			if row == .Wallpaper do bkg_picker_open()
			else do settings_pick_open(row)
			return
		}
		if row == .Launch_Mode do return // rewrites sign-in settings: only from the picker, on purpose
		n, cur := settings_choice_count(row)
		if n <= 1 do return
		// counts stop at their ends; lists of names wrap around
		next := row == .Home_Per_Row || row == .Banner_Backdrop ? clamp(cur + step, 0, n - 1) : cycle(cur, step, n)
		settings_set(row, next)
	case .Slider:
		if step == 0 do return
		if row == .Volume do set_volume(app.settings.volume + f32(step) * 0.05)
		else do set_bkg_opacity(app.settings.bkg_opacity + f32(step) * 0.05)
		sfx_click()
	case .Toggle:
		on := settings_toggle_on(row)
		want := step == 0 ? !on : step > 0
		if want == on do return
		#partial switch row {
		case .Online_Mode: set_online_mode(want)
		case .Startup_Programs:
			app.settings.shell_startup = want
			save_settings()
			set_status(want ? "Sign-in programs will start with Saber from the next sign-in" : "Sign-in programs won't start from the next sign-in")
			sfx_click()
		}
	case .Open, .Action:
		if step != 0 do return
		#partial switch row {
		case .Ignored_Drives: drives_menu_open()
		case .Visible_Tabs:   tabs_menu_open()
		case .Shader_Options: fx_menu_open()
		case .Emulation:      emu_open(false)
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

settings_draw_hints :: proc(w, h: f32) {
	if sui.rail {
		draw_hints(w, h, []Hint{{"UP / DOWN", "Section"}, {"A", "Enter"}, {"B", "Home"}, {"LB / RB", "Menus"}, {"SELECT", "Power"}})
	} else {
		draw_hints(w, h, []Hint{settings_hint_a(), {"Y", "Next Section"}, {"B", "Sections"}, {"LB / RB", "Menus"}, {"SELECT", "Power"}})
	}
}

// What A does on the focused row (the hint bar).
settings_hint_a :: proc() -> Hint {
	rows := settings_rows()
	row := settings_focused(rows)
	switch settings_kind(row) {
	case .Choice: return {"A", row == .Wallpaper ? "Browse" : "Choose"}
	case .Slider: return {"LEFT / RIGHT", "Adjust"}
	case .Toggle: return {"A", "Toggle"}
	case .Open:   return {"A", "Open"}
	case .Action:
		#partial switch row {
		case .Updates: return {"A", "Check"}
		case .Restart: return {"A", "Restart"}
		}
	}
	return {"A", "Select"}
}

// ---------------------------------------------------------------------------
// The value picker (A on a Choice row). app.dropdown_kind is the row it belongs to.

Settings_UI :: struct {
	scroll, hl_y, rail_y: f32,
	placed:     bool, // drawn once: positions ease from here on
	sw:         [Settings_Row]f32, // switch knobs, eased
	pick_first: int, // first value shown in the picker
	pick_fresh: bool, // opened this frame (by a click that must not also pick)
	pick_orig:  string, // the UI theme before the picker's live preview
	rail:       bool, // the pad is on the section rail, not the rows
}

@(private = "file")
sui: Settings_UI

SET_PICK_VISIBLE :: 7

settings_pick_open :: proc(row: Settings_Row) {
	n, cur := settings_choice_count(row)
	if n == 0 {
		#partial switch row {
		case .Music: set_status("No tracks in APP/assets/bgm")
		case: set_status("Nothing to choose from")
		}
		sfx_back()
		return
	}
	app.dropdown_open = true
	app.dropdown_kind = row
	app.dropdown_sel = cur
	app.dropdown_t = 0
	app.settings_focus = int(row)
	sui.pick_first = max(cur - SET_PICK_VISIBLE / 2, 0)
	sui.pick_fresh = true
	sui.pick_orig = app.settings.ui_theme
	sfx_click()
}

// The picker's highlight moved to value i: the UI theme previews live.
settings_pick_hover :: proc(i: int) {
	if app.dropdown_kind == .Ui_Theme do apply_ui_theme(UI_THEMES[i].name)
}

settings_pick_close :: proc() {
	if app.dropdown_kind == .Ui_Theme do apply_ui_theme(sui.pick_orig) // undo the preview
	app.dropdown_open = false
	sfx_back()
}

// Closes the picker without a sound (leaving the tab), undoing a theme preview.
settings_pick_dismiss :: proc() {
	if app.dropdown_open && app.dropdown_kind == .Ui_Theme do apply_ui_theme(sui.pick_orig)
	app.dropdown_open = false
}

settings_pick_choose :: proc(i: int) {
	row := app.dropdown_kind
	app.dropdown_open = false
	if row == .Ui_Theme {
		apply_ui_theme(UI_THEMES[i].name) // already previewed: keep it
		save_settings()
		sfx_click()
		return
	}
	if _, cur := settings_choice_count(row); i == cur {
		sfx_back()
		return
	}
	settings_set(row, i)
}

handle_dropdown_input :: proc() {
	n, _ := settings_choice_count(app.dropdown_kind)
	if n == 0 {
		app.dropdown_open = false
		return
	}
	if nav_list(&app.dropdown_sel, n) do settings_pick_hover(app.dropdown_sel)
	if input.cancel || input.power {
		settings_pick_close()
		return
	}
	if input.confirm do settings_pick_choose(app.dropdown_sel)
}

// A theme's look in a little pill (its background, accent and text colors); returns its width.
settings_draw_swatch :: proc(t: Ui_Theme, x, cy: f32) -> f32 {
	r := rl.Rectangle{x, cy - 11, 48, 22}
	rl.DrawRectangleRounded(r, 1, 8, with_alpha(t.bg, 255))
	rl.DrawRectangleRoundedLinesEx(r, 1, 8, 1.5, with_alpha(COL_TINT, 50))
	rl.DrawCircleV({r.x + 14, cy}, 6, t.accent)
	rl.DrawCircleV({r.x + 32, cy}, 6, with_alpha(t.text, 255))
	return r.width
}

settings_draw_picker :: proc(row_r, bounds: rl.Rectangle) {
	app.dropdown_t = smooth_to(app.dropdown_t, app.dropdown_open ? 1 : 0, 18)
	if !app.dropdown_open && app.dropdown_t < 0.02 do return
	row := app.dropdown_kind
	n, cur := settings_choice_count(row)
	if n == 0 {
		app.dropdown_open = false
		return
	}
	if row == .Ui_Theme do cur = index_of_ui_theme(sui.pick_orig) // the mark stays on the saved theme
	app.dropdown_sel = clamp(app.dropdown_sel, 0, n - 1)
	has_sub := false
	for i in 0 ..< n {
		if _, sub := settings_choice(row, i); sub != "" {
			has_sub = true
			break
		}
	}
	ih: f32 = has_sub ? 58 : 44
	vis := min(n, SET_PICK_VISIBLE)
	scroll_follow(&sui.pick_first, app.dropdown_sel, vis, n)

	a := app.dropdown_t
	pw := clamp(row_r.width * 0.56, 340, 540)
	ph := f32(vis) * ih + 16
	py := clamp(row_r.y + row_r.height * 0.5 - ph * 0.5, bounds.y, max(bounds.y + bounds.height - ph, bounds.y))
	box := rl.Rectangle{row_r.x + row_r.width - pw, py + (1 - a) * 10, pw, ph}
	draw_soft_shadow(box, RADIUS, a * 1.6)
	draw_glass(box, RADIUS, COL_PANEL_SOLID, 0.7, COL_ACCENT, 0.3, a)
	if a < 0.6 do return

	can_click := app.dropdown_open && !sui.pick_fresh
	sui.pick_fresh = false
	clicked_inside := false
	for k in sui.pick_first ..< sui.pick_first + vis {
		it := rl.Rectangle{box.x + 8, box.y + 8 + f32(k - sui.pick_first) * ih, box.width - 16, ih}
		if app.dropdown_open && !input.using_pad && rl.CheckCollisionPointRec(rl.GetMousePosition(), it) {
			if rl.GetMouseDelta() != {} && app.dropdown_sel != k {
				app.dropdown_sel = k
				hover_enter(fmt.tprintf("set-pick-%d", k))
				settings_pick_hover(k)
			}
			if can_click && rl.IsMouseButtonPressed(.LEFT) {
				clicked_inside = true
				settings_pick_choose(k)
			}
		}
		sel := k == app.dropdown_sel
		if sel do draw_glass(it, 10, mix_color(COL_PANEL_HI, COL_ACCENT, 0.3), 0.45, COL_ACCENT, 0.4, refract = 6)
		name, sub := settings_choice(row, k)
		ty := has_sub ? it.y + 9 : it.y + (ih - 18) * 0.5
		draw_radio({it.x + 10, ty, 20, 20}, k == cur, sel)
		right: f32 = 12
		if row == .Ui_Theme do right += settings_draw_swatch(UI_THEMES[k], it.x + it.width - 60, it.y + ih * 0.5) + 8
		draw_t_fit(name, it.x + 42, ty + 1, it.width - 42 - right, 18, sel ? COL_TEXT : COL_MUTED, sel)
		if sub != "" do draw_t_fit(sub, it.x + 42, it.y + 33, it.width - 54, 13, COL_MUTED, false)
	}
	if n > vis do draw_scrollbar({box.x + box.width - 6, box.y + 10, 3, box.height - 20}, f32(sui.pick_first), vis, n, COL_ACCENT_SOFT)
	if can_click && !clicked_inside && clicked_outside(box) do settings_pick_close()
}

// ---------------------------------------------------------------------------
// Drawing

SETTINGS_HELP := [Settings_Row]string {
	.Ui_Theme          = "Menu colors inspired by classic consoles. The picker previews each one live.",
	.Ui_Shaders        = "How panels, cards, buttons and bars are drawn: shader themes from the themes folder. Colors still come from the UI theme.",
	.Shader_Options    = "Settings the shader theme offers (its theme.css @option list).",
	.Font              = "Bundled fonts from APP/assets/fonts, then Windows fonts.",
	.Wallpaper         = "Images and shaders from APP/assets/bkg. A opens the picker; Left / Right cycles.",
	.Wallpaper_Opacity = "How strongly the wallpaper shows through the dark shading. 50% is the default.",
	.Wallpaper_Auto    = "Picks a random wallpaper each period, never repeating until all were shown.",
	.Visible_Tabs      = "Choose which tabs show in the header. Settings is always visible.",
	.Home_Per_Row      = "How many games fit in a row on Home before it wraps into a grid. Unlimited keeps one long carousel.",
	.Banner_Backdrop   = "How dark Home gets behind a live 3DS banner, so it stands out from the wallpaper.",
	.Platform_Banner   = "The platform strip across the top or bottom of GAMES cards, with the console's logo when a plugin provides one (EasyGameCovers).",
	.Music             = "Tracks from APP/assets/bgm. Plays on the menus; games and the file explorer pause it.",
	.Volume            = "Background music level.",
	.Music_Auto        = "Picks a random track each period, never repeating until all were played.",
	.Emulation         = "Video, audio, controls, speed and emulator cores for console games, for all games or one.",
	.Save_States       = "",
	.Ignored_Drives    = "Hard drives (besides the system drive) that are never scanned for games.",
	.Xbox_Button       = "Saber: the Xbox button only opens Saber's menu (Windows' Game Bar is kept off it while Saber runs). Game Bar: Windows opens Game Bar too.",
	.Online_Mode       = "Lets plugins use the internet (e.g. cover downloads). Turning it off stops all online activity at once.",
	.Updates           = "Downloads the latest release with SaberUpdater, then restarts Saber. Needs Online Mode.",
	.Launch_Mode       = "",
	.Startup_Programs  = "As the account shell, also start the programs Windows would at sign-in (Run keys, Startup folders). Applies from the next sign-in.",
	.Desktop           = "Starts Explorer without closing Saber.",
	.Restart           = "Closes and reopens Saber, e.g. after turning a plugin on or off.",
}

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

settings_help :: proc(row: Settings_Row) -> string {
	#partial switch row {
	case .Launch_Mode: return platforms.LAUNCH_MODE_HELP[app.settings.launch_mode]
	case .Save_States: return SAVE_MODE_HELP[app.settings.save_mode]
	}
	return SETTINGS_HELP[row]
}

// The text (and its color) on the right of an Open / Action row.
settings_value_text :: proc(row: Settings_Row) -> (string, rl.Color) {
	#partial switch row {
	case .Visible_Tabs:
		if app.settings.hidden_tabs != {} do return fmt.tprintf("%d hidden", card(app.settings.hidden_tabs)), COL_MUTED
		return "All shown", COL_MUTED
	case .Emulation: return "Video, audio, controls", COL_MUTED
	case .Shader_Options:
		n := len(fx_main().opts)
		return fmt.tprintf("%d option%s", n, n == 1 ? "" : "s"), COL_MUTED
	case .Ignored_Drives:
		if app.settings.ignore_drives != 0 do return drive_letters(app.settings.ignore_drives, ", "), COL_MUTED
		return "None", COL_MUTED
	case .Updates:
		st := update_get_state()
		#partial switch st {
		case .Failed:     return UPDATE_STATUS[st], COL_WARN
		case .Up_To_Date: return UPDATE_STATUS[st], COL_ACCENT
		}
		if !app.settings.online_mode do return "Needs Online Mode", COL_MUTED
		return UPDATE_STATUS[st], COL_MUTED
	case .Desktop: return "Open Explorer", COL_MUTED
	}
	return "", COL_MUTED
}

SET_ROW_H :: 56
SET_HEAD_H :: 50
SET_HELP_H :: 66
ROW_GAP :: 8 // also the plugin settings list's

draw_settings :: proc(w, h: f32) {
	top := f32(HEADER_H + 28)
	draw_heading("SETTINGS", -1, top)
	modal := app.dropdown_open || drives_menu.open || tabs_menu.open || bkg_picker.open || fxm.open
	rows := settings_rows()
	focus := settings_focused(rows)

	pw := min(w - PAD * 2, 1240)
	x := (w - pw) * 0.5
	y := top + 36
	area_h := h - FOOTER_H - 30 - y
	rail_w: f32 = pw >= 820 ? clamp(pw * 0.24, 210, 270) : 0 // narrow windows: rows only
	gap: f32 = rail_w > 0 ? 44 : 0
	// frosted panels behind the rail and the list, so they read over any wallpaper
	if rail_w > 0 do settings_draw_backdrop({x - 14, y - 14, rail_w + 28, area_h + 28})
	settings_draw_backdrop({x + rail_w + gap - 18, y - 14, pw - rail_w - gap + 36, area_h + 28})
	if rail_w > 0 do settings_draw_rail({x, y, rail_w, area_h}, rows, focus, modal)
	settings_draw_content({x + rail_w + gap, y, pw - rail_w - gap, area_h}, rows, focus, modal)
	sui.placed = true

	drives_menu_draw(w, h)
	tabs_menu_draw(w, h)
	bkg_picker_draw(w, h)
	fx_menu_draw(w, h)
}

settings_draw_backdrop :: proc(r: rl.Rectangle) {
	draw_soft_shadow(r, RADIUS + 4, 1.4)
	draw_glass(r, RADIUS + 4, COL_PANEL_SOLID, 0.72, refract = 4)
	rl.DrawRectangleRoundedLinesEx(r, roundness(r, RADIUS + 4), 10, 1, COL_FAINT)
}

settings_draw_rail :: proc(rail: rl.Rectangle, rows: []Settings_Row, focus: Settings_Row, modal: bool) {
	ih: f32 = 50
	active := settings_section_of(focus)
	ay := rail.y + f32(int(active)) * (ih + 4)
	sui.rail_y = sui.placed ? smooth_to(sui.rail_y, ay, 18) : ay
	hl := rl.Rectangle{rail.x, sui.rail_y, rail.width, ih}
	draw_glass(hl, 14, mix_color(COL_PANEL_HI, COL_ACCENT, sui.rail ? 0.45 : 0.3), 0.45, COL_ACCENT, sui.rail ? 0.8 : 0.35, refract = 6)
	if sui.rail do draw_triangle_dir(hl.x + hl.width - 18, hl.y + ih * 0.5, 12, .Right, COL_ACCENT)
	for sec in Settings_Section {
		r := rl.Rectangle{rail.x, rail.y + f32(int(sec)) * (ih + 4), rail.width, ih}
		on := sec == active
		hovered := !modal && mouse_over(r)
		if hovered && !on {
			rl.DrawRectangleRounded(r, roundness(r, 14), 8, with_alpha(COL_TINT, 14))
			hover_enter(fmt.tprintf("set-sec-%d", int(sec)))
			if rl.IsMouseButtonPressed(.LEFT) {
				settings_jump(sec, rows)
				sui.rail = false
			}
		}
		draw_menu_icon(SETTINGS_SECTION_ICONS[sec], {r.x + 30, r.y + ih * 0.5}, MENU_ICON_R, on ? COL_ACCENT : COL_MUTED)
		draw_t_fit(SETTINGS_SECTION_NAMES[sec], r.x + 58, r.y + (ih - 19) * 0.5, r.width - 70, 19, on || hovered ? COL_TEXT : COL_MUTED, false)
	}

	// about Saber, when there's room under the sections
	card := rl.Rectangle{rail.x, rail.y + rail.height - 100, rail.width, 100}
	if card.y < rail.y + f32(len(Settings_Section)) * (ih + 4) + 16 do return
	draw_glass(card, 14, COL_PANEL, 0.35, refract = 4)
	draw_t("SABER", card.x + 16, card.y + 14, 13, COL_ACCENT)
	draw_t(fmt.tprintf("v%s", saber_version()), card.x + 22 + measure_t("SABER", 13), card.y + 14, 13, COL_MUTED)
	draw_t_fit(LAUNCH_MODE_NAMES[app.settings.launch_mode], card.x + 16, card.y + 40, card.width - 32, 16, COL_TEXT, false)
	online := app.settings.online_mode
	rl.DrawCircleV({card.x + 20, card.y + 75}, 4, online ? COL_ACCENT : COL_MUTED)
	draw_t(online ? "Online Mode on" : "Offline", card.x + 32, card.y + 67, 14, COL_MUTED)
}

settings_draw_content :: proc(content: rl.Rectangle, rows: []Settings_Row, focus: Settings_Row, modal: bool) {
	focus := focus
	// rows with a title before each section's first one
	Item :: struct {
		head: bool,
		sec:  Settings_Section,
		row:  Settings_Row,
	}
	items := make([dynamic]Item, 0, len(rows) + len(Settings_Section), context.temp_allocator)
	for r, i in rows {
		sec := settings_section_of(r)
		if i == 0 || settings_section_of(rows[i - 1]) != sec do append(&items, Item{head = true, sec = sec})
		append(&items, Item{sec = sec, row = r})
	}
	ys := make([]f32, len(items) + 1, context.temp_allocator)
	fi := 0
	for it, i in items {
		hgt: f32 = SET_ROW_H + 6
		if it.head do hgt = i == 0 ? SET_HEAD_H - 14 : SET_HEAD_H
		ys[i + 1] = ys[i] + hgt
		if !it.head && it.row == focus do fi = i
	}
	total := ys[len(items)]

	list := rl.Rectangle{content.x, content.y, content.width - 12, content.height - SET_HELP_H}
	// the mouse wheel moves the focus a row per notch
	if !modal && mouse_over(list) {
		if wm := rl.GetMouseWheelMove(); wm != 0 {
			i := clamp(settings_row_index(rows, focus) + (wm > 0 ? -1 : 1), 0, len(rows) - 1)
			if rows[i] != focus {
				app.settings_focus = int(rows[i])
				focus = rows[i]
				sfx_click()
				for it, k in items do if !it.head && it.row == focus do fi = k
			}
		}
	}

	// scroll keeps the focused row (and its section title) in view
	target := sui.scroll
	view_top := fi > 0 && items[fi - 1].head ? ys[fi - 1] : ys[fi]
	view_bottom := ys[fi] + SET_ROW_H + 8
	if view_top < target do target = view_top
	if view_bottom > target + list.height do target = view_bottom - list.height
	target = clamp(target, 0, max(total - list.height, 0))
	sui.scroll = sui.placed ? smooth_to(sui.scroll, target, 16) : target
	sui.hl_y = sui.placed ? smooth_to(sui.hl_y, ys[fi], 22) : ys[fi]

	push_clip({list.x - 6, list.y - 2, list.width + 12, list.height + 4})
	hl := rl.Rectangle{list.x, list.y + sui.hl_y - sui.scroll, list.width, SET_ROW_H}
	if sui.rail {
		rl.DrawRectangleRounded(hl, roundness(hl, 12), 8, with_alpha(COL_TINT, 24)) // where Right lands
	} else {
		draw_glass(hl, 12, mix_color(COL_PANEL_HI, COL_ACCENT, 0.3), 0.45, COL_ACCENT, 0.4, refract = 6)
	}
	focus_r := rl.Rectangle{}
	for it, i in items {
		ry := list.y + ys[i] - sui.scroll
		if it.head {
			if ry + SET_HEAD_H < list.y || ry > list.y + list.height do continue
			hy := ry + (i == 0 ? 6 : 20)
			label := ascii_upper(SETTINGS_SECTION_NAMES[it.sec], context.temp_allocator)
			draw_t(label, list.x + 10, hy - 1, 14, COL_ACCENT)
			lx := list.x + 22 + measure_t(label, 14)
			rl.DrawRectangleRec({lx, hy + 7, list.x + list.width - lx - 6, 1}, COL_FAINT)
			continue
		}
		r := rl.Rectangle{list.x, ry, list.width, SET_ROW_H}
		if it.row == focus do focus_r = r
		if r.y + r.height < list.y - 2 || r.y > list.y + list.height do continue
		if !modal && (it.row != focus || sui.rail) && mouse_over(r) && mouse_over(list) && rl.GetMouseDelta() != {} {
			app.settings_focus = int(it.row)
			sui.rail = false
			hover_enter(fmt.tprintf("set-%d", int(it.row)))
		}
		settings_draw_row(r, it.row, it.row == focus && !sui.rail, modal)
	}
	pop_clip()
	if total > list.height {
		track := rl.Rectangle{list.x + list.width + 6, list.y, 4, list.height}
		rl.DrawRectangleRounded(track, 1, 4, with_alpha(COL_TINT, 20))
		th := track.height * list.height / total
		rl.DrawRectangleRounded({track.x, track.y + (track.height - th) * sui.scroll / (total - list.height), 4, th}, 1, 4, COL_ACCENT_SOFT)
	}

	// what the focused row does
	help_y := content.y + content.height - SET_HELP_H + 14
	rl.DrawRectangleRec({content.x, help_y - 8, content.width, 1}, COL_FAINT)
	emu_draw_wrapped(settings_help(focus), content.x + 4, help_y, content.width - 8, 15, 2, COL_MUTED)

	settings_draw_picker(focus_r, content)
}

settings_draw_row :: proc(r: rl.Rectangle, row: Settings_Row, focused, modal: bool) {
	if !focused do rl.DrawRectangleRounded(r, roundness(r, 12), 8, with_alpha(COL_TINT, 12))
	clicked := !modal && focused && mouse_over(r) && rl.IsMouseButtonPressed(.LEFT)
	cy := r.y + r.height * 0.5
	split := r.width * 0.46
	label := SETTINGS_LABELS[row]
	label_w := min(measure_t(label, 19), split - 40)
	draw_t_fit(label, r.x + 22, cy - 9.5, split - 40, 19, focused ? COL_TEXT : COL_MUTED, focused)

	// theme music playing: a little equalizer after the label
	if row == .Music && theme.has_music && rl.IsMusicStreamPlaying(theme.music) {
		t := f32(rl.GetTime())
		ex := r.x + 22 + label_w + 12
		for b in 0 ..< 3 {
			bh := 4 + 10 * (0.5 + 0.5 * math.sin(t * 7 + f32(b) * 1.9))
			rl.DrawRectangleRounded({ex + f32(b) * 5, cy + 7 - bh, 3, bh}, 1, 4, COL_ACCENT)
		}
	}

	val := rl.Rectangle{r.x + split, r.y + 6, r.width - split - 12, r.height - 12}
	switch settings_kind(row) {
	case .Choice:
		n, cur := settings_choice_count(row)
		value := settings_choice_value(row)
		if row == .Ui_Theme do settings_draw_swatch(UI_THEMES[cur], val.x - 60, cy)
		if row == .Wallpaper {
			th := rl.Rectangle{val.x + 2, r.y + 8, (r.height - 16) * 16.0 / 9.0, r.height - 16}
			if theme.has_bkg {
				draw_texture_rounded(theme.bkg_tex, th, 6)
			} else if theme.bkg_shader.ok {
				thumb_shader_draw(&theme.bkg_shader, th, 6)
			} else {
				rl.DrawRectangleRounded(th, roundness(th, 6), 6, with_alpha(COL_TINT, 16))
				draw_menu_icon(.Image, {th.x + th.width * 0.5, th.y + th.height * 0.5}, 8, COL_MUTED)
			}
			rl.DrawRectangleRoundedLinesEx(th, roundness(th, 6), 6, 1, COL_FAINT)
			val.x += th.width + 10
			val.width -= th.width + 10
		}
		if row == .Launch_Mode || row == .Save_States {
			draw_select_box(val, value, focused)
			if clicked do settings_change(row, 0)
			break
		}
		counted := n > 2 && (row == .Ui_Theme || row == .Ui_Shaders || row == .Font || row == .Wallpaper || row == .Music)
		if d := draw_stepper(val, value, cur, counted ? n : 0, focused); d != 0 && !modal {
			settings_change(row, d)
		} else if clicked {
			settings_change(row, 0)
		}
	case .Slider:
		if row == .Volume {
			if draw_slider(val, &app.settings.volume, focused, 1) && theme.has_music do rl.SetMusicVolume(theme.music, app.settings.volume)
		} else {
			draw_slider(val, &app.settings.bkg_opacity, focused, 2)
		}
	case .Toggle:
		on := settings_toggle_on(row)
		k: f32 = on ? 1 : 0
		sui.sw[row] = sui.placed ? smooth_to(sui.sw[row], k, 16) : k
		sw := rl.Rectangle{r.x + r.width - 76, cy - 15, 58, 30}
		draw_switch(sw, sui.sw[row], focused)
		draw_t_right(on ? "On" : "Off", sw.x - 14, cy - 8, 16, COL_MUTED)
		if clicked do settings_change(row, 0)
	case .Open, .Action:
		text, col := settings_value_text(row)
		right := r.x + r.width - 52
		if settings_kind(row) == .Open {
			draw_triangle_dir(r.x + r.width - 26, cy, 14, .Right, focused ? COL_ACCENT : COL_MUTED)
			right = r.x + r.width - 46
		} else {
			draw_glyph("A", r.x + r.width - 40, cy)
		}
		draw_t_right(text, right, cy - 8, 16, col)
		if row == .Updates && update_get_state() == .Checking {
			a := f32(rl.GetTime()) * 360
			rl.DrawRing({right - measure_t(text, 16) - 16, cy}, 5, 8, a, a + 270, 16, COL_ACCENT)
		}
		if clicked do settings_change(row, 0)
	}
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

// ---------------------------------------------------------------------------
// Modal menus: close/power dialog and the in-game overlay
