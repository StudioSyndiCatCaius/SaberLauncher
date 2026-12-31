package saber

import "core:fmt"
import "core:math"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import rl "vendor:raylib"
import "platforms"

// Emulation settings: one menu for the built-in libretro frontend, reachable from the launcher's
// Settings screen, from a game's actions menu (Game Settings) and from the in-game overlay.
// A sidebar of pages, each a list that can open submenus (B goes back up):
//   Core Options  the running core's own options, in the core's categories (in-game only)
//   Video         aspect ratio, integer scaling, filter, scanlines, FPS counter, speed
//   Audio         game volume, audio latency
//   Controls      deadzone, face layout, Button Mapping (bindings + a live controller picture),
//                 Map All Buttons (one button after another)
//   Cores         which core each console uses
//
// With a game picked (in-game, or Game Settings from its menu) Y switches between All Games and
// This Game. This Game edits only that game: its own video / audio values, core options, core and
// controls. Rows the game sets itself carry a GAME badge; X puts a row back to the global value.
//
//   APP/libretro/emulation.ini        everything global except core options
//   APP/libretro/options.menu.ini     core options changed in the menu (options.ini still loads first)
//   APP/libretro/games/<key>.ini      a game's own values, core (core=) and core options (opt.<key>=)
//   APP/libretro/controls/<key>.ini   a game's own controls
// <key> = <platform>-<save key> (retro_save_key).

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
EMU_OFF_ON := [?]string{"Off", "On"}
// Emulation speed in percent: slow motion, normal, fast forward. It is for this session only:
// every game starts at normal speed (EMU_SPEED_NORMAL).
EMU_SPEEDS := [?]int{25, 50, 75, 100, 125, 150, 200, 300, 400, 500, 600, 700}
EMU_SPEED_NORMAL :: 100
EMU_FF_DEFAULT :: 300 // what F3 / the first fast forward goes to
EMU_LATENCIES := [?]int{30, 50, 80, 120, 200} // ms of audio kept buffered
EMU_LATENCY_DEFAULT :: 1

// The video / audio settings, each stored as an int (Volume in percent, the others a choice index).
Emu_Field :: enum {
	Aspect,
	Integer,
	Smooth,
	Scanlines,
	Show_FPS,
	Speed,       // percent (EMU_SPEEDS); not saved
	Speed_Sound, // sound keeps playing (time-stretched) away from normal speed
	Volume,
	Latency,
}

Emu_Field_Info :: struct {
	key:    string, // emulation.ini and the game files ("" = not saved)
	label:  string,
	help:   string,
	def:    int,
	game:   bool, // a game can have its own value
	toggle: bool, // an On / Off switch
}

EMU_FIELDS := [Emu_Field]Emu_Field_Info {
	.Aspect    = {"aspect", "Aspect ratio", "Shape of the picture. Core default uses what the console outputs.", 0, true, false},
	.Integer   = {"integer", "Integer scaling", "Zooms by whole numbers only, so every pixel keeps the same size (may leave borders).", 0, true, true},
	.Smooth    = {"smooth", "Pixel filter", "Sharp keeps hard pixel edges; Smooth blurs them slightly.", 0, true, false},
	.Scanlines = {"scanlines", "Scanlines", "A CRT-style line pattern over the picture.", 0, true, false},
	.Show_FPS  = {"fps", "Show FPS", "Frames per second in the top corner.", 0, false, true},
	.Speed     = {"", "Emulation speed", "Slow motion or fast forward, for this session (also LB / RB in the pause menu, F3 on the keyboard). Every game starts at normal speed.", EMU_SPEED_NORMAL, false, false},
	.Speed_Sound = {"speed_sound", "Sound at other speeds", "Keeps the game's sound playing in slow motion and fast forward, at its normal pitch. Off mutes it.", 1, false, true},
	.Volume    = {"volume", "Game volume", "Loudness of emulated games.", 70, true, false},
	.Latency   = {"latency", "Audio latency", "Lower reacts faster; raise it if the sound crackles.", EMU_LATENCY_DEFAULT, true, false},
}

emu_field_count :: proc(f: Emu_Field) -> int {
	switch f {
	case .Aspect:                      return len(Emu_Aspect)
	case .Integer, .Smooth, .Show_FPS, .Speed_Sound: return 2
	case .Scanlines:                   return len(EMU_SCANLINE_NAMES)
	case .Speed:                       return len(EMU_SPEEDS)
	case .Volume:                      return 21 // 0..100% in 5% steps
	case .Latency:                     return len(EMU_LATENCIES)
	}
	return 1
}

// Choice index of stored value v, and back.
emu_field_index :: proc(f: Emu_Field, v: int) -> int {
	#partial switch f {
	case .Volume: return clamp((v + 2) / 5, 0, emu_field_count(f) - 1)
	case .Speed:  return emu_speed_index(v)
	}
	return clamp(v, 0, emu_field_count(f) - 1)
}

emu_field_value :: proc(f: Emu_Field, i: int) -> int {
	#partial switch f {
	case .Volume: return i * 5
	case .Speed:  return EMU_SPEEDS[clamp(i, 0, len(EMU_SPEEDS) - 1)]
	}
	return i
}

// The EMU_SPEEDS entry nearest to `percent`.
emu_speed_index :: proc(percent: int) -> int {
	best := 0
	for v, i in EMU_SPEEDS do if abs(v - percent) < abs(EMU_SPEEDS[best] - percent) do best = i
	return best
}

// "0.25x", "1x", "7x"
emu_speed_short :: proc(percent: int) -> string {
	if percent % 100 == 0 do return fmt.tprintf("%dx", percent / 100)
	if percent % 10 == 0 do return fmt.tprintf("%d.%dx", percent / 100, (percent % 100) / 10)
	return fmt.tprintf("%d.%02dx", percent / 100, percent % 100)
}

// "Normal (1x)", "Slow motion (0.5x)", "Fast forward (3x)"
emu_speed_text :: proc(percent: int) -> string {
	kind := percent < EMU_SPEED_NORMAL ? "Slow motion" : percent > EMU_SPEED_NORMAL ? "Fast forward" : "Normal"
	return fmt.tprintf("%s (%s)", kind, emu_speed_short(percent))
}

emu_ff_last := EMU_FF_DEFAULT // the last fast-forward speed: F3 goes back to it

// Changes the session's speed (the pause menu's strip, LB / RB, F3, the settings row).
emu_speed_set :: proc(percent: int) {
	if percent == emu.vals[.Speed] do return
	emu.vals[.Speed] = percent
	emu_field_applied(.Speed)
}

// F3: normal speed <-> the last fast-forward speed.
emu_speed_toggle :: proc() {
	emu_speed_set(emu.vals[.Speed] == EMU_SPEED_NORMAL ? emu_ff_last : EMU_SPEED_NORMAL)
}

emu_speed_sound :: proc() -> bool {
	return emu.vals[.Speed_Sound] != 0
}

emu_field_choice :: proc(f: Emu_Field, i: int) -> string {
	switch f {
	case .Aspect:            return EMU_ASPECT_NAMES[Emu_Aspect(i)]
	case .Integer, .Show_FPS, .Speed_Sound: return i != 0 ? "On" : "Off"
	case .Smooth:            return i != 0 ? "Smooth" : "Sharp"
	case .Scanlines:         return EMU_SCANLINE_NAMES[i]
	case .Speed:             return emu_speed_text(EMU_SPEEDS[i])
	case .Volume:            return fmt.tprintf("%d%%", i * 5)
	case .Latency:           return fmt.tprintf("%d ms", EMU_LATENCIES[i])
	}
	return ""
}

emu_field_choices :: proc(f: Emu_Field) -> []string {
	list := make([]string, emu_field_count(f), context.temp_allocator)
	for &c, i in list do c = emu_field_choice(f, i)
	return list
}

Emu_Settings :: struct {
	loaded:    bool,
	vals:      [Emu_Field]int,
	ctl:       Emu_Controls, // global controls; a game may have its own (emu_game)
	cores:     map[string]string, // platform dir -> preferred core dll
	core_opts: map[string]string, // core option key -> value chosen in the menu
}

emu: Emu_Settings

// The value in effect: the game's own when it has one, else the global one.
emu_get :: proc(f: Emu_Field) -> int {
	if emu_game.active && f in emu_game.set do return emu_game.vals[f]
	return emu.vals[f]
}

emu_init :: proc() {
	if emu.loaded do return
	emu.loaded = true
	for info, f in EMU_FIELDS do emu.vals[f] = info.def
	emu.ctl = emu_default_controls()

	if data, err := os.read_entire_file(retro_dir("emulation.ini"), context.temp_allocator); err == nil {
		text := string(data)
		emu_fields_read(text, &emu.vals, nil)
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

// Reads the fields `text` has into vals (marking each in set, when given).
emu_fields_read :: proc(text: string, vals: ^[Emu_Field]int, set: ^bit_set[Emu_Field]) {
	for info, f in EMU_FIELDS {
		if info.key == "" do continue
		v, found := ini_get(text, info.key)
		if !found do continue
		n, ok := strconv.parse_int(v)
		if !ok do continue
		vals^[f] = emu_field_value(f, emu_field_index(f, n))
		if set != nil do set^ += {f}
	}
}

emu_save :: proc() {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "[emulation]\n")
	for info, f in EMU_FIELDS do if info.key != "" do fmt.sbprintf(&b, "%s=%d\n", info.key, emu.vals[f])
	emu_controls_write(&b, &emu.ctl)
	for dir, core in emu.cores do fmt.sbprintf(&b, "core.%s=%s\n", dir, core)
	os.make_directory(retro_dir())
	_ = os.write_entire_file(retro_dir("emulation.ini"), strings.to_string(b))
	emu_game_save()
}

// --- string maps (core options, cores) -----------------------------------------------------

emu_map_set :: proc(m: ^map[string]string, key, value: string) {
	emu_map_del(m, key)
	m[strings.clone(key)] = strings.clone(value)
}

emu_map_del :: proc(m: ^map[string]string, key: string) -> bool {
	old_k, old_v := delete_key(m, key)
	if old_k == "" do return false
	delete(old_k)
	delete(old_v)
	return true
}

emu_map_clear :: proc(m: ^map[string]string) {
	for k, v in m {
		delete(k)
		delete(v)
	}
	clear(m)
}

// --- core options chosen in the menu -----------------------------------------------------

emu_load_core_opts :: proc() {
	data, err := os.read_entire_file(retro_dir("options.menu.ini"), context.temp_allocator)
	if err != nil do return
	it := string(data)
	for k, v in ini_next(&it) do if k != "" do emu_map_set(&emu.core_opts, k, v)
}

emu_save_core_opts :: proc() {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "[menu]\n")
	for k, v in emu.core_opts do fmt.sbprintf(&b, "%s=%s\n", k, v)
	os.make_directory(retro_dir())
	_ = os.write_entire_file(retro_dir("options.menu.ini"), strings.to_string(b))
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
	return f64(emu_get(.Speed)) / 100
}

emu_audio_target_sec :: proc() -> f64 {
	return f64(EMU_LATENCIES[emu_get(.Latency)]) / 1000
}

emu_volume :: proc() -> f32 {
	return f32(emu_get(.Volume)) / 100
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
	return strings.trim_suffix(strings.trim_suffix(name, ".dll"), "_libretro")
}

// Which RETRO_CORES candidates exist on disk; refreshed when the library is scanned, the menu opens and
// a game starts.
emu_installed: [Retro_Platform]u32

emu_scan_cores :: proc() {
	for p in Retro_Platform {
		emu_installed[p] = 0
		for name, i in RETRO_CORES[p] do if _, ok := emu_core_installed(name); ok do emu_installed[p] |= 1 << uint(i)
	}
}

// Every installed candidate core of a platform, in preference order.
emu_cores_of :: proc(p: Retro_Platform) -> [dynamic]string {
	list := make([dynamic]string, context.temp_allocator)
	for name, i in RETRO_CORES[p] do if emu_installed[p] & (1 << uint(i)) != 0 do append(&list, name)
	return list
}

emu_platforms :: proc() -> []Retro_Platform {
	@(static) list: [len(Retro_Platform)]Retro_Platform
	@(static) n: int
	if n == 0 {
		for p in Retro_Platform do if len(RETRO_CORES[p]) > 0 {
			list[n] = p
			n += 1
		}
	}
	return list[:n]
}

EMU_MAKERS := [?]string{"Nintendo", "Sony", "Sega", "Microsoft", "Other"}

emu_maker :: proc(p: Retro_Platform) -> string {
	#partial switch p {
	case .PS1, .PS2, .PSP, .PS3, .VITA, .PS4: return "Sony"
	case .GB, .GBC, .GBA, .NES, .SNES, .N64, .NDS, .GC, .WII, .N3DS, .SWITCH: return "Nintendo"
	case .MD, .SMS, .GG, .DC: return "Sega"
	case .XBOX, .X360: return "Microsoft"
	}
	return "Other"
}

// The core the console's games get: its pick in Cores, else the first installed one.
emu_console_core_label :: proc(p: Retro_Platform) -> string {
	installed := emu_cores_of(p)
	if len(installed) == 0 do return "none installed"
	if pref, ok := emu.cores[RETRO_PLATFORM_DIR[p]]; ok {
		for name in installed do if name == pref do return emu_core_label(pref)
	}
	return emu_core_label(installed[0])
}

// ======== this game's own settings ========

