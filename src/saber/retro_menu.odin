package saber

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import rl "vendor:raylib"
import "platforms"

// Emulation settings: one menu for the built-in libretro frontend, reachable from the
// launcher's Settings screen and from the in-game overlay (Settings). Pages:
//   Core Options  the running core's own options (in-game only)
//   Video         aspect ratio, integer scaling, filter, scanlines, FPS counter, speed
//   Audio         game volume, audio latency
//   Controls      deadzone, A/B layout, rebinding of every pad button and key
//   Cores         which core each console uses
//
//   APP/libretro/emulation.ini     everything above except core options
//   APP/libretro/options.menu.ini  core options changed in the menu (options.ini still loads first)

Emu_Aspect :: enum {
	Core,
	Four_Three,
	Sixteen_Nine,
	Stretch,
}

EMU_ASPECT_NAMES := [Emu_Aspect]string {
	.Core         = "Core default",
	.Four_Three   = "4:3",
	.Sixteen_Nine = "16:9",
	.Stretch      = "Stretch to screen",
}

EMU_SCANLINE_NAMES := [?]string{"Off", "Light", "Strong"}
EMU_SPEEDS := [?]int{50, 75, 100, 150, 200, 300} // percent
EMU_SPEED_DEFAULT :: 2
EMU_LATENCIES := [?]int{30, 50, 80, 120, 200} // ms of audio kept buffered
EMU_LATENCY_DEFAULT :: 1

Emu_Settings :: struct {
	loaded:        bool,
	aspect:        Emu_Aspect,
	integer_scale: bool,
	smooth:        bool, // bilinear instead of sharp pixels
	scanlines:     int,
	show_fps:      bool,
	speed:         int, // index into EMU_SPEEDS
	volume:        int, // percent
	latency:       int, // index into EMU_LATENCIES
	ctl:           Emu_Controls, // global controls (retro_controls.odin); a game may have its own
	cores:         map[string]string, // platform dir -> preferred core dll
	core_opts:     map[string]string, // core option key -> value chosen in the menu
}

emu: Emu_Settings

emu_init :: proc() {
	if emu.loaded do return
	emu.loaded = true
	emu.volume = 70
	emu.speed = EMU_SPEED_DEFAULT
	emu.latency = EMU_LATENCY_DEFAULT
	emu.ctl = emu_default_controls()

	if data, err := os.read_entire_file(retro_dir("emulation.ini"), context.temp_allocator); err == nil {
		text := string(data)
		geti :: proc(text, key: string, fallback: int) -> int {
			if v, found := ini_get(text, key); found {
				if n, ok := strconv.parse_int(v); ok do return n
			}
			return fallback
		}
		emu.aspect = Emu_Aspect(clamp(geti(text, "aspect", 0), 0, len(Emu_Aspect) - 1))
		emu.integer_scale = geti(text, "integer", 0) != 0
		emu.smooth = geti(text, "smooth", 0) != 0
		emu.scanlines = clamp(geti(text, "scanlines", 0), 0, len(EMU_SCANLINE_NAMES) - 1)
		emu.show_fps = geti(text, "fps", 0) != 0
		emu.speed = clamp(geti(text, "speed", EMU_SPEED_DEFAULT), 0, len(EMU_SPEEDS) - 1)
		emu.volume = clamp(geti(text, "volume", 70), 0, 100)
		emu.latency = clamp(geti(text, "latency", EMU_LATENCY_DEFAULT), 0, len(EMU_LATENCIES) - 1)
		emu_controls_read(text, &emu.ctl)
		for p in Retro_Platform {
			if p == .None do continue
			if v, found := ini_get(text, fmt.tprintf("core.%s", RETRO_PLATFORM_DIR[p])); found && v != "" {
				emu.cores[strings.clone(RETRO_PLATFORM_DIR[p])] = strings.clone(v)
			}
		}
	}
	emu_load_core_opts()
}

emu_save :: proc() {
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, "[emulation]\naspect=%d\ninteger=%d\nsmooth=%d\nscanlines=%d\nfps=%d\nspeed=%d\nvolume=%d\nlatency=%d\n",
		int(emu.aspect), int(emu.integer_scale), int(emu.smooth), emu.scanlines, int(emu.show_fps),
		emu.speed, emu.volume, emu.latency)
	emu_controls_write(&b, &emu.ctl)
	for dir, core in emu.cores do fmt.sbprintf(&b, "core.%s=%s\n", dir, core)
	os.make_directory(retro_dir())
	_ = os.write_entire_file(retro_dir("emulation.ini"), strings.to_string(b))
	emu_game_save()
}

// --- core options chosen in the menu -----------------------------------------------------

emu_set_core_opt :: proc(key, value: string) {
	if old_k, old_v := delete_key(&emu.core_opts, key); old_k != "" {
		delete(old_k)
		delete(old_v)
	}
	emu.core_opts[strings.clone(key)] = strings.clone(value)
}