// A game's own settings: the game running now, or one picked from the launcher (Game Settings).
Emu_Game :: struct {
	active:    bool, // there is a game: the menu offers This Game
	running:   bool, // it is running: its core options can be edited
	platform:  Retro_Platform,
	key:       string, // <platform>-<save key>: names its files
	title:     string,
	has:       bool,   // it has its own controls (controls/<key>.ini)
	ctl:       Emu_Controls,
	set:       bit_set[Emu_Field], // fields it has its own value for (games/<key>.ini)
	vals:      [Emu_Field]int,
	core:      string, // its own core ("" = the console's)
	core_opts: map[string]string,
	dirty:     bool, // games/<key>.ini needs writing
}

emu_game: Emu_Game

emu_game_key :: proc(g: ^Game) -> string {
	if g.platform == .None || platform_external(g.platform) do return ""
	save_key, _ := retro_save_key(g)
	if save_key == "" do return ""
	return safe_file_name(fmt.tprintf("%s-%s", RETRO_PLATFORM_DIR[g.platform], save_key))
}

emu_game_settings_path :: proc(key := "") -> string {
	return retro_dir("games", fmt.tprintf("%s.ini", key != "" ? key : emu_game.key))
}

emu_game_controls_path :: proc() -> string {
	return retro_dir("controls", fmt.tprintf("%s.ini", emu_game.key))
}

emu_game_fields :: proc() -> (s: bit_set[Emu_Field]) {
	for info, f in EMU_FIELDS do if info.game do s += {f}
	return
}

// The game's own core, read before it starts (retro_play).
emu_game_core_of :: proc(g: ^Game) -> string {
	key := emu_game_key(g)
	if key == "" do return ""
	data, err := os.read_entire_file(emu_game_settings_path(key), context.temp_allocator)
	if err != nil do return ""
	v, _ := ini_get(string(data), "core")
	return v
}

// Picks up the game's own settings and controls. running = it is being played (retro_play).
emu_game_begin :: proc(g: ^Game, running: bool) {
	emu_game_end()
	key := emu_game_key(g)
	if key == "" do return
	emu_init()
	emu_game.active = true
	emu_game.running = running
	emu_game.platform = g.platform
	emu_game.key = strings.clone(key)
	emu_game.title = strings.clone(g.title)
	if data, err := os.read_entire_file(emu_game_controls_path(), context.temp_allocator); err == nil {
		emu_game.ctl = emu.ctl
		emu_game.has = emu_controls_read(string(data), &emu_game.ctl)
	}
	if data, err := os.read_entire_file(emu_game_settings_path(), context.temp_allocator); err == nil {
		text := string(data)
		emu_fields_read(text, &emu_game.vals, &emu_game.set)
		emu_game.set &= emu_game_fields()
		it := text
		for k, v in ini_next(&it) {
			if k == "core" && v != "" {
				emu_game.core = strings.clone(v)
			} else if strings.has_prefix(k, "opt.") && len(k) > 4 {
				emu_map_set(&emu_game.core_opts, k[4:], v)
			}
		}
	}
}

emu_game_end :: proc() {
	delete(emu_game.key)
	delete(emu_game.title)
	delete(emu_game.core)
	emu_map_clear(&emu_game.core_opts)
	delete(emu_game.core_opts)
	emu_game = {}
}

emu_game_save :: proc() {
	if !emu_game.active do return
	if emu_game.has {
		b := strings.builder_make(context.temp_allocator)
		fmt.sbprintf(&b, "; controls for %s\n[controls]\n", emu_game.title)
		emu_controls_write(&b, &emu_game.ctl)
		os.make_directory(retro_dir())
		os.make_directory(retro_dir("controls"))
		_ = os.write_entire_file(emu_game_controls_path(), strings.to_string(b))
	}
	if !emu_game.dirty do return
	emu_game.dirty = false
	if emu_game.set == {} && emu_game.core == "" && len(emu_game.core_opts) == 0 {
		_ = os.remove(emu_game_settings_path())
		return
	}
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, "; Saber settings for %s\n[game]\n", emu_game.title)
	for info, f in EMU_FIELDS do if f in emu_game.set do fmt.sbprintf(&b, "%s=%d\n", info.key, emu_game.vals[f])
	if emu_game.core != "" do fmt.sbprintf(&b, "core=%s\n", emu_game.core)
	for k, v in emu_game.core_opts do fmt.sbprintf(&b, "opt.%s=%s\n", k, v)
	os.make_directory(retro_dir())
	os.make_directory(retro_dir("games"))
	_ = os.write_entire_file(emu_game_settings_path(), strings.to_string(b))
}

// How many things the game sets itself (the This Game tab's badge).
emu_game_overrides :: proc() -> int {
	if !emu_game.active do return 0
	return card(emu_game.set) + (emu_game.core != "" ? 1 : 0) + len(emu_game.core_opts) + (emu_game.has ? 1 : 0)
}

// Gives the game its own controls (starting from the global ones), or drops them.
emu_game_set_own :: proc(own: bool) {
	if !emu_game.active || own == emu_game.has do return
	emu_game.has = own
	if own {
		emu_game.ctl = emu.ctl
		emu_game_save()
	} else {
		_ = os.remove(emu_game_controls_path())
	}
}

emu_game_clear_core_opts :: proc() {
	emu_map_clear(&emu_game.core_opts)
	emu_game.dirty = true
	if emu_game.running do retro_refresh_options()
}

// ======== editing in the current view (All Games / This Game) ========

emu_scope_game :: proc() -> bool {
	return emu_game.active && emu_menu.game_scope
}

// A field's value as the current view shows it.
emu_field_shown :: proc(f: Emu_Field) -> int {
	return emu_scope_game() ? emu_get(f) : emu.vals[f]
}

emu_field_set :: proc(f: Emu_Field, idx: int) {
	v := emu_field_value(f, clamp(idx, 0, emu_field_count(f) - 1))
	if emu_scope_game() && EMU_FIELDS[f].game {
		emu_game.set += {f}
		emu_game.vals[f] = v
		emu_game.dirty = true
	} else {
		emu.vals[f] = v
	}
	emu_field_applied(f)
}

// This Game: back to the global value. All Games: back to the default.
emu_field_reset :: proc(f: Emu_Field) -> bool {
	if emu_scope_game() && EMU_FIELDS[f].game {
		if f not_in emu_game.set do return false
		emu_game.set -= {f}
		emu_game.dirty = true
	} else {
		if emu.vals[f] == EMU_FIELDS[f].def do return false
		emu.vals[f] = EMU_FIELDS[f].def
	}
	emu_field_applied(f)
	return true
}

emu_field_applied :: proc(f: Emu_Field) {
	#partial switch f {
	case .Volume: if raudio.ok do rl.SetAudioStreamVolume(raudio.stream, emu_volume())
	case .Speed:
		if emu.vals[.Speed] > EMU_SPEED_NORMAL do emu_ff_last = emu.vals[.Speed]
		retro.has_run = false // pacing starts over
		retro_stretch_reset()
	}
}

// A core option's value as the current view shows it.
emu_opt_shown :: proc(o: ^Retro_Option) -> int {
	return emu_scope_game() ? o.current : retro_option_base(o)
}

emu_opt_game_has :: proc(o: ^Retro_Option) -> bool {
	return emu_game.active && string(o.key) in emu_game.core_opts
}

emu_opt_set :: proc(o: ^Retro_Option, idx: int) {
	value := string(o.values[clamp(idx, 0, len(o.values) - 1)])
	if emu_scope_game() {
		emu_map_set(&emu_game.core_opts, string(o.key), value)
		emu_game.dirty = true
	} else {
		emu_map_set(&emu.core_opts, string(o.key), value)
		emu_save_core_opts()
	}
	retro_refresh_options()
}

// This Game: back to the global value. All Games: drops the menu's choice (back to the default).
emu_opt_reset :: proc(o: ^Retro_Option) -> bool {
	if emu_scope_game() {
		if !emu_map_del(&emu_game.core_opts, string(o.key)) do return false
		emu_game.dirty = true
	} else {
		if !emu_map_del(&emu.core_opts, string(o.key)) do return false
		emu_save_core_opts()
	}
	retro_refresh_options()
	return true
}

emu_reset_core_options :: proc() {
	emu_map_clear(&emu.core_opts)
	emu_save_core_opts()
	retro_refresh_options()
}

emu_opt_label :: proc(o: ^Retro_Option, in_group: bool) -> string {
	if in_group && o.desc_cat != "" do return o.desc_cat
	if o.desc != "" do return o.desc
	return string(o.key)
}

emu_opt_value_label :: proc(o: ^Retro_Option, i: int) -> string {
	if i < len(o.labels) && o.labels[i] != "" do return o.labels[i]
	v := string(o.values[i])
	switch v {
	case "enabled":  return "On"
	case "disabled": return "Off"
	}
	return v
}

emu_opt_on :: proc(o: ^Retro_Option, i: int) -> bool {
	v := string(o.values[i])
	return v == "enabled" || v == "true" || v == "On" || v == "on"
}

// Two values, one on and one off: an On / Off switch.
emu_opt_is_toggle :: proc(o: ^Retro_Option) -> bool {
	if len(o.values) != 2 do return false
	off :: proc(v: string) -> bool { return v == "disabled" || v == "false" || v == "Off" || v == "off" }
	a, b := string(o.values[0]), string(o.values[1])
	return (emu_opt_on(o, 0) && off(b)) || (off(a) && emu_opt_on(o, 1))
}

// The controls the current view edits / shows. Editing This Game gives the game its own copy.
emu_ctl_edit :: proc() -> ^Emu_Controls {
	if emu_scope_game() {
		if !emu_game.has do emu_game_set_own(true)
		return &emu_game.ctl
	}
	return &emu.ctl
}

emu_ctl_view :: proc() -> ^Emu_Controls {
	if emu_scope_game() && emu_game.has do return &emu_game.ctl
	return &emu.ctl
}

// ======== core option groups ========

Emu_Opt_Group :: struct {
	name: string,
	info: string,
	opts: [dynamic]int, // indexes into retro.options
}

EMU_GROUP_MIN :: 12 // fewer options than this stay one list when the core has no categories

// The core's options in groups: its own categories (options v2), else groups guessed from the keys
// (swanstation_GPU_*, swanstation_Display_*...). loose = options in no group. Hidden options are left out.
emu_opt_groups :: proc() -> (groups: [dynamic]Emu_Opt_Group, loose: [dynamic]int) {
	groups = make([dynamic]Emu_Opt_Group, context.temp_allocator)
	loose = make([dynamic]int, context.temp_allocator)
	if len(retro.categories) > 0 {
		for c in retro.categories {
			g := Emu_Opt_Group{name = c.desc != "" ? c.desc : c.key, info = c.info, opts = make([dynamic]int, context.temp_allocator)}
			for &o, i in retro.options do if !o.hidden && o.category == c.key do append(&g.opts, i)
			if len(g.opts) > 0 do append(&groups, g)
		}
		outer: for &o, i in retro.options {
			if o.hidden do continue
			for c in retro.categories do if c.key == o.category do continue outer
			append(&loose, i)
		}
		return
	}

	visible := 0
	for &o, i in retro.options do if !o.hidden {
		visible += 1
		append(&loose, i)
	}
	if visible < EMU_GROUP_MIN do return

	// the keys' common prefix up to a '_' ("swanstation_"), then the next word groups them
	prefix := ""
	for i in loose {
		k := string(retro.options[i].key)
		if prefix == "" {
			prefix = k
			continue
		}
		n := 0
		for n < len(prefix) && n < len(k) && prefix[n] == k[n] do n += 1
		prefix = prefix[:n]
	}
	if cut := strings.last_index_byte(prefix, '_'); cut >= 0 {
		prefix = prefix[:cut + 1]
	} else {
		prefix = ""
	}
	token :: proc(key, prefix: string) -> string {
		rest := key[len(prefix):]
		if us := strings.index_byte(rest, '_'); us > 0 do return rest[:us]
		return ""
	}
	counts := make(map[string]int, context.temp_allocator)
	for i in loose do if t := token(string(retro.options[i].key), prefix); t != "" do counts[t] += 1
	grouped := 0
	big := 0
	for _, n in counts do if n >= 3 {
		big += 1
		grouped += n
	}
	if big < 2 || grouped * 2 < visible do return

	rest := make([dynamic]int, context.temp_allocator)
	for i in loose {
		t := token(string(retro.options[i].key), prefix)
		if t == "" || counts[t] < 3 {
			append(&rest, i)
			continue
		}
		name := len(t) <= 3 ? ascii_upper(t, context.temp_allocator) : strings.concatenate({ascii_upper(t[:1], context.temp_allocator), t[1:]}, context.temp_allocator)
		found := false
		for &g in groups do if g.name == name {
			append(&g.opts, i)
			found = true
			break
		}
		if !found {
			g := Emu_Opt_Group{name = name, opts = make([dynamic]int, context.temp_allocator)}
			append(&g.opts, i)
			append(&groups, g)
		}
	}
	return groups, rest
}

// ======== the menu ========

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

EMU_PAGE_ICONS := [Emu_Page]Menu_Icon {
	.Core_Options = .Mods,
	.Video        = .Desktop,
	.Audio        = .Speaker,
	.Controls     = .Gamepad,
	.Cores        = .Chip,
}

emu_page_name :: proc(p: Emu_Page) -> string {
	if p == .Cores && emu_scope_game() do return "Core"
	return EMU_PAGE_NAMES[p]
}

Emu_Level_Kind :: enum u8 {
	Root,
	Group,   // a core option group
	Mapping, // Controls > Button Mapping
}

Emu_Level :: struct {
	kind:   Emu_Level_Kind,
	arg:    int, // Group: index into emu_opt_groups
	sel:    int,
	scroll: f32,
	hl_y:   f32, // the focus highlight glides to the selected row
	placed: bool,
}

Emu_Row_Kind :: enum u8 {
	Header,  // section title (not selectable)
	Info,    // a note (not selectable)
	Choice,  // < value >; A opens the list of choices
	Toggle,  // On / Off switch
	Action,
	Submenu, // A opens a list
	Bind,    // a controller button and its inputs
}

Emu_Row_Ref :: enum u8 {
	None,
	Field,      // idx = Emu_Field
	Core_Opt,   // idx = retro.options index
	Group,      // idx = emu_opt_groups index
	Reset_Core_Opts,
	Clear_Game_Opts,
	Deadzone,
	Swap_AB,
	Mapping,
	Map_All,
	Reset_Controls,
	Use_Global_Controls,
	Bind,       // idx = libretro joypad id
	Core_Pref,  // idx = Retro_Platform
	Game_Core,
}

Emu_Row :: struct {
	kind:    Emu_Row_Kind,
	ref:     Emu_Row_Ref,
	idx:     int,
	label:   string,
	sub:     string, // smaller text after the label
	value:   string, // Action / Submenu / Info text
	help:    string,
	choices: []string,
	cur:     int,
	def:     int,  // the default choice (-1: none), marked in the choice list
	on:      bool, // Toggle
	game:    bool, // the game has its own value for this
	changed: bool, // changed in this view (a dot)
	danger:  bool, // asks for a second press
	warn:    bool, // value in the warning colour
}

Emu_Pick :: struct {
	open:  bool,
	fresh: bool, // opened this frame: the click that opened it doesn't count inside it
	sel:   int,
	first: int,
}

Emu_Menu :: struct {
	open:       bool,
	in_game:    bool, // over a running game
	game_scope: bool, // editing This Game (emu_game) instead of All Games
	from_game:  bool, // opened from a game's actions menu: emu_game ends with the menu
	page:       Emu_Page,
	stack:      [3]Emu_Level,
	depth:      int,
	t:          f32,
	rail_y:     f32,
	rail:       bool, // the pad is on the page rail (B from a page's rows), not the rows
	armed:      bool, // a danger row was pressed once
	pick:       Emu_Pick,
	notice_buf: [96]u8,
	notice:     string,
	notice_at:  f64,
}

emu_menu: Emu_Menu
emu_last_page: Maybe(Emu_Page) // the page the menu opens on next time
emu_last_scope_buf: [256]u8
emu_last_scope: string // the game whose menu was last closed on This Game: it opens there again

emu_level :: proc() -> ^Emu_Level {
	return &emu_menu.stack[emu_menu.depth]
}

emu_notice :: proc(format: string, args: ..any) {
	emu_menu.notice = fmt.bprintf(emu_menu.notice_buf[:], format, ..args)
	emu_menu.notice_at = rl.GetTime()
}

emu_pages :: proc() -> []Emu_Page {
	@(static) all := [?]Emu_Page{.Core_Options, .Video, .Audio, .Controls, .Cores}
	return emu_menu.in_game ? all[:] : all[1:]
}

emu_open :: proc(in_game: bool) {
	emu_init()
	emu_scan_cores()
	emu_menu = {open = true, in_game = in_game, game_scope = in_game && emu_game.active && emu_last_scope != "" && emu_last_scope == emu_game.key}
	pages := emu_pages()
	page := pages[0]
	if in_game && len(retro.options) == 0 do page = .Video
	if last, ok := emu_last_page.?; ok {
		for p in pages do if p == last do page = last
	}
	emu_menu.page = page
	sfx_click()
}

// The launcher's Game Settings: the menu on This Game for a game that isn't running.
emu_open_game :: proc(g: ^Game) {
	emu_game_begin(g, running = false)
	if !emu_game.active {
		set_status("This game has no emulation settings")
		sfx_back()
		return
	}
	emu_open(false)
	emu_menu.game_scope = true
	emu_menu.from_game = true
}

emu_close :: proc() {
	emu_menu.open = false
	emu_menu.pick.open = false
	emu_capture.on = false
	emu_last_page = emu_menu.page
	emu_last_scope = emu_scope_game() ? fmt.bprint(emu_last_scope_buf[:], emu_game.key) : ""
	emu_save()
	if emu_menu.from_game do emu_game_end()
	sfx_back()
}

emu_set_page :: proc(p: Emu_Page) {
	if p == emu_menu.page do return
	emu_menu.page = p
	emu_menu.depth = 0
	emu_menu.stack[0] = {}
	emu_menu.armed = false
	sfx_click()
}

// The pad moves to the page rail (B / Left from a page's top level).
emu_rail_enter :: proc() {
	emu_menu.rail = true
	emu_menu.pick.open = false
	emu_menu.armed = false
	sfx_back()
}

emu_push :: proc(kind: Emu_Level_Kind, arg := 0) {
	if emu_menu.depth + 1 >= len(emu_menu.stack) do return
	emu_menu.depth += 1
	emu_menu.stack[emu_menu.depth] = {kind = kind, arg = arg}
	emu_menu.armed = false
	sfx_click()
}

emu_pop :: proc() {
	if emu_menu.depth == 0 do return
	emu_menu.depth -= 1
	emu_menu.armed = false
	sfx_back()
}

emu_toggle_scope :: proc() {
	if !emu_game.active do return
	emu_menu.game_scope = !emu_menu.game_scope
	emu_menu.armed = false
	if emu_menu.game_scope {
		emu_notice("Now editing %s only", emu_game.title)
	} else {
		emu_notice("Now editing every game")
	}
	sfx_click()
}

// --- rows ----------------------------------------------------------------------------------

emu_header :: proc(rows: ^[dynamic]Emu_Row, label: string) {
	append(rows, Emu_Row{kind = .Header, label = label})
}

emu_field_row :: proc(f: Emu_Field) -> Emu_Row {
	info := EMU_FIELDS[f]
	shown := emu_field_shown(f)
	cur := emu_field_index(f, shown)
	r := Emu_Row {
		kind    = info.toggle ? .Toggle : .Choice,
		ref     = .Field,
		idx     = int(f),
		label   = info.label,
		help    = info.help,
		choices = emu_field_choices(f),
		cur     = cur,
		on      = cur != 0,
		def     = emu_field_index(f, info.def),
	}
	r.game = emu_game.active && f in emu_game.set
	r.changed = emu_scope_game() ? r.game : shown != info.def
	if !emu_scope_game() && r.game {
		r.help = fmt.tprintf("This game uses its own value (%s): Y switches to This Game to change it.", emu_field_choice(f, emu_field_index(f, emu_game.vals[f])))
	}
	return r
}

emu_opt_row :: proc(i: int, in_group: bool) -> Emu_Row {
	o := &retro.options[i]
	cur := emu_opt_shown(o)
	choices := make([]string, len(o.values), context.temp_allocator)
	for &c, k in choices do c = emu_opt_value_label(o, k)
	r := Emu_Row {
		kind    = emu_opt_is_toggle(o) ? .Toggle : .Choice,
		ref     = .Core_Opt,
		idx     = i,
		label   = emu_opt_label(o, in_group),
		choices = choices,
		cur     = cur,
		on      = emu_opt_on(o, cur),
		def     = o.default,
	}
	r.game = emu_opt_game_has(o)
	r.changed = emu_scope_game() ? r.game : string(o.key) in emu.core_opts
	info := o.info != "" ? o.info : "Some options only take effect after restarting the game."
	r.help = fmt.tprintf("%s  Default: %s.", info, emu_opt_value_label(o, o.default))
	if !emu_scope_game() && r.game {
		r.help = fmt.tprintf("This game uses its own value (%s): Y switches to This Game to change it.", emu_opt_value_label(o, o.current))
	}
	return r
}

// "8 options  ·  2 changed"
emu_group_summary :: proc(g: Emu_Opt_Group) -> string {
	changed := 0
	for i in g.opts {
		o := &retro.options[i]
		if emu_scope_game() ? emu_opt_game_has(o) : string(o.key) in emu.core_opts do changed += 1
	}
	n := len(g.opts)
	base := n == 1 ? "1 option" : fmt.tprintf("%d options", n)
	return changed > 0 ? fmt.tprintf("%s  ·  %d changed", base, changed) : base
}

emu_rows :: proc() -> [dynamic]Emu_Row {
	rows := make([dynamic]Emu_Row, context.temp_allocator)
	lv := emu_level()
	game := emu_scope_game()
	switch lv.kind {
	case .Group:
		groups, _ := emu_opt_groups()
		if lv.arg < len(groups) {
			for i in groups[lv.arg].opts do append(&rows, emu_opt_row(i, true))
		}
		return rows
	case .Mapping:
		c := emu_ctl_view()
		for id in EMU_MAP_ORDER {
			help := "A adds a key or pad input (up to 4: keys play as player 1, pad inputs for every player). X clears it."
			if other := emu_conflicts(c, id); other >= 0 do help = fmt.tprintf("An input here also presses %s.  %s", emu_button_name(other), help)
			append(&rows, Emu_Row{kind = .Bind, ref = .Bind, idx = id, label = emu_button_name(id), sub = emu_button_sub(id), help = help})
		}
		return rows
	case .Root:
	}

	switch emu_menu.page {
	case .Core_Options:
		if len(retro.options) == 0 {
			append(&rows, Emu_Row{kind = .Info, label = "This core has no options."})
			break
		}
		groups, loose := emu_opt_groups()
		if len(groups) > 0 {
			emu_header(&rows, "Categories")
			for g, gi in groups {
				help := g.info != "" ? g.info : fmt.tprintf("Options for %s.", g.name)
				append(&rows, Emu_Row{kind = .Submenu, ref = .Group, idx = gi, label = g.name, value = emu_group_summary(g), help = help})
			}
		}
		if len(loose) > 0 {
			if len(groups) > 0 do emu_header(&rows, "General")
			for i in loose do append(&rows, emu_opt_row(i, false))
		}
		emu_header(&rows, "")
		if game {
			n := len(emu_game.core_opts)
			append(&rows, Emu_Row{kind = .Action, ref = .Clear_Game_Opts, label = "Use Global Values for Every Option", value = n > 0 ? fmt.tprintf("%d set for this game", n) : "",
				help = "Forgets every core option this game sets itself.", danger = true})
		} else {
			append(&rows, Emu_Row{kind = .Action, ref = .Reset_Core_Opts, label = "Reset All Options to Defaults",
				help = "Puts every option of this core back to its default (games' own values stay).", danger = true})
		}
	case .Video:
		emu_header(&rows, "Picture")
		append(&rows, emu_field_row(.Aspect), emu_field_row(.Integer), emu_field_row(.Smooth))
		emu_header(&rows, "Effects")
		append(&rows, emu_field_row(.Scanlines))
		if !game {
			emu_header(&rows, "Performance")
			append(&rows, emu_field_row(.Show_FPS))
			emu_header(&rows, "Speed")
			// cores that emulate on their own clock (RPCS3) can't change speed
			if emu_menu.in_game && !retro_free_running() do append(&rows, emu_field_row(.Speed))
			append(&rows, emu_field_row(.Speed_Sound))
		}
	case .Audio:
		emu_header(&rows, "Sound")
		append(&rows, emu_field_row(.Volume), emu_field_row(.Latency))
	case .Controls:
		c := emu_ctl_view()
		if game {
			if emu_game.has {
				append(&rows, Emu_Row{kind = .Action, ref = .Use_Global_Controls, label = "Use Global Controls", value = "Own controls",
					help = "Deletes this game's own controls: it goes back to the ones every game uses.", danger = true})
			} else {
				append(&rows, Emu_Row{kind = .Info, label = "Uses the global controls. Changing anything here gives this game its own copy."})
			}
		} else if emu_game.active && emu_game.has {
			append(&rows, Emu_Row{kind = .Info, label = "This game has its own controls: Y switches to This Game to edit them."})
		}
		emu_header(&rows, "Buttons")
		summary, problem := emu_mapping_summary(c)
		append(&rows, Emu_Row{kind = .Submenu, ref = .Mapping, label = "Button Mapping", value = summary, warn = problem,
			help = "Every controller button with its keys and pad inputs, and a live picture of the pad."})
		append(&rows, Emu_Row{kind = .Action, ref = .Map_All, label = "Map All Buttons",
			help = "Press each button in turn on your pad or keyboard. Wait a few seconds to skip one; Esc stops."})
		emu_header(&rows, "Sticks & Layout")
		dz := make([]string, 11, context.temp_allocator)
		for &s, i in dz do s = i == 0 ? "Off" : fmt.tprintf("%d%%", i * 5)
		append(&rows, Emu_Row{kind = .Choice, ref = .Deadzone, label = "Stick deadzone", choices = dz, cur = clamp(c.deadzone / 5, 0, 10), def = 3,
			changed = c.deadzone != 15, help = "How far a stick must move before it counts. Raise it if a character drifts on its own."})
		append(&rows, Emu_Row{kind = .Toggle, ref = .Swap_AB, label = "Nintendo face layout", cur = int(c.swap_ab), on = c.swap_ab, choices = EMU_OFF_ON[:], def = 0,
			changed = c.swap_ab, help = "Swaps A / B and X / Y so the face buttons match a Nintendo pad's printed letters."})
		emu_header(&rows, "")
		append(&rows, Emu_Row{kind = .Action, ref = .Reset_Controls, label = "Reset Controls to Default", danger = true,
			help = game ? "Puts this game's controls back to Saber's defaults." : "Puts the global controls back to Saber's default pad and keyboard bindings."})
	case .Cores:
		if game {
			p := emu_game.platform
			emu_header(&rows, RETRO_PLATFORM_NAME[p])
			installed := emu_cores_of(p)
			choices := make([dynamic]string, context.temp_allocator)
			append(&choices, fmt.tprintf("Same as console (%s)", emu_console_core_label(p)))
			cur := 0
			for name in installed {
				if name == emu_game.core do cur = len(choices)
				append(&choices, emu_core_label(name))
			}
			append(&rows, Emu_Row{kind = .Choice, ref = .Game_Core, idx = int(p), label = "Core for this game", choices = choices[:], cur = cur, def = 0,
				game = emu_game.core != "", changed = emu_game.core != "",
				help = len(installed) == 0 ? "No core installed for this console: cores go in APP\\libretro\\cores." : "Takes effect the next time the game starts."})
			if !emu_menu.in_game && len(emu_game.core_opts) > 0 {
				emu_header(&rows, "Core Options")
				append(&rows, Emu_Row{kind = .Action, ref = .Clear_Game_Opts, label = "Clear This Game's Core Options", value = fmt.tprintf("%d saved", len(emu_game.core_opts)),
					help = "Forgets the core options this game sets itself (edit them in-game under Core Options).", danger = true})
			}
			break
		}
		for maker in EMU_MAKERS {
			first := true
			for p in emu_platforms() {
				if emu_maker(p) != maker do continue
				if first do emu_header(&rows, maker)
				first = false
				installed := emu_cores_of(p)
				choices := make([dynamic]string, context.temp_allocator)
				pref := emu.cores[RETRO_PLATFORM_DIR[p]]
				cur := 0
				if len(installed) == 0 {
					append(&choices, "No core installed")
				} else {
					append(&choices, fmt.tprintf("Auto (%s)", emu_core_label(installed[0])))
					for name in installed {
						if name == pref do cur = len(choices)
						append(&choices, emu_core_label(name))
					}
				}
				append(&rows, Emu_Row{kind = .Choice, ref = .Core_Pref, idx = int(p), label = RETRO_PLATFORM_NAME[p], choices = choices[:], cur = cur, def = 0,
					changed = cur != 0, warn = len(installed) == 0,
					help = "Takes effect the next time a game starts. Cores go in APP\\libretro\\cores."})
			}
		}
	}
	return rows
}