emu_load_core_opts :: proc() {
	data, err := os.read_entire_file(retro_dir("options.menu.ini"), context.temp_allocator)
	if err != nil do return
	it := string(data)
	for k, v in ini_next(&it) do if k != "" do emu_set_core_opt(k, v)
}

emu_save_core_opts :: proc() {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "[menu]\n")
	for k, v in emu.core_opts do fmt.sbprintf(&b, "%s=%s\n", k, v)
	os.make_directory(retro_dir())
	_ = os.write_entire_file(retro_dir("options.menu.ini"), strings.to_string(b))
}

emu_reset_core_options :: proc() {
	for k, v in emu.core_opts {
		delete(k)
		delete(v)
	}
	clear(&emu.core_opts)
	emu_save_core_opts()
	retro_clear_overrides()
	retro_load_overrides()
	for &o in retro.options do retro_pick_override(&o)
	retro.options_dirty = true
}

// --- helpers the frontend calls -----------------------------------------------------------

// Nintendo layout swaps the south/east and west/north buttons.
emu_joy_id :: proc(id: u8) -> u8 {
	if !emu_controls().swap_ab do return id
	switch id {
	case RETRO_DEVICE_ID_JOYPAD_B: return RETRO_DEVICE_ID_JOYPAD_A
	case RETRO_DEVICE_ID_JOYPAD_A: return RETRO_DEVICE_ID_JOYPAD_B
	case RETRO_DEVICE_ID_JOYPAD_Y: return RETRO_DEVICE_ID_JOYPAD_X
	case RETRO_DEVICE_ID_JOYPAD_X: return RETRO_DEVICE_ID_JOYPAD_Y
	}
	return id
}

emu_speed :: proc() -> f64 {
	return f64(EMU_SPEEDS[emu.speed]) / 100
}

emu_audio_target_sec :: proc() -> f64 {
	return f64(EMU_LATENCIES[emu.latency]) / 1000
}

emu_volume :: proc() -> f32 {
	return f32(emu.volume) / 100
}

emu_core_installed :: proc(name: string) -> (string, bool) {
	file := platforms.core_file_name(name)
	for dir in ([]string{retro_dir("cores"), retro_dir()}) {
		path := path_join({dir, file})
		if os.exists(path) do return path, true
	}
	for dir in platforms.SYSTEM_CORE_DIRS {
		path := path_join({dir, file})
		if os.exists(path) do return path, true
	}
	return "", false
}

emu_core_label :: proc(name: string) -> string {
	return strings.trim_suffix(name, "_libretro.dll")
}

// --- the menu ----------------------------------------------------------------------------

Emu_Page :: enum {
	Core_Options,
	Video,
	Audio,
	Controls,
	Cores,
}

EMU_PAGE_NAMES := [Emu_Page]string {
	.Core_Options = "Core Options",
	.Video        = "Video",
	.Audio        = "Audio",
	.Controls     = "Controls",
	.Cores        = "Cores",
}

Emu_Row :: struct {
	label:  string,
	value:  string,
	help:   string,
	action: bool, // activated with A instead of stepped
}

Emu_Menu :: struct {
	open:     bool,
	in_game:  bool,
	page:     Emu_Page,
	sel:      int,
	first:    int, // first visible row
	t:        f32,
}

emu_menu: Emu_Menu

EMU_BUTTON_NAMES := [16]string {
	"B (bottom)", "Y (left)", "Select", "Start", "D-Pad Up", "D-Pad Down", "D-Pad Left", "D-Pad Right",
	"A (right)", "X (top)", "L", "R", "L2", "R2", "L3", "R3",
}

emu_pad_name :: proc(b: rl.GamepadButton) -> string {
	#partial switch b {
	case .UNKNOWN: return "—"
	case .LEFT_FACE_UP: return "D-Pad Up"
	case .LEFT_FACE_DOWN: return "D-Pad Down"
	case .LEFT_FACE_LEFT: return "D-Pad Left"
	case .LEFT_FACE_RIGHT: return "D-Pad Right"
	case .RIGHT_FACE_DOWN: return "South"
	case .RIGHT_FACE_RIGHT: return "East"
	case .RIGHT_FACE_LEFT: return "West"
	case .RIGHT_FACE_UP: return "North"
	case .LEFT_TRIGGER_1: return "LB"
	case .LEFT_TRIGGER_2: return "LT"
	case .RIGHT_TRIGGER_1: return "RB"
	case .RIGHT_TRIGGER_2: return "RT"
	case .MIDDLE_LEFT: return "Back"
	case .MIDDLE_RIGHT: return "Start"
	case .MIDDLE: return "Guide"
	case .LEFT_THUMB: return "L Stick"
	case .RIGHT_THUMB: return "R Stick"
	}
	return "?"
}