emu_selectable :: proc(r: Emu_Row) -> bool {
	return r.kind != .Header && r.kind != .Info
}

// Puts sel on a selectable row (the next one down, else up); -1 when there is none.
emu_fix_sel :: proc(rows: []Emu_Row, sel: ^int) {
	if len(rows) == 0 {
		sel^ = -1
		return
	}
	s := clamp(sel^, 0, len(rows) - 1)
	for i in s ..< len(rows) do if emu_selectable(rows[i]) {
		sel^ = i
		return
	}
	for i := s; i >= 0; i -= 1 do if emu_selectable(rows[i]) {
		sel^ = i
		return
	}
	sel^ = -1
}

emu_nav :: proc(rows: []Emu_Row, sel: ^int, dir: int) -> bool {
	n := len(rows)
	i := sel^
	for _ in 0 ..< n {
		i = cycle(i, dir, n)
		if emu_selectable(rows[i]) {
			if i == sel^ do return false
			sel^ = i
			return true
		}
	}
	return false
}

// --- acting on a row -----------------------------------------------------------------------

emu_row_set :: proc(row: Emu_Row, idx: int) {
	idx := clamp(idx, 0, max(len(row.choices) - 1, 0))
	#partial switch row.ref {
	case .Field:    emu_field_set(Emu_Field(row.idx), idx)
	case .Core_Opt: emu_opt_set(&retro.options[row.idx], idx)
	case .Deadzone: emu_ctl_edit().deadzone = idx * 5
	case .Swap_AB:  emu_ctl_edit().swap_ab = idx != 0
	case .Core_Pref:
		p := Retro_Platform(row.idx)
		installed := emu_cores_of(p)
		if len(installed) == 0 do return
		dir := RETRO_PLATFORM_DIR[p]
		emu_map_del(&emu.cores, dir)
		if idx > 0 do emu.cores[strings.clone(dir)] = strings.clone(installed[idx - 1])
	case .Game_Core:
		installed := emu_cores_of(emu_game.platform)
		delete(emu_game.core)
		emu_game.core = idx > 0 && idx <= len(installed) ? strings.clone(installed[idx - 1]) : ""
		emu_game.dirty = true
	}
}

// Left / Right. Toggles: Left = off, Right = on. Lists stop at their ends.
emu_row_step :: proc(row: Emu_Row, d: int) {
	next := row.cur
	if row.kind == .Toggle {
		want := d > 0
		if want == row.on do return
		next = 1 - row.cur
	} else {
		next = clamp(row.cur + d, 0, len(row.choices) - 1)
	}
	if next == row.cur do return
	emu_row_set(row, next)
	sfx_click()
}

// A.
emu_row_activate :: proc(row: Emu_Row, rows: []Emu_Row) {
	switch row.kind {
	case .Header, .Info:
	case .Toggle:
		emu_row_set(row, 1 - row.cur)
		sfx_click()
	case .Choice:
		switch {
		case len(row.choices) > 2:
			emu_menu.pick = {open = true, fresh = true, sel = row.cur}
			sfx_click()
		case len(row.choices) == 2:
			emu_row_set(row, 1 - row.cur)
			sfx_click()
		case:
			sfx_back()
		}
	case .Submenu:
		#partial switch row.ref {
		case .Group:   emu_push(.Group, row.idx)
		case .Mapping: emu_push(.Mapping)
		}
	case .Bind:
		emu_ctl_edit()
		emu_capture_start(row.idx)
		sfx_click()
	case .Action:
		if row.danger && !confirm_twice(&emu_menu.armed) do return
		emu_menu.armed = false
		#partial switch row.ref {
		case .Reset_Core_Opts:
			emu_reset_core_options()
			emu_notice("Core options reset to defaults")
		case .Clear_Game_Opts:
			emu_game_clear_core_opts()
			emu_notice("This game now uses the global core options")
		case .Reset_Controls:
			emu_ctl_edit()^ = emu_default_controls()
			emu_notice("Controls reset to default")
		case .Use_Global_Controls:
			emu_game_set_own(false)
			emu_notice("This game now uses the global controls")
		case .Map_All:
			emu_ctl_edit()
			emu_push(.Mapping)
			emu_capture_start(EMU_MAP_ORDER[0], wizard = true)
		}
		sfx_click()
	}
}

// X: back to the global value (This Game) / the default, or clears a button's inputs.
emu_row_reset :: proc(row: Emu_Row) -> bool {
	#partial switch row.ref {
	case .Field:    return emu_field_reset(Emu_Field(row.idx))
	case .Core_Opt: return emu_opt_reset(&retro.options[row.idx])
	case .Bind:
		c := emu_ctl_view()
		if !emu_bound(c, row.idx) do return false
		emu_ctl_edit().binds[row.idx] = {}
		return true
	case .Deadzone:
		if emu_ctl_view().deadzone == 15 do return false
		emu_ctl_edit().deadzone = 15
		return true
	case .Swap_AB:
		if !emu_ctl_view().swap_ab do return false
		emu_ctl_edit().swap_ab = false
		return true
	case .Core_Pref:
		return emu_map_del(&emu.cores, RETRO_PLATFORM_DIR[Retro_Platform(row.idx)])
	case .Game_Core:
		if emu_game.core == "" do return false
		delete(emu_game.core)
		emu_game.core = ""
		emu_game.dirty = true
		return true
	}
	return false
}

// What X does on a row, for the hint bar ("" = nothing).
emu_row_reset_label :: proc(row: Emu_Row) -> string {
	#partial switch row.ref {
	case .Bind: return "Clear"
	case .Field, .Core_Opt:
		if emu_scope_game() do return row.game ? "Use Global" : ""
		return row.changed ? "Default" : ""
	case .Game_Core: return row.game ? "Use Console's" : ""
	case .Deadzone, .Swap_AB, .Core_Pref: return row.changed ? "Default" : ""
	}
	return ""
}

// --- input ---------------------------------------------------------------------------------

emu_menu_input :: proc() {
	if emu_capture.on {
		emu_capture_step(emu_ctl_edit())
		eat_input()
		return
	}
	rows := emu_rows()
	lv := emu_level()
	if lv.kind == .Group && len(rows) == 0 {
		emu_pop() // its options were all hidden
		return
	}
	if emu_menu.pick.open {
		emu_pick_input(rows[:])
		return
	}
	pages := emu_pages()
	if input.menu_l || input.menu_r {
		pi := 0
		for p, i in pages do if p == emu_menu.page do pi = i
		emu_set_page(pages[cycle(pi, input.menu_l ? -1 : 1, len(pages))])
		return
	}
	if input.extra && emu_game.active {
		emu_toggle_scope()
		return
	}
	if input.power {
		emu_close()
		return
	}
	if emu_menu.rail {
		// on the page rail: Up / Down switch pages (shown at once), Right / A go into the rows
		if input.up != input.down {
			pi := 0
			for p, i in pages do if p == emu_menu.page do pi = i
			emu_set_page(pages[cycle(pi, input.up ? -1 : 1, len(pages))])
		} else if input.right || input.confirm {
			emu_menu.rail = false
			sfx_click()
		} else if input.cancel {
			emu_close()
		}
		return
	}
	if input.cancel {
		if emu_menu.depth > 0 do emu_pop()
		else do emu_rail_enter()
		return
	}
	lv = emu_level()
	emu_fix_sel(rows[:], &lv.sel)
	if lv.sel < 0 do return
	old := lv.sel
	if input.up != input.down && emu_nav(rows[:], &lv.sel, input.up ? -1 : 1) do sfx_click()
	if wheel := rl.GetMouseWheelMove(); wheel != 0 && !input.using_pad {
		if emu_nav(rows[:], &lv.sel, wheel > 0 ? -1 : 1) do hover_enter(fmt.tprintf("emu-%d", lv.sel))
	}
	if lv.sel != old do emu_menu.armed = false
	row := rows[lv.sel]
	steps := row.kind == .Choice || row.kind == .Toggle
	if input.left != input.right && steps do emu_row_step(row, input.left ? -1 : 1)
	if input.left && !input.right && !steps { // nothing to step: Left goes back a level, then to the rail
		if emu_menu.depth > 0 do emu_pop()
		else do emu_rail_enter()
		return
	}
	if input.confirm do emu_row_activate(row, rows[:])
	if input.action && emu_row_reset(row) do sfx_back()
}

emu_pick_input :: proc(rows: []Emu_Row) {
	lv := emu_level()
	if lv.sel < 0 || lv.sel >= len(rows) {
		emu_menu.pick.open = false
		return
	}
	row := rows[lv.sel]
	n := len(row.choices)
	nav_list(&emu_menu.pick.sel, n)
	if input.left do emu_menu.pick.sel = max(0, emu_menu.pick.sel - 8)
	if input.right do emu_menu.pick.sel = min(n - 1, emu_menu.pick.sel + 8)
	if wheel := rl.GetMouseWheelMove(); wheel != 0 && !input.using_pad do emu_menu.pick.sel = clamp(emu_menu.pick.sel - int(wheel), 0, n - 1)
	if input.cancel || input.power {
		emu_menu.pick.open = false
		sfx_back()
		return
	}
	if input.confirm {
		emu_menu.pick.open = false
		if emu_menu.pick.sel != row.cur do emu_row_set(row, emu_menu.pick.sel)
		sfx_click()
	}
}

// --- drawing -------------------------------------------------------------------------------

EMU_ROW_H :: 52
EMU_ROW_GAP :: 6
EMU_HEADER_H :: 40
EMU_SPACER_H :: 14
EMU_RAIL_W :: 236
EMU_HELP_H :: 60

emu_row_height :: proc(r: Emu_Row) -> f32 {
	if r.kind == .Header do return r.label == "" ? EMU_SPACER_H : EMU_HEADER_H
	return EMU_ROW_H + EMU_ROW_GAP
}

emu_menu_draw :: proc(w, h: f32) {
	if !modal_fade(&emu_menu.t, emu_menu.open) do return
	dim_screen(w, h, 190 * emu_menu.t)
	if emu_menu.t < 0.5 || !emu_menu.open do return

	pw := min(w - PAD * 2, 1240)
	ph := h - 2 * PAD - FOOTER_H
	pr := rl.Rectangle{(w - pw) * 0.5, PAD, pw, ph}
	draw_panel(pr, false, with_alpha(COL_PANEL_SOLID, 248))

	emu_draw_header(pr)
	body_y := pr.y + 96
	rail := rl.Rectangle{pr.x + 16, body_y, EMU_RAIL_W, pr.y + pr.height - 16 - body_y}
	emu_draw_rail(rail)
	rl.DrawRectangleRec({rail.x + rail.width + 14, rail.y + 4, 1, rail.height - 8}, COL_FAINT)
	cx := rail.x + rail.width + 34
	content := rl.Rectangle{cx, body_y, pr.x + pr.width - 28 - cx, rail.height}
	rows := emu_rows()
	emu_draw_content(content, rows[:])
	if emu_capture.on do emu_draw_capture(pr)
	emu_draw_hints(w, h, rows[:])
}

emu_draw_header :: proc(pr: rl.Rectangle) {
	rl.DrawRectangleRounded({pr.x + 28, pr.y + 26, 4, 28}, 1, 4, COL_ACCENT)
	draw_t("EMULATION SETTINGS", pr.x + 44, pr.y + 22, 26, COL_TEXT)
	sub := "Applies to every game played in Saber"
	if emu_game.active {
		sub = fmt.tprintf("%s  ·  %s", emu_game.title, RETRO_PLATFORM_NAME[emu_game.platform])
		if emu_menu.in_game && retro.core_path_c != nil do sub = fmt.tprintf("%s  ·  %s", sub, emu_core_label(filepath.base(string(retro.core_path_c))))
	}

	right := pr.x + pr.width - 28
	if emu_game.active {
		// All Games | This Game, Y switches
		labels := [2]string{"All Games", "This Game"}
		if n := emu_game_overrides(); n > 0 do labels[1] = fmt.tprintf("This Game  ·  %d", n)
		segw: [2]f32
		total: f32 = 8
		for l, i in labels {
			segw[i] = measure_t(l, 16) + 36
			total += segw[i]
		}
		box := rl.Rectangle{right - total, pr.y + 22, total, 42}
		draw_glass(box, box.height * 0.5, COL_PANEL, 0.25, refract = 4)
		x := box.x + 4
		for l, i in labels {
			seg := rl.Rectangle{x, box.y + 4, segw[i], box.height - 8}
			active := emu_menu.game_scope == (i == 1)
			if active do draw_glass(seg, seg.height * 0.5, mix_color(COL_PANEL_HI, COL_ACCENT, 0.45), 0.5, COL_ACCENT, 0.5, refract = 4)
			hovered := !emu_capture.on && !emu_menu.pick.open && mouse_over(seg, true)
			draw_t_center(l, seg.x + seg.width * 0.5, seg.y + (seg.height - 16) * 0.5, 16, active || hovered ? COL_TEXT : COL_MUTED)
			if hovered && !active && rl.IsMouseButtonPressed(.LEFT) do emu_toggle_scope()
			x += segw[i]
		}
		draw_glyph("Y", box.x - 34, box.y + box.height * 0.5)
		right = box.x - 46
	}
	draw_t_fit(sub, pr.x + 44, pr.y + 58, right - pr.x - 60, 15, COL_MUTED, false)
	rl.DrawRectangleRec({pr.x + 20, pr.y + 84, pr.width - 40, 1}, COL_FAINT)
}

emu_draw_rail :: proc(rail: rl.Rectangle) {
	pages := emu_pages()
	ih: f32 = 50
	for p, i in pages {
		y := rail.y + f32(i) * (ih + 4)
		if p == emu_menu.page {
			emu_menu.rail_y = emu_menu.rail_y == 0 ? y : smooth_to(emu_menu.rail_y, y, 18)
		}
	}
	hl := rl.Rectangle{rail.x, emu_menu.rail_y, rail.width, ih}
	on_rail := emu_menu.rail
	draw_glass(hl, 14, mix_color(COL_PANEL_HI, COL_ACCENT, on_rail ? 0.45 : 0.3), 0.45, COL_ACCENT, on_rail ? 0.8 : 0.35, refract = 6)
	if on_rail do draw_triangle_dir(hl.x + hl.width - 18, hl.y + ih * 0.5, 12, .Right, COL_ACCENT)
	for p, i in pages {
		r := rl.Rectangle{rail.x, rail.y + f32(i) * (ih + 4), rail.width, ih}
		active := p == emu_menu.page
		hovered := !emu_capture.on && !emu_menu.pick.open && mouse_over(r, true)
		if hovered && !active {
			rl.DrawRectangleRounded(r, roundness(r, 14), 8, with_alpha(COL_TINT, 14))
			hover_enter(fmt.tprintf("emu-page-%d", i))
			if rl.IsMouseButtonPressed(.LEFT) {
				emu_set_page(p)
				emu_menu.rail = false
			}
		}
		draw_menu_icon(EMU_PAGE_ICONS[p], {r.x + 30, r.y + ih * 0.5}, MENU_ICON_R, active ? COL_ACCENT : COL_MUTED)
		draw_t(emu_page_name(p), r.x + 58, r.y + (ih - 19) * 0.5, 19, active || hovered ? COL_TEXT : COL_MUTED)
	}

	// what the edits apply to
	card := rl.Rectangle{rail.x, rail.y + rail.height - 92, rail.width, 92}
	game := emu_scope_game()
	draw_glass(card, 14, game ? mix_color(COL_PANEL_HI, COL_ACCENT, 0.35) : COL_PANEL, 0.35, game ? COL_ACCENT : rl.Color{}, game ? 0.35 : 0, refract = 4)
	draw_t(game ? "EDITING THIS GAME" : "EDITING ALL GAMES", card.x + 16, card.y + 14, 13, game ? COL_ACCENT : COL_MUTED)
	line1 := game ? emu_game.title : "Every game uses these"
	line2 := game ? "Its own values win over All Games" : emu_game.active ? "unless it sets its own (This Game)" : "B or LB / RB switch pages"
	draw_t_fit(line1, card.x + 16, card.y + 38, card.width - 32, 16, COL_TEXT, false)
	draw_t_fit(line2, card.x + 16, card.y + 62, card.width - 32, 13, COL_MUTED, false)
}

emu_draw_content :: proc(content: rl.Rectangle, rows: []Emu_Row) {
	lv := emu_level()
	modal := emu_capture.on || emu_menu.pick.open

	// title / breadcrumb
	ty := content.y + 2
	title := emu_page_name(emu_menu.page)
	switch lv.kind {
	case .Root:
		draw_t(title, content.x, ty, 24, COL_TEXT)
	case .Group, .Mapping:
		crumb := fmt.tprintf("%s  ›  ", title)
		name := "Button Mapping"
		if lv.kind == .Group {
			groups, _ := emu_opt_groups()
			name = lv.arg < len(groups) ? groups[lv.arg].name : ""
		}
		draw_t(crumb, content.x, ty + 4, 18, COL_MUTED)
		draw_t_fit(name, content.x + measure_t(crumb, 18), ty, content.width * 0.6, 24, COL_TEXT, false)
		back := rl.Rectangle{content.x + content.width - 96, ty - 4, 96, 34}
		if !modal && mouse_over(back, true) {
			rl.DrawRectangleRounded(back, 1, 8, with_alpha(COL_TINT, 18))
			if rl.IsMouseButtonPressed(.LEFT) do emu_pop()
		}
		gw := draw_glyph("B", back.x + 10, back.y + back.height * 0.5)
		draw_t("Back", back.x + 18 + gw, back.y + 8, 16, COL_MUTED)
	}

	list := rl.Rectangle{content.x - 8, content.y + 46, content.width + 8, content.height - 46 - EMU_HELP_H}
	side := rl.Rectangle{}
	if lv.kind == .Mapping {
		side = {list.x + list.width * 0.56 + 20, list.y, list.width * 0.44 - 20, list.height}
		list.width *= 0.56
	}

	emu_fix_sel(rows, &lv.sel)
	// row positions; scroll keeps the selection (and its section title) in view
	ys := make([]f32, len(rows) + 1, context.temp_allocator)
	for r, i in rows do ys[i + 1] = ys[i] + emu_row_height(r)
	total := ys[len(rows)]
	target := lv.scroll
	if lv.sel >= 0 {
		top := ys[lv.sel]
		if lv.sel > 0 && rows[lv.sel - 1].kind == .Header do top = ys[lv.sel - 1]
		bottom := ys[lv.sel] + EMU_ROW_H + 8
		if top < target do target = top
		if bottom > target + list.height do target = bottom - list.height
	}
	target = clamp(target, 0, max(total - list.height, 0))
	lv.scroll = lv.placed ? smooth_to(lv.scroll, target, 18) : target
	if lv.sel >= 0 do lv.hl_y = lv.placed ? smooth_to(lv.hl_y, ys[lv.sel], 22) : ys[lv.sel]
	lv.placed = true

	push_clip({list.x - 6, list.y - 2, list.width + 12, list.height + 4})
	if lv.sel >= 0 {
		hl := rl.Rectangle{list.x, list.y + lv.hl_y - lv.scroll, list.width, EMU_ROW_H}
		if emu_menu.rail {
			rl.DrawRectangleRounded(hl, roundness(hl, 12), 8, with_alpha(COL_TINT, 22)) // where Right lands
		} else {
			draw_glass(hl, 12, mix_color(COL_PANEL_HI, COL_ACCENT, 0.3), 0.45, COL_ACCENT, 0.4, refract = 6)
		}
	}
	c := emu_ctl_view()
	for row, i in rows {
		y := list.y + ys[i] - lv.scroll
		if y + EMU_ROW_H < list.y - 2 || y > list.y + list.height do continue
		r := rl.Rectangle{list.x, y, list.width, EMU_ROW_H}
		focused := i == lv.sel
		if emu_selectable(row) && !modal && mouse_over(r, true) && rl.CheckCollisionPointRec(rl.GetMousePosition(), list) {
			if rl.GetMouseDelta() != {} && (lv.sel != i || emu_menu.rail) {
				lv.sel = i
				emu_menu.armed = false
				emu_menu.rail = false
				hover_enter(fmt.tprintf("emu-%d", i))
			}
		}
		emu_draw_row(r, row, focused && !emu_menu.rail, modal, c, rows)
	}
	pop_clip()
	if total > list.height {
		track := rl.Rectangle{list.x + list.width + 4, list.y, 4, list.height}
		rl.DrawRectangleRounded(track, 1, 4, with_alpha(COL_TINT, 20))
		th := track.height * list.height / total
		rl.DrawRectangleRounded({track.x, track.y + (track.height - th) * lv.scroll / (total - list.height), 4, th}, 1, 4, COL_ACCENT_SOFT)
	}
	if len(rows) == 0 do draw_t_center("Nothing to configure here", list.x + list.width * 0.5, list.y + 40, 20, COL_MUTED)

	if lv.kind == .Mapping do emu_draw_mapping_side(side, lv.sel >= 0 ? rows[lv.sel].idx : -1, c)

	// help (or the last notice) under the list
	help_y := content.y + content.height - EMU_HELP_H + 12
	rl.DrawRectangleRec({content.x, help_y - 8, content.width, 1}, COL_FAINT)
	if emu_menu.notice != "" && rl.GetTime() - emu_menu.notice_at < 3 {
		rl.DrawCircleV({content.x + 6, help_y + 11}, 4, COL_ACCENT)
		draw_t_fit(emu_menu.notice, content.x + 20, help_y + 2, content.width - 20, 17, COL_TEXT, false)
	} else if lv.sel >= 0 {
		emu_draw_wrapped(rows[lv.sel].help, content.x, help_y, content.width, 15, 2, COL_MUTED)
	}

	if emu_menu.pick.open && lv.sel >= 0 {
		r := rl.Rectangle{list.x, list.y + ys[lv.sel] - lv.scroll, list.width, EMU_ROW_H}
		emu_draw_picker(r, rows[lv.sel], content)
	}
}