emu_key_name :: proc(k: rl.KeyboardKey) -> string {
	if k == .KEY_NULL do return "—"
	return ascii_lower(fmt.tprintf("%v", k), context.temp_allocator)
}

emu_pages :: proc() -> []Emu_Page {
	@(static) all := [?]Emu_Page{.Core_Options, .Video, .Audio, .Controls, .Cores}
	return emu_menu.in_game ? all[:] : all[1:]
}

emu_open :: proc(in_game: bool) {
	emu_init()
	emu_scan_cores()
	emu_menu = {open = true, in_game = in_game, page = in_game && len(retro.options) > 0 ? .Core_Options : .Video}
	sfx_click()
}

emu_close :: proc() {
	emu_menu.open = false
	emu_capture.on = false
	emu_save()
	sfx_back()
}

emu_percent :: proc(v: int) -> string {
	return fmt.tprintf("%d%%", v)
}

emu_on_off :: proc(v: bool) -> string {
	return v ? "On" : "Off"
}

// Choices of the preferred-core row for one platform: "Auto" then every installed candidate.
emu_core_choices :: proc(p: Retro_Platform) -> [dynamic]string {
	list := make([dynamic]string, context.temp_allocator)
	append(&list, "")
	for name, i in RETRO_CORES[p] do if emu_installed[p] & (1 << uint(i)) != 0 do append(&list, name)
	return list
}

// Which RETRO_CORES candidates exist on disk; refreshed when the menu opens.
emu_installed: [Retro_Platform]u32

emu_scan_cores :: proc() {
	for p in Retro_Platform {
		emu_installed[p] = 0
		for name, i in RETRO_CORES[p] do if _, ok := emu_core_installed(name); ok do emu_installed[p] |= 1 << uint(i)
	}
}

emu_platforms :: proc() -> []Retro_Platform {
	@(static) list: [len(Retro_Platform)]Retro_Platform
	@(static) n: int
	if n == 0 {
		for p in Retro_Platform do if p != .None && !platform_external(p) {
			list[n] = p
			n += 1
		}
	}
	return list[:n]
}

emu_rows :: proc(page: Emu_Page) -> [dynamic]Emu_Row {
	rows := make([dynamic]Emu_Row, context.temp_allocator)
	switch page {
	case .Core_Options:
		append(&rows, Emu_Row{label = "Reset to defaults", value = "", action = true, help = "Puts every option of this core back to its default."})
		for &o in retro.options {
			label := o.desc != "" ? o.desc : string(o.key)
			append(&rows, Emu_Row{label = label, value = string(o.values[o.current]), help = "Some options only take effect after restarting the game."})
		}
	case .Video:
		append(&rows, Emu_Row{label = "Aspect ratio", value = EMU_ASPECT_NAMES[emu.aspect], help = "Shape of the picture. Core default uses what the console outputs."})
		append(&rows, Emu_Row{label = "Integer scaling", value = emu_on_off(emu.integer_scale), help = "Only whole-number zoom levels keep every pixel the same size."})
		append(&rows, Emu_Row{label = "Smoothing", value = emu.smooth ? "Smooth" : "Sharp pixels", help = "Smooth blurs pixels slightly; sharp keeps hard edges."})
		append(&rows, Emu_Row{label = "Scanlines", value = EMU_SCANLINE_NAMES[emu.scanlines], help = "A CRT-style line pattern over the picture."})
		append(&rows, Emu_Row{label = "Show FPS", value = emu_on_off(emu.show_fps), help = "Frames per second in the corner."})
		append(&rows, Emu_Row{label = "Emulation speed", value = emu_percent(EMU_SPEEDS[emu.speed]), help = "Slow motion or fast forward. Audio is muted when not at 100%."})
	case .Audio:
		append(&rows, Emu_Row{label = "Game volume", value = emu_percent(emu.volume), help = "Loudness of emulated games."})
		append(&rows, Emu_Row{label = "Audio latency", value = fmt.tprintf("%d ms", EMU_LATENCIES[emu.latency]), help = "Lower reacts faster; raise it if the sound crackles."})
	case .Controls:
		c := emu_controls()
		if emu_bind_row0() == 4 {
			append(&rows, Emu_Row{label = "Controls for", value = emu_game.has ? "This game only" : "All games",
				help = emu_game.has ? "This game keeps its own controls. Switch back to use the global ones." : "Switch to give this game its own controls, starting from the global ones."})
		}
		append(&rows, Emu_Row{label = "Stick deadzone", value = emu_percent(c.deadzone), help = "How far a stick must move before it counts."})
		append(&rows, Emu_Row{label = "Nintendo button layout", value = emu_on_off(c.swap_ab), help = "Swaps A/B and X/Y so the face buttons match Nintendo pads."})
		append(&rows, Emu_Row{label = "Reset controls", value = "", action = true, help = "Restores the default pad and keyboard bindings."})
		for id in 0 ..< 16 {
			value := emu_binds_label(c, id)
			if emu_capture.on && emu_capture.id == id {
				value = emu_capture.armed ? fmt.tprintf("Press a key or button...  (%ds, Esc cancels)", emu_capture_left()) : "Release everything..."
			}
			append(&rows, Emu_Row{label = EMU_BUTTON_NAMES[id], value = value, action = true,
				help = "A adds a key or button (up to 4; keys are player 1, pad inputs every player). X clears this button."})
		}
	case .Cores:
		for p in emu_platforms() {
			pref := emu.cores[RETRO_PLATFORM_DIR[p]]
			choices := emu_core_choices(p)
			value := "No core installed"
			if len(choices) > 1 do value = pref == "" ? fmt.tprintf("Auto (%s)", emu_core_label(choices[1])) : emu_core_label(pref)
			append(&rows, Emu_Row{label = RETRO_PLATFORM_NAME[p], value = value, help = "Takes effect the next time a game starts. Cores go in APP\\libretro\\cores."})
		}
	}
	return rows
}

// delta: -1 / +1 steps a value, 0 activates the row (steps forward for plain values).
emu_change :: proc(row: int, delta: int) {
	step := delta == 0 ? 1 : delta
	switch emu_menu.page {
	case .Core_Options:
		if row == 0 {
			if delta == 0 {
				emu_reset_core_options()
				retro_osd("Core options reset")
				sfx_click()
			}
			return
		}
		o := &retro.options[row - 1]
		o.current = cycle(o.current, step, len(o.values))
		emu_set_core_opt(string(o.key), string(o.values[o.current]))
		emu_save_core_opts()
		retro.options_dirty = true
		sfx_click()
	case .Video:
		switch row {
		case 0: emu.aspect = Emu_Aspect(cycle(int(emu.aspect), step, len(Emu_Aspect)))
		case 1: emu.integer_scale = !emu.integer_scale
		case 2: emu.smooth = !emu.smooth
		case 3: emu.scanlines = cycle(emu.scanlines, step, len(EMU_SCANLINE_NAMES))
		case 4: emu.show_fps = !emu.show_fps
		case 5:
			emu.speed = cycle(emu.speed, step, len(EMU_SPEEDS))
			retro.has_run = false
		}
		sfx_click()
	case .Audio:
		switch row {
		case 0:
			if delta == 0 {
				emu.volume = emu.volume >= 100 ? 0 : min(100, emu.volume + 10) // A wraps around
			} else {
				emu.volume = clamp(emu.volume + delta * 5, 0, 100)
			}
			if raudio.ok do rl.SetAudioStreamVolume(raudio.stream, emu_volume())
		case 1: emu.latency = cycle(emu.latency, step, len(EMU_LATENCIES))
		}
		sfx_click()
	case .Controls:
		c := emu_controls()
		r := row
		if emu_bind_row0() == 4 {
			if r == 0 {
				emu_game_set_own(!emu_game.has)
				sfx_click()
				return
			}
			r -= 1
		}
		switch r {
		case 0: c.deadzone = clamp(c.deadzone + (delta == 0 ? 5 : delta * 5), 0, 50)
		case 1: c.swap_ab = !c.swap_ab
		case 2:
			if delta == 0 do c^ = emu_default_controls()
		case:
			if delta == 0 do emu_capture_start(r - 3)
		}
		sfx_click()
	case .Cores:
		p := emu_platforms()[row]
		choices := emu_core_choices(p)
		if len(choices) <= 1 do return
		cur := 0
		for c, i in choices do if c == emu.cores[RETRO_PLATFORM_DIR[p]] do cur = i
		next := choices[cycle(cur, step, len(choices))]
		dir := RETRO_PLATFORM_DIR[p]
		if old_k, old_v := delete_key(&emu.cores, dir); old_k != "" {
			delete(old_k)
			delete(old_v)
		}
		if next != "" do emu.cores[strings.clone(dir)] = strings.clone(next)
		sfx_click()
	}
}

// First row of the Controls page that binds a button (the profile row comes first in-game).
emu_bind_row0 :: proc() -> int {
	return emu_menu.in_game && emu_game.active ? 4 : 3
}

emu_menu_input :: proc() {
	if emu_capture.on {
		if emu_capture_step(emu_controls()) do eat_input()
		return
	}
	pages := emu_pages()
	pi := 0
	for p, i in pages do if p == emu_menu.page do pi = i
	if input.menu_l || input.menu_r {
		emu_menu.page = pages[cycle(pi, input.menu_l ? -1 : 1, len(pages))]
		emu_menu.sel, emu_menu.first = 0, 0
		sfx_click()
		return
	}
	if input.cancel || input.power {
		emu_close()
		return
	}
	rows := emu_rows(emu_menu.page)
	n := len(rows)
	if n == 0 do return
	emu_menu.sel = clamp(emu_menu.sel, 0, n - 1)
	nav_list(&emu_menu.sel, n)
	if wheel := rl.GetMouseWheelMove(); wheel != 0 && !input.using_pad do emu_menu.sel = clamp(emu_menu.sel - int(wheel), 0, n - 1)
	row := rows[emu_menu.sel]
	if input.left && !row.action do emu_change(emu_menu.sel, -1)
	if input.right && !row.action do emu_change(emu_menu.sel, 1)
	if input.confirm do emu_change(emu_menu.sel, 0)
	if input.action && emu_menu.page == .Controls && emu_menu.sel >= emu_bind_row0() {
		emu_controls().binds[emu_menu.sel - emu_bind_row0()] = {}
		sfx_back()
	}
}