emu_draw_row :: proc(r: rl.Rectangle, row: Emu_Row, focused, modal: bool, c: ^Emu_Controls, rows: []Emu_Row) {
	switch row.kind {
	case .Header:
		if row.label == "" do return
		label := ascii_upper(row.label, context.temp_allocator)
		draw_t(label, r.x + 10, r.y + 16, 13, COL_ACCENT)
		lx := r.x + 22 + measure_t(label, 13)
		rl.DrawRectangleRec({lx, r.y + 23, r.x + r.width - lx - 6, 1}, COL_FAINT)
		return
	case .Info:
		rl.DrawRectangleRounded(r, roundness(r, 12), 8, with_alpha(COL_ACCENT, 22))
		rl.DrawRectangleRounded({r.x + 8, r.y + 12, 3, r.height - 24}, 1, 4, COL_ACCENT)
		draw_t_fit(row.label, r.x + 24, r.y + (r.height - 16) * 0.5, r.width - 40, 16, COL_TEXT, false)
		return
	case .Choice, .Toggle, .Action, .Submenu, .Bind:
	}
	if !focused do rl.DrawRectangleRounded(r, roundness(r, 12), 8, with_alpha(COL_TINT, 9))
	clicked := !modal && focused && mouse_over(r, true) && rl.IsMouseButtonPressed(.LEFT)

	// label (+ the changed dot, the GAME badge)
	label := row.label
	lcol := focused ? COL_TEXT : COL_MUTED
	if row.kind == .Action && row.danger && focused && emu_menu.armed {
		label = "Press again to confirm"
		lcol = COL_WARN
	}
	label_w := row.kind == .Bind ? r.width * 0.30 : r.width * 0.5 - 30
	lx := r.x + 22
	if row.changed && !row.game do rl.DrawCircleV({r.x + 11, r.y + r.height * 0.5}, 3, COL_ACCENT)
	badge_w: f32 = row.game ? measure_t("GAME", 11) + 14 : 0
	sub_w: f32 = row.sub != "" ? measure_t(row.sub, 13) + 10 : 0
	text_w := min(measure_t(label, 19), label_w - badge_w - sub_w)
	draw_t_fit(label, lx, r.y + (r.height - 19) * 0.5, label_w - badge_w - sub_w, 19, lcol, focused)
	bx := lx + text_w + 10
	if row.sub != "" {
		draw_t(row.sub, bx, r.y + (r.height - 13) * 0.5 + 1, 13, COL_MUTED)
		bx += sub_w
	}
	if row.game {
		b := rl.Rectangle{bx, r.y + r.height * 0.5 - 10, badge_w, 20}
		game := emu_scope_game()
		rl.DrawRectangleRounded(b, 1, 8, with_alpha(game ? COL_ACCENT : COL_TINT, game ? 70 : 28))
		draw_t("GAME", b.x + 7, b.y + 4, 11, game ? COL_TEXT : COL_MUTED)
	}

	val := rl.Rectangle{r.x + r.width * 0.5, r.y + 6, r.width * 0.5 - 12, r.height - 12}
	switch row.kind {
	case .Header, .Info:
	case .Choice:
		n := len(row.choices)
		value := n > 0 ? row.choices[clamp(row.cur, 0, n - 1)] : ""
		if row.warn {
			draw_t_fit(value, val.x + 44, val.y + 11, val.width - 88, 18, COL_WARN, false)
		} else if d := draw_stepper(val, value, row.cur, emu_row_counted(row) ? n : 0, focused, modal = true); d != 0 && !modal {
			emu_row_step(row, d)
		} else if clicked {
			emu_row_activate(row, rows)
		}
	case .Toggle:
		sw := rl.Rectangle{r.x + r.width - 76, r.y + (r.height - 30) * 0.5, 58, 30}
		draw_switch(sw, row.on ? 1 : 0, focused)
		state := row.on ? "On" : "Off"
		if row.ref == .Core_Opt && row.cur < len(row.choices) do state = row.choices[row.cur]
		draw_t_right(state, sw.x - 14, r.y + (r.height - 16) * 0.5, 16, COL_MUTED)
		if clicked do emu_row_activate(row, rows)
	case .Action:
		draw_glyph("A", r.x + r.width - 40, r.y + r.height * 0.5)
		draw_t_right(row.value, r.x + r.width - 52, r.y + (r.height - 16) * 0.5, 16, COL_MUTED)
		if clicked do emu_row_activate(row, rows)
	case .Submenu:
		draw_triangle_dir(r.x + r.width - 26, r.y + r.height * 0.5, 14, .Right, focused ? COL_ACCENT : COL_MUTED)
		draw_t_right(row.value, r.x + r.width - 46, r.y + (r.height - 16) * 0.5, 16, row.warn ? COL_WARN : COL_MUTED)
		if clicked do emu_row_activate(row, rows)
	case .Bind:
		x := r.x + r.width * 0.32
		limit := r.x + r.width - 12
		if emu_capture.on && emu_capture.id == row.idx {
			pulse := 0.5 + 0.5 * math.sin(f32(rl.GetTime()) * 6)
			draw_t("Waiting for input…", x, r.y + (r.height - 17) * 0.5, 17, with_alpha(COL_ACCENT, u8(150 + 105 * pulse)))
		} else {
			n := 0
			for b in c.binds[row.idx] {
				if b.kind == .None do continue
				if x + emu_chip_width(b) > limit {
					draw_t("…", x, r.y + 14, 18, COL_MUTED)
					break
				}
				x += emu_draw_chip(b, x, r.y + r.height * 0.5, emu_bind_conflict(c, row.idx, b) >= 0) + 8
				n += 1
			}
			if n == 0 do draw_t("Not bound", x, r.y + (r.height - 16) * 0.5, 16, COL_WARN)
		}
		if clicked do emu_row_activate(row, rows)
	}
}

// Long lists of names get a "3/7" counter; numbers (volume, deadzone) don't need one.
emu_row_counted :: proc(row: Emu_Row) -> bool {
	if len(row.choices) <= 2 do return false
	#partial switch row.ref {
	case .Core_Opt, .Core_Pref, .Game_Core: return true
	}
	return false
}

// Word-wrapped text, at most max_lines (the last one ellipsized).
emu_draw_wrapped :: proc(s: string, x, y, max_w, size: f32, max_lines: int, col: rl.Color) {
	rest := strings.trim_space(s)
	for line in 0 ..< max_lines {
		if rest == "" do return
		if line == max_lines - 1 || measure_t(rest, size) <= max_w {
			draw_t_fit(rest, x, y + f32(line) * (size + 6), max_w, size, col, false)
			return
		}
		cut := 0
		for i in 0 ..< len(rest) {
			if rest[i] != ' ' do continue
			if measure_t(rest[:i], size) > max_w do break
			cut = i
		}
		if cut == 0 {
			draw_t_fit(rest, x, y + f32(line) * (size + 6), max_w, size, col, false)
			return
		}
		draw_t(rest[:cut], x, y + f32(line) * (size + 6), size, col)
		rest = strings.trim_left_space(rest[cut:])
	}
}

EMU_PICK_ITEM_H :: 44
EMU_PICK_VISIBLE :: 8

// The list of a Choice row's values, opened over its value.
emu_draw_picker :: proc(row_r: rl.Rectangle, row: Emu_Row, bounds: rl.Rectangle) {
	pick := &emu_menu.pick
	n := len(row.choices)
	if n == 0 {
		pick.open = false
		return
	}
	pick.sel = clamp(pick.sel, 0, n - 1)
	can_click := !pick.fresh
	pick.fresh = false
	vis := min(n, EMU_PICK_VISIBLE)
	scroll_follow(&pick.first, pick.sel, vis, n)
	pw := max(row_r.width * 0.5 + 20, 320)
	ph := f32(vis) * EMU_PICK_ITEM_H + 16
	px := row_r.x + row_r.width - pw + 6
	py := clamp(row_r.y + row_r.height * 0.5 - ph * 0.5, bounds.y, bounds.y + bounds.height - ph)
	box := rl.Rectangle{px, py, pw, ph}
	draw_soft_shadow(box, RADIUS, 1.6)
	draw_glass(box, RADIUS, COL_PANEL_SOLID, 0.7, COL_ACCENT, 0.3)
	clicked_inside := false
	for k in pick.first ..< pick.first + vis {
		it := rl.Rectangle{box.x + 8, box.y + 8 + f32(k - pick.first) * EMU_PICK_ITEM_H, box.width - 16, EMU_PICK_ITEM_H}
		if !input.using_pad && rl.CheckCollisionPointRec(rl.GetMousePosition(), it) {
			if rl.GetMouseDelta() != {} && pick.sel != k {
				pick.sel = k
				hover_enter(fmt.tprintf("emu-pick-%d", k))
			}
			if can_click && rl.IsMouseButtonPressed(.LEFT) {
				clicked_inside = true
				pick.open = false
				if k != row.cur do emu_row_set(row, k)
				sfx_click()
			}
		}
		if k == pick.sel do draw_glass(it, 10, mix_color(COL_PANEL_HI, COL_ACCENT, 0.3), 0.45, COL_ACCENT, 0.4, refract = 6)
		draw_radio({it.x + 10, it.y + 12, 20, 20}, k == row.cur, k == pick.sel)
		tag := k == row.def ? "Default" : ""
		tw: f32 = tag != "" ? measure_t(tag, 12) + 18 : 0
		draw_t_fit(row.choices[k], it.x + 42, it.y + 12, it.width - 54 - tw, 18, k == pick.sel ? COL_TEXT : COL_MUTED, k == pick.sel)
		if tag != "" {
			t := rl.Rectangle{it.x + it.width - tw - 6, it.y + 11, tw, 22}
			rl.DrawRectangleRounded(t, 1, 8, with_alpha(COL_TINT, 24))
			draw_t(tag, t.x + 9, t.y + 5, 12, COL_MUTED)
		}
	}
	if n > vis do draw_scrollbar({box.x + box.width - 6, box.y + 10, 3, box.height - 20}, f32(pick.first), vis, n, COL_ACCENT_SOFT)
	if can_click && !clicked_inside && clicked_outside(box) {
		pick.open = false
		sfx_back()
	}
}

emu_draw_hints :: proc(w, h: f32, rows: []Emu_Row) {
	if emu_capture.on {
		if emu_capture.wizard {
			draw_hints(w, h, []Hint{{"Wait", "Skip"}, {"Esc", "Stop"}})
		} else {
			draw_hints(w, h, []Hint{{"Esc", "Cancel"}})
		}
		return
	}
	if emu_menu.pick.open {
		draw_hints(w, h, []Hint{{"A", "Choose"}, {"B", "Cancel"}})
		return
	}
	hints := make([dynamic]Hint, context.temp_allocator)
	if emu_menu.rail {
		append(&hints, Hint{"UP / DOWN", "Page"}, Hint{"A", "Enter"})
		if emu_game.active do append(&hints, Hint{"Y", emu_menu.game_scope ? "All Games" : "This Game"})
		append(&hints, Hint{"B", "Close"})
		draw_hints(w, h, hints[:])
		return
	}
	lv := emu_level()
	if lv.sel >= 0 && lv.sel < len(rows) {
		row := rows[lv.sel]
		a := ""
		switch row.kind {
		case .Header, .Info:
		case .Choice:  a = len(row.choices) > 2 ? "Choose" : len(row.choices) == 2 ? "Switch" : ""
		case .Toggle:  a = "Toggle"
		case .Action:  a = "Select"
		case .Submenu: a = "Open"
		case .Bind:    a = "Add Input"
		}
		if a != "" do append(&hints, Hint{"A", a})
		if x := emu_row_reset_label(row); x != "" do append(&hints, Hint{"X", x})
	}
	if emu_game.active do append(&hints, Hint{"Y", emu_menu.game_scope ? "All Games" : "This Game"})
	append(&hints, Hint{"LB / RB", "Page"})
	append(&hints, Hint{"B", emu_menu.depth > 0 ? "Back" : "Pages"})
	draw_hints(w, h, hints[:])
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
EMU_CAPTURE_SEC :: 8.0  // one button: gives up after this
EMU_WIZARD_SEC :: 5.0   // Map All Buttons: skips a button after this

// Button Mapping's order (and Map All Buttons'): d-pad, face buttons, shoulders, sticks, Select / Start.
EMU_MAP_ORDER := [16]int {
	RETRO_DEVICE_ID_JOYPAD_UP, RETRO_DEVICE_ID_JOYPAD_DOWN, RETRO_DEVICE_ID_JOYPAD_LEFT, RETRO_DEVICE_ID_JOYPAD_RIGHT,
	RETRO_DEVICE_ID_JOYPAD_B, RETRO_DEVICE_ID_JOYPAD_A, RETRO_DEVICE_ID_JOYPAD_Y, RETRO_DEVICE_ID_JOYPAD_X,
	RETRO_DEVICE_ID_JOYPAD_L, RETRO_DEVICE_ID_JOYPAD_R, RETRO_DEVICE_ID_JOYPAD_L2, RETRO_DEVICE_ID_JOYPAD_R2,
	RETRO_DEVICE_ID_JOYPAD_L3, RETRO_DEVICE_ID_JOYPAD_R3, RETRO_DEVICE_ID_JOYPAD_SELECT, RETRO_DEVICE_ID_JOYPAD_START,
}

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

// Map All Buttons: `b` replaces the button's inputs of the same kind (keys, or pad inputs).
emu_bind_replace :: proc(c: ^Emu_Controls, id: int, b: Emu_Bind) {
	is_key := b.kind == .Key
	kept: [EMU_BINDS_PER]Emu_Bind
	n := 0
	for o in c.binds[id] do if o.kind != .None && (o.kind == .Key) != is_key {
		kept[n] = o
		n += 1
	}
	c.binds[id] = kept
	emu_bind_add(c, id, b)
}

emu_bound :: proc(c: ^Emu_Controls, id: int) -> bool {
	for b in c.binds[id] do if b.kind != .None do return true
	return false
}

// Another button with the same input (-1: none).
emu_bind_conflict :: proc(c: ^Emu_Controls, id: int, b: Emu_Bind) -> int {
	if b.kind == .None do return -1
	for row, other in c.binds {
		if other == id do continue
		for o in row do if o == b do return other
	}
	return -1
}

// The first other button sharing any of `id`'s inputs (-1: none).
emu_conflicts :: proc(c: ^Emu_Controls, id: int) -> int {
	for b in c.binds[id] do if other := emu_bind_conflict(c, id, b); other >= 0 do return other
	return -1
}

// "16 buttons bound" / "2 not bound  ·  1 shared input"; problem = something to look at.
emu_mapping_summary :: proc(c: ^Emu_Controls) -> (string, bool) {
	unbound, shared := 0, 0
	for id in 0 ..< 16 {
		if !emu_bound(c, id) do unbound += 1
		if emu_conflicts(c, id) >= 0 do shared += 1
	}
	switch {
	case unbound > 0 && shared > 0: return fmt.tprintf("%d not bound  ·  %d share inputs", unbound, shared), true
	case unbound > 0:               return fmt.tprintf("%d not bound", unbound), true
	case shared > 0:                return fmt.tprintf("%d share inputs", shared), true
	}
	return "All 16 buttons bound", false
}

// PlayStation games name the face buttons by their shapes.
emu_playstation :: proc() -> bool {
	if !emu_game.active do return false
	#partial switch emu_game.platform {
	case .PS1, .PS2, .PSP, .PS3, .VITA, .PS4: return true
	}
	return false
}