EMU_ROW_H :: 50
EMU_ROW_GAP :: 6

emu_menu_draw :: proc(w, h: f32) {
	if !modal_fade(&emu_menu.t, emu_menu.open) do return
	dim_screen(w, h, 190 * emu_menu.t)
	if emu_menu.t < 0.5 do return

	pw := min(w - PAD * 2, 940)
	ph := h - 2 * PAD - FOOTER_H
	pr := rl.Rectangle{(w - pw) * 0.5, PAD, pw, ph}
	draw_panel(pr, false, with_alpha(COL_PANEL_SOLID, 248))
	draw_t("EMULATION", pr.x + 28, pr.y + 22, 26, COL_TEXT)

	// page tabs
	pages := emu_pages()
	tx := pr.x + 28
	ty := pr.y + 66
	for p in pages {
		label := EMU_PAGE_NAMES[p]
		tw := measure_t(label, 18) + 28
		tr := rl.Rectangle{tx, ty, tw, 34}
		active := p == emu_menu.page
		hovered := !emu_capture.on && mouse_over(tr, true)
		if active || hovered do rl.DrawRectangleRounded(tr, 1, 8, with_alpha(COL_ACCENT, active ? 60 : 30))
		draw_t_center(label, tr.x + tw * 0.5, tr.y + 7, 18, active ? COL_TEXT : COL_MUTED)
		if hovered && !active && rl.IsMouseButtonPressed(.LEFT) {
			emu_menu.page = p
			emu_menu.sel, emu_menu.first = 0, 0
			sfx_click()
		}
		tx += tw + 8
	}

	rows := emu_rows(emu_menu.page)
	list := rl.Rectangle{pr.x + 20, pr.y + 116, pr.width - 40, pr.height - 116 - 54}
	if len(rows) == 0 {
		draw_t_center("Nothing to configure here", pr.x + pr.width * 0.5, list.y + 40, 20, COL_MUTED)
		draw_hints(w, h, []Hint{{"B", "Back"}, {"LB/RB", "Page"}})
		return
	}
	emu_menu.sel = clamp(emu_menu.sel, 0, len(rows) - 1)
	vis := max(1, int(list.height) / (EMU_ROW_H + EMU_ROW_GAP))
	scroll_follow(&emu_menu.first, emu_menu.sel, vis, len(rows))

	for i in emu_menu.first ..< min(len(rows), emu_menu.first + vis) {
		row := rows[i]
		r := rl.Rectangle{list.x, list.y + f32(i - emu_menu.first) * (EMU_ROW_H + EMU_ROW_GAP), list.width, EMU_ROW_H}
		if !emu_capture.on && !input.using_pad && mouse_over(r, true) && rl.GetMouseDelta() != {} && emu_menu.sel != i {
			emu_menu.sel = i
			hover_enter(fmt.tprintf("emu-%d", i))
		}
		focused := emu_menu.sel == i
		rl.DrawRectangleRounded(r, roundness(r, 10), 8, focused ? with_alpha(COL_ACCENT, 38) : with_alpha(COL_TINT, 10))
		if focused do rl.DrawRectangleRoundedLinesEx(r, roundness(r, 10), 8, 1.5, COL_ACCENT_SOFT)
		draw_t_fit(row.label, r.x + 20, r.y + 14, r.width * 0.4 - 24, 20, focused ? COL_TEXT : COL_MUTED, focused)
		val := rl.Rectangle{r.x + r.width * 0.42, r.y + 4, r.width * 0.58 - 12, r.height - 8}
		if row.action {
			draw_t_fit(row.value, val.x + 8, r.y + 15, val.width - 50, 18, focused ? COL_TEXT : COL_MUTED, false)
			draw_glyph("A", val.x + val.width - 30, r.y + r.height * 0.5)
			if !emu_capture.on && focused && mouse_over(r, true) && rl.IsMouseButtonPressed(.LEFT) do emu_change(i, 0)
		} else if d := draw_stepper(val, row.value, 0, 0, focused, modal = true); d != 0 && !emu_capture.on {
			emu_menu.sel = i
			emu_change(i, d)
		}
		if !emu_capture.on && !row.action && focused && mouse_over(rl.Rectangle{r.x, r.y, r.width * 0.42, r.height}, true) && rl.IsMouseButtonPressed(.LEFT) {
			emu_change(i, 0)
		}
	}
	draw_scrollbar({list.x + list.width + 4, list.y, 4, list.height}, f32(emu_menu.first), vis, len(rows), COL_ACCENT_SOFT, with_alpha(COL_TINT, 20))
	draw_t_fit(rows[emu_menu.sel].help, pr.x + 28, pr.y + pr.height - 38, pr.width - 56, 16, COL_MUTED, false)

	if emu_capture.on {
		draw_hints(w, h, []Hint{{"Esc", "Cancel"}})
	} else if emu_menu.page == .Controls && emu_menu.sel >= emu_bind_row0() {
		draw_hints(w, h, []Hint{{"B", "Back"}, {"LB/RB", "Page"}, {"A", "Add"}, {"X", "Clear"}})
	} else {
		hints := [?]Hint{{"B", "Back"}, {"LB/RB", "Page"}, {"A", "Select"}}
		draw_hints(w, h, hints[:])
	}
}

// In-game: runs the menu over the paused picture until it closes.
emu_menu_run_in_game :: proc() {
	emu_open(true)
	emu_menu.t = 1
	for first := true; emu_menu.open; first = false {
		if !retro_overlay_input(first) {
			emu_close()
			return
		}
		emu_menu_input()
		w, h := retro_overlay_begin()
		emu_menu_draw(w, h)
		retro_overlay_end()
	}
}

// ======== retro_controls ========

// Emulated controller bindings. Every libretro joypad button takes up to EMU_BINDS_PER inputs:
// keyboard keys (player 1), pad buttons and pad axes (sticks / analog triggers, every pad).
// The global set lives in emulation.ini; a game can carry its own copy in
// APP/libretro/controls/<platform>-<save key>.ini, used whenever that game runs.

EMU_BINDS_PER :: 4
EMU_AXIS_ON :: 0.5      // a stick pushed this far counts as pressed
EMU_TRIGGER_ON :: -0.5 // triggers rest at -1
EMU_CAPTURE_SEC :: 8.0

Emu_Bind_Kind :: enum u8 {
	None,
	Key,  // code = rl.KeyboardKey
	Pad,  // code = rl.GamepadButton
	Axis, // code = axis * 2 + (1 = positive direction)
}

Emu_Bind :: struct {
	kind: Emu_Bind_Kind,
	code: i32,
}

Emu_Controls :: struct {
	deadzone: int,  // percent
	swap_ab:  bool, // Nintendo layout: A/B and X/Y trade places
	binds:    [16][EMU_BINDS_PER]Emu_Bind, // by libretro joypad id
}

// The running game's own controls, when it has any.
Emu_Game_Controls :: struct {
	active: bool, // a game is running: the in-game menu may edit its profile
	has:    bool, // it has its own controls file
	key:    string,
	title:  string,
	ctl:    Emu_Controls,
}

emu_game: Emu_Game_Controls

// The controls in effect now.
emu_controls :: proc() -> ^Emu_Controls {
	return emu_game.active && emu_game.has ? &emu_game.ctl : &emu.ctl
}

emu_default_controls :: proc() -> Emu_Controls {
	c := Emu_Controls{deadzone = 15}
	for b in RETRO_PAD_BINDS do emu_bind_add(&c, int(b.id), {.Pad, i32(b.button)})
	emu_bind_add(&c, RETRO_DEVICE_ID_JOYPAD_L2, {.Pad, i32(rl.GamepadButton.LEFT_TRIGGER_2)})
	emu_bind_add(&c, RETRO_DEVICE_ID_JOYPAD_L2, {.Axis, i32(rl.GamepadAxis.LEFT_TRIGGER) * 2 + 1})
	emu_bind_add(&c, RETRO_DEVICE_ID_JOYPAD_R2, {.Pad, i32(rl.GamepadButton.RIGHT_TRIGGER_2)})
	emu_bind_add(&c, RETRO_DEVICE_ID_JOYPAD_R2, {.Axis, i32(rl.GamepadAxis.RIGHT_TRIGGER) * 2 + 1})
	for k in RETRO_KEY_BINDS do emu_bind_add(&c, int(k.id), {.Key, i32(k.key)})
	return c
}

// Adds `b` to `id` unless it is already there; a full row drops its oldest binding.
emu_bind_add :: proc(c: ^Emu_Controls, id: int, b: Emu_Bind) {
	row := &c.binds[id]
	for o in row do if o == b do return
	for &o in row do if o.kind == .None {
		o = b
		return
	}
	for i in 0 ..< EMU_BINDS_PER - 1 do row[i] = row[i + 1]
	row[EMU_BINDS_PER - 1] = b
}