emu_button_name :: proc(id: int) -> string {
	ps := emu_playstation()
	switch id {
	case RETRO_DEVICE_ID_JOYPAD_B:      return ps ? "Cross" : "B"
	case RETRO_DEVICE_ID_JOYPAD_Y:      return ps ? "Square" : "Y"
	case RETRO_DEVICE_ID_JOYPAD_SELECT: return "Select"
	case RETRO_DEVICE_ID_JOYPAD_START:  return "Start"
	case RETRO_DEVICE_ID_JOYPAD_UP:     return "D-Pad Up"
	case RETRO_DEVICE_ID_JOYPAD_DOWN:   return "D-Pad Down"
	case RETRO_DEVICE_ID_JOYPAD_LEFT:   return "D-Pad Left"
	case RETRO_DEVICE_ID_JOYPAD_RIGHT:  return "D-Pad Right"
	case RETRO_DEVICE_ID_JOYPAD_A:      return ps ? "Circle" : "A"
	case RETRO_DEVICE_ID_JOYPAD_X:      return ps ? "Triangle" : "X"
	case RETRO_DEVICE_ID_JOYPAD_L:      return ps ? "L1" : "L"
	case RETRO_DEVICE_ID_JOYPAD_R:      return ps ? "R1" : "R"
	case RETRO_DEVICE_ID_JOYPAD_L2:     return "L2"
	case RETRO_DEVICE_ID_JOYPAD_R2:     return "R2"
	case RETRO_DEVICE_ID_JOYPAD_L3:     return "L3"
	case RETRO_DEVICE_ID_JOYPAD_R3:     return "R3"
	}
	return "?"
}

emu_button_sub :: proc(id: int) -> string {
	switch id {
	case RETRO_DEVICE_ID_JOYPAD_B:  return "bottom"
	case RETRO_DEVICE_ID_JOYPAD_A:  return "right"
	case RETRO_DEVICE_ID_JOYPAD_Y:  return "left"
	case RETRO_DEVICE_ID_JOYPAD_X:  return "top"
	case RETRO_DEVICE_ID_JOYPAD_L3: return "stick click"
	case RETRO_DEVICE_ID_JOYPAD_R3: return "stick click"
	}
	return ""
}

// "Z", "Enter", "Right Shift", "Num 4"
emu_key_label :: proc(k: rl.KeyboardKey) -> string {
	code := i32(k)
	if code == 0 do return "—"
	if (code >= 'A' && code <= 'Z') || (code >= '0' && code <= '9') do return fmt.tprintf("%c", rune(code))
	name := fmt.tprintf("%v", k)
	if strings.has_prefix(name, "KP_") do name = fmt.tprintf("NUM_%s", name[3:])
	b := strings.builder_make(context.temp_allocator)
	start := true
	for ch in name {
		if ch == '_' {
			strings.write_byte(&b, ' ')
			start = true
			continue
		}
		strings.write_rune(&b, start ? ch : (ch >= 'A' && ch <= 'Z' ? ch + 32 : ch))
		start = false
	}
	return strings.to_string(b)
}

// Pad face buttons in Xbox letters (the hint bar's glyphs).
emu_face_letter :: proc(b: rl.GamepadButton) -> string {
	#partial switch b {
	case .RIGHT_FACE_DOWN:  return "A"
	case .RIGHT_FACE_RIGHT: return "B"
	case .RIGHT_FACE_LEFT:  return "X"
	case .RIGHT_FACE_UP:    return "Y"
	}
	return ""
}

emu_pad_name :: proc(b: rl.GamepadButton) -> string {
	#partial switch b {
	case .UNKNOWN:          return "—"
	case .LEFT_FACE_UP:     return "D-Pad Up"
	case .LEFT_FACE_DOWN:   return "D-Pad Down"
	case .LEFT_FACE_LEFT:   return "D-Pad Left"
	case .LEFT_FACE_RIGHT:  return "D-Pad Right"
	case .RIGHT_FACE_DOWN:  return "A"
	case .RIGHT_FACE_RIGHT: return "B"
	case .RIGHT_FACE_LEFT:  return "X"
	case .RIGHT_FACE_UP:    return "Y"
	case .LEFT_TRIGGER_1:   return "LB"
	case .LEFT_TRIGGER_2:   return "LT"
	case .RIGHT_TRIGGER_1:  return "RB"
	case .RIGHT_TRIGGER_2:  return "RT"
	case .MIDDLE_LEFT:      return "Back"
	case .MIDDLE_RIGHT:     return "Start"
	case .MIDDLE:           return "Guide"
	case .LEFT_THUMB:       return "LS Click"
	case .RIGHT_THUMB:      return "RS Click"
	}
	return "?"
}

emu_bind_name :: proc(b: Emu_Bind) -> string {
	switch b.kind {
	case .None: return ""
	case .Key:  return emu_key_label(rl.KeyboardKey(b.code))
	case .Pad:  return emu_pad_name(rl.GamepadButton(b.code))
	case .Axis:
		pos := b.code & 1 == 1
		switch rl.GamepadAxis(b.code / 2) {
		case .LEFT_X:        return pos ? "LS Right" : "LS Left"
		case .LEFT_Y:        return pos ? "LS Down" : "LS Up"
		case .RIGHT_X:       return pos ? "RS Right" : "RS Left"
		case .RIGHT_Y:       return pos ? "RS Down" : "RS Up"
		case .LEFT_TRIGGER:  return "LT Analog"
		case .RIGHT_TRIGGER: return "RT Analog"
		}
	}
	return "?"
}

// --- chips: one input drawn as a key cap / pad glyph / pill --------------------------------

EMU_CHIP_TEXT :: 13

emu_chip_width :: proc(b: Emu_Bind) -> f32 {
	if b.kind == .Pad && emu_face_letter(rl.GamepadButton(b.code)) != "" do return 24
	return measure_t(emu_bind_name(b), EMU_CHIP_TEXT) + (b.kind == .Key ? 20 : 22)
}

// Returns its width.
emu_draw_chip :: proc(b: Emu_Bind, x, cy: f32, conflict: bool) -> f32 {
	if b.kind == .Pad {
		if letter := emu_face_letter(rl.GamepadButton(b.code)); letter != "" {
			rl.DrawCircleV({x + 12, cy}, 12, glyph_color(letter))
			draw_t_center(letter, x + 12, cy - 8, 16, rl.Color{16, 18, 24, 255})
			if conflict do rl.DrawRing({x + 12, cy}, 12, 14, 0, 360, 24, COL_WARN)
			return 24
		}
	}
	text := emu_bind_name(b)
	w := emu_chip_width(b)
	r := rl.Rectangle{x, cy - 12, w, 24}
	if b.kind == .Key {
		// a key cap: raised face over a darker lip
		face := mix_color(COL_PANEL_SOLID, COL_TINT, 0.16)
		face.a = 255
		rl.DrawRectangleRounded({r.x, r.y + 3, r.width, r.height}, 0.35, 6, with_alpha(COL_SHADE, 160))
		rl.DrawRectangleRounded(r, 0.35, 6, face)
		rl.DrawRectangleRoundedLinesEx(r, 0.35, 6, 1, conflict ? COL_WARN : with_alpha(COL_TINT, 60))
	} else {
		rl.DrawRectangleRounded(r, 1, 8, with_alpha(COL_TINT, 34))
		if conflict do rl.DrawRectangleRoundedLinesEx(r, 1, 8, 1.5, COL_WARN)
	}
	draw_t_center(text, r.x + w * 0.5, cy - 7, EMU_CHIP_TEXT, COL_TEXT)
	return w
}

// --- Button Mapping's controller picture ----------------------------------------------------

emu_bind_down :: proc(b: Emu_Bind) -> bool {
	switch b.kind {
	case .None: return false
	case .Key:  return rl.IsKeyDown(rl.KeyboardKey(b.code))
	case .Pad:
		for p in 0 ..< i32(MAX_PADS) do if rl.IsGamepadAvailable(p) && rl.IsGamepadButtonDown(p, rl.GamepadButton(b.code)) do return true
	case .Axis:
		for p in 0 ..< i32(MAX_PADS) do if rl.IsGamepadAvailable(p) && emu_axis_down(p, b.code) do return true
	}
	return false
}

// Buttons whose inputs are held right now (before the Nintendo layout swap).
emu_live_bits :: proc(c: ^Emu_Controls) -> (bits: u16) {
	for row, id in c.binds {
		for b in row do if emu_bind_down(b) {
			bits |= 1 << uint(id)
			break
		}
	}
	return
}

Emu_Pad_Look :: struct {
	sel:     int,
	pressed: u16,
	bound:   u16,
	pulse:   f32,
}

emu_pad_fill :: proc(look: ^Emu_Pad_Look, id: int) -> (fill: rl.Color, bright: bool) {
	base := mix_color(COL_PANEL_SOLID, COL_TINT, 0.24)
	base.a = 255
	switch {
	case look.pressed & (1 << uint(id)) != 0: return {104, 200, 120, 255}, true
	case id == look.sel:                       return mix_color(base, COL_ACCENT, 0.55 + 0.45 * look.pulse), true
	}
	return base, false
}

emu_pad_outline :: proc(look: ^Emu_Pad_Look, id: int, r: rl.Rectangle, round: f32) {
	if id == look.sel {
		o := rl.Rectangle{r.x - 3, r.y - 3, r.width + 6, r.height + 6}
		rl.DrawRectangleRoundedLinesEx(o, round, 8, 2, COL_ACCENT)
	} else if look.bound & (1 << uint(id)) == 0 {
		rl.DrawRectangleRoundedLinesEx(r, round, 8, 1.5, COL_WARN)
	}
}

emu_pad_rect :: proc(look: ^Emu_Pad_Look, id: int, r: rl.Rectangle, round: f32, label := "", size: f32 = 12) {
	fill, bright := emu_pad_fill(look, id)
	rl.DrawRectangleRounded(r, round, 8, fill)
	emu_pad_outline(look, id, r, round)
	if label != "" do draw_t_center(label, r.x + r.width * 0.5, r.y + (r.height - size) * 0.5, size, bright ? rl.Color{16, 18, 24, 255} : COL_TEXT)
}

emu_pad_circle :: proc(look: ^Emu_Pad_Look, id: int, c: rl.Vector2, rad: f32) -> bool {
	fill, bright := emu_pad_fill(look, id)
	rl.DrawCircleV(c, rad, fill)
	if id == look.sel {
		rl.DrawRing(c, rad + 2, rad + 4, 0, 360, 32, COL_ACCENT)
	} else if look.bound & (1 << uint(id)) == 0 {
		rl.DrawRing(c, rad - 1.5, rad, 0, 360, 32, COL_WARN)
	}
	return bright
}

// A face button's mark: PlayStation shapes, else the RetroPad letter.
emu_pad_face_mark :: proc(id: int, c: rl.Vector2, rad: f32, bright: bool) {
	col := bright ? rl.Color{16, 18, 24, 255} : COL_TEXT
	if !emu_playstation() {
		draw_t_center(emu_button_name(id), c.x, c.y - rad * 0.55, rad * 1.1, col)
		return
	}
	s := rad * 0.48
	th := max(rad * 0.14, 1.5)
	switch id {
	case RETRO_DEVICE_ID_JOYPAD_B: // cross
		rl.DrawLineEx({c.x - s, c.y - s}, {c.x + s, c.y + s}, th, col)
		rl.DrawLineEx({c.x - s, c.y + s}, {c.x + s, c.y - s}, th, col)
	case RETRO_DEVICE_ID_JOYPAD_A: // circle
		rl.DrawRing(c, s - th * 0.5, s + th * 0.5, 0, 360, 24, col)
	case RETRO_DEVICE_ID_JOYPAD_Y: // square
		rl.DrawRectangleLinesEx({c.x - s * 0.85, c.y - s * 0.85, s * 1.7, s * 1.7}, th, col)
	case RETRO_DEVICE_ID_JOYPAD_X: // triangle
		a := rl.Vector2{c.x, c.y - s}
		b := rl.Vector2{c.x - s, c.y + s * 0.75}
		d := rl.Vector2{c.x + s, c.y + s * 0.75}
		rl.DrawLineEx(a, b, th, col)
		rl.DrawLineEx(b, d, th, col)
		rl.DrawLineEx(d, a, th, col)
	}
}