emu_bind_name :: proc(b: Emu_Bind) -> string {
	switch b.kind {
	case .None: return ""
	case .Key:  return fmt.tprintf("Key %s", emu_key_name(rl.KeyboardKey(b.code)))
	case .Pad:  return emu_pad_name(rl.GamepadButton(b.code))
	case .Axis:
		pos := b.code & 1 == 1
		switch rl.GamepadAxis(b.code / 2) {
		case .LEFT_X:        return pos ? "L Stick Right" : "L Stick Left"
		case .LEFT_Y:        return pos ? "L Stick Down" : "L Stick Up"
		case .RIGHT_X:       return pos ? "R Stick Right" : "R Stick Left"
		case .RIGHT_Y:       return pos ? "R Stick Down" : "R Stick Up"
		case .LEFT_TRIGGER:  return "LT (analog)"
		case .RIGHT_TRIGGER: return "RT (analog)"
		}
	}
	return "?"
}

emu_binds_label :: proc(c: ^Emu_Controls, id: int) -> string {
	b := strings.builder_make(context.temp_allocator)
	for o in c.binds[id] {
		if o.kind == .None do continue
		if strings.builder_len(b) > 0 do strings.write_string(&b, "  ·  ")
		strings.write_string(&b, emu_bind_name(o))
	}
	return strings.builder_len(b) > 0 ? strings.to_string(b) : "Unbound"
}

// --- reading the bindings ------------------------------------------------------------------

emu_axis_down :: proc(pad: i32, code: i32) -> bool {
	axis := rl.GamepadAxis(code / 2)
	v := rl.GetGamepadAxisMovement(pad, axis)
	if axis == .LEFT_TRIGGER || axis == .RIGHT_TRIGGER do return v > EMU_TRIGGER_ON
	return code & 1 == 1 ? v > EMU_AXIS_ON : v < -EMU_AXIS_ON
}

// Joypad bits from one pad's buttons / axes (keys are added for port 0 separately).
emu_pad_bits :: proc(c: ^Emu_Controls, pad: i32) -> (bits: u16) {
	for row, id in c.binds {
		for b in row {
			down := false
			#partial switch b.kind {
			case .Pad:
				down = rl.IsGamepadButtonDown(pad, rl.GamepadButton(b.code))
				for cb, i in COMBO_BUTTONS do if rl.GamepadButton(b.code) == cb && combo_override[i] != 0 do down = combo_override[i] > 0
			case .Axis: down = emu_axis_down(pad, b.code)
			}
			if down {
				bits |= 1 << emu_joy_id(u8(id))
				break
			}
		}
	}
	return
}

emu_key_bits :: proc(c: ^Emu_Controls) -> (bits: u16) {
	for row, id in c.binds {
		for b in row do if b.kind == .Key && rl.IsKeyDown(rl.KeyboardKey(b.code)) {
			bits |= 1 << emu_joy_id(u8(id))
			break
		}
	}
	return
}

// --- capture (rebinding in the menu) -------------------------------------------------------
// The capture waits until every key and button is released (the A / Enter / click that started
// it included), then takes the first new press. raylib's GetGamepadButtonPressed can't be used:
// it keeps reporting the last button, so A used to bind to itself at once.

Emu_Capture :: struct {
	on:      bool,
	armed:   bool, // everything was released since it started
	id:      int,
	started: f64,
}

emu_capture: Emu_Capture

emu_capture_start :: proc(id: int) {
	emu_capture = {on = true, id = id, started = rl.GetTime()}
}

emu_capture_left :: proc() -> int {
	return max(0, int(EMU_CAPTURE_SEC - (rl.GetTime() - emu_capture.started) + 0.999))
}

// The input held right now, if any (keys, then pad buttons, then axes).
emu_input_held :: proc() -> (Emu_Bind, bool) {
	for k in i32(32) ..= i32(348) {
		if rl.IsKeyDown(rl.KeyboardKey(k)) do return {.Key, k}, true
	}
	for p in 0 ..< i32(MAX_PADS) {
		if !rl.IsGamepadAvailable(p) do continue
		for b in i32(rl.GamepadButton.LEFT_FACE_UP) ..= i32(rl.GamepadButton.RIGHT_THUMB) {
			if rl.IsGamepadButtonDown(p, rl.GamepadButton(b)) do return {.Pad, b}, true
		}
		for a in i32(0) ..< 6 {
			v := rl.GetGamepadAxisMovement(p, rl.GamepadAxis(a))
			if a >= 4 {
				if v > 0.3 do return {.Axis, a * 2 + 1}, true
			} else if abs(v) > 0.7 {
				return {.Axis, a * 2 + (v > 0 ? 1 : 0)}, true
			}
		}
	}
	return {}, false
}

// One frame of capture; returns true when it ended this frame.
emu_capture_step :: proc(c: ^Emu_Controls) -> bool {
	if rl.GetTime() - emu_capture.started > EMU_CAPTURE_SEC {
		emu_capture.on = false
		sfx_back()
		return true
	}
	held, any := emu_input_held()
	if !emu_capture.armed {
		emu_capture.armed = !any
		return false
	}
	if !any do return false
	emu_capture.on = false
	if held.kind == .Key && rl.KeyboardKey(held.code) == .ESCAPE {
		sfx_back()
		return true
	}
	emu_bind_add(c, emu_capture.id, held)
	sfx_click()
	return true
}