// A stylized pad in `area`: the selected button glows, held inputs light up green, unbound
// buttons get a warning outline, and the sticks follow the first pad's sticks.
emu_draw_pad :: proc(area: rl.Rectangle, look: ^Emu_Pad_Look) {
	dw := min(area.width, area.height * 1.5)
	o := rl.Vector2{area.x + (area.width - dw) * 0.5, area.y + (area.height - dw / 1.5) * 0.5}
	P :: proc(o: rl.Vector2, dw, x, y: f32) -> rl.Vector2 { return {o.x + x * dw, o.y + y * dw} }
	R :: proc(o: rl.Vector2, dw, x0, y0, x1, y1: f32) -> rl.Rectangle { return {o.x + x0 * dw, o.y + y0 * dw, (x1 - x0) * dw, (y1 - y0) * dw} }
	ps := emu_playstation()

	// shoulders behind the body
	emu_pad_rect(look, RETRO_DEVICE_ID_JOYPAD_L2, R(o, dw, 0.17, 0.015, 0.31, 0.10), 0.5, "L2")
	emu_pad_rect(look, RETRO_DEVICE_ID_JOYPAD_R2, R(o, dw, 0.69, 0.015, 0.83, 0.10), 0.5, "R2")
	emu_pad_rect(look, RETRO_DEVICE_ID_JOYPAD_L, R(o, dw, 0.13, 0.105, 0.35, 0.165), 0.8, ps ? "L1" : "L")
	emu_pad_rect(look, RETRO_DEVICE_ID_JOYPAD_R, R(o, dw, 0.65, 0.105, 0.87, 0.165), 0.8, ps ? "R1" : "R")

	// body: a wide rounded slab and two grips, with a soft shadow
	body := mix_color(COL_PANEL_SOLID, COL_TINT, 0.10)
	body.a = 255
	shadow := with_alpha(COL_SHADE, 120)
	slab := R(o, dw, 0.07, 0.15, 0.93, 0.47)
	for k in 0 ..< 2 {
		col := k == 0 ? shadow : body
		off: f32 = k == 0 ? dw * 0.012 : 0
		rl.DrawRectangleRounded({slab.x, slab.y + off, slab.width, slab.height}, 0.7, 16, col)
		rl.DrawCircleV(P(o, dw, 0.22, 0.47) + rl.Vector2{0, off}, dw * 0.15, col)
		rl.DrawCircleV(P(o, dw, 0.78, 0.47) + rl.Vector2{0, off}, dw * 0.15, col)
	}

	// d-pad
	dc := P(o, dw, 0.24, 0.29)
	arm := dw * 0.05
	half := dw * 0.022
	center := rl.Rectangle{dc.x - half, dc.y - half, half * 2, half * 2}
	base := mix_color(COL_PANEL_SOLID, COL_TINT, 0.24)
	base.a = 255
	rl.DrawRectangleRec(center, base)
	emu_pad_rect(look, RETRO_DEVICE_ID_JOYPAD_UP, {dc.x - half, dc.y - half - arm, half * 2, arm}, 0.3)
	emu_pad_rect(look, RETRO_DEVICE_ID_JOYPAD_DOWN, {dc.x - half, dc.y + half, half * 2, arm}, 0.3)
	emu_pad_rect(look, RETRO_DEVICE_ID_JOYPAD_LEFT, {dc.x - half - arm, dc.y - half, arm, half * 2}, 0.3)
	emu_pad_rect(look, RETRO_DEVICE_ID_JOYPAD_RIGHT, {dc.x + half, dc.y - half, arm, half * 2}, 0.3)

	// face buttons
	fc := P(o, dw, 0.76, 0.29)
	off := dw * 0.062
	rad := dw * 0.029
	faces := [4]struct {
		id:  int,
		pos: rl.Vector2,
	}{{RETRO_DEVICE_ID_JOYPAD_X, {0, -off}}, {RETRO_DEVICE_ID_JOYPAD_B, {0, off}}, {RETRO_DEVICE_ID_JOYPAD_Y, {-off, 0}}, {RETRO_DEVICE_ID_JOYPAD_A, {off, 0}}}
	for f in faces {
		c := fc + f.pos
		bright := emu_pad_circle(look, f.id, c, rad)
		emu_pad_face_mark(f.id, c, rad, bright)
	}

	// select / start, guide
	emu_pad_rect(look, RETRO_DEVICE_ID_JOYPAD_SELECT, R(o, dw, 0.405, 0.235, 0.465, 0.26), 1)
	emu_pad_rect(look, RETRO_DEVICE_ID_JOYPAD_START, R(o, dw, 0.535, 0.235, 0.595, 0.26), 1)
	draw_t_center("SELECT", o.x + 0.435 * dw, o.y + 0.268 * dw, 10, COL_MUTED)
	draw_t_center("START", o.x + 0.565 * dw, o.y + 0.268 * dw, 10, COL_MUTED)
	rl.DrawCircleV(P(o, dw, 0.5, 0.19), dw * 0.018, with_alpha(COL_TINT, 40))

	// sticks: the ring is fixed, the cap follows the first pad's stick and is L3 / R3
	axes: [2][2]f32
	for p in 0 ..< i32(MAX_PADS) do if rl.IsGamepadAvailable(p) {
		axes = {{rl.GetGamepadAxisMovement(p, .LEFT_X), rl.GetGamepadAxisMovement(p, .LEFT_Y)}, {rl.GetGamepadAxisMovement(p, .RIGHT_X), rl.GetGamepadAxisMovement(p, .RIGHT_Y)}}
		break
	}
	sticks := [2]struct {
		id: int,
		c:  rl.Vector2,
	}{{RETRO_DEVICE_ID_JOYPAD_L3, P(o, dw, 0.37, 0.40)}, {RETRO_DEVICE_ID_JOYPAD_R3, P(o, dw, 0.63, 0.40)}}
	for s, k in sticks {
		ring := dw * 0.052
		rl.DrawCircleV(s.c, ring, with_alpha(COL_SHADE, 150))
		rl.DrawRing(s.c, ring - 1.5, ring, 0, 360, 32, with_alpha(COL_TINT, 50))
		cap := s.c + rl.Vector2{clamp(axes[k][0], -1, 1), clamp(axes[k][1], -1, 1)} * ring * 0.4
		emu_pad_circle(look, s.id, cap, ring * 0.66)
	}
}

emu_draw_mapping_side :: proc(side: rl.Rectangle, sel: int, c: ^Emu_Controls) {
	look := Emu_Pad_Look {
		sel     = emu_capture.on ? emu_capture.id : sel,
		pressed = emu_live_bits(c),
		pulse   = 0.5 + 0.5 * math.sin(f32(rl.GetTime()) * 4),
	}
	for id in 0 ..< 16 do if emu_bound(c, id) do look.bound |= 1 << uint(id)
	card := rl.Rectangle{side.x, side.y, side.width, side.height}
	rl.DrawRectangleRounded(card, roundness(card, 16), 10, with_alpha(COL_TINT, 8))
	pad := rl.Rectangle{card.x + 16, card.y + 16, card.width - 32, card.height * 0.62}
	emu_draw_pad(pad, &look)

	// the selected button and its inputs
	y := pad.y + pad.height + 10
	if look.sel >= 0 {
		name := emu_button_name(look.sel)
		draw_t(name, card.x + 20, y, 22, COL_TEXT)
		if s := emu_button_sub(look.sel); s != "" do draw_t(s, card.x + 30 + measure_t(name, 22), y + 6, 14, COL_MUTED)
		y += 36
		x := card.x + 20
		n := 0
		for b in c.binds[look.sel] {
			if b.kind == .None do continue
			cw := emu_chip_width(b)
			if x + cw > card.x + card.width - 20 {
				x = card.x + 20
				y += 32
			}
			x += emu_draw_chip(b, x, y + 12, emu_bind_conflict(c, look.sel, b) >= 0) + 8
			n += 1
		}
		if n == 0 do draw_t("Not bound: A adds an input", x, y + 4, 15, COL_WARN)
		y += 36
	}
	draw_t_fit("Live: press anything to see which button it is", card.x + 20, min(y, card.y + card.height - 28), card.width - 40, 13, COL_MUTED, false)
}

// --- capture (rebinding in the menu) -------------------------------------------------------
// The capture waits until every key and button is released (the A / Enter / click that started
// it included), then takes the first new press. raylib's GetGamepadButtonPressed can't be used:
// it keeps reporting the last button, so A used to bind to itself at once.

Emu_Capture :: struct {
	on:      bool,
	armed:   bool, // everything was released since it started
	id:      int,
	started: f64,  // when it was armed: the countdown runs from there
	wizard:  bool, // Map All Buttons: goes on through EMU_MAP_ORDER
	step:    int,
	done:    int,  // wizard: buttons bound so far
}

emu_capture: Emu_Capture

emu_capture_start :: proc(id: int, wizard := false) {
	emu_capture = {on = true, id = id, started = rl.GetTime(), wizard = wizard}
	emu_capture_follow()
}

emu_capture_limit :: proc() -> f64 {
	return emu_capture.wizard ? EMU_WIZARD_SEC : EMU_CAPTURE_SEC
}

// 1 at the start of the countdown, 0 when it runs out.
emu_capture_left :: proc() -> f32 {
	if !emu_capture.armed do return 1
	return clamp(1 - f32((rl.GetTime() - emu_capture.started) / emu_capture_limit()), 0, 1)
}

// Button Mapping's selection follows the button being captured.
emu_capture_follow :: proc() {
	lv := emu_level()
	if lv.kind != .Mapping do return
	for id, i in EMU_MAP_ORDER do if id == emu_capture.id do lv.sel = i
}

emu_wizard_next :: proc() {
	emu_capture.step += 1
	if emu_capture.step >= len(EMU_MAP_ORDER) {
		emu_capture.on = false
		emu_notice("Map All Buttons: %d of 16 buttons bound", emu_capture.done)
		return
	}
	emu_capture.id = EMU_MAP_ORDER[emu_capture.step]
	emu_capture.armed = false
	emu_capture.started = rl.GetTime()
	emu_capture_follow()
}

emu_capture_stop :: proc() {
	emu_capture.on = false
	if emu_capture.wizard do emu_notice("Map All Buttons stopped: %d buttons bound", emu_capture.done)
	sfx_back()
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

// One frame of capture.
emu_capture_step :: proc(c: ^Emu_Controls) {
	held, any := emu_input_held()
	if !emu_capture.armed {
		if !any {
			emu_capture.armed = true
			emu_capture.started = rl.GetTime()
		}
		return
	}
	if rl.GetTime() - emu_capture.started > emu_capture_limit() {
		if emu_capture.wizard {
			emu_wizard_next()
		} else {
			emu_capture.on = false
			sfx_back()
		}
		return
	}
	if !any do return
	if held.kind == .Key && rl.KeyboardKey(held.code) == .ESCAPE {
		emu_capture_stop()
		return
	}
	sfx_click()
	if emu_capture.wizard {
		emu_bind_replace(c, emu_capture.id, held)
		emu_capture.done += 1
		emu_wizard_next()
		return
	}
	emu_bind_add(c, emu_capture.id, held)
	emu_capture.on = false
	if other := emu_bind_conflict(c, emu_capture.id, held); other >= 0 {
		emu_notice("%s also presses %s", emu_bind_name(held), emu_button_name(other))
	}
}

// The "press a button" card over the menu.
emu_draw_capture :: proc(pr: rl.Rectangle) {
	rl.DrawRectangleRounded(pr, roundness(pr, RADIUS), 10, with_alpha(COL_SHADE, 110))
	cw: f32 = 560
	ch: f32 = 270
	card := rl.Rectangle{pr.x + (pr.width - cw) * 0.5, pr.y + (pr.height - ch) * 0.5, cw, ch}
	draw_soft_shadow(card, RADIUS, 1.6)
	draw_glass(card, RADIUS, COL_PANEL_SOLID, 0.75, COL_ACCENT, 0.4)

	title := emu_capture.wizard ? fmt.tprintf("MAP ALL BUTTONS  ·  %d OF 16", emu_capture.step + 1) : "ADD AN INPUT"
	draw_t(title, card.x + 28, card.y + 24, 13, COL_ACCENT)
	if emu_capture.wizard {
		bar := rl.Rectangle{card.x + 28, card.y + 46, card.width - 56, 4}
		draw_progress_bar(bar, f32(emu_capture.step) / 16)
	}

	// countdown ring with the button's name beside it
	rc := rl.Vector2{card.x + 78, card.y + 128}
	left := emu_capture_left()
	rl.DrawRing(rc, 34, 40, 0, 360, 48, with_alpha(COL_TINT, 26))
	if emu_capture.armed do rl.DrawRing(rc, 34, 40, -90, -90 + 360 * left, 48, COL_ACCENT)
	secs := int(f32(emu_capture_limit()) * left + 0.999)
	draw_t_center(emu_capture.armed ? fmt.tprintf("%d", secs) : "…", rc.x, rc.y - 13, 26, COL_TEXT)

	name := emu_button_name(emu_capture.id)
	draw_t("Press the input for", card.x + 140, card.y + 92, 16, COL_MUTED)
	draw_t_fit(name, card.x + 140, card.y + 114, card.width - 170, 34, COL_TEXT, false)
	if s := emu_button_sub(emu_capture.id); s != "" do draw_t(s, card.x + 140, card.y + 154, 15, COL_MUTED)
	msg := emu_capture.armed ? "A key, pad button, stick direction or trigger" : "Let go of every button first…"
	draw_t_fit(msg, card.x + 28, card.y + 186, card.width - 56, 15, emu_capture.armed ? COL_MUTED : COL_WARN, false)

	// mouse buttons
	by := card.y + card.height - 58
	if emu_capture.wizard {
		if ui_button("emu-cap-skip", {card.x + card.width - 316, by, 140, 40}, "Skip", modal = true) do emu_wizard_next()
		if ui_button("emu-cap-stop", {card.x + card.width - 164, by, 140, 40}, "Stop", modal = true) do emu_capture_stop()
	} else {
		if ui_button("emu-cap-cancel", {card.x + card.width - 164, by, 140, 40}, "Cancel", modal = true) do emu_capture_stop()
	}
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