// --- saving --------------------------------------------------------------------------------

// "bind.<id>=K65,P7,A9"
emu_controls_write :: proc(b: ^strings.Builder, c: ^Emu_Controls) {
	fmt.sbprintf(b, "deadzone=%d\nswap_ab=%d\n", c.deadzone, int(c.swap_ab))
	for row, id in c.binds {
		fmt.sbprintf(b, "bind.%d=", id)
		n := 0
		for o in row {
			if o.kind == .None do continue
			tags := "-KPA"
			fmt.sbprintf(b, "%s%c%d", n > 0 ? "," : "", tags[int(o.kind)], o.code)
			n += 1
		}
		strings.write_byte(b, '\n')
	}
}

// Reads the controls in `text` over `c`. found = it had any bindings.
emu_controls_read :: proc(text: string, c: ^Emu_Controls) -> (found: bool) {
	if v, ok := ini_get(text, "deadzone"); ok do c.deadzone = clamp(strconv.parse_int(v) or_else 15, 0, 50)
	if v, ok := ini_get(text, "swap_ab"); ok do c.swap_ab = v == "1"
	for id in 0 ..< 16 {
		v, ok := ini_get(text, fmt.tprintf("bind.%d", id))
		if !ok do continue
		found = true
		c.binds[id] = {}
		it := v
		for part in strings.split_iterator(&it, ",") {
			p := strings.trim_space(part)
			if len(p) < 2 do continue
			code, cok := strconv.parse_int(p[1:])
			if !cok do continue
			kind: Emu_Bind_Kind
			switch p[0] {
			case 'K': kind = .Key
			case 'P': kind = .Pad
			case 'A': kind = .Axis
			case: continue
			}
			emu_bind_add(c, id, {kind, i32(code)})
		}
	}
	if found do return
	// Saber 1.x: pad.<id>=button, key.<id>.<slot>=key
	for id in 0 ..< 16 {
		if v, ok := ini_get(text, fmt.tprintf("pad.%d", id)); ok {
			found = true
			c.binds[id] = {}
			if n, nok := strconv.parse_int(v); nok && n > 0 && n <= int(rl.GamepadButton.RIGHT_THUMB) do emu_bind_add(c, id, {.Pad, i32(n)})
		}
		for slot in 0 ..< 2 {
			if v, ok := ini_get(text, fmt.tprintf("key.%d.%d", id, slot)); ok {
				if n, nok := strconv.parse_int(v); nok && n > 0 && n < 512 do emu_bind_add(c, id, {.Key, i32(n)})
			}
		}
	}
	if found {
		// 1.x always read the analog triggers as L2 / R2
		emu_bind_add(c, RETRO_DEVICE_ID_JOYPAD_L2, {.Axis, i32(rl.GamepadAxis.LEFT_TRIGGER) * 2 + 1})
		emu_bind_add(c, RETRO_DEVICE_ID_JOYPAD_R2, {.Axis, i32(rl.GamepadAxis.RIGHT_TRIGGER) * 2 + 1})
	}
	return
}

emu_game_path :: proc() -> string {
	return retro_dir("controls", fmt.tprintf("%s.ini", emu_game.key))
}

// retro_play: picks up the game's own controls, if it has a file.
emu_game_begin :: proc(g: ^Game, save_key: string) {
	emu_game_end()
	emu_game.active = true
	emu_game.key = strings.clone(safe_file_name(fmt.tprintf("%s-%s", RETRO_PLATFORM_DIR[g.platform], save_key)))
	emu_game.title = strings.clone(g.title)
	if data, err := os.read_entire_file(emu_game_path(), context.temp_allocator); err == nil {
		emu_game.ctl = emu.ctl
		emu_game.has = emu_controls_read(string(data), &emu_game.ctl)
	}
}

emu_game_end :: proc() {
	delete(emu_game.key)
	delete(emu_game.title)
	emu_game = {}
}

emu_game_save :: proc() {
	if !emu_game.active || !emu_game.has do return
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, "; controls for %s\n[controls]\n", emu_game.title)
	emu_controls_write(&b, &emu_game.ctl)
	os.make_directory(retro_dir())
	os.make_directory(retro_dir("controls"))
	_ = os.write_entire_file(emu_game_path(), strings.to_string(b))
}

// Switches the running game between its own controls (starting from the global ones) and the global set.
emu_game_set_own :: proc(own: bool) {
	if !emu_game.active || own == emu_game.has do return
	emu_game.has = own
	if own {
		emu_game.ctl = emu.ctl
		emu_game_save()
	} else {
		_ = os.remove(emu_game_path())
	}
}
