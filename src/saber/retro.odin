package saber

import "base:runtime"
import "core:c"
import "core:dynlib"
import "core:encoding/endian"
import "core:fmt"
import "core:hash"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import rl "vendor:raylib"
import "consoles"
import "platforms"

// Built-in libretro frontend (ported from SimpRetro): runs a core inside Saber's own
// window, so console games play without leaving the launcher. Video is software-rendered
// frames uploaded to a raylib texture; audio goes through a raylib AudioStream (raylib
// already owns miniaudio). Disc games read the physical drive through retro_disc.odin.
//
//   APP/libretro/cores/   *_libretro.dll
//   APP/libretro/system/  BIOS files (e.g. scph1001.bin)
//   APP/libretro/saves/<platform>/   memory card (shared, like a real console) + save states
//   APP/libretro/options.ini         optional core option overrides (key=value)
//   APP/libretro/retro.log           core log of the last session

// The consoles Saber plays (consoles.odin).
Retro_Platform :: consoles.Platform

RETRO_PLATFORM_NAME := [Retro_Platform]string {
	.None  = "",
	.PS1   = "PlayStation",
	.PS2   = "PlayStation 2",
	.PSP   = "PlayStation Portable",
	.DC    = "Dreamcast",
	.GB    = "Game Boy",
	.GBC   = "Game Boy Color",
	.GBA   = "Game Boy Advance",
	.NES   = "NES",
	.SNES  = "Super Nintendo",
	.N64   = "Nintendo 64",
	.MD    = "Mega Drive / Genesis",
	.SMS   = "Master System",
	.GG    = "Game Gear",
	.NDS   = "Nintendo DS",
	.PCE   = "PC Engine / TurboGrafx-16",
	.A2600 = "Atari 2600",
	.GC    = "GameCube",
	.WII   = "Wii",
	.PS3   = "PlayStation 3",
	.N3DS  = "Nintendo 3DS",
	.SWITCH = "Nintendo Switch",
	.XBOX  = "Xbox",
	.X360  = "Xbox 360",
	.VITA  = "PlayStation Vita",
	.PS4   = "PlayStation 4",
}
RETRO_PLATFORM_DIR := [Retro_Platform]string {
	.None  = "",
	.PS1   = "ps1",
	.PS2   = "ps2",
	.PSP   = "psp",
	.DC    = "dc",
	.GB    = "gb",
	.GBC   = "gbc",
	.GBA   = "gba",
	.NES   = "nes",
	.SNES  = "snes",
	.N64   = "n64",
	.MD    = "md",
	.SMS   = "sms",
	.GG    = "gg",
	.NDS   = "nds",
	.PCE   = "pce",
	.A2600 = "a2600",
	.GC    = "gc",
	.WII   = "wii",
	.PS3   = "ps3",
	.N3DS  = "3ds",
	.SWITCH = "switch",
	.XBOX  = "xbox",
	.X360  = "xbox360",
	.VITA  = "psvita",
	.PS4   = "ps4",
}

// First core found wins. An empty list = an external emulator platform; one that also has an emulator
// app (Xbox, Xbox 360, PS Vita: EXT_EMU_DEFAULT) uses the app while none of its cores is installed (platform_external).
RETRO_CORES := [Retro_Platform][]string {
	.None  = {},
	.PS1   = {"swanstation_libretro.dll", "mednafen_psx_hw_libretro.dll", "mednafen_psx_libretro.dll", "pcsx_rearmed_libretro.dll"},
	.PS2   = {"pcsx2_libretro.dll"},
	.PSP   = {"ppsspp_libretro.dll"},
	.DC    = {"flycast_libretro.dll"},
	.GB    = {"gambatte_libretro.dll", "sameboy_libretro.dll", "mgba_libretro.dll"},
	.GBC   = {"gambatte_libretro.dll", "sameboy_libretro.dll", "mgba_libretro.dll"},
	.GBA   = {"mgba_libretro.dll", "vbam_libretro.dll", "vba_next_libretro.dll"},
	.NES   = {"mesen_libretro.dll", "nestopia_libretro.dll", "fceumm_libretro.dll", "quicknes_libretro.dll"},
	.SNES  = {"snes9x_libretro.dll", "bsnes_libretro.dll", "snes9x2010_libretro.dll"},
	.N64   = {"mupen64plus_next_libretro.dll", "parallel_n64_libretro.dll"},
	.MD    = {"genesis_plus_gx_libretro.dll", "picodrive_libretro.dll"},
	.SMS   = {"genesis_plus_gx_libretro.dll", "picodrive_libretro.dll"},
	.GG    = {"genesis_plus_gx_libretro.dll"},
	.NDS   = {"melondsds_libretro.dll", "melonds_libretro.dll", "desmume_libretro.dll"},
	.PCE   = {"mednafen_pce_fast_libretro.dll", "mednafen_pce_libretro.dll"},
	.A2600 = {"stella_libretro.dll", "stella2014_libretro.dll"},
	.GC    = {"dolphin_libretro.dll"},
	.WII   = {"dolphin_libretro.dll"},
	.PS3   = {"rpcs3_libretro.dll"},
	.N3DS  = {"azahar_libretro.dll", "citra_libretro.dll"},
	.SWITCH = {"eden_libretro.dll"},
	.XBOX  = {"xemu_libretro.dll"},
	.X360  = {"xenia_edge_libretro.dll"},
	.VITA  = {"vita3k_libretro.dll"},
	.PS4   = {"shadps4_libretro.dll"},
}

// Where Saber wants something else than the core's own default.
// Saber only presents software frames, so make cores pick their software renderer.
// Dual-screen cores default to side-by-side (Saber is always landscape).
// 3DS: large top screen on the left, smaller bottom screen on the right
// (Azahar's value, and libretro Citra's spelling of the same layout).
RETRO_OPTION_DEFAULTS := [?][2]string {
	{"swanstation_GPU_Renderer", "Software"},
	{"melonds_screen_layout1", "left-right"}, // melonDS DS: "Left and Right"
	{"melonds_screen_layout", "Left/Right"},  // melonDS
	{"desmume_screens_layout", "left/right"},
	{"citra_layout_option", "large_screen"},
	{"citra_swap_screen", "Top"},
	{"rpcs3_savestate_compatible", "enabled"}, // some PS3 games refuse every save state without it (2% more processor load)
}

// Same setting, different value text between cores. Either spelling counts.
RETRO_OPTION_ALIASES := [?][2]string {
	{"large_screen", "Large Screen, Small Screen"},
}

// Wii: what Dolphin plugs into every port (dolphin_wiimote_default_device). The core's own
// default is a bare upright Wii Remote, with the left stick as tilt, which most games can't
// be played with from a pad. Picked by game ID (first 3 characters: same game in any region,
// and Riivolution packs like CTGP keep the base game's ID); options.ini or the emulation menu
// still win. Every other Wii game gets a Nunchuk, which nearly all of them accept.
WII_PAD_DEFAULT :: "nunchuk"
WII_PAD_BY_GAME := [?][2]string {
	{"RMC", "classic"},  // Mario Kart Wii (and CTGP, other track packs)
	{"RSB", "classic"},  // Super Smash Bros. Brawl
	{"RMH", "classic"},  // Monster Hunter Tri
	{"SX4", "classic"},  // Xenoblade Chronicles
	{"SLS", "classic"},  // The Last Story
	{"RFE", "classic"},  // Fire Emblem: Radiant Dawn
	{"SNC", "classic"},  // Sonic Colors
	{"SVM", "classic"},  // Super Mario All-Stars
	{"SMN", "sideways"}, // New Super Mario Bros. Wii
	{"SF8", "sideways"}, // Donkey Kong Country Returns
	{"SUK", "sideways"}, // Kirby's Return to Dream Land
	{"R8P", "sideways"}, // Super Paper Mario
	{"R3O", "sideways"}, // Metroid: Other M
	{"SOU", "motionplus_nunchuk"}, // Zelda: Skyward Sword
}

wii_pad_device :: proc(g: ^Game) -> string {
	if g.platform != .WII do return ""
	id := g.disc_serial
	if len(id) >= 3 {
		prefix := ascii_upper(id[:3], context.temp_allocator)
		for e in WII_PAD_BY_GAME do if prefix == e[0] do return e[1]
	}
	return WII_PAD_DEFAULT
}

// A core option. Cores on the v1 / v2 options API also give a description, labels for the values,
// a default and (v2) the category it belongs to; SET_VARIABLES cores give only desc + values.
Retro_Option :: struct {
	key:      cstring,
	desc:     string, // shown in the emulation menu
	desc_cat: string, // v2: shorter label used inside its category ("" = desc)
	info:     string, // longer help text
	category: string, // v2 category key ("" = none)
	values:   [dynamic]cstring,
	labels:   [dynamic]string, // shown for each value ("" = the value itself)
	default:  int,
	current:  int,
	hidden:   bool, // SET_CORE_OPTIONS_DISPLAY
}

Retro_Option_Category :: struct {
	key:  string,
	desc: string,
	info: string,
}

Retro :: struct {
	core:            Core_API,
	av:              System_AV_Info,
	pixel_format:    Pixel_Format,
	ctx:             runtime.Context,
	quit:            bool,

	frame:           [dynamic]u8, // RGBA8 copy of the last frame
	frame_w:         i32,
	frame_h:         i32,
	frame_dirty:     bool,
	tex:             rl.Texture2D,
	has_tex:         bool,

	options:         [dynamic]Retro_Option,
	categories:      [dynamic]Retro_Option_Category, // core options v2
	options_dirty:   bool,
	options_display_cb: proc "c" () -> bool, // SET_CORE_OPTIONS_UPDATE_DISPLAY_CALLBACK
	overrides:       map[string]string, // every layer (retro_load_overrides)
	base_overrides:  map[string]string, // the same without the game's own (Game Settings) layer
	dolphin_textures: bool, // the game has Dolphin texture packs on: custom textures forced on

	disk:            Disk_Control,
	has_disk:        bool,
	disc_letter:     u8,
	disc_present:    bool,
	disc_serial:     u32,
	disc_path_c:     cstring,
	disc_iso:        bool, // the disc is served as .iso (cd_open(iso = true)), not .cue/.bin
	disc_check_at:   f64,
	rom_data:        []byte, // ROM games whose core wants the file in memory (need_fullpath = false)

	frame_time_cb:   Frame_Time_Callback,
	last_run:        time.Tick,
	has_run:         bool,

	joy:             [4]u16,
	analog:          [4][2][2]i16, // port, stick, axis
	trigger:         [4][2]i16,
	// After the overlay closes, whatever the game would see as held is hidden from it until
	// that very input is released (judged with the game's own bindings and thresholds).
	hold_capture:    bool,
	hold_joy:        [4]u16,
	hold_analog:     [4][2]bool,
	hold_trigger:    [4][2]bool,
	single_samples:  [dynamic]i16,
	controller_ports: int,
	controller_dev:  u32,
	rumble:          [4][2]u16, // what the core wants each port's motors at (heavy, light)
	rumble_sent:     [4][2]u16, // what the pads were last set to
	rumble_pad:      [4]int,    // the port's pad among the XInput pads (retro_update_input), -1 = not one
	wii_pad:         string, // dolphin_wiimote_default_device for this game (wii_pad_device)

	system_dir_c:    cstring,
	saves_dir_c:     cstring,
	core_path_c:     cstring,
	assets_dir_c:    cstring,
	game_path_c:     cstring,
	sram_path:       string,
	state_base:      string, // saves/<save key>: states are <base>.state, <base>.slotNN.state, <base>.suspend.state
	save_mode:       Save_Mode, // fixed for the whole session (Settings tab only)
	sram_snapshot:   []byte,
	sram_check:      f64,

	// Start during the console's boot intro fast-forwards through it (retro_boot_skip)
	boot_frames:     int,      // frames run since load_game
	boot_skip:       bool,     // fast-forwarding right now
	boot_shell_hash: u64,      // PS1: hash of the BIOS shell's first bytes in RAM (retro_boot_watch)
	boot_shell_prev: u64,      // last frame's hash: the snapshot is taken once it holds still
	boot_start_down: bool,     // Start was held on the previous frame (edge detection)

	osd_buf:         [128]u8,
	osd:             string,
	osd_until:       f64,
	refused_buf:     [160]u8, // retro_state_refused
	osd_mute:        bool, // the core's own messages aren't shown (retro_state_try)
	core_msg:        string, // the core's last message, and whether it closed the game itself: together
	core_closed:     bool,   // the reason a PS Vita game didn't start (retro_play)
	shown:           bool,   // the core has handed over a picture
	touch:           [2]Retro_Touch, // PS Vita: front screen, rear touchpad (retro_update_touch)

	log_lock:        sync.Mutex,
	log_file:        ^os.File,
}

retro: Retro

// ---------------------------------------------------------------------------
// Audio: the core's samples go into a lock-free ring that raylib's audio thread drains.

RING_FRAMES :: 1 << 15 // power of two

Retro_Audio :: struct {
	stream:    rl.AudioStream,
	ok:        bool,
	rate:      f64,
	ring:      [RING_FRAMES * 2]i16,
	read_pos:  u64, // written by the audio thread
	write_pos: u64, // written by the main thread
	produced:  bool,
}

raudio: Retro_Audio

retro_audio_callback :: proc "c" (buffer: rawptr, frames: c.uint) {
	out := ([^]i16)(buffer)
	r := sync.atomic_load_explicit(&raudio.read_pos, .Relaxed)
	w := sync.atomic_load_explicit(&raudio.write_pos, .Acquire)
	n := min(u64(frames), w - r)
	for i in 0 ..< n {
		idx := ((r + i) & (RING_FRAMES - 1)) * 2
		out[i * 2 + 0] = raudio.ring[idx + 0]
		out[i * 2 + 1] = raudio.ring[idx + 1]
	}
	for i in n ..< u64(frames) {
		out[i * 2 + 0] = 0
		out[i * 2 + 1] = 0
	}
	sync.atomic_store_explicit(&raudio.read_pos, r + n, .Release)
}

retro_audio_open :: proc(rate: f64) {
	retro_audio_close()
	raudio.rate = rate > 0 ? rate : 44100
	rl.SetAudioStreamBufferSizeDefault(1024)
	raudio.stream = rl.LoadAudioStream(c.uint(raudio.rate + 0.5), 16, 2)
	if !rl.IsAudioStreamValid(raudio.stream) do return
	rl.SetAudioStreamCallback(raudio.stream, retro_audio_callback)
	rl.SetAudioStreamVolume(raudio.stream, emu_volume())
	rl.PlayAudioStream(raudio.stream)
	raudio.ok = true
}

retro_audio_close :: proc() {
	if raudio.ok {
		rl.StopAudioStream(raudio.stream)
		rl.UnloadAudioStream(raudio.stream)
		raudio.ok = false
	}
	sync.atomic_store(&raudio.read_pos, 0)
	sync.atomic_store(&raudio.write_pos, 0)
	retro_stretch_reset()
}

retro_audio_buffered :: proc() -> u64 {
	return sync.atomic_load(&raudio.write_pos) - sync.atomic_load(&raudio.read_pos)
}

retro_audio_push :: proc(data: [^]i16, frames: int) {
	if !raudio.ok || frames <= 0 do return
	if retro.boot_skip do return
	speed := emu_speed()
	normal := speed == 1 || retro_free_running()
	if !normal && !emu_speed_sound() do return // muted: paced by the clock instead
	raudio.produced = true
	if normal {
		retro_ring_write(data, frames)
	} else {
		retro_stretch_push(data, frames, speed)
	}
}

retro_ring_write :: proc(data: [^]i16, frames: int) {
	w := sync.atomic_load_explicit(&raudio.write_pos, .Relaxed)
	r := sync.atomic_load_explicit(&raudio.read_pos, .Acquire)
	limit := u64(RING_FRAMES)
	// a free-running core's audio isn't the clock: keep its backlog near the target latency
	if retro_free_running() do limit = min(limit, u64(raudio.rate * (emu_audio_target_sec() + 0.05)))
	for i in 0 ..< frames {
		if w - r >= limit do break // overflow: drop
		idx := (w & (RING_FRAMES - 1)) * 2
		raudio.ring[idx + 0] = data[i * 2 + 0]
		raudio.ring[idx + 1] = data[i * 2 + 1]
		w += 1
	}
	sync.atomic_store_explicit(&raudio.write_pos, w, .Release)
}

// ---------------------------------------------------------------------------
// Time-stretch (WSOLA): slow motion and fast forward keep their sound at its normal pitch.
// The core's audio is cut into short grains read `speed` grains apart (overlapping in slow
// motion, skipping in fast forward); each grain starts where the input best continues the
// previous one (searched over STRETCH_SEEK_SEC) and fades in over its tail, so the output
// runs at real time. The audio ring then paces emulation at `speed` as usual.

STRETCH_GRAIN_SEC :: 0.025
STRETCH_FADE_SEC :: 0.006
STRETCH_SEEK_SEC :: 0.004

Retro_Stretch :: struct {
	input: [dynamic]i16, // stereo frames not consumed yet
	pos:   f64,          // nominal start of the next grain, in frames into input
	tail:  [dynamic]i16, // the frames right after the last grain: the next one fades in over them
}

rstretch: Retro_Stretch

retro_stretch_reset :: proc() {
	clear(&rstretch.input)
	clear(&rstretch.tail)
	rstretch.pos = 0
}

retro_stretch_push :: proc(data: [^]i16, frames: int, speed: f64) {
	append(&rstretch.input, ..data[:frames * 2])
	grain := max(int(raudio.rate * STRETCH_GRAIN_SEC), 64)
	fade := max(int(raudio.rate * STRETCH_FADE_SEC), 16)
	seek := max(int(raudio.rate * STRETCH_SEEK_SEC), 8)
	out := make([]i16, grain * 2, context.temp_allocator)
	for {
		have := len(rstretch.input) / 2
		nominal := int(rstretch.pos)
		if nominal + seek + grain + fade > have do break
		start := nominal
		has_tail := len(rstretch.tail) == fade * 2
		if has_tail {
			// the offset whose opening best matches the tail (mono dot product, every other sample)
			best_score := min(f64)
			for k := max(0, nominal - seek); k <= nominal + seek; k += 2 {
				score: f64
				for i := 0; i < fade; i += 2 {
					a := f64(i32(rstretch.tail[i * 2]) + i32(rstretch.tail[i * 2 + 1]))
					b := f64(i32(rstretch.input[(k + i) * 2]) + i32(rstretch.input[(k + i) * 2 + 1]))
					score += a * b
				}
				if score > best_score {
					best_score = score
					start = k
				}
			}
		}
		src := rstretch.input[start * 2:]
		for i in 0 ..< grain {
			l, r := f32(src[i * 2]), f32(src[i * 2 + 1])
			if has_tail && i < fade {
				t := (f32(i) + 0.5) / f32(fade)
				l = f32(rstretch.tail[i * 2]) * (1 - t) + l * t
				r = f32(rstretch.tail[i * 2 + 1]) * (1 - t) + r * t
			}
			out[i * 2 + 0] = i16(clamp(l, -32768, 32767))
			out[i * 2 + 1] = i16(clamp(r, -32768, 32767))
		}
		resize(&rstretch.tail, fade * 2)
		copy(rstretch.tail[:], src[grain * 2:(grain + fade) * 2])
		retro_ring_write(raw_data(out), grain)
		rstretch.pos += f64(grain) * speed
	}
	// forget input no grain can reach any more
	if drop := min(int(rstretch.pos) - seek, len(rstretch.input) / 2); drop > 0 {
		n := len(rstretch.input) - drop * 2
		copy(rstretch.input[:n], rstretch.input[drop * 2:])
		resize(&rstretch.input, n)
		rstretch.pos -= f64(drop)
	}
}

// ---------------------------------------------------------------------------
// Discs

// A PlayStation disc in an optical drive (SYSTEM.CNF with BOOT=, or a PSP disc's
// UMD_DATA.BIN) becomes a Main-screen game.
disc_game :: proc(letter: rune, label: string) -> (Game, bool) {
	if g, ok := psp_disc_game(letter, label); ok do return g, true
	label := label
	data, err := os.read_entire_file(platforms.drive_path(letter, "SYSTEM.CNF"), context.temp_allocator)
	if err != nil {
		// burned discs whose mounted UDF side hides the game; its volume label is bogus too
		ok: bool
		data, ok = iso_read_root_file(u8(letter), "SYSTEM.CNF", allocator = context.temp_allocator)
		if !ok do return dc_disc_game(letter, label)
		label = ""
	}
	platform, serial := consoles.system_cnf_id(string(data))
	if serial == "" do return {}, false

	g := new_disc_game(letter, label, platform, serial)
	plugins_apply(&g)
	return g, true
}

new_disc_game :: proc(letter: rune, label: string, platform: Retro_Platform, serial: string, title := "") -> Game {
	g: Game
	g.root = strings.clone(platforms.drive_root(letter))
	g.drive_label = strings.clone(label)
	g.from_drive = true
	g.platform = platform
	g.meta_platform = platform
	g.disc_letter = u8(letter)
	g.disc_serial = strings.clone(serial)
	has_label := label != "" && !strings.has_suffix(label, ":")
	switch {
	case title != "": g.title = strings.clone(title)
	case has_label:   g.title = strings.clone(label)
	case:             g.title = fmt.aprintf("%s Disc", RETRO_PLATFORM_NAME[platform])
	}
	if disc_is_recordable(u8(letter)) {
		// named after the disc's own label, else the drive
		g.mod_name = has_label ? strings.clone(label) : fmt.aprintf("Drive %c", letter)
	}
	return g
}

// PSP: UMD_DATA.BIN starts with "ULUS-10540|..."; PSP_GAME/PARAM.SFO has the title,
// PSP_GAME/ICON0.PNG is the disc's own icon (shown until a plugin supplies a cover).
psp_disc_game :: proc(letter: rune, label: string) -> (Game, bool) {
	umd, err := os.read_entire_file(platforms.drive_path(letter, "UMD_DATA.BIN"), context.temp_allocator)
	if err != nil do return {}, false
	serial, _, _ := strings.partition(string(umd), "|")
	serial = ascii_upper(strings.trim_space(serial), context.temp_allocator)
	if len(serial) < 9 do return {}, false
	title := ""
	if sfo, e := os.read_entire_file(platforms.drive_path(letter, "PSP_GAME", "PARAM.SFO"), context.temp_allocator); e == nil {
		title = consoles.sfo_string(sfo, "TITLE")
	}
	g := new_disc_game(letter, label, .PSP, serial, title)
	icon := platforms.drive_path(letter, "PSP_GAME", "ICON0.PNG")
	if os.exists(icon) do game_set_box(&g, icon)
	plugins_apply(&g)
	return g, true
}

// Replaces characters Windows doesn't allow in file names.
safe_file_name :: proc(s: string) -> string {
	b := transmute([]byte)strings.clone(strings.trim_space(s), context.temp_allocator)
	for &c in b do if strings.index_byte(`<>:"/\|?*`, c) >= 0 || c < 32 do c = '_'
	return string(b)
}

// Optical drives are polled on a background thread: while a freshly inserted disc spins
// up, volume_serial (GetVolumeInformationW) blocks for seconds, which froze the UI (and
// stuttered games during disc swaps). The main thread only reads the results.

MEDIA_POLL_MS :: 1000

Media_Watch :: struct {
	slots:   [26]u64, // atomic: bit 32 = disc present, low 32 bits = volume serial
	sig:     u64,     // atomic: changes whenever a disc is inserted, removed or swapped
	ready:   bool,    // atomic: first full pass done
	started: bool,
}

media: Media_Watch

media_watch_start :: proc() {
	if media.started do return
	media.started = true
	thread.run(media_watch_loop)
}

media_watch_loop :: proc() {
	for {
		sig: u64
		mask := platforms.current_drive_mask()
		for i in 0 ..< 26 {
			slot: u64
			if mask & (u32(1) << u32(i)) != 0 {
				if platforms.drive_type(rune('A' + i)) == DRIVE_CDROM {
					if serial, ok := platforms.volume_serial(u8('A' + i)); ok {
						slot = 1 << 32 | u64(serial)
						sig = sig * 31 + u64(serial) + u64(i + 1)
					}
				}
			}
			sync.atomic_store(&media.slots[i], slot)
		}
		sync.atomic_store(&media.sig, sig)
		sync.atomic_store(&media.ready, true)
		free_all(context.temp_allocator)
		platforms.sleep_ms(MEDIA_POLL_MS)
	}
}

optical_media_signature :: proc() -> u64 {
	return sync.atomic_load(&media.sig)
}

// Last polled state of the disc in `letter`; never blocks. ok = false until the first poll finished.
media_volume :: proc(letter: u8) -> (serial: u32, present: bool, ok: bool) {
	if !sync.atomic_load(&media.ready) do return
	slot := sync.atomic_load(&media.slots[(letter | 0x20) - 'a'])
	return u32(slot), slot >> 32 != 0, true
}

// ---------------------------------------------------------------------------
// Session

// APP/libretro/<parts...> (temp)
retro_dir :: proc(parts: ..string) -> string {
	all := make([dynamic]string, context.temp_allocator)
	append(&all, app.exe_dir, "libretro")
	append(&all, ..parts)
	return tjoin(all[:])
}

// The game's own core (its Game Settings), then the one picked for the console in the emulation
// menu; otherwise the first installed candidate.
find_retro_core :: proc(p: Retro_Platform, game_core := "") -> (string, bool) {
	emu_init()
	if game_core != "" {
		if path, found := emu_core_installed(game_core); found do return path, true
	}
	if pref, ok := emu.cores[RETRO_PLATFORM_DIR[p]]; ok {
		if path, found := emu_core_installed(pref); found do return path, true
	}
	for name in RETRO_CORES[p] {
		if path, found := emu_core_installed(name); found do return path, true
	}
	return "", false
}

// Platforms whose games come on discs (memory card shared by every game, states per serial).
retro_disc_platform :: proc(p: Retro_Platform) -> bool {
	return p == .PS1 || p == .PS2 || p == .PSP || p == .DC
}

// Plays a disc game in Saber's window. Blocks until the player quits.
retro_play :: proc(g: ^Game) -> (ok: bool, err: string) {
	if g.gdrom {
		_, _, why := dc_prepare(g) // only explains why it can't play
		return false, why
	}
	core_path, has_core := find_retro_core(g.platform, emu_game_core_of(g))
	if !has_core {
		return false, fmt.tprintf("No %s core: put %s in APP\\libretro\\cores", RETRO_PLATFORM_NAME[g.platform], platforms.core_file_name(RETRO_CORES[g.platform][0]))
	}
	is_rom := g.rom_path != ""
	// PS1 gets raw sectors behind a generated .cue; PSP and PS2 (DVD and CD alike) a plain .iso
	retro_iso := g.platform == .PSP || g.platform == .PS2
	cue: string
	if is_rom {
		if !os.exists(g.rom_path) do return false, fmt.tprintf("Couldn't find %s", g.rom_path)
		if g.platform == .PS3 && os.is_dir(g.rom_path) {
			_, _, eboot, found := consoles.ps3_dir_info(g.rom_path)
			if !found do return false, fmt.tprintf("%s has no PS3 game in it anymore", g.rom_path)
			cue = strings.clone(eboot)
		} else if g.platform == .X360 {
			boot := x360_boot_file(g)
			if !os.exists(boot) do return false, fmt.tprintf("%s has no %s in it anymore", g.rom_path, consoles.X360_EXE)
			cue = strings.clone(boot)
		} else if g.platform == .PS4 {
			if why := ps4_prepare(g); why != "" do return false, why
			cue = strings.clone(os.is_dir(g.rom_path) ? tjoin({g.rom_path, consoles.PS4_EXE}) : g.rom_path)
		} else if boot := wii_mods_boot(g); boot != "" {
			cue = strings.clone(boot) // Wii mods on: Dolphin boots a game mod descriptor (mods_wii.odin)
		} else if g.platform == .VITA && vita_is_vitamin(g.rom_path) {
			return false, vita_vitamin_refused(g.rom_path)
		} else {
			cue = strings.clone(g.rom_path)
		}
	} else if g.platform == .DC {
		// Flycast can't use the live VFS disc: boot a copy on disk (made on first play)
		dc_ok: bool
		dc_err: string
		if cue, dc_ok, dc_err = dc_prepare(g); !dc_ok do return false, dc_err
	} else {
		disc_ok: bool
		cue, disc_ok = cd_open(g.disc_letter, retro_iso)
		if !disc_ok do return false, fmt.tprintf("Couldn't read the disc in %c:", g.disc_letter)
	}

	emu_init()
	retro = {}
	retro.ctx = context
	boot_platform = g.platform
	emu_filter_tex = 0
	retro.disc_letter = g.platform == .DC ? 0 : g.disc_letter // no live disc swaps for a copied disc
	retro.disc_iso = retro_iso
	if !is_rom && g.platform != .DC do retro.disc_serial, retro.disc_present = platforms.volume_serial(g.disc_letter)
	plat := RETRO_PLATFORM_DIR[g.platform]
	saves := retro_dir("saves", plat)
	os.make_directory(retro_dir())
	os.make_directory(retro_dir("saves"))
	os.make_directory(saves)
	os.make_directory(retro_dir("system"))
	system := retro_dir("system")
	if g.platform == .XBOX {
		if why := xbox_prepare(); why != "" do return false, why
		system = retro_dir("system", XBOX_BIOS_DIR)
	}
	if g.platform == .PS3 {
		if why := ps3_firmware_check(); why != "" do return false, why
	}
	if g.platform == .VITA do vita_prepare(g)
	if g.platform == .SWITCH do switch_prepare(g)
	retro.system_dir_c = strings.clone_to_cstring(system)
	retro.saves_dir_c = strings.clone_to_cstring(saves)
	retro.assets_dir_c = strings.clone_to_cstring(retro_dir())
	retro.core_path_c = strings.clone_to_cstring(core_path)
	save_key, cart := retro_save_key(g)
	emu_game_begin(g, running = true)
	defer emu_game_end()
	switch {
	case cart:             retro.sram_path = path_join({saves, fmt.tprintf("%s.srm", save_key)})
	case g.mod_name != "": retro.sram_path = path_join({saves, fmt.tprintf("Memory Card-%s.srm", save_key)})
	case:                  retro.sram_path = path_join({saves, "Memory Card.srm"})
	}
	retro.state_base = path_join({saves, save_key})
	// Vita3K, Xenia, Eden and shadPS4 have no save states
	stateless := g.platform == .VITA || g.platform == .X360 || g.platform == .SWITCH || g.platform == .PS4
	retro.save_mode = stateless ? .None : app.settings.save_mode
	retro_log_open()
	retro.wii_pad = wii_pad_device(g)
	// the game's preconfig.lua (gamedata.odin): its core options go into the overrides below
	gamedata_begin(g, "retroarch", filepath.base(core_path), "")
	defer gamedata_end()
	// Dolphin texture packs among the game's mods (mods_wii.odin): linked in, custom textures on
	retro.dolphin_textures = dolphin_texture_mods(g)
	retro_load_overrides()
	defer retro_free()

	platforms.net_sockets_init()
	platforms.crash_note("retro: loading core %s", core_path)
	if _, loaded := dynlib.initialize_symbols(&retro.core, core_path, "retro_", "__handle"); !loaded {
		cd_close()
		return false, fmt.tprintf("Couldn't load %s", core_path)
	}
	defer {
		platforms.crash_note("retro: unloading core %s", core_path)
		dynlib.unload_library(retro.core.__handle)
		platforms.timer_resolution_restore() // some cores (Dolphin) release Saber's 1 ms timer on the way out
		platforms.crash_note("retro: back in the menu after %s", core_path)
	}

	sys: System_Info
	retro.core.get_system_info(&sys)
	if g.platform == .PS3 && has_ext(g.rom_path, ".iso") && !retro_core_takes(&sys, "iso") {
		// an older RPCS3 core that can't open images: boot an extracted copy (made on first play)
		eboot, extracted, why := ps3_prepare(g)
		delete(cue)
		if !extracted do return false, why
		cue = eboot
	}

	// RetroArch's order: environment, init, then the other callbacks. Some cores (Mesen)
	// only create the objects those setters write to in retro_init.
	retro.core.set_environment(retro_environment)
	retro.core.init()
	retro.core.set_video_refresh(retro_video_refresh)
	retro.core.set_audio_sample(retro_audio_sample)
	retro.core.set_audio_sample_batch(retro_audio_sample_batch)
	retro.core.set_input_poll(retro_input_poll)
	retro.core.set_input_state(retro_input_state)

	retro.game_path_c = strings.clone_to_cstring(cue)
	delete(cue)
	info := Game_Info{path = retro.game_path_c}
	if g.platform == .X360 {
		if list, index, multi := x360_disc_list(g); multi {
			info.path = strings.clone_to_cstring(list, context.temp_allocator)
			if retro.disk.set_initial_image != nil do retro.disk.set_initial_image(c.uint(index), retro.game_path_c)
		}
	}
	if is_rom {
		// an older RPCS3 core says need_fullpath = false but only uses the path (and g.rom_path is the whole .iso)
		if !sys.need_fullpath && g.platform != .PS3 {
			data, err := os.read_entire_file(g.rom_path, context.allocator)
			if err != nil {
				retro.core.deinit()
				return false, fmt.tprintf("Couldn't read %s", g.rom_path)
			}
			retro.rom_data = data
			info.data, info.size = raw_data(data), c.size_t(len(data))
		}
	}
	if !retro.core.load_game(&info) {
		retro.core.deinit()
		cd_close()
		if g.platform == .PS3 {
			why := retro.core_msg != "" ? fmt.tprintf(" (%s)", retro.core_msg) : ""
			return false, fmt.tprintf("RPCS3 couldn't start this game%s. What it says is in APP\\libretro\\retro.log", why)
		}
		if g.platform == .XBOX do return false, "xemu couldn't start this game (what it says is in APP\\libretro\\retro.log)"
		if g.platform == .X360 {
			why := retro.core_msg != "" ? fmt.tprintf(" (%s)", retro.core_msg) : ""
			return false, fmt.tprintf("Xenia couldn't start this game%s. What it says is in APP\\libretro\\retro.log", why)
		}
		if g.platform == .SWITCH do return false, switch_load_error(g)
		if g.platform == .PS4 {
			why := retro.core_msg != "" ? fmt.tprintf(" (%s)", strings.trim_prefix(retro.core_msg, "shadPS4: ")) : ""
			return false, fmt.tprintf("shadPS4 couldn't start this game%s. What it says is in APP\\libretro\\retro.log", why)
		}
		if is_rom {
			// cartridge ROMs only: disc images legitimately start with zeros (ISO system area)
			if _, cart_rom := consoles.rom_platform(ext_lower(g.rom_path)); cart_rom && rom_is_blank(g.rom_path) {
				return false, "This ROM file is blank (all zeros): the copy is damaged, burn / copy it again"
			}
			return false, "The emulator couldn't load this game (bad ROM, or missing BIOS in APP\\libretro\\system?)"
		}
		bios_dir := g.platform == .PS2 ? "system\\pcsx2\\bios" : "system"
		return false, fmt.tprintf("The emulator couldn't boot this disc (missing BIOS in APP\\libretro\\%s?)", bios_dir)
	}
	if g.platform == .PS3 && retro.core.serialize_size() <= 0 do retro.save_mode = .None // older cores have no save states
	retro.core.get_system_av_info(&retro.av)
	if !retro_hw_start(i32(retro.av.geometry.max_width), i32(retro.av.geometry.max_height)) {
		retro_hw_stop()
		retro.core.unload_game()
		retro.core.deinit()
		cd_close()
		return false, "Couldn't create the OpenGL context this emulator needs"
	}
	retro_sram_load()
	retro_apply_controller()
	mods_start(g)

	theme_pause_for_game()
	if !splash.active do sfx_start()
	emu.vals[.Speed] = EMU_SPEED_NORMAL // speed is per session
	retro_audio_open(retro.av.timing.sample_rate)
	rl.SetTargetFPS(0) // paced by audio + vsync instead
	guide_reset()
	started := rl.GetTime()
	platforms.crash_note("retro: running %s", g.title)
	retro_run_loop(g)
	game_played(g, int(rl.GetTime() - started))
	g.suspend_checked = 0
	if retro_touch_platform(g.platform) && vcursor.on do vcursor_set(false) // Touch Screen lasts as long as the game
	retro_rumble_stop()
	mods_stop() // while the core is still loaded (on_stop may read memory)

	platforms.crash_note("retro: quit, saving memory card")
	retro_sram_save()
	platforms.crash_note("retro: quit, closing audio stream")
	retro_audio_close()
	retro_hw_begin()
	platforms.crash_note("retro: quit, core context_destroy")
	if rhw.ready && rhw.cb.context_destroy != nil do rhw.cb.context_destroy()
	rhw.cb.context_destroy = nil
	platforms.crash_note("retro: quit, core unload_game")
	retro.core.unload_game()
	platforms.crash_note("retro: quit, core deinit")
	retro.core.deinit()
	retro_hw_end()
	platforms.crash_note("retro: quit, destroying GL context")
	retro_hw_stop()
	cd_close()
	rl.SetTargetFPS(TARGET_FPS)
	platforms.crash_note("retro: quit, resuming menu music")
	theme_resume_after_game()
	eat_input()
	if g.platform == .VITA && retro.core_closed && !retro.shown {
		// it prepares the game while already running (vita_prepare), so load_game never says no
		why := retro.core_msg != "" ? fmt.tprintf(" (%s)", retro.core_msg) : ""
		return false, fmt.tprintf("Vita3K couldn't start this game%s. What it says is in APP\\libretro\\retro.log", why)
	}
	if g.platform == .PS4 && retro.core_closed && (!retro.shown || retro.core_msg != "") {
		// the emulator is a program of its own, which can fail at any time while Saber goes on
		why := strings.trim_prefix(retro.core_msg, "shadPS4: ")
		if !retro.shown {
			return false, fmt.tprintf("shadPS4 couldn't start this game%s. More is in APP\\libretro\\system\\shadPS4\\log", why != "" ? fmt.tprintf(" (%s)", why) : "")
		}
		alert(fmt.tprintf("%s stopped", g.title), fmt.tprintf("In shadPS4, %s. More is in APP\\libretro\\system\\shadPS4\\log", why))
	}
	return true, ""
}

// Xbox: the core reads the files the Install BIOS card puts in system/xbox (XBOX_BIOS_DIR), the same
// hard disk image the xemu app plays from, so saves carry over between the two. A missing hard disk
// image is no problem (the core writes a blank one); the console's settings come along from the app.
// Returns what's missing ("" = ready to go).
xbox_prepare :: proc() -> string {
	dir := retro_dir("system", XBOX_BIOS_DIR)
	os.make_directory(dir)
	os.make_directory(tjoin({dir, "xemu"})) // each game's cache partitions, shader cache
	// the core also looks in system/xbox/xemu, xemu's usual place under RetroArch
	have :: proc(dir: string, names: ..string) -> bool {
		for n in names do if os.exists(tjoin({dir, "xemu", n})) || os.exists(tjoin({dir, n})) do return true
		return false
	}
	mcpx := have(dir, "mcpx_1.0.bin")
	bios := have(dir, "Complex_4627.bin", "Complex_4627v1.03.bin")
	if !mcpx || !bios {
		what := mcpx ? "Complex_4627.bin" : bios ? "mcpx_1.0.bin" : "mcpx_1.0.bin and Complex_4627.bin"
		return fmt.tprintf("Xbox games need %s in APP\\libretro\\system\\xbox (Install BIOS copies them from a drive)", what)
	}
	if !have(dir, "xbox_eeprom.bin") {
		if app_eeprom := tjoin({app.exe_dir, "savedata", "apps", "Xemu", "eeprom.bin"}); os.exists(app_eeprom) {
			os.copy_file(tjoin({dir, "xbox_eeprom.bin"}), app_eeprom)
		}
	}
	return ""
}

// PS3: the core installs the firmware by itself, on its first start, from the PS3UPDAT.PUP the Install
// BIOS card puts in system/rpcs3/firmware; without one a game only shows a black screen. Returns what's
// missing ("" = ready to go).
ps3_firmware_check :: proc() -> string {
	dir := retro_dir("system", "rpcs3")
	os.make_directory(dir)
	os.make_directory(tjoin({dir, "firmware"}))
	if os.exists(tjoin({dir, "dev_flash", "sys", "external", "liblv2.sprx"})) do return "" // installed
	for d in ([]string{tjoin({dir, "firmware"}), dir, retro_dir("system")}) {
		if os.exists(tjoin({d, "PS3UPDAT.PUP"})) do return ""
	}
	return "PS3 games need PS3UPDAT.PUP in APP\\libretro\\system\\rpcs3\\firmware (Install BIOS copies it from a drive)"
}

// The file Xenia starts an Xbox 360 game from (temp): a folder game's default.xex, else the game's own.
x360_boot_file :: proc(g: ^Game) -> string {
	return os.is_dir(g.rom_path) ? tjoin({g.rom_path, consoles.X360_EXE}) : g.rom_path
}

// Xbox 360 games ask for their next disc by number, and the core puts it in by itself when it was started
// from a list of them (line = disc number). Writes that list for a game whose discs are grouped on one card
// (group_discs), with the place of the disc being played in it; not multi = nothing to list, or one is missing.
x360_disc_list :: proc(g: ^Game) -> (list: string, index: int, multi: bool) {
	for games in ([][]Game{app.library_games[:], app.drive_games[:]}) {
		for &head in games {
			if head.platform != .X360 || len(head.discs) == 0 do continue
			index = -1
			lines := make([dynamic]string, context.temp_allocator)
			for k in 0 ..= len(head.discs) {
				d := game_disc(&head, k)
				if d == g do index = k
				if d.disc_n == k + 1 do append(&lines, x360_boot_file(d))
			}
			if index < 0 do continue
			if len(lines) != len(head.discs) + 1 do return "", 0, false
			dir := retro_dir("system", "Xenia-Edge")
			os.make_directory(dir)
			list = tjoin({dir, "discs.m3u"})
			ok := os.write_entire_file(list, strings.join(lines[:], "\n", context.temp_allocator)) == nil
			return list, index, ok
		}
	}
	return "", 0, false
}

// The core lists the extension ("iso", no dot) among the files it opens.
retro_core_takes :: proc(sys: ^System_Info, ext: string) -> bool {
	list := string(sys.valid_extensions)
	for e in strings.split_iterator(&list, "|") do if eq_fold(e, ext) do return true
	return false
}

// PS Vita: the core keeps the console's storage in system/vita3k and what the player makes (accounts,
// saves, trophies) in saves/psvita/vita3k, laid out like the storage. It installs firmware packages it
// finds in system/vita3k and tells them apart by name, so the ones the Install BIOS card puts in
// system/vita (VITA_PUPS) get a second name there; each is installed once, while its part is missing.
// A game first played with the Vita3K app brings its saves along; the app keeps its own.
VITA_CORE_DIR :: "vita3k"
VITA_PUPS := [?][2]string{{"PSVUPDAT.PUP", "firmware.pup"}, {"PSP2UPDAT.PUP", "font.pup"}}

vita_prepare :: proc(g: ^Game) {
	dir := retro_dir("system", VITA_CORE_DIR)
	os.make_directory(dir)
	for p in VITA_PUPS {
		src, dst := retro_dir("system", VITA_BIOS_DIR, p[0]), tjoin({dir, p[1]})
		if !os.exists(src) || files_same(src, dst, quick = true) do continue
		os.remove(dst)
		if !platforms.file_link(dst, src) do os.copy_file(dst, src)
	}
	if g.disc_serial == "" do return
	SAVES :: "ux0/user/00/savedata"
	theirs := tjoin({app.exe_dir, "savedata", "apps", "Vita3K", "fs", SAVES, g.disc_serial})
	ours := tjoin({retro_dir("saves", RETRO_PLATFORM_DIR[.VITA]), VITA_CORE_DIR, SAVES, g.disc_serial})
	if os.is_dir(theirs) && !os.exists(ours) do copy_tree(theirs, ours)
}

// Nintendo Switch: the Eden core reads the keys and firmware the Install BIOS card puts in
// system/switch, keeps the console's storage in system/eden and the games' saves in saves/switch/eden.
// What goes with a game (updates and DLC switched on in its Mods menu, mods switched on) is listed for
// it in system/switch/addons.txt. A game first played with the Eden app brings its saves along, and
// the first game of all the app's player profile, whose ID the saves are filed under; the app keeps
// its own.
switch_prepare :: proc(g: ^Game) {
	_ = os.make_directory_all(retro_dir("system", SWITCH_KEYS_DIR))
	_ = os.make_directory_all(retro_dir("system", SWITCH_FW_DIR))
	full :: proc(path: string) -> string {
		abs, err := filepath.abs(path, context.temp_allocator)
		return err == nil ? abs : path
	}
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintfln(&b, "game=%s", full(g.rom_path))
	content_off, _ := mods_state_load(content_state_path(g))
	for a in switch_addons(g) {
		if mods_name_in(content_off[:], a.name) do continue
		if !has_ext(a.path, ".nsp") && !has_ext(a.path, ".xci") do continue // compressed dumps: Eden can't read them
		fmt.sbprintfln(&b, "package=%s", full(a.path))
	}
	for gdir in mods_game_folders(g) {
		off, _ := mods_state_load(mods_state_path(g, gdir))
		for mf in mods_in_folder(gdir, true) {
			if !mods_name_in(off[:], mf.name) do fmt.sbprintfln(&b, "mod=%s", full(mf.fullpath))
		}
	}
	_ = os.write_entire_file(retro_dir("system", "switch", "addons.txt"), strings.to_string(b))

	theirs := tjoin({os.get_env("APPDATA", context.temp_allocator), "eden"})
	if exe, _, found := ext_emu_resolve(.SWITCH); found {
		if portable := tjoin({filepath.dir(exe), "user"}); os.is_dir(portable) do theirs = portable
	}
	PROFILES :: "nand/system/save/8000000000000010"
	MIIS :: "nand/system/save/8000000000000030"
	core := retro_dir("system", "eden")
	if profile := "su/avators/profiles.dat"; os.exists(tjoin({theirs, PROFILES, profile})) && !os.exists(tjoin({core, PROFILES, profile})) {
		copy_tree(tjoin({theirs, PROFILES}), tjoin({core, PROFILES}))
		if os.is_dir(tjoin({theirs, MIIS})) && !os.exists(tjoin({core, MIIS})) do copy_tree(tjoin({theirs, MIIS}), tjoin({core, MIIS}))
	}
	id := consoles.switch_base_id(g.disc_serial)
	if id == "" do return
	SAVES :: "user/save/0000000000000000"
	users, _ := list_dir(tjoin({theirs, "nand", SAVES}))
	for u in users { // one folder per profile; all zeros = what the profiles share
		src := tjoin({u.fullpath, id})
		dst := tjoin({retro_dir("saves", RETRO_PLATFORM_DIR[.SWITCH]), "eden", SAVES, u.name, id})
		if os.is_dir(src) && !os.exists(dst) do copy_tree(src, dst)
	}
}

// PlayStation 4: the shadPS4 core keeps the console's storage, its caches and logs in system/shadPS4 and the
// saves and trophies in saves/ps4/shadPS4. It reads what the player adds from system/shadPS4: the system
// modules and fonts some games need, the keys for .pkg games. Returns what's missing ("" = ready to go).
PS4_DIR :: "shadPS4"
PS4_MODULES_DIR :: "shadPS4/sys_modules"
PS4_PKG_KEYS :: "pkg_keys.txt"

ps4_prepare :: proc(g: ^Game) -> string {
	_ = os.make_directory_all(retro_dir("system", PS4_MODULES_DIR))
	if os.is_dir(g.rom_path) {
		if !os.is_file(tjoin({g.rom_path, consoles.PS4_EXE})) do return fmt.tprintf("%s has no %s in it anymore", g.rom_path, consoles.PS4_EXE)
		return ""
	}
	if os.exists(retro_dir("system", PS4_DIR, PS4_PKG_KEYS)) do return ""
	return "This game is a .pkg, which only opens with the PKG keys: put your " + PS4_PKG_KEYS + " into APP\\libretro\\system\\shadPS4 (Install BIOS copies it from a drive). A game already unpacked to a folder needs none"
}

// Why the Eden core refused a game.
switch_load_error :: proc(g: ^Game) -> string {
	if has_ext(g.rom_path, ".nsz") || has_ext(g.rom_path, ".xcz") {
		return "Eden can't read compressed dumps (.nsz, .xcz): convert this one to .nsp or .xci"
	}
	if !os.exists(retro_dir("system", SWITCH_KEYS_DIR, "prod.keys")) {
		return "Switch games need prod.keys in APP\\libretro\\system\\switch\\keys (Install BIOS copies it from a drive)"
	}
	if strings.contains(retro.core_msg, "needs the console's firmware") { // it names the whole path
		return "This game needs the console's firmware: put its .nca files into APP\\libretro\\system\\switch\\firmware (Install BIOS copies them from a drive)"
	}
	why := retro.core_msg != "" ? fmt.tprintf(" (%s)", retro.core_msg) : ""
	return fmt.tprintf("Eden couldn't start this game%s. What it says is in APP\\libretro\\retro.log", why)
}

// Name the game's states (and cartridge SRAM) are saved under. cart = a cartridge ROM,
// whose save is named after the ROM file; discs share one memory card per platform.
retro_save_key :: proc(g: ^Game) -> (key: string, cart: bool) {
	// a modded (burned) disc gets its own memory card and states: "<serial>-<disc name>"
	key = g.disc_serial
	if g.mod_name != "" do key = fmt.tprintf("%s-%s", g.disc_serial, safe_file_name(g.mod_name))
	// a disc installed into the library (install.odin) shares the physical disc's card and states
	is_rom := g.rom_path != ""
	installed_disc := is_rom && !g.from_drive && g.disc_serial != "" && retro_disc_platform(g.platform)
	if is_rom && !installed_disc do return safe_file_name(g.rom_name), true
	return key, false
}

// The game was suspended and resumes on its next start (cards show a bubble).
// Checked at most every couple of seconds per game.
game_suspended :: proc(g: ^Game) -> bool {
	if g.platform == .None || g.gdrom || app.settings.save_mode == .None do return false
	now := rl.GetTime()
	if g.suspend_checked == 0 || now - g.suspend_checked > 2 {
		g.suspend_checked = now
		key, _ := retro_save_key(g)
		g.suspended = key != "" && os.exists(tjoin({retro_dir("saves", RETRO_PLATFORM_DIR[g.platform]), fmt.tprintf("%s.suspend.state", key)}))
	}
	return g.suspended
}

retro_free :: proc() {
	if retro.has_tex do rl.UnloadTexture(retro.tex)
	retro_options_clear()
	delete(retro.options)
	delete(retro.categories)
	retro_clear_overrides()
	delete(retro.overrides)
	delete(retro.base_overrides)
	delete(retro.frame)
	delete(retro.single_samples)
	delete(retro.sram_snapshot)
	delete(retro.system_dir_c)
	delete(retro.saves_dir_c)
	delete(retro.assets_dir_c)
	delete(retro.core_path_c)
	delete(retro.game_path_c)
	delete(retro.disc_path_c)
	delete(retro.rom_data)
	delete(retro.sram_path)
	delete(retro.state_base)
	delete(retro.core_msg)
	if retro.log_file != nil do os.close(retro.log_file)
	retro.log_file = nil
}

retro_run_loop :: proc(g: ^Game) {
	next_frame := time.tick_now()
	resume_checked := false
	for !retro.quit {
		if rl.WindowShouldClose() && !app.in_shell do break
		platforms.keep_fullscreen()

		if retro_pause_pressed() {
			rl.PauseAudioStream(raudio.stream)
			retro_pause_menu(g)
			rl.ResumeAudioStream(raudio.stream)
			retro.hold_capture = true
			combo_guard_reset()
			retro.has_run = false
			next_frame = time.tick_now()
			if retro.quit do break
		}

		if retro.disc_letter != 0 do retro_watch_disc()
		retro_speed_hotkey()
		retro_update_input()
		retro_update_touch()
		retro_boot_skip_check()
		mods_frame()
		retro_run_frame()
		retro_fast_forward(&next_frame)
		// after one frame: some cores can't take a state straight after load_game. xemu starts up on
		// its own thread and would only promise to load it later: ask once it really can.
		if !resume_checked && (boot_platform != .XBOX || retro.core.serialize_size() > 0) {
			resume_checked = true
			if !retro_resume_suspended() && retro_boot_intro_frames() > 0 {
				retro_osd("Start: skip the intro")
			}
		}
		if retro.boot_skip do retro_boot_skip_run()
		retro_upload_frame()

		w := f32(rl.GetScreenWidth())
		h := f32(rl.GetScreenHeight())
		rl.BeginDrawing()
		rl.ClearBackground(rl.BLACK)
		retro_draw_frame(w, h, rl.WHITE)
		mods_draw(w, h)
		splash_draw_over_game(w, h)
		retro_draw_osd(w, h)
		rl.EndDrawing()

		retro_sram_autosave()
		if retro.boot_skip {
			next_frame = time.tick_now() // as fast as it goes; no audio while skipping
		} else {
			retro_pace(&next_frame)
		}
		free_all(context.temp_allocator)
	}
}

// ---------------------------------------------------------------------------
// Boot intro skip: Start while the console's BIOS intro plays (PS1 / PS2 logos, Dreamcast
// swirl) runs the core flat out, silent and drawn once per batch, until the game itself starts.
// PS1 knows exactly when: the intro is the BIOS shell, which sits in RAM at 0x30000, and the
// game's program overwrites it when it loads (retro_boot_watch). Otherwise (and as a fallback)
// the intro's longest length in emulated seconds. Start is kept from the game until let go.

BOOT_INTRO_SEC := #partial [Retro_Platform]f64 {
	.PS1 = 16, // fallback only: games whose program doesn't reach 0x30000
	.PS2 = 14,
	.DC  = 6,
}

BOOT_DONE :: 1 << 40 // boot_frames once the game runs (or after a state load): no intro left
BOOT_SKIP_BUDGET :: 25 * time.Millisecond // emulation per drawn frame while skipping
PS1_SHELL_ADDR :: 0x30000 // the BIOS shell (logos) in RAM; DuckStation's fast boot hooks it there
PS1_SHELL_PROBE :: 0x800  // bytes hashed

boot_platform: Retro_Platform // the running game's platform (set by retro_play)

retro_boot_intro_frames :: proc() -> int {
	sec := BOOT_INTRO_SEC[boot_platform]
	if sec <= 0 do return 0
	fps := retro.av.timing.fps > 0 ? retro.av.timing.fps : 60
	return int(sec * fps)
}

// After every frame of the intro window (PS1): once the shell's code is in RAM and has held
// still for a frame, it is remembered; when it changes, the game's program was loaded over it.
retro_boot_watch :: proc() {
	if boot_platform != .PS1 || retro.boot_frames >= retro_boot_intro_frames() do return
	ptr := retro.core.get_memory_data(RETRO_MEMORY_SYSTEM_RAM)
	size := int(retro.core.get_memory_size(RETRO_MEMORY_SYSTEM_RAM))
	if ptr == nil || size < PS1_SHELL_ADDR + PS1_SHELL_PROBE do return
	probe := ([^]u8)(ptr)[PS1_SHELL_ADDR:][:PS1_SHELL_PROBE]
	h := hash.fnv64a(probe)
	zero := true
	for b in probe do if b != 0 { zero = false; break }
	switch {
	case zero:
	case retro.boot_shell_hash == 0:
		if h == retro.boot_shell_prev do retro.boot_shell_hash = h // copied in, holding still
	case h != retro.boot_shell_hash:
		retro.boot_frames = BOOT_DONE // the game's program replaced the shell: the game runs
	}
	retro.boot_shell_prev = h
}

// Before the frame runs: a Start press inside the intro window starts the skip.
retro_boot_skip_check :: proc() {
	start_bit := u16(1) << RETRO_DEVICE_ID_JOYPAD_START
	down := false
	for j in retro.joy do if j & start_bit != 0 do down = true
	pressed := down && !retro.boot_start_down
	retro.boot_start_down = down
	if retro.boot_skip || !pressed do return
	limit := retro_boot_intro_frames()
	if limit == 0 || retro.boot_frames >= limit do return
	retro.boot_skip = true
	retro.hold_capture = true // hide the Start press from the game until it is released
	retro_hide_held()
	retro_osd("Skipping the intro…")
}

// After the frame ran: keep running frames for a while, ending the skip once the intro is done.
retro_boot_skip_run :: proc() {
	start := time.tick_now()
	for retro.boot_frames < retro_boot_intro_frames() {
		if time.tick_since(start) >= BOOT_SKIP_BUDGET do return
		mods_frame()
		retro_run_frame()
	}
	retro.boot_skip = false
	retro.osd_until = 0
}

retro_run_frame :: proc() {
	if retro.frame_time_cb.callback != nil {
		now := time.tick_now()
		usec := retro.frame_time_cb.reference
		// away from normal speed the core is told every frame took its usual time
		if retro.has_run && !retro.boot_skip && emu_get(.Speed) == EMU_SPEED_NORMAL do usec = i64(time.tick_diff(retro.last_run, now) / time.Microsecond)
		retro.last_run = now
		retro.frame_time_cb.callback(usec)
	}
	retro.has_run = true
	retro.boot_frames += 1
	raudio.produced = false
	retro_hw_begin()
	retro.core.run()
	retro_hw_end()
	retro_flush_single_samples()
	retro_rumble_update()
	retro_boot_watch()
}

// Cores that emulate on their own threads in real time (RPCS3, xemu, shadPS4): retro_run only polls input and
// hands over the latest frame and the audio made meanwhile, so they're paced by the clock.
// Waiting on their audio (bursty, on the emulator's clock) stalled retro_run, and input with it.
retro_free_running :: proc() -> bool {
	return boot_platform == .PS3 || boot_platform == .XBOX || boot_platform == .PS4
}

// Eden's console runs in real time, in step with retro_run (and at the speed ENV_GET_THROTTLE_STATE says):
// a call that is early or late costs a picture. The sound card takes its samples some 10 ms at a time, so
// waiting for it made the calls come 8, 17 and 25 ms apart. They go by the clock, nudged by the sound.
// The same goes for shadPS4, whose console shows a picture per call.
retro_clock_paced :: proc() -> bool {
	return boot_platform == .SWITCH || boot_platform == .PS4
}

// The audio ring is the clock (the core made sound this frame and runs on Saber's clock).
retro_audio_paced :: proc() -> bool {
	return raudio.ok && raudio.produced && !retro_free_running() && !retro_clock_paced()
}

// How much later the next frame should come so that the audio ring stays near the latency target: the
// sound card's clock and the PC's differ a little, and a hitch leaves the ring short.
retro_clock_nudge :: proc(next_frame: time.Tick) -> time.Duration {
	if !raudio.ok || !raudio.produced do return 0
	target := emu_audio_target_sec()
	left := f64(retro_audio_buffered()) / raudio.rate - time.duration_seconds(time.tick_diff(time.tick_now(), next_frame))
	if left < target / 2 do return -2 * time.Millisecond
	return time.Duration(clamp((left - target) * 0.02, -0.00025, 0.00025) * f64(time.Second))
}

retro_display_hz :: proc() -> f64 {
	hz := rl.GetMonitorRefreshRate(rl.GetCurrentMonitor())
	return hz >= 24 ? f64(hz) : 60
}

FF_MAX_FRAMES :: 16 // core frames per drawn frame at most

// Fast forward: after the drawn frame's own core frame, runs more until the audio ring is back
// at the latency target (or, without sound, until the clock is caught up), within most of one
// display refresh. vsync then shows only the last one. Without this the speed was capped at the
// display's refresh rate.
retro_fast_forward :: proc(next_frame: ^time.Tick) {
	speed := emu_speed()
	if speed <= 1 || retro.boot_skip || retro_free_running() do return
	fps := retro.av.timing.fps > 0 ? retro.av.timing.fps : 60
	period := time.Duration(f64(time.Second) / (fps * speed))
	budget := time.Duration(0.8 * f64(time.Second) / retro_display_hz())
	target := u64(raudio.rate * emu_audio_target_sec())
	start := time.tick_now()
	for _ in 1 ..< FF_MAX_FRAMES {
		if time.tick_since(start) >= budget do break
		if retro_audio_paced() {
			if retro_audio_buffered() >= target do break
		} else {
			// retro_pace counts this drawn frame's slot; run another only when the one after is due
			if time.tick_diff(time.tick_add(next_frame^, period), time.tick_now()) < 0 do break
			next_frame^ = time.tick_add(next_frame^, period)
		}
		mods_frame()
		retro_run_frame()
	}
}

// F3 in-game: normal speed <-> fast forward (unless F3 is bound to a button).
retro_speed_hotkey :: proc() {
	if !rl.IsKeyPressed(.F3) || retro_free_running() do return
	for row in emu_controls().binds do for b in row do if b.kind == .Key && rl.KeyboardKey(b.code) == .F3 do return
	emu_speed_toggle()
	retro_osd("%s", emu_speed_text(emu_get(.Speed)))
}

retro_pace :: proc(next_frame: ^time.Tick) {
	if retro_audio_paced() {
		// Audio-driven: wait until the device has drained down to the target latency. In fast
		// forward, grains arrive in chunks: allow one refresh more so vsync isn't missed.
		target := u64(raudio.rate * emu_audio_target_sec())
		if emu_speed() > 1 do target += u64(raudio.rate / retro_display_hz())
		start := time.tick_now()
		for retro_audio_buffered() > target && time.tick_since(start) < 100 * time.Millisecond do platforms.sleep_ms(1)
		next_frame^ = time.tick_now()
		return
	}
	fps := retro.av.timing.fps > 0 ? retro.av.timing.fps : 60
	fps *= emu_speed()
	next_frame^ = time.tick_add(next_frame^, time.Duration(f64(time.Second) / fps))
	if retro_clock_paced() do next_frame^ = time.tick_add(next_frame^, retro_clock_nudge(next_frame^))
	ahead := time.tick_diff(time.tick_now(), next_frame^)
	if ahead < -100 * time.Millisecond || ahead > 100 * time.Millisecond {
		next_frame^ = time.tick_now()
		return
	}
	for time.tick_diff(time.tick_now(), next_frame^) > 2 * time.Millisecond do platforms.sleep_ms(1)
}

// ---------------------------------------------------------------------------
// Disc swapping: open the tray, put the next disc in, and the core sees a disc change.

DISC_CHECK_SEC :: 0.5

retro_watch_disc :: proc() {
	now := rl.GetTime()
	if now < retro.disc_check_at do return
	retro.disc_check_at = now + DISC_CHECK_SEC
	serial, present, polled := media_volume(retro.disc_letter)
	if !polled do return
	if present == retro.disc_present && serial == retro.disc_serial do return

	d := retro.disk
	if retro.disc_present {
		if retro.has_disk && d.set_eject_state != nil do d.set_eject_state(true)
		cd_close()
		retro.disc_present = false
		retro_osd("Disc ejected")
	}
	if !present do return
	cue, ok := cd_open(retro.disc_letter, retro.disc_iso)
	if !ok do return
	defer delete(cue)
	retro.disc_present = true
	retro.disc_serial = serial
	if !retro.has_disk || d.add_image_index == nil || d.replace_image_index == nil || d.set_image_index == nil || d.get_num_images == nil {
		retro_osd("This core can't change discs")
		return
	}
	delete(retro.disc_path_c)
	retro.disc_path_c = strings.clone_to_cstring(cue)
	info := Game_Info{path = retro.disc_path_c}
	if d.add_image_index() {
		idx := d.get_num_images() - 1
		if d.replace_image_index(idx, &info) && d.set_image_index(idx) {
			if d.set_eject_state != nil do d.set_eject_state(false)
			retro_osd("Disc inserted")
			return
		}
	}
	retro_osd("Couldn't insert the new disc")
}

// ---------------------------------------------------------------------------
// Video

retro_video_refresh :: proc "c" (data: rawptr, width, height: c.uint, pitch: c.size_t) {
	context = retro.ctx
	if data != nil do retro.shown = true
	if data == RETRO_HW_FRAME_BUFFER_VALID {
		rhw.frame = true
		retro.frame_w, retro.frame_h = i32(width), i32(height)
		return
	}
	if data == nil do return // dupe: keep the previous frame
	w, h := int(width), int(height)
	resize(&retro.frame, w * h * 4)
	retro_convert_frame(([^]u8)(data), int(pitch), ([^]u32)(raw_data(retro.frame)), w, h, retro.pixel_format)
	retro.frame_w, retro.frame_h = i32(w), i32(h)
	retro.frame_dirty = true
}

// Every frame of a software core: its pixels to RGBA8 (u32 = 0xAABBGGRR), a whole pixel per
// store. Sizes come from the frame itself, so no bounds checks in here.
retro_convert_frame :: proc(src: [^]u8, pitch: int, dst: [^]u32, w, h: int, format: Pixel_Format) #no_bounds_check {
	for y in 0 ..< h {
		o := dst[y * w:]
		switch format {
		case .XRGB8888: // 0x--RRGGBB
			px := ([^]u32)(src[y * pitch:])
			for x in 0 ..< w {
				v := px[x]
				o[x] = 0xFF000000 | (v & 0xFF) << 16 | v & 0xFF00 | (v >> 16) & 0xFF
			}
		case .RGB565:
			px := ([^]u16)(src[y * pitch:])
			for x in 0 ..< w {
				v := u32(px[x])
				r, g, b := v >> 11, (v >> 5) & 63, v & 31
				o[x] = 0xFF000000 | (b << 3 | b >> 2) << 16 | (g << 2 | g >> 4) << 8 | (r << 3 | r >> 2)
			}
		case .RGB1555:
			px := ([^]u16)(src[y * pitch:])
			for x in 0 ..< w {
				v := u32(px[x])
				r, g, b := (v >> 10) & 31, (v >> 5) & 31, v & 31
				o[x] = 0xFF000000 | (b << 3 | b >> 2) << 16 | (g << 3 | g >> 2) << 8 | (r << 3 | r >> 2)
			}
		}
	}
}

retro_upload_frame :: proc() {
	if !retro.frame_dirty || retro.frame_w <= 0 || retro.frame_h <= 0 do return
	retro.frame_dirty = false
	if !retro.has_tex || retro.tex.width != retro.frame_w || retro.tex.height != retro.frame_h {
		if retro.has_tex do rl.UnloadTexture(retro.tex)
		img := rl.Image{data = raw_data(retro.frame), width = retro.frame_w, height = retro.frame_h, mipmaps = 1, format = .UNCOMPRESSED_R8G8B8A8}
		retro.tex = rl.LoadTextureFromImage(img)
		retro.has_tex = retro.tex.id != 0
		emu_filter_tex = 0
		emu_apply_filter(retro.tex)
		return
	}
	rl.UpdateTexture(retro.tex, raw_data(retro.frame))
}

emu_filter_tex: u32 // texture the current smoothing mode was applied to
emu_filter_smooth: bool

emu_apply_filter :: proc(tex: rl.Texture2D) {
	smooth := emu_get(.Smooth) != 0
	if emu_filter_tex == tex.id && emu_filter_smooth == smooth do return
	rl.SetTextureFilter(tex, smooth ? .BILINEAR : .POINT)
	emu_filter_tex, emu_filter_smooth = tex.id, smooth
}

// The current frame (software or hardware-rendered) and where it goes on a w x h screen.
retro_frame_layout :: proc(w, h: f32, integer_scale := true) -> (tex: rl.Texture2D, src, dst: rl.Rectangle, ok: bool) {
	tex, src = retro.tex, rl.Rectangle{0, 0, f32(retro.tex.width), f32(retro.tex.height)}
	if hw_tex, hw_src, hw := retro_hw_texture(); hw {
		tex, src = hw_tex, hw_src
	} else if !retro.has_tex {
		return
	}
	aspect := retro.av.geometry.aspect_ratio
	if aspect <= 0 do aspect = f32(retro.frame_w) / f32(retro.frame_h)
	shape := Emu_Aspect(emu_get(.Aspect))
	switch shape {
	case .Four_Three: aspect = 4.0 / 3
	case .Sixteen_Nine: aspect = 16.0 / 9
	case .Stretch: aspect = w / h
	case .Core:
	}
	dh := h
	dw := dh * aspect
	if dw > w {
		dw = w
		dh = dw / aspect
	}
	if integer_scale && emu_get(.Integer) != 0 && shape != .Stretch {
		// largest whole multiple of the source height that still fits
		if sh := abs(src.height); sh > 0 {
			if k := f32(int(min(dh / sh, dw / (sh * aspect)))); k >= 1 {
				dh = sh * k
				dw = dh * aspect
			}
		}
	}
	return tex, src, {(w - dw) / 2, (h - dh) / 2, dw, dh}, true
}

retro_draw_frame :: proc(w, h: f32, tint: rl.Color) {
	tex, src, dst, ok := retro_frame_layout(w, h)
	if !ok do return
	emu_apply_filter(tex)
	rl.DrawTexturePro(tex, src, dst, {}, 0, tint)
	if scan := emu_get(.Scanlines); scan > 0 {
		lines := int(abs(src.height))
		if pitch := dst.height / f32(max(lines, 1)); pitch >= 2 {
			col := rl.Color{0, 0, 0, scan == 1 ? 55 : 120}
			for i in 0 ..< lines do rl.DrawRectangleRec({dst.x, dst.y + f32(i) * pitch + pitch * 0.5, dst.width, pitch * 0.5}, col)
		}
	}
}

retro_osd :: proc(format: string, args: ..any) {
	retro.osd = fmt.bprintf(retro.osd_buf[:], format, ..args)
	retro.osd_until = rl.GetTime() + 3
}

// What the core has to say (SET_MESSAGE), on screen; `keep`: as the reason, should the game not start.
retro_core_message :: proc(msg: cstring, keep := true) {
	if keep {
		delete(retro.core_msg)
		retro.core_msg = strings.clone(string(msg))
	}
	if !retro.osd_mute do retro_osd("%s", msg)
}

retro_draw_osd :: proc(w, h: f32) {
	if v := emu_get(.Speed); v != EMU_SPEED_NORMAL && !retro_free_running() {
		// top left: >> 3x (fast forward) or || 0.5x (slow motion)
		label := emu_speed_short(v)
		tw := measure_t(label, 18)
		r := rl.Rectangle{16, 16, tw + 64, 34}
		rl.DrawRectangleRounded(r, 0.4, 8, {0, 0, 0, 170})
		cy := r.y + r.height * 0.5
		if v > EMU_SPEED_NORMAL {
			draw_triangle_dir(r.x + 18, cy, 14, .Right, COL_ACCENT)
			draw_triangle_dir(r.x + 28, cy, 14, .Right, COL_ACCENT)
		} else {
			rl.DrawRectangleRec({r.x + 13, cy - 7, 3, 14}, COL_ACCENT)
			draw_triangle_dir(r.x + 26, cy, 14, .Right, COL_ACCENT)
		}
		draw_t(label, r.x + 44, r.y + 8, 18, rl.WHITE)
	}
	if emu_get(.Show_FPS) != 0 {
		label := fmt.tprintf("%d FPS", rl.GetFPS())
		tw := measure_t(label, 18)
		rl.DrawRectangleRounded({w - tw - 40, 16, tw + 24, 34}, 0.4, 8, {0, 0, 0, 170})
		draw_t(label, w - tw - 28, 24, 18, rl.WHITE)
	}
	if retro.osd == "" || rl.GetTime() > retro.osd_until do return
	size: f32 = 22
	tw := measure_t(retro.osd, size)
	r := rl.Rectangle{24, h - 24 - size - 20, tw + 28, size + 20}
	rl.DrawRectangleRounded(r, 0.3, 8, {0, 0, 0, 190})
	draw_t(retro.osd, r.x + 14, r.y + 10, size, rl.WHITE)
}

// ---------------------------------------------------------------------------
// In-game overlay (Home / Esc)

// Overlays over the paused game (pause menu, save slots, emulation settings) run their own
// frame loop. Input: false when the window is closing (the game quits). The press that
// opened the overlay still reads as "pressed" on its first frame, so that one is dropped.
retro_overlay_input :: proc(first: bool) -> bool {
	if rl.WindowShouldClose() && !app.in_shell {
		retro.quit = true
		return false
	}
	input_poll()
	if first {
		eat_input()
		guide_pressed(false)
	}
	return true
}

// B / Guide / Esc / F1 backs out of an overlay.
retro_overlay_back :: proc() -> bool {
	return guide_pressed(false) || input.cancel || rl.IsKeyPressed(.ESCAPE) || rl.IsKeyPressed(.F1)
}

// Starts an overlay frame: the frozen game picture, also the glass panels' backdrop.
retro_overlay_begin :: proc() -> (w, h: f32) {
	w, h = f32(rl.GetScreenWidth()), f32(rl.GetScreenHeight())
	if glass_capture_begin(w, h) {
		rl.ClearBackground(rl.BLACK)
		retro_draw_frame(w, h, rl.WHITE)
		glass_capture_end(.Wall)
	}
	rl.BeginDrawing()
	rl.ClearBackground(rl.BLACK)
	retro_draw_frame(w, h, rl.WHITE)
	return
}

retro_overlay_end :: proc() {
	rl.EndDrawing()
	free_all(context.temp_allocator)
}

Pause_Item :: enum {
	Resume,
	Quick_Save,
	Quick_Load,
	Save_State,
	Load_State,
	Suspend,
	Touch, // PS Vita
	Emu_Settings,
	Quit,
}

PAUSE_ITEM_ICONS := [Pause_Item]Menu_Icon {
	.Resume       = .Play,
	.Quick_Save   = .Save,
	.Quick_Load   = .Load,
	.Save_State   = .Save,
	.Load_State   = .Load,
	.Suspend      = .Pause,
	.Touch        = .Pointer,
	.Emu_Settings = .Settings,
	.Quit         = .Power,
}

PAUSE_ITEM_LABELS := [Pause_Item]string {
	.Resume       = "Resume",
	.Quick_Save   = "Quick Save",
	.Quick_Load   = "Quick Load",
	.Save_State   = "Save State",
	.Load_State   = "Load State",
	.Suspend      = "Suspend",
	.Touch        = "Touch Screen: Off",
	.Emu_Settings = "Emulation Settings",
	.Quit         = "Quit Game",
}

// What the pause menu offers in each Save_Mode.
PAUSE_ITEMS_NONE := [?]Pause_Item{.Resume, .Emu_Settings, .Quit}
PAUSE_ITEMS_SUSPEND := [?]Pause_Item{.Resume, .Suspend, .Emu_Settings, .Quit}
PAUSE_ITEMS_QUICK := [?]Pause_Item{.Resume, .Quick_Save, .Quick_Load, .Suspend, .Emu_Settings, .Quit}
PAUSE_ITEMS_FREE := [?]Pause_Item{.Resume, .Save_State, .Load_State, .Suspend, .Emu_Settings, .Quit}
PAUSE_ITEMS_TOUCH := [?]Pause_Item{.Resume, .Touch, .Emu_Settings, .Quit} // PS Vita, Switch: no save states

retro_pause_items :: proc() -> []Pause_Item {
	if retro_touch_platform(boot_platform) do return PAUSE_ITEMS_TOUCH[:]
	switch retro.save_mode {
	case .None:    return PAUSE_ITEMS_NONE[:]
	case .Suspend: return PAUSE_ITEMS_SUSPEND[:]
	case .Quick:   return PAUSE_ITEMS_QUICK[:]
	case .Free:    return PAUSE_ITEMS_FREE[:]
	}
	return PAUSE_ITEMS_NONE[:]
}

retro_pause_pressed :: proc() -> bool {
	if guide_pressed(false) do return true
	if rl.IsKeyPressed(.ESCAPE) || rl.IsKeyPressed(.F1) do return true
	for p in 0 ..< i32(MAX_PADS) {
		if !rl.IsGamepadAvailable(p) do continue
		// Back + Start for pads without a usable guide button
		if rl.IsGamepadButtonDown(p, .MIDDLE_LEFT) && rl.IsGamepadButtonDown(p, .MIDDLE_RIGHT) &&
		   (rl.IsGamepadButtonPressed(p, .MIDDLE_LEFT) || rl.IsGamepadButtonPressed(p, .MIDDLE_RIGHT)) {
			return true
		}
	}
	return false
}

retro_pause_menu :: proc(g: ^Game) {
	// Overlay owns the pad: drop the last in-game snapshot so a core that
	// samples input while we are paused cannot see the A/B that closes us.
	retro.joy, retro.analog, retro.trigger = {}, {}, {}
	retro_rumble_stop()
	sfx_click()
	app.pause_sel = 0
	app.pause_t = 0
	// the virtual cursor rests while the overlay is up: the pad drives the overlay as usual
	cursor := vcursor.on
	if cursor do vcursor_suspend(true)
	defer if cursor do vcursor_suspend(false)
	sub := g.tags
	speeds := !retro_free_running() // RPCS3 and xemu run on their own clock
	items := retro_pause_items()
	labels := make([]string, len(items))
	defer delete(labels)
	icons := make([]Menu_Icon, len(items))
	defer delete(icons)
	emu_item := 0
	for it, i in items {
		labels[i] = PAUSE_ITEM_LABELS[it]
		icons[i] = PAUSE_ITEM_ICONS[it]
		if it == .Emu_Settings do emu_item = i
		if it == .Touch && cursor do labels[i] = "Touch Screen: On"
	}
	// Quicksave mode shows the quicksave's screenshot beside the menu
	thumb: rl.Texture2D
	has_thumb := false
	if retro.save_mode == .Quick do thumb, has_thumb = load_texture_smooth(retro_slot_path(0, "png"), THUMB_W)
	defer if has_thumb do rl.UnloadTexture(thumb)
	first := true
	clicked_row := -1 // a click while drawing: acted on next frame (input_poll clears input)
	for {
		if !retro_overlay_input(first) do return
		if clicked_row >= 0 {
			app.pause_sel = clicked_row
			input.confirm = true
			clicked_row = -1
		}
		nav_list(&app.pause_sel, len(items))
		if !first && retro_overlay_back() {
			sfx_back()
			return
		}
		if !first && input.extra {
			app.pause_sel = emu_item // Y: straight to Emulation Settings
			input.confirm = true
		}
		// LB / RB: slower / faster (slow motion, normal, fast forward), the strip under the menu
		if !first && speeds && (input.menu_l || input.menu_r) {
			idx := emu_speed_index(emu.vals[.Speed])
			if next := clamp(idx + (input.menu_r ? 1 : -1), 0, len(EMU_SPEEDS) - 1); next != idx {
				emu_speed_set(EMU_SPEEDS[next])
				sfx_click()
			}
		}
		if input.confirm {
			switch items[app.pause_sel] {
			case .Resume: return
			case .Quick_Save:
				if retro_save_slot(0) {
					sub = "Quick saved"
					if has_thumb do rl.UnloadTexture(thumb)
					thumb, has_thumb = load_texture_smooth(retro_slot_path(0, "png"), THUMB_W)
					sfx_click()
				} else {
					sub = retro_state_refused("Couldn't save state")
					sfx_back()
				}
			case .Quick_Load:
				if retro_load_state_file(retro_slot_path(0)) {
					sfx_click()
					retro_osd("State loaded")
					return
				}
				sub = "No quicksave yet"
				sfx_back()
			case .Save_State, .Load_State:
				if retro_slots_menu(g, items[app.pause_sel] == .Save_State) {
					retro_osd("State loaded")
					return
				}
				if retro.quit do return
				app.pause_t = 1
				first = true
			case .Suspend:
				// the quit path writes the memory card; the state comes back on the next start
				if retro_save_state_file(retro_suspend_path()) {
					sfx_back()
					retro.quit = true
					return
				}
				sub = retro_state_refused("Couldn't suspend this game")
				sfx_back()
			case .Touch: // back to the game either way: on = to touch, off = to play with the pad
				sfx_click()
				if cursor {
					cursor = false
					vcursor_suspend(false)
					vcursor_set(false) // closes its keyboard
					retro_osd("Touch screen off")
				} else {
					vcursor_set(true)
					// starts on the picture: A clicks whatever is under the pointer
					_, _, dst, ok := retro_frame_layout(f32(rl.GetScreenWidth()), f32(rl.GetScreenHeight()))
					if ok && !rl.CheckCollisionPointRec(rl.GetMousePosition(), dst) {
						rl.SetMousePosition(i32(dst.x + dst.width / 2), i32(dst.y + dst.height / 2))
					}
					if boot_platform == .VITA do retro_osd("Left stick points, A touches the screen, B the back. Home: turn it off")
					else if boot_platform == .PS4 do retro_osd("Left stick points, A touches the touchpad, B presses it. Home: turn it off")
					else do retro_osd("Left stick points, A touches the screen. Home: turn it off")
				}
				return
			case .Emu_Settings:
				emu_menu_run_in_game()
				if retro.quit do return
				app.pause_t = 1
				first = true
			case .Quit:
				sfx_back()
				retro.quit = true
				return
			}
		}

		app.pause_t = smooth_to(app.pause_t, 1, 12)
		w, h := retro_overlay_begin()
		dim_screen(w, h, 150 * app.pause_t)
		if clicked := draw_modal_menu(g.title, sub, labels, app.pause_sel, app.pause_t, w, h, true, icons = icons); clicked >= 0 {
			app.pause_sel = clicked
			clicked_row = clicked
		}
		if has_thumb && app.pause_t > 0.5 {
			// right of draw_modal_menu's panel (460 wide)
			tw: f32 = 320
			r := rl.Rectangle{w * 0.5 + 230 + 28, h * 0.5 - (tw * 0.75 + 56) * 0.5, tw + 24, tw * 0.75 + 56}
			draw_panel(r, false, with_alpha(COL_PANEL_SOLID, u8(244 * app.pause_t)))
			draw_t("Quicksave", r.x + 12, r.y + 12, 16, COL_MUTED)
			draw_texture_contain(thumb, {r.x + 12, r.y + 44, tw, tw * 0.75})
		}
		if speeds && app.pause_t > 0.5 {
			// under draw_modal_menu's panel, or over it when that doesn't fit
			ph := 104 + f32(len(labels)) * 64 + 14
			sh: f32 = 92
			sy := h * 0.5 + ph * 0.5 + 18
			if sy + sh > h - FOOTER_H do sy = max(8, h * 0.5 - ph * 0.5 - 18 - sh)
			if pick := retro_draw_speed_strip(w, sy, sh, app.pause_t); pick >= 0 {
				emu_speed_set(EMU_SPEEDS[pick])
				sfx_click()
			}
		}
		if speeds {
			draw_hints(w, h, []Hint{{"A", "Select"}, {"Y", "Settings"}, {"LB / RB", "Speed"}, {"B", "Resume"}})
		} else {
			draw_hints(w, h, []Hint{{"A", "Select"}, {"Y", "Settings"}, {"B", "Resume"}})
		}
		retro_overlay_end()
		first = false
	}
}

// The pause menu's speed strip: every EMU_SPEEDS step, the current one lit. Returns the step
// clicked this frame, else -1.
retro_draw_speed_strip :: proc(w, y, height, t: f32) -> int {
	n := len(EMU_SPEEDS)
	sw := min(w - PAD * 2, 820)
	r := rl.Rectangle{(w - sw) * 0.5, y, sw, height}
	draw_panel(r, false, with_alpha(COL_PANEL_SOLID, u8(244 * t)))
	cur := emu_speed_index(emu.vals[.Speed])
	v := EMU_SPEEDS[cur]
	draw_t("SPEED", r.x + 22, r.y + 14, 13, COL_ACCENT)
	label := emu_speed_text(v)
	if v != EMU_SPEED_NORMAL && !emu_speed_sound() do label = fmt.tprintf("%s  ·  muted", label)
	draw_t_right(label, r.x + r.width - 22, r.y + 12, 16, v == EMU_SPEED_NORMAL ? COL_MUTED : COL_TEXT)

	gx := r.x + 22
	gw := draw_glyph("LB", gx, r.y + 62)
	rx := r.x + r.width - 22 - (measure_t("RB", 12) + 16)
	draw_glyph("RB", rx, r.y + 62)
	x0 := gx + gw + 12
	span := rx - 12 - x0
	gap: f32 = 6
	pw := (span - gap * f32(n - 1)) / f32(n)
	hit := -1
	for speed, i in EMU_SPEEDS {
		p := rl.Rectangle{x0 + f32(i) * (pw + gap), r.y + 48, pw, 28}
		hovered := mouse_over(p, true)
		switch {
		case i == cur:
			draw_glass(p, 14, mix_color(COL_PANEL_HI, COL_ACCENT, 0.6), 0.6, COL_ACCENT, 0.6, refract = 4)
		case hovered:
			rl.DrawRectangleRounded(p, 1, 8, with_alpha(COL_TINT, 34))
		case:
			rl.DrawRectangleRounded(p, 1, 8, with_alpha(COL_TINT, speed == EMU_SPEED_NORMAL ? 26 : 12))
		}
		if speed == EMU_SPEED_NORMAL && i != cur do rl.DrawRectangleRoundedLinesEx(p, 1, 8, 1, with_alpha(COL_TINT, 60))
		draw_t_center(emu_speed_short(speed), p.x + p.width * 0.5, p.y + 7, 13, i == cur || hovered ? COL_TEXT : COL_MUTED)
		if hovered {
			hover_enter(fmt.tprintf("speed-%d", i))
			if rl.IsMouseButtonPressed(.LEFT) && i != cur do hit = i
		}
	}
	return hit
}

// ---------------------------------------------------------------------------
// Free Save: SAVE_SLOTS state slots with screenshots

Retro_Slot :: struct {
	used:    bool,
	saved:   time.Time,
	tex:     rl.Texture2D,
	has_tex: bool,
}

retro_slot_refresh :: proc(s: ^Retro_Slot, slot: int) {
	if s.has_tex do rl.UnloadTexture(s.tex)
	s^ = {}
	s.saved, s.used = file_mtime(retro_slot_path(slot))
	if s.used do s.tex, s.has_tex = load_texture_smooth(retro_slot_path(slot, "png"), THUMB_W)
}

SLOT_COLS :: 5
SLOT_ROWS :: (SAVE_SLOTS + SLOT_COLS - 1) / SLOT_COLS

Slot_Grid :: struct {
	x, y, cw, ch, gap, label_h: f32,
}

// Cards as big as fit between the title and the hint bar.
slot_grid :: proc(w, h: f32) -> (g: Slot_Grid) {
	g.gap, g.label_h, g.y = 16, 40, 120
	avail_h := h - FOOTER_H - 24 - g.y
	g.cw = (min(w - PAD * 2, 1500) - g.gap * (SLOT_COLS - 1)) / SLOT_COLS
	if max_cw := ((avail_h - g.gap * (SLOT_ROWS - 1)) / SLOT_ROWS - g.label_h - 16) / 0.75 + 16; g.cw > max_cw do g.cw = max_cw
	g.ch = (g.cw - 16) * 0.75 + 16 + g.label_h
	g.x = (w - (g.cw * SLOT_COLS + g.gap * (SLOT_COLS - 1))) * 0.5
	return
}

slot_card :: proc(g: Slot_Grid, i: int) -> rl.Rectangle {
	return {g.x + f32(i % SLOT_COLS) * (g.cw + g.gap), g.y + f32(i / SLOT_COLS) * (g.ch + g.gap), g.cw, g.ch}
}

SLOT_SAVE_COL :: rl.Color{230, 70, 70, 255}
SLOT_LOAD_COL :: rl.Color{70, 140, 240, 255}

// Grid of slots over the paused game, in save (red) or load (blue) mode. Save: A saves
// (a filled slot needs a second press). Load: A loads a filled slot. B goes back.
// Returns true when a state was loaded.
retro_slots_menu :: proc(game: ^Game, save: bool) -> bool {
	slots: [SAVE_SLOTS]Retro_Slot // slots[i] is slot i + 1
	for &s, i in slots do retro_slot_refresh(&s, i + 1)
	defer for s in slots do if s.has_tex do rl.UnloadTexture(s.tex)

	col := save ? SLOT_SAVE_COL : SLOT_LOAD_COL
	sel, overwrite := 0, -1
	msg_buf: [128]u8
	msg := save ? "Pick a slot to save into" : "Pick a save to load"
	t: f32
	for first := true; ; first = false {
		if !retro_overlay_input(first) do return false
		grid := slot_grid(f32(rl.GetScreenWidth()), f32(rl.GetScreenHeight()))

		moved := false
		if input.left && sel % SLOT_COLS > 0 { sel -= 1; moved = true }
		if input.right && sel % SLOT_COLS < SLOT_COLS - 1 && sel + 1 < SAVE_SLOTS { sel += 1; moved = true }
		if input.up && sel >= SLOT_COLS { sel -= SLOT_COLS; moved = true }
		if input.down && sel + SLOT_COLS < SAVE_SLOTS { sel += SLOT_COLS; moved = true }
		pick := input.confirm
		for i in 0 ..< SAVE_SLOTS {
			if !mouse_over(slot_card(grid, i), true) do continue
			if sel != i do moved = true
			if list_row_mouse("slot", i, slot_card(grid, i), &sel) do pick = true
		}
		if moved {
			sfx_click()
			overwrite = -1
		}
		if !first && retro_overlay_back() {
			sfx_back()
			return false
		}
		slot := sel + 1
		if first || !pick {
			// opening press / nothing picked
		} else if !save {
			if !slots[sel].used {
				msg = fmt.bprintf(msg_buf[:], "Slot %d is empty", slot)
				sfx_back()
			} else if retro_load_state_file(retro_slot_path(slot)) {
				sfx_click()
				return true
			} else {
				msg = fmt.bprintf(msg_buf[:], "Couldn't load slot %d", slot)
				sfx_back()
			}
		} else if slots[sel].used && overwrite != sel {
			overwrite = sel
			msg = fmt.bprintf(msg_buf[:], "Slot %d already has a save: press A again to overwrite it", slot)
			sfx_click()
		} else if retro_save_slot(slot) {
			overwrite = -1
			retro_slot_refresh(&slots[sel], slot)
			msg = fmt.bprintf(msg_buf[:], "Saved to slot %d", slot)
			sfx_click()
		} else {
			msg = retro_state_refused("Couldn't save state")
			sfx_back()
		}

		t = smooth_to(t, 1, 12)
		w, h := retro_overlay_begin()
		dim_screen(w, h, 190 * t)
		rl.DrawRectangleRec({0, 0, w, 6}, col)
		draw_t_fit(fmt.tprintf("%s - %s", save ? "Save State" : "Load State", game.title), grid.x, 40, w - grid.x * 2, 28, col, true)
		draw_t(msg, grid.x, 80, 16, overwrite >= 0 ? COL_WARN : COL_MUTED)
		for i in 0 ..< SAVE_SLOTS {
			r := slot_card(grid, i)
			s := slots[i]
			draw_panel(r, i == sel)
			shot := rl.Rectangle{r.x + 8, r.y + 8, r.width - 16, (r.width - 16) * 0.75}
			rl.DrawRectangleRec(shot, {0, 0, 0, 120})
			if s.has_tex {
				draw_texture_contain(s.tex, shot)
			} else {
				draw_t_center(s.used ? "No picture" : "Empty", shot.x + shot.width * 0.5, shot.y + shot.height * 0.5 - 9, 18, COL_MUTED)
			}
			ly := shot.y + shot.height + (grid.label_h - 16) * 0.5
			draw_t(fmt.tprintf("Slot %d", i + 1), r.x + 12, ly, 16, i == sel ? col : COL_MUTED)
			if s.used {
				y, mo, d := time.date(s.saved)
				hh, mm, _ := time.clock_from_time(s.saved)
				draw_t_right(fmt.tprintf("%04d-%02d-%02d %02d:%02d", y, int(mo), d, hh, mm), r.x + r.width - 12, ly + 2, 13, COL_MUTED)
			}
			if i == sel {
				draw_focus_ring(r)
				rl.DrawRectangleRoundedLinesEx(r, 0.08, 8, 3, col)
			}
		}
		draw_hints(w, h, []Hint{{"A", save ? (slots[sel].used ? "Overwrite" : "Save") : "Load"}, {"B", "Back"}})
		retro_overlay_end()
	}
}

// ---------------------------------------------------------------------------
// Input

Retro_Pad_Bind :: struct {
	button: rl.GamepadButton,
	id:     u8,
}

// Positional, like RetroArch: the bottom face button is libretro B (PlayStation Cross).
RETRO_PAD_BINDS := [?]Retro_Pad_Bind {
	{.LEFT_FACE_UP, RETRO_DEVICE_ID_JOYPAD_UP},
	{.LEFT_FACE_DOWN, RETRO_DEVICE_ID_JOYPAD_DOWN},
	{.LEFT_FACE_LEFT, RETRO_DEVICE_ID_JOYPAD_LEFT},
	{.LEFT_FACE_RIGHT, RETRO_DEVICE_ID_JOYPAD_RIGHT},
	{.RIGHT_FACE_DOWN, RETRO_DEVICE_ID_JOYPAD_B},
	{.RIGHT_FACE_RIGHT, RETRO_DEVICE_ID_JOYPAD_A},
	{.RIGHT_FACE_LEFT, RETRO_DEVICE_ID_JOYPAD_Y},
	{.RIGHT_FACE_UP, RETRO_DEVICE_ID_JOYPAD_X},
	{.LEFT_TRIGGER_1, RETRO_DEVICE_ID_JOYPAD_L},
	{.RIGHT_TRIGGER_1, RETRO_DEVICE_ID_JOYPAD_R},
	{.LEFT_THUMB, RETRO_DEVICE_ID_JOYPAD_L3},
	{.RIGHT_THUMB, RETRO_DEVICE_ID_JOYPAD_R3},
	{.MIDDLE_LEFT, RETRO_DEVICE_ID_JOYPAD_SELECT},
	{.MIDDLE_RIGHT, RETRO_DEVICE_ID_JOYPAD_START},
}

Retro_Key_Bind :: struct {
	key: rl.KeyboardKey,
	id:  u8,
}

RETRO_KEY_BINDS := [?]Retro_Key_Bind {
	{.UP, RETRO_DEVICE_ID_JOYPAD_UP},
	{.DOWN, RETRO_DEVICE_ID_JOYPAD_DOWN},
	{.LEFT, RETRO_DEVICE_ID_JOYPAD_LEFT},
	{.RIGHT, RETRO_DEVICE_ID_JOYPAD_RIGHT},
	{.X, RETRO_DEVICE_ID_JOYPAD_A},
	{.Z, RETRO_DEVICE_ID_JOYPAD_B},
	{.S, RETRO_DEVICE_ID_JOYPAD_X},
	{.A, RETRO_DEVICE_ID_JOYPAD_Y},
	{.Q, RETRO_DEVICE_ID_JOYPAD_L},
	{.W, RETRO_DEVICE_ID_JOYPAD_R},
	{.E, RETRO_DEVICE_ID_JOYPAD_L2},
	{.R, RETRO_DEVICE_ID_JOYPAD_R2},
	{.C, RETRO_DEVICE_ID_JOYPAD_L3},
	{.V, RETRO_DEVICE_ID_JOYPAD_R3},
	{.ENTER, RETRO_DEVICE_ID_JOYPAD_START},
	{.RIGHT_SHIFT, RETRO_DEVICE_ID_JOYPAD_SELECT},
	{.BACKSPACE, RETRO_DEVICE_ID_JOYPAD_SELECT},
}

stick_axis :: proc(v: f32) -> i16 {
	if abs(v) < f32(emu_controls().deadzone) / 100 do return 0
	return i16(clamp(v, -1, 1) * 32767)
}

trigger_axis :: proc(v: f32) -> i16 {
	return i16(clamp((v + 1) / 2, 0, 1) * 32767) // raylib reports triggers as -1 (released) .. 1
}

retro_update_input :: proc() {
	retro.joy, retro.analog, retro.trigger = {}, {}, {}

	// Connected pads fill ports in order, whatever index raylib gave them. With the virtual cursor
	// on (vcursor.odin) the pad is the mouse: the game gets no pad input.
	vcursor_update()
	port, xpads := 0, 0
	retro.rumble_pad = -1
	for p in 0 ..< i32(MAX_PADS) {
		if vcursor.on || !rl.IsGamepadAvailable(p) do continue
		if pad_is_xinput(p) {
			retro.rumble_pad[port] = xpads
			xpads += 1
		}
		lt := trigger_axis(rl.GetGamepadAxisMovement(p, .LEFT_TRIGGER))
		rt := trigger_axis(rl.GetGamepadAxisMovement(p, .RIGHT_TRIGGER))
		combo_guard_step(p)
		retro.joy[port] = emu_pad_bits(emu_controls(), p)
		combo_override = {}
		retro.trigger[port] = {lt, rt}
		retro.analog[port] = {
			{stick_axis(rl.GetGamepadAxisMovement(p, .LEFT_X)), stick_axis(rl.GetGamepadAxisMovement(p, .LEFT_Y))},
			{stick_axis(rl.GetGamepadAxisMovement(p, .RIGHT_X)), stick_axis(rl.GetGamepadAxisMovement(p, .RIGHT_Y))},
		}
		port += 1
		if port >= 4 do break
	}
	retro.joy[0] |= emu_key_bits(emu_controls())
	retro_hide_held()
}

// Menu A/B/Start are edge-triggered but the game reads level, so the press that closed the
// overlay (or anything else still down) used to land in-game. Snapshot exactly what the game
// would see on the first frame back, and keep each input hidden until it is let go.
TRIGGER_RELEASED :: 0x1000 // analog triggers rarely settle at exactly 0

retro_hide_held :: proc() {
	if retro.hold_capture {
		retro.hold_capture = false
		retro.hold_joy = retro.joy
		for port in 0 ..< 4 {
			for s in 0 ..< 2 {
				retro.hold_analog[port][s] = retro.analog[port][s] != {}
				retro.hold_trigger[port][s] = retro.trigger[port][s] >= TRIGGER_RELEASED
			}
		}
	}
	for port in 0 ..< 4 {
		retro.hold_joy[port] &= retro.joy[port]
		retro.joy[port] &~= retro.hold_joy[port]
		for s in 0 ..< 2 {
			if retro.hold_analog[port][s] {
				if retro.analog[port][s] == {} {
					retro.hold_analog[port][s] = false
				} else {
					retro.analog[port][s] = {}
				}
			}
			if retro.hold_trigger[port][s] {
				if retro.trigger[port][s] < TRIGGER_RELEASED {
					retro.hold_trigger[port][s] = false
				} else {
					retro.trigger[port][s] = 0
				}
			}
		}
	}
}

// ---------------------------------------------------------------------------
// Back + Start opens the overlay on pads without a usable guide button. Whichever half went
// down first used to reach the game before the combo completed, so a lone Back or Start is
// held back for COMBO_WAIT; a tap shorter than that is delivered afterwards as a short pulse.

COMBO_WAIT :: 0.12
COMBO_PULSE_FRAMES :: 4
COMBO_BUTTONS := [2]rl.GamepadButton{.MIDDLE_LEFT, .MIDDLE_RIGHT}

Combo_Guard :: struct {
	down_at: [2]f64,
	pulse:   [2]int,
	eaten:   bool, // both went down together: neither reaches the game until both are up
}

combo_guard: [MAX_PADS]Combo_Guard
combo_override: [2]i8 // for the pad being read: -1 forced up, 1 forced down (emu_pad_bits)

combo_guard_reset :: proc() {
	for p in 0 ..< i32(MAX_PADS) {
		g := &combo_guard[p]
		g^ = {}
		if rl.IsGamepadAvailable(p) do g.eaten = rl.IsGamepadButtonDown(p, .MIDDLE_LEFT) || rl.IsGamepadButtonDown(p, .MIDDLE_RIGHT)
	}
}

combo_guard_step :: proc(p: i32) {
	g := &combo_guard[p]
	now := rl.GetTime()
	down: [2]bool
	for b, i in COMBO_BUTTONS do down[i] = rl.IsGamepadButtonDown(p, b)
	if down[0] && down[1] do g.eaten = true
	if g.eaten {
		if !down[0] && !down[1] do g.eaten = false
		g.down_at, g.pulse = {}, {}
		combo_override = {-1, -1}
		return
	}
	combo_override = {}
	for i in 0 ..< 2 {
		if down[i] {
			if g.down_at[i] == 0 do g.down_at[i] = now
			if now - g.down_at[i] < COMBO_WAIT do combo_override[i] = -1
		} else if g.down_at[i] != 0 {
			if now - g.down_at[i] < COMBO_WAIT do g.pulse[i] = COMBO_PULSE_FRAMES
			g.down_at[i] = 0
		}
		if g.pulse[i] > 0 {
			g.pulse[i] -= 1
			combo_override[i] = 1
		}
	}
}

// ---------------------------------------------------------------------------
// Rumble. Only the Xbox, Xbox 360 and PS3 cores get it so far (ENV_GET_RUMBLE_INTERFACE): raylib can't drive the motors on
// the desktop, so it goes to XInput. The core speaks up only when a motor changes, so what it wants
// is kept: the pause menu stops the motors and the next frame of the game sets them again.

// GLFW names XInput pads itself: "Xbox Controller", "Wireless Xbox Controller", "XInput ...". It
// finds them in XInput's own order, so the n-th one here is the n-th connected one there.
pad_is_xinput :: proc(p: i32) -> bool {
	name := string(rl.GetGamepadName(p))
	return strings.contains(name, "Xbox Controller") || strings.contains(name, "XInput")
}

retro_set_rumble_state :: proc "c" (port: c.uint, effect: c.int, strength: u16) -> bool {
	if port >= 4 || effect < 0 || effect > 1 do return false
	retro.rumble[port][effect] = strength
	return true
}

retro_rumble_update :: proc() {
	for port in 0 ..< 4 {
		if retro.rumble[port] == retro.rumble_sent[port] || retro.rumble_pad[port] < 0 do continue
		platforms.pad_rumble(retro.rumble_pad[port], retro.rumble[port][0], retro.rumble[port][1])
		retro.rumble_sent[port] = retro.rumble[port]
	}
}

retro_rumble_stop :: proc() {
	for port in 0 ..< 4 {
		if retro.rumble_sent[port] == {} do continue
		if retro.rumble_pad[port] >= 0 do platforms.pad_rumble(retro.rumble_pad[port], 0, 0)
		retro.rumble_sent[port] = {}
	}
}

// ---------------------------------------------------------------------------
// Touch screens (PS Vita, Switch) and the PS4 pad's touchpad: the mouse over the picture is a finger, left
// button = the screen or touchpad, right button = the Vita's rear touchpad, or the PS4's pressed down (the core
// reads that one as port 2's pointer). From a pad: Touch Screen in
// the pause menu turns the virtual cursor on (vcursor.odin), whose A and B are those buttons.

Retro_Touch :: struct {
	down: bool,
	x, y: i16, // libretro pointer coordinates: -0x7fff..0x7fff over the picture
}

retro_touch_platform :: proc(p: Retro_Platform) -> bool {
	return p == .VITA || p == .SWITCH || p == .PS4
}

retro_update_touch :: proc() {
	if !retro_touch_platform(boot_platform) do return
	_, _, dst, ok := retro_frame_layout(f32(rl.GetScreenWidth()), f32(rl.GetScreenHeight()))
	if !ok || dst.width <= 0 || dst.height <= 0 {
		retro.touch = {}
		return
	}
	m := rl.GetMousePosition()
	inside := rl.CheckCollisionPointRec(m, dst)
	axis :: proc(v: f32) -> i16 {return i16((clamp(v, 0, 1) * 2 - 1) * 0x7fff)}
	for button, i in ([2]rl.MouseButton{.LEFT, .RIGHT}) {
		t := &retro.touch[i]
		// starts on the picture; a drag may leave it, held at the edge
		t.down = rl.IsMouseButtonDown(button) && (inside || t.down)
		if t.down do t.x, t.y = axis((m.x - dst.x) / dst.width), axis((m.y - dst.y) / dst.height)
	}
}

retro_input_poll :: proc "c" () {}

retro_input_state :: proc "c" (port, device, index, id: c.uint) -> i16 {
	if port >= 4 do return 0
	switch device & RETRO_DEVICE_MASK {
	case RETRO_DEVICE_JOYPAD:
		bits := retro.joy[port]
		if id == RETRO_DEVICE_ID_JOYPAD_MASK do return i16(bits)
		if id < 16 do return i16((bits >> id) & 1)
	case RETRO_DEVICE_ANALOG:
		if index == RETRO_DEVICE_INDEX_ANALOG_BUTTON {
			if id == RETRO_DEVICE_ID_JOYPAD_L2 do return retro.trigger[port][0]
			if id == RETRO_DEVICE_ID_JOYPAD_R2 do return retro.trigger[port][1]
			if id < 16 && ((retro.joy[port] >> id) & 1) != 0 do return 0x7fff
			return 0
		}
		if index <= 1 && id <= 1 do return retro.analog[port][index][id]
	case RETRO_DEVICE_POINTER: // consoles with a touch screen (retro_update_touch)
		if port > 1 || index != 0 || !retro.touch[port].down do return 0
		switch id {
		case RETRO_DEVICE_ID_POINTER_X:       return retro.touch[port].x
		case RETRO_DEVICE_ID_POINTER_Y:       return retro.touch[port].y
		case RETRO_DEVICE_ID_POINTER_PRESSED: return 1
		case RETRO_DEVICE_ID_POINTER_COUNT:   return 1
		}
	}
	return 0
}

// Some cores ignore input until a device is plugged in, like RetroArch does at start.
retro_apply_controller :: proc() {
	ports := retro.controller_ports > 0 ? min(retro.controller_ports, 4) : 2
	dev := retro.controller_dev != 0 ? retro.controller_dev : RETRO_DEVICE_JOYPAD
	for port in 0 ..< ports do retro.core.set_controller_port_device(c.uint(port), c.uint(dev))
}

// ---------------------------------------------------------------------------
// Audio callbacks

retro_audio_sample :: proc "c" (left, right: i16) {
	context = retro.ctx
	append(&retro.single_samples, left, right)
}

retro_audio_sample_batch :: proc "c" (data: [^]i16, frames: c.size_t) -> c.size_t {
	context = retro.ctx
	retro_flush_single_samples()
	retro_audio_push(data, int(frames))
	return frames
}

retro_flush_single_samples :: proc() {
	if len(retro.single_samples) == 0 do return
	retro_audio_push(raw_data(retro.single_samples), len(retro.single_samples) / 2)
	clear(&retro.single_samples)
}

// ---------------------------------------------------------------------------
// Saves

SAVE_SLOTS :: 20 // Free Save mode
THUMB_W :: 256
THUMB_H :: 192

// Slot 0 is the quicksave (<key>.state, the file older Saber builds wrote); 1..SAVE_SLOTS are
// the Free Save slots (<key>.slotNN.state). Each has a <same name>.png screenshot.
retro_slot_path :: proc(slot: int, ext := "state") -> string {
	if slot == 0 do return fmt.tprintf("%s.%s", retro.state_base, ext)
	return fmt.tprintf("%s.slot%02d.%s", retro.state_base, slot, ext)
}

retro_suspend_path :: proc() -> string {
	return fmt.tprintf("%s.suspend.state", retro.state_base)
}

STATE_WAIT :: 4 * time.Second
PS3_STATE_HEADER :: 32 // "RPCS3LR1", the length of what follows, the title id

// The core's serialize (save) / unserialize. xemu refuses both within a second of the game's last hard
// disk write (the disk isn't part of the state) and nothing else tells: the game then runs on, with
// no input, until the core takes it. Its clock stands still between frames, so waiting alone won't do.
retro_state_try :: proc(buf: []byte, save: bool) -> bool {
	attempt :: proc(buf: []byte, save: bool) -> bool {
		retro_hw_begin()
		defer retro_hw_end()
		if save do return retro.core.serialize(raw_data(buf), c.size_t(len(buf)))
		return retro.core.unserialize(raw_data(buf), c.size_t(len(buf)))
	}
	if attempt(buf, save) do return true
	if boot_platform != .XBOX do return false
	retro.joy, retro.analog, retro.trigger = {}, {}, {}
	retro.osd_mute = true // "State not saved": it is about to be
	defer retro.osd_mute = false
	start := time.tick_now()
	next := start
	for n := 1; time.tick_since(start) < STATE_WAIT; n += 1 {
		retro_run_frame()
		retro_pace(&next)
		if n % 6 == 0 && attempt(buf, save) {
			retro_run_frame() // the refusals' message comes with the next frame: while still muted
			retro_rumble_stop()
			return true
		}
	}
	retro_rumble_stop()
	return false
}

// What the menus say when a state wasn't saved: after STATE_WAIT the only thing in an Xbox game's way
// is that it is still writing to its hard disk. RPCS3 has several reasons, and its core names the one
// (a copy: the menus show it for many frames).
retro_state_refused :: proc(other: string) -> string {
	#partial switch boot_platform {
	case .XBOX: return "The game is busy saving: try again in a moment"
	case .PS3:  if retro.core_msg != "" do return fmt.bprint(retro.refused_buf[:], retro.core_msg)
	}
	return other
}

retro_save_state_file :: proc(path: string) -> bool {
	size := int(retro.core.serialize_size())
	if size <= 0 do return false
	buf := make([]byte, size)
	defer delete(buf)
	delete(retro.core_msg)
	retro.core_msg = "" // a refusal's reason, not an earlier message (retro_state_refused)
	if !retro_state_try(buf, true) do return false
	if os.write_entire_file(path, retro_state_trim(buf)) != nil do return false
	mods_save_state(path)
	return true
}

// xemu asks for 139 MB, room for every case, and a state fills about half: the empty end isn't written.
// The core finds its way by the lengths in the state's header; what follows the data is a short name
// padded with zeros, hence the page kept after the last byte in use.
// RPCS3's core can't tell the size beforehand and asks for a gigabyte: its header has the real one.
retro_state_trim :: proc(buf: []byte) -> []byte {
	if boot_platform == .PS3 {
		if len(buf) < PS3_STATE_HEADER || string(buf[:8]) != "RPCS3LR1" do return buf
		size := endian.unchecked_get_u64le(buf[8:])
		return size <= u64(len(buf) - PS3_STATE_HEADER) ? buf[:PS3_STATE_HEADER + int(size)] : buf
	}
	if boot_platform != .XBOX do return buf
	n := len(buf)
	for n > 0 && buf[n - 1] == 0 do n -= 1
	return buf[:min(n + 4096, len(buf))]
}

retro_load_state_file :: proc(path: string) -> bool {
	data, err := os.read_entire_file(path, context.allocator)
	if err != nil do return false
	defer delete(data)
	if !retro_state_try(data, false) do return false
	retro.boot_frames = BOOT_DONE
	mods_load_state(path)
	return true
}

// Saves the state + a small screenshot of the frozen frame (call while paused).
retro_save_slot :: proc(slot: int) -> bool {
	if !retro_save_state_file(retro_slot_path(slot)) do return false
	retro_save_thumb(retro_slot_path(slot, "png"))
	return true
}

// Draws the current frame into a small render texture, so hardware-rendered frames work too.
retro_save_thumb :: proc(path: string) {
	tex, src, dst, ok := retro_frame_layout(THUMB_W, THUMB_H, false)
	if !ok do return
	rt := rl.LoadRenderTexture(THUMB_W, THUMB_H)
	if rt.id == 0 do return
	defer rl.UnloadRenderTexture(rt)
	rl.SetTextureFilter(tex, .BILINEAR)
	emu_filter_tex = 0 // the game's own filter goes back on at the next draw
	rl.BeginTextureMode(rt)
	rl.ClearBackground(rl.BLACK)
	rl.DrawTexturePro(tex, src, dst, {}, 0, rl.WHITE)
	rl.EndTextureMode()
	img := rl.LoadImageFromTexture(rt.texture)
	defer rl.UnloadImage(img)
	rl.ImageFlipVertical(&img) // render textures come back bottom-up
	rl.ExportImage(img, text_cs(path))
}

// A suspended game picks up where it was; the suspend state is used once.
retro_resume_suspended :: proc() -> bool {
	if retro.save_mode == .None do return false
	path := retro_suspend_path()
	if !os.exists(path) do return false
	if retro_load_state_file(path) {
		_ = os.remove(path)
		_ = os.remove(fmt.tprintf("%s.mods", path)) // mods' state saved with it
		retro_osd("Resumed")
		return true
	}
	retro_osd("Couldn't resume the suspended game")
	return false
}

retro_sram :: proc() -> []byte {
	ptr := retro.core.get_memory_data(RETRO_MEMORY_SAVE_RAM)
	size := int(retro.core.get_memory_size(RETRO_MEMORY_SAVE_RAM))
	if ptr == nil || size <= 0 do return nil
	return ([^]byte)(ptr)[:size]
}

retro_sram_load :: proc() {
	sram := retro_sram()
	if sram == nil do return
	if data, err := os.read_entire_file(retro.sram_path, context.allocator); err == nil {
		copy(sram, data)
		delete(data)
	}
	retro.sram_snapshot = slice.clone(sram)
	retro.sram_check = rl.GetTime()
}

retro_sram_save :: proc() {
	if sram := retro_sram(); sram != nil do _ = os.write_entire_file(retro.sram_path, sram)
}

// Writes the memory card shortly after the game changes it, so a crash never eats a save.
retro_sram_autosave :: proc() {
	now := rl.GetTime()
	if now - retro.sram_check < 5 do return
	retro.sram_check = now
	sram := retro_sram()
	if sram == nil do return
	if len(retro.sram_snapshot) == len(sram) && mem.compare(retro.sram_snapshot, sram) == 0 do return
	delete(retro.sram_snapshot)
	retro.sram_snapshot = slice.clone(sram)
	retro_sram_save()
}

// ---------------------------------------------------------------------------
// Core options

retro_set_override :: proc(k, v: string, game_layer := false) {
	put :: proc(m: ^map[string]string, k, v: string) {
		if old_k, old_v := delete_key(m, k); old_k != "" {
			delete(old_k)
			delete(old_v)
		}
		m[strings.clone(k)] = strings.clone(v)
	}
	put(&retro.overrides, k, v)
	if !game_layer do put(&retro.base_overrides, k, v)
}

retro_clear_overrides :: proc() {
	for k, v in retro.overrides {
		delete(k)
		delete(v)
	}
	clear(&retro.overrides)
	for k, v in retro.base_overrides {
		delete(k)
		delete(v)
	}
	clear(&retro.base_overrides)
}

// Defaults, then options.ini, then whatever was chosen in the emulation menu, then the running game's
// own (its preconfig.lua, gamedata.odin), then the game's own choices in the emulation menu (Game
// Settings: retro.base_overrides leaves those out, for the menu's All Games view).
retro_load_overrides :: proc() {
	emu_init()
	for d in RETRO_OPTION_DEFAULTS do retro_set_override(d[0], d[1])
	if retro.wii_pad != "" do retro_set_override("dolphin_wiimote_default_device", retro.wii_pad)
	if data, err := os.read_entire_file(retro_dir("options.ini"), context.temp_allocator); err == nil {
		it := string(data)
		for k, v in ini_next(&it) do if k != "" do retro_set_override(k, v)
	}
	for k, v in emu.core_opts do retro_set_override(k, v)
	for k, v in gamedata.core_opts do retro_set_override(k, v)
	if retro.dolphin_textures do retro_set_override("dolphin_load_custom_textures", "enabled")
	if emu_game.active do for k, v in emu_game.core_opts do retro_set_override(k, v, game_layer = true)
}

// Rebuilds the overrides after the menu changed a layer, re-picks every option and tells the core.
retro_refresh_options :: proc() {
	retro_clear_overrides()
	retro_load_overrides()
	for &o in retro.options do retro_pick_override(&o)
	retro.options_dirty = true
	retro_options_update_display()
}

// Lets the core show / hide options that depend on others (SET_CORE_OPTIONS_UPDATE_DISPLAY_CALLBACK).
retro_options_update_display :: proc() {
	if retro.options_display_cb != nil do retro.options_display_cb()
}

retro_option_matches :: proc(have, want: string) -> bool {
	if have == want do return true
	for a in RETRO_OPTION_ALIASES {
		if (have == a[0] && want == a[1]) || (have == a[1] && want == a[0]) do return true
	}
	return false
}

// The value `overrides` asks for, else the core's default.
retro_option_pick_from :: proc(opt: ^Retro_Option, overrides: ^map[string]string) -> int {
	if want, ok := overrides[string(opt.key)]; ok {
		for v, idx in opt.values do if retro_option_matches(string(v), want) do return idx
	}
	return opt.default
}

// Selects the value an override asks for, else the core's default.
retro_pick_override :: proc(opt: ^Retro_Option) {
	opt.current = retro_option_pick_from(opt, &retro.overrides)
}

// The value the option has for every game (without the running game's own choice).
retro_option_base :: proc(opt: ^Retro_Option) -> int {
	return retro_option_pick_from(opt, &retro.base_overrides)
}

retro_options_clear :: proc() {
	for &o in retro.options {
		delete(o.key)
		delete(o.desc)
		delete(o.desc_cat)
		delete(o.info)
		delete(o.category)
		for v in o.values do delete(v)
		delete(o.values)
		for l in o.labels do delete(l)
		delete(o.labels)
	}
	clear(&retro.options)
	for c in retro.categories {
		delete(c.key)
		delete(c.desc)
		delete(c.info)
	}
	clear(&retro.categories)
}

// RETRO_ENVIRONMENT_SET_VARIABLES entries: "Description; default|b|c".
retro_set_variables :: proc(vars: [^]Retro_Variable) {
	retro_options_clear()
	for i := 0; vars[i].key != nil; i += 1 {
		key := string(vars[i].key)
		spec := string(vars[i].value)
		opt := Retro_Option{key = strings.clone_to_cstring(key)}
		if semi := strings.index(spec, "; "); semi >= 0 {
			opt.desc = strings.clone(spec[:semi])
			spec = spec[semi + 2:]
		}
		for v in strings.split_iterator(&spec, "|") {
			append(&opt.values, strings.clone_to_cstring(v))
			append(&opt.labels, "")
		}
		if len(opt.values) == 0 {
			append(&opt.values, strings.clone_to_cstring(""))
			append(&opt.labels, "")
		}
		retro_pick_override(&opt)
		append(&retro.options, opt)
	}
}

// --- core options v1 / v2 (libretro.h retro_core_option_definition / _v2_definition) ---------

RETRO_NUM_CORE_OPTION_VALUES_MAX :: 128

Core_Option_Value :: struct {
	value: cstring,
	label: cstring,
}

Core_Option_Def :: struct {
	key:           cstring,
	desc:          cstring,
	info:          cstring,
	values:        [RETRO_NUM_CORE_OPTION_VALUES_MAX]Core_Option_Value,
	default_value: cstring,
}

Core_Options_Intl :: struct {
	us:    [^]Core_Option_Def,
	local: [^]Core_Option_Def,
}

Core_Option_Category :: struct {
	key:  cstring,
	desc: cstring,
	info: cstring,
}

Core_Option_Def_V2 :: struct {
	key:              cstring,
	desc:             cstring,
	desc_categorized: cstring,
	info:             cstring,
	info_categorized: cstring,
	category_key:     cstring,
	values:           [RETRO_NUM_CORE_OPTION_VALUES_MAX]Core_Option_Value,
	default_value:    cstring,
}

Core_Options_V2 :: struct {
	categories:  [^]Core_Option_Category,
	definitions: [^]Core_Option_Def_V2,
}

Core_Options_V2_Intl :: struct {
	us:    ^Core_Options_V2,
	local: ^Core_Options_V2,
}

Core_Option_Display :: struct {
	key:     cstring,
	visible: bool,
}

Core_Options_Update_Display :: struct {
	callback: proc "c" () -> bool,
}

@(private = "file")
cstr_clone :: proc(s: cstring) -> string {
	return s == nil ? "" : strings.clone(string(s))
}

@(private = "file")
retro_option_add :: proc(key, desc, desc_cat, info, category: cstring, values: ^[RETRO_NUM_CORE_OPTION_VALUES_MAX]Core_Option_Value, default_value: cstring) {
	opt := Retro_Option {
		key      = strings.clone_to_cstring(string(key)),
		desc     = cstr_clone(desc),
		desc_cat = cstr_clone(desc_cat),
		info     = cstr_clone(info),
		category = cstr_clone(category),
	}
	for v in values {
		if v.value == nil do break
		if default_value != nil && string(v.value) == string(default_value) do opt.default = len(opt.values)
		append(&opt.values, strings.clone_to_cstring(string(v.value)))
		append(&opt.labels, cstr_clone(v.label))
	}
	if len(opt.values) == 0 {
		append(&opt.values, strings.clone_to_cstring(""))
		append(&opt.labels, "")
	}
	retro_pick_override(&opt)
	append(&retro.options, opt)
}

retro_set_options_v1 :: proc(defs: [^]Core_Option_Def) {
	retro_options_clear()
	if defs == nil do return
	for i := 0; defs[i].key != nil; i += 1 {
		d := &defs[i]
		retro_option_add(d.key, d.desc, nil, d.info, nil, &d.values, d.default_value)
	}
}

retro_set_options_v2 :: proc(opts: ^Core_Options_V2) {
	retro_options_clear()
	if opts == nil do return
	if opts.categories != nil {
		for i := 0; opts.categories[i].key != nil; i += 1 {
			c := &opts.categories[i]
			append(&retro.categories, Retro_Option_Category{key = cstr_clone(c.key), desc = cstr_clone(c.desc), info = cstr_clone(c.info)})
		}
	}
	if opts.definitions == nil do return
	for i := 0; opts.definitions[i].key != nil; i += 1 {
		d := &opts.definitions[i]
		info := d.info_categorized != nil ? d.info_categorized : d.info
		retro_option_add(d.key, d.desc, d.desc_categorized, info, d.category_key, &d.values, d.default_value)
	}
}

retro_option :: proc(key: cstring) -> ^Retro_Option {
	for &o in retro.options do if o.key == key do return &o
	return nil
}

// ---------------------------------------------------------------------------
// Environment

retro_environment :: proc "c" (cmd: c.uint, data: rawptr) -> bool {
	context = retro.ctx
	switch cmd {
	case ENV_GET_CAN_DUPE: (^bool)(data)^ = true
	case ENV_GET_OVERSCAN: (^bool)(data)^ = false
	case ENV_SET_MESSAGE:
		m := (^Retro_Message)(data)
		retro_core_message(m.msg)
	case ENV_SET_MESSAGE_EXT:
		m := (^Retro_Message_Ext)(data)
		if m.target != 2 do retro_core_message(m.msg, m.type != 3) // target 2 = log only, type 3 = progress
	case ENV_GET_MESSAGE_INTERFACE_VERSION: (^c.uint)(data)^ = 1
	case ENV_SHUTDOWN: retro.quit, retro.core_closed = true, true
	case ENV_GET_SYSTEM_DIRECTORY: (^cstring)(data)^ = retro.system_dir_c
	case ENV_GET_SAVE_DIRECTORY: (^cstring)(data)^ = retro.saves_dir_c
	case ENV_GET_CORE_ASSETS_DIRECTORY: (^cstring)(data)^ = retro.assets_dir_c
	case ENV_GET_LIBRETRO_PATH: (^cstring)(data)^ = retro.core_path_c
	case ENV_SET_PIXEL_FORMAT:
		f := (^Pixel_Format)(data)^
		if f < .RGB1555 || f > .RGB565 do return false
		retro.pixel_format = f
	case ENV_SET_HW_RENDER: return retro_hw_request((^HW_Render_Callback)(data))
	case ENV_GET_PREFERRED_HW_RENDER: (^c.uint)(data)^ = c.uint(HW_Context_Type.OPENGL)
	case ENV_GET_CURRENT_SOFTWARE_FRAMEBUFFER: return false
	case ENV_GET_RUMBLE_INTERFACE:
		if boot_platform != .XBOX && boot_platform != .X360 && boot_platform != .PS3 && boot_platform != .SWITCH && boot_platform != .PS4 do return false
		(^Rumble_Interface)(data).set_rumble_state = retro_set_rumble_state
	case ENV_GET_VFS_INTERFACE:
		info := (^Vfs_Interface_Info)(data)
		if info.required_interface_version > 3 do return false
		info.required_interface_version = 3
		info.iface = &vfs_iface
	case ENV_GET_VARIABLE:
		v := (^Retro_Variable)(data)
		v.value = nil
		if v.key == nil do return false
		opt := retro_option(v.key)
		if opt == nil do return false
		v.value = opt.values[opt.current]
	case ENV_SET_VARIABLES:
		if data != nil do retro_set_variables((^Retro_Variable)(data))
	case ENV_SET_VARIABLE:
		if data == nil do return true
		v := (^Retro_Variable)(data)
		if v.key == nil || v.value == nil do return false
		opt := retro_option(v.key)
		if opt == nil do return false
		for val, i in opt.values do if val == v.value do opt.current = i
	case ENV_GET_VARIABLE_UPDATE:
		(^bool)(data)^ = retro.options_dirty
		retro.options_dirty = false
	case ENV_GET_CORE_OPTIONS_VERSION: (^c.uint)(data)^ = 2 // categories, labels, help text, defaults
	case ENV_SET_CORE_OPTIONS:
		retro_set_options_v1(([^]Core_Option_Def)(data))
	case ENV_SET_CORE_OPTIONS_INTL:
		if data != nil do retro_set_options_v1((^Core_Options_Intl)(data).us)
	case ENV_SET_CORE_OPTIONS_V2:
		retro_set_options_v2((^Core_Options_V2)(data))
		return true // true = the frontend shows categories
	case ENV_SET_CORE_OPTIONS_V2_INTL:
		if data != nil do retro_set_options_v2((^Core_Options_V2_Intl)(data).us)
		return true
	case ENV_SET_CORE_OPTIONS_DISPLAY:
		if data == nil do return true
		d := (^Core_Option_Display)(data)
		if d.key == nil do return false
		if opt := retro_option(d.key); opt != nil do opt.hidden = !d.visible
	case ENV_SET_CORE_OPTIONS_UPDATE_DISPLAY_CB:
		retro.options_display_cb = data == nil ? nil : (^Core_Options_Update_Display)(data).callback
	case ENV_SET_DISK_CONTROL_INTERFACE:
		retro.disk = {}
		mem.copy(&retro.disk, data, 7 * size_of(rawptr))
		retro.has_disk = true
	case ENV_SET_DISK_CONTROL_EXT_INTERFACE:
		retro.disk = (^Disk_Control)(data)^
		retro.has_disk = true
	case ENV_GET_DISK_CONTROL_INTERFACE_VERSION: (^c.uint)(data)^ = 1
	case ENV_GET_INPUT_DEVICE_CAPABILITIES: (^u64)(data)^ = (1 << RETRO_DEVICE_JOYPAD) | (1 << RETRO_DEVICE_ANALOG)
	case ENV_GET_INPUT_BITMASKS:
	case ENV_GET_INPUT_MAX_USERS: (^c.uint)(data)^ = 4
	case ENV_GET_LOG_INTERFACE: (^rawptr)(data)^ = rawptr(retro_log)
	case ENV_GET_PERF_INTERFACE:
		(^Perf_Callback)(data)^ = {
			get_time_usec    = retro_perf_time_usec,
			get_cpu_features = retro_perf_cpu_features,
			get_perf_counter = retro_perf_counter,
			perf_register    = retro_perf_noop,
			perf_start       = retro_perf_noop,
			perf_stop        = retro_perf_noop,
			perf_log         = retro_perf_log_noop,
		}
	case ENV_SET_SYSTEM_AV_INFO:
		old_rate := retro.av.timing.sample_rate
		retro.av = (^System_AV_Info)(data)^
		if rhw.ready {
			retro_hw_begin()
			retro_hw_resize(max(rhw.w, i32(retro.av.geometry.max_width)), max(rhw.h, i32(retro.av.geometry.max_height)))
			retro_hw_end()
		}
		if raudio.ok && retro.av.timing.sample_rate != old_rate do retro_audio_open(retro.av.timing.sample_rate)
	case ENV_SET_GEOMETRY:
		g := (^Game_Geometry)(data)
		retro.av.geometry.base_width = g.base_width
		retro.av.geometry.base_height = g.base_height
		retro.av.geometry.aspect_ratio = g.aspect_ratio
	case ENV_GET_USERNAME: (^cstring)(data)^ = "Player"
	case ENV_GET_LANGUAGE: (^c.uint)(data)^ = 0
	case ENV_GET_AUDIO_VIDEO_ENABLE:
		if data != nil do (^c.int)(data)^ = 3
	case ENV_GET_FASTFORWARDING: (^bool)(data)^ = false
	case ENV_GET_TARGET_REFRESH_RATE: (^f32)(data)^ = f32(retro.av.timing.fps)
	case ENV_GET_THROTTLE_STATE:
		state := Throttle_State{mode = THROTTLE_NONE, rate = f32(retro.av.timing.fps)}
		// Xenia's and Eden's games go by a clock, which follows the speed it is told here. The other cores
		// go by the frames they run: they are always told normal speed, so none skips or drops its own.
		if speed := emu_speed(); (boot_platform == .X360 || boot_platform == .SWITCH) && speed != 1 {
			state = {mode = speed > 1 ? THROTTLE_FAST_FORWARD : THROTTLE_SLOW_MOTION, rate = f32(retro.av.timing.fps * speed)}
		}
		(^Throttle_State)(data)^ = state
	case ENV_GET_SAVESTATE_CONTEXT:
		if data != nil do (^c.int)(data)^ = 0
	case ENV_GET_JIT_CAPABLE:
		if data != nil do (^bool)(data)^ = true
	case ENV_SET_FRAME_TIME_CALLBACK: retro.frame_time_cb = (^Frame_Time_Callback)(data)^
	case ENV_SET_CONTROLLER_INFO:
		infos := ([^]Controller_Info)(data)
		n := 0
		for infos[n].types != nil {
			if n == 0 {
				descs := ([^]Controller_Description)(infos[n].types)
				for t in 0 ..< int(infos[n].num_types) {
					// PlayStation cores: plug in a DualShock rather than the digital pad
					if descs[t].desc != nil && strings.contains(string(descs[t].desc), "DualShock") do retro.controller_dev = u32(descs[t].id)
				}
			}
			n += 1
		}
		retro.controller_ports = n
	case ENV_SET_PERFORMANCE_LEVEL, ENV_SET_INPUT_DESCRIPTORS, ENV_SET_SUBSYSTEM_INFO, ENV_SET_MEMORY_MAPS,
	     ENV_SET_SUPPORT_ACHIEVEMENTS, ENV_SET_SERIALIZATION_QUIRKS, ENV_SET_SUPPORT_NO_GAME,
	     ENV_SET_PROC_ADDRESS_CALLBACK, ENV_SET_CONTENT_INFO_OVERRIDE, ENV_SET_HW_SHARED_CONTEXT:
	case:
		retro_log_line("[env] unhandled %d%s", cmd & 0xffff, cmd & RETRO_ENVIRONMENT_EXPERIMENTAL != 0 ? " (exp)" : "")
		return false
	}
	return true
}

// ---------------------------------------------------------------------------
// Log (APP/libretro/retro.log)

retro_log_open :: proc() {
	f, err := os.open(retro_dir("retro.log"), {.Write, .Create, .Trunc})
	if err == nil do retro.log_file = f
	if nt_snprintf == nil do nt_snprintf = platforms.load_snprintf()
}

retro_log_line :: proc(format: string, args: ..any) {
	if retro.log_file == nil do return
	sync.mutex_lock(&retro.log_lock)
	defer sync.mutex_unlock(&retro.log_lock)
	fmt.fprintfln(retro.log_file, format, ..args)
}

// The C runtime's snprintf, loaded at runtime by load_snprintf (on Windows ntdll's: linking
// a CRT printf clashes with static raylib's CRT).
Snprintf_Proc :: platforms.Snprintf_Proc
nt_snprintf: Snprintf_Proc

// The real signature is variadic (level, fmt, ...). On Win64 variadic args travel like
// fixed integer ones (doubles are mirrored in integer registers), so taking six spare
// slots and handing them back to snprintf formats the common cases correctly.
retro_log :: proc "c" (level: c.int, format: cstring, a0, a1, a2, a3, a4, a5: uintptr) {
	context = runtime.default_context() // may be called from core threads
	if retro.log_file == nil || format == nil || nt_snprintf == nil do return
	buf: [1024]u8
	nt_snprintf(&buf[0], len(buf) - 1, format, a0, a1, a2, a3, a4, a5)
	line := strings.trim_right(string(cstring(&buf[0])), "\r\n")
	LEVELS := [4]string{"debug", "info", "warn", "error"}
	sync.mutex_lock(&retro.log_lock)
	defer sync.mutex_unlock(&retro.log_lock)
	fmt.fprintfln(retro.log_file, "[%s] %s", LEVELS[clamp(level, 0, 3)], line)
}

retro_perf_time_usec :: proc "c" () -> i64 {
	return time.tick_now()._nsec / 1000
}
retro_perf_cpu_features :: proc "c" () -> u64 {
	return 0
}
retro_perf_counter :: proc "c" () -> u64 {
	return u64(time.tick_now()._nsec)
}
retro_perf_noop :: proc "c" (counter: ^Perf_Counter) {}
retro_perf_log_noop :: proc "c" () {}

// ======== libretro ========

// Minimal libretro.h bindings (only what Saber uses; shared with SimpRetro).

RETRO_API_VERSION :: 1

RETRO_DEVICE_TYPE_SHIFT :: 8
RETRO_DEVICE_MASK       :: (1 << RETRO_DEVICE_TYPE_SHIFT) - 1
RETRO_DEVICE_NONE       :: 0
RETRO_DEVICE_JOYPAD     :: 1
RETRO_DEVICE_ANALOG     :: 5
RETRO_DEVICE_POINTER    :: 6

RETRO_DEVICE_ID_JOYPAD_B      :: 0
RETRO_DEVICE_ID_JOYPAD_Y      :: 1
RETRO_DEVICE_ID_JOYPAD_SELECT :: 2
RETRO_DEVICE_ID_JOYPAD_START  :: 3
RETRO_DEVICE_ID_JOYPAD_UP     :: 4
RETRO_DEVICE_ID_JOYPAD_DOWN   :: 5
RETRO_DEVICE_ID_JOYPAD_LEFT   :: 6
RETRO_DEVICE_ID_JOYPAD_RIGHT  :: 7
RETRO_DEVICE_ID_JOYPAD_A      :: 8
RETRO_DEVICE_ID_JOYPAD_X      :: 9
RETRO_DEVICE_ID_JOYPAD_L      :: 10
RETRO_DEVICE_ID_JOYPAD_R      :: 11
RETRO_DEVICE_ID_JOYPAD_L2     :: 12
RETRO_DEVICE_ID_JOYPAD_R2     :: 13
RETRO_DEVICE_ID_JOYPAD_L3     :: 14
RETRO_DEVICE_ID_JOYPAD_R3     :: 15
RETRO_DEVICE_ID_JOYPAD_MASK   :: 256

RETRO_DEVICE_INDEX_ANALOG_LEFT   :: 0
RETRO_DEVICE_INDEX_ANALOG_RIGHT  :: 1
RETRO_DEVICE_INDEX_ANALOG_BUTTON :: 2
RETRO_DEVICE_ID_POINTER_X        :: 0
RETRO_DEVICE_ID_POINTER_Y        :: 1
RETRO_DEVICE_ID_POINTER_PRESSED  :: 2
RETRO_DEVICE_ID_POINTER_COUNT    :: 3
RETRO_DEVICE_ID_ANALOG_X         :: 0
RETRO_DEVICE_ID_ANALOG_Y         :: 1

RETRO_MEMORY_SAVE_RAM :: 0
RETRO_MEMORY_RTC      :: 1
RETRO_MEMORY_SYSTEM_RAM :: 2

RETRO_ENVIRONMENT_EXPERIMENTAL :: 0x10000

// Environment commands
ENV_SET_ROTATION                          :: 1
ENV_GET_OVERSCAN                          :: 2
ENV_GET_CAN_DUPE                          :: 3
ENV_SET_MESSAGE                           :: 6
ENV_SHUTDOWN                              :: 7
ENV_SET_PERFORMANCE_LEVEL                 :: 8
ENV_GET_SYSTEM_DIRECTORY                  :: 9
ENV_SET_PIXEL_FORMAT                      :: 10
ENV_SET_INPUT_DESCRIPTORS                 :: 11
ENV_SET_KEYBOARD_CALLBACK                 :: 12
ENV_SET_DISK_CONTROL_INTERFACE            :: 13
ENV_SET_HW_RENDER                         :: 14
ENV_GET_VARIABLE                          :: 15
ENV_SET_VARIABLES                         :: 16
ENV_GET_VARIABLE_UPDATE                   :: 17
ENV_SET_SUPPORT_NO_GAME                   :: 18
ENV_GET_LIBRETRO_PATH                     :: 19
ENV_SET_FRAME_TIME_CALLBACK               :: 21
ENV_SET_AUDIO_CALLBACK                    :: 22
ENV_GET_RUMBLE_INTERFACE                  :: 23
ENV_GET_INPUT_DEVICE_CAPABILITIES         :: 24
ENV_GET_LOG_INTERFACE                     :: 27
ENV_GET_PERF_INTERFACE                    :: 28
ENV_GET_CORE_ASSETS_DIRECTORY             :: 30
ENV_GET_SAVE_DIRECTORY                    :: 31
ENV_SET_SYSTEM_AV_INFO                    :: 32
ENV_SET_PROC_ADDRESS_CALLBACK             :: 33
ENV_SET_SUBSYSTEM_INFO                    :: 34
ENV_SET_CONTROLLER_INFO                   :: 35
ENV_SET_MEMORY_MAPS                       :: 36 | RETRO_ENVIRONMENT_EXPERIMENTAL
ENV_SET_GEOMETRY                          :: 37
ENV_GET_USERNAME                          :: 38
ENV_GET_LANGUAGE                          :: 39
ENV_SET_SUPPORT_ACHIEVEMENTS              :: 42 | RETRO_ENVIRONMENT_EXPERIMENTAL
ENV_SET_SERIALIZATION_QUIRKS              :: 44
ENV_SET_HW_SHARED_CONTEXT                 :: 44 | RETRO_ENVIRONMENT_EXPERIMENTAL
ENV_GET_AUDIO_VIDEO_ENABLE                :: 47 | RETRO_ENVIRONMENT_EXPERIMENTAL
ENV_GET_FASTFORWARDING                    :: 49 | RETRO_ENVIRONMENT_EXPERIMENTAL
ENV_GET_TARGET_REFRESH_RATE               :: 50 | RETRO_ENVIRONMENT_EXPERIMENTAL
ENV_GET_INPUT_BITMASKS                    :: 51 | RETRO_ENVIRONMENT_EXPERIMENTAL
ENV_GET_CORE_OPTIONS_VERSION              :: 52
ENV_SET_CORE_OPTIONS                      :: 53
ENV_SET_CORE_OPTIONS_INTL                 :: 54
ENV_SET_CORE_OPTIONS_DISPLAY              :: 55
ENV_GET_PREFERRED_HW_RENDER               :: 56
ENV_GET_DISK_CONTROL_INTERFACE_VERSION    :: 57
ENV_SET_DISK_CONTROL_EXT_INTERFACE        :: 58
ENV_GET_MESSAGE_INTERFACE_VERSION         :: 59
ENV_SET_MESSAGE_EXT                       :: 60
ENV_GET_INPUT_MAX_USERS                   :: 61
ENV_SET_CONTENT_INFO_OVERRIDE             :: 65
ENV_SET_CORE_OPTIONS_V2                   :: 67
ENV_SET_CORE_OPTIONS_V2_INTL              :: 68
ENV_SET_CORE_OPTIONS_UPDATE_DISPLAY_CB    :: 69
ENV_SET_VARIABLE                          :: 70
ENV_GET_THROTTLE_STATE                    :: 71 | RETRO_ENVIRONMENT_EXPERIMENTAL
ENV_GET_SAVESTATE_CONTEXT                 :: 72 | RETRO_ENVIRONMENT_EXPERIMENTAL
ENV_GET_JIT_CAPABLE                       :: 74

Pixel_Format :: enum c.int {
	RGB1555  = 0,
	XRGB8888 = 1,
	RGB565   = 2,
}

HW_Context_Type :: enum c.int {
	NONE             = 0,
	OPENGL           = 1,
	OPENGLES2        = 2,
	OPENGL_CORE      = 3,
	OPENGLES3        = 4,
	OPENGLES_VERSION = 5,
	VULKAN           = 6,
	D3D11            = 7,
	D3D10            = 8,
	D3D12            = 9,
	D3D9             = 10,
}

RETRO_HW_FRAME_BUFFER_VALID :: rawptr(~uintptr(0))

HW_Context_Reset_Proc  :: #type proc "c" ()
HW_Get_FB_Proc         :: #type proc "c" () -> uintptr
HW_Get_Proc_Addr_Proc  :: #type proc "c" (sym: cstring) -> rawptr

HW_Render_Callback :: struct {
	context_type:            HW_Context_Type,
	context_reset:           HW_Context_Reset_Proc,
	get_current_framebuffer: HW_Get_FB_Proc,
	get_proc_address:        HW_Get_Proc_Addr_Proc,
	depth:                   bool,
	stencil:                 bool,
	bottom_left_origin:      bool,
	version_major:           c.uint,
	version_minor:           c.uint,
	cache_context:           bool,
	context_destroy:         HW_Context_Reset_Proc,
	debug_context:           bool,
}

System_Info :: struct {
	library_name:     cstring,
	library_version:  cstring,
	valid_extensions: cstring,
	need_fullpath:    bool,
	block_extract:    bool,
}

Game_Geometry :: struct {
	base_width:   c.uint,
	base_height:  c.uint,
	max_width:    c.uint,
	max_height:   c.uint,
	aspect_ratio: f32,
}

System_Timing :: struct {
	fps:         f64,
	sample_rate: f64,
}

System_AV_Info :: struct {
	geometry: Game_Geometry,
	timing:   System_Timing,
}

Game_Info :: struct {
	path: cstring,
	data: rawptr,
	size: c.size_t,
	meta: cstring,
}

Retro_Variable :: struct {
	key:   cstring,
	value: cstring,
}

Retro_Message :: struct {
	msg:    cstring,
	frames: c.uint,
}

Retro_Message_Ext :: struct {
	msg:      cstring,
	duration: c.uint,
	priority: c.uint,
	level:    c.int,
	target:   c.int,
	type:     c.int,
	progress: i8,
}

Frame_Time_Callback :: struct {
	callback:  proc "c" (usec: i64),
	reference: i64,
}

Rumble_Interface :: struct {
	set_rumble_state: proc "c" (port: c.uint, effect: c.int, strength: u16) -> bool,
}

Perf_Counter :: struct {
	ident:      cstring,
	start:      u64,
	total:      u64,
	call_cnt:   u64,
	registered: bool,
}

Perf_Callback :: struct {
	get_time_usec:    proc "c" () -> i64,
	get_cpu_features: proc "c" () -> u64,
	get_perf_counter: proc "c" () -> u64,
	perf_register:    proc "c" (counter: ^Perf_Counter),
	perf_start:       proc "c" (counter: ^Perf_Counter),
	perf_stop:        proc "c" (counter: ^Perf_Counter),
	perf_log:         proc "c" (),
}

// The real signature is variadic: void (*)(enum retro_log_level, const char *fmt, ...).
// On the Win64 ABI the caller cleans up the stack and variadic arguments are
// passed exactly like fixed ones, so a callee that only reads the first two
// arguments is safe.
Log_Callback :: struct {
	log: proc "c" (level: c.int, fmt: cstring),
}

Controller_Description :: struct {
	desc: cstring,
	id:   c.uint,
}

Controller_Info :: struct {
	types:     rawptr,
	num_types: c.uint,
}

Throttle_State :: struct {
	mode: c.uint,
	rate: f32,
}

THROTTLE_NONE         :: 0
THROTTLE_FAST_FORWARD :: 2
THROTTLE_SLOW_MOTION  :: 3

// Covers both retro_disk_control_callback and retro_disk_control_ext_callback;
// the ext fields are only valid when the core used the EXT interface.
Disk_Control :: struct {
	set_eject_state:     proc "c" (ejected: bool) -> bool,
	get_eject_state:     proc "c" () -> bool,
	get_image_index:     proc "c" () -> c.uint,
	set_image_index:     proc "c" (index: c.uint) -> bool,
	get_num_images:      proc "c" () -> c.uint,
	replace_image_index: proc "c" (index: c.uint, info: ^Game_Info) -> bool,
	add_image_index:     proc "c" () -> bool,
	set_initial_image:   proc "c" (index: c.uint, path: cstring) -> bool,
	get_image_path:      proc "c" (index: c.uint, path: [^]u8, len: c.size_t) -> bool,
	get_image_label:     proc "c" (index: c.uint, label: [^]u8, len: c.size_t) -> bool,
}

Environment_Proc        :: #type proc "c" (cmd: c.uint, data: rawptr) -> bool
Video_Refresh_Proc      :: #type proc "c" (data: rawptr, width, height: c.uint, pitch: c.size_t)
Audio_Sample_Proc       :: #type proc "c" (left, right: i16)
Audio_Sample_Batch_Proc :: #type proc "c" (data: [^]i16, frames: c.size_t) -> c.size_t
Input_Poll_Proc         :: #type proc "c" ()
Input_State_Proc        :: #type proc "c" (port, device, index, id: c.uint) -> i16

// Loaded with dynlib.initialize_symbols using the "retro_" prefix.
Core_API :: struct {
	set_environment:            proc "c" (cb: Environment_Proc),
	set_video_refresh:          proc "c" (cb: Video_Refresh_Proc),
	set_audio_sample:           proc "c" (cb: Audio_Sample_Proc),
	set_audio_sample_batch:     proc "c" (cb: Audio_Sample_Batch_Proc),
	set_input_poll:             proc "c" (cb: Input_Poll_Proc),
	set_input_state:            proc "c" (cb: Input_State_Proc),
	init:                       proc "c" (),
	deinit:                     proc "c" (),
	api_version:                proc "c" () -> c.uint,
	get_system_info:            proc "c" (info: ^System_Info),
	get_system_av_info:         proc "c" (info: ^System_AV_Info),
	set_controller_port_device: proc "c" (port, device: c.uint),
	reset:                      proc "c" (),
	run:                        proc "c" (),
	serialize_size:             proc "c" () -> c.size_t,
	serialize:                  proc "c" (data: rawptr, size: c.size_t) -> bool,
	unserialize:                proc "c" (data: rawptr, size: c.size_t) -> bool,
	cheat_reset:                proc "c" (),
	cheat_set:                  proc "c" (index: c.uint, enabled: bool, code: cstring),
	load_game:                  proc "c" (game: ^Game_Info) -> bool,
	unload_game:                proc "c" (),
	get_memory_data:            proc "c" (id: c.uint) -> rawptr,
	get_memory_size:            proc "c" (id: c.uint) -> c.size_t,
	__handle:                   dynlib.Library,
}

// ---------------------------------------------------------------------------
// VFS (retro_vfs_interface, v3). Lets Saber serve files that don't exist on disk,
// e.g. a physical CD exposed as a virtual .cue/.bin.

ENV_GET_VFS_INTERFACE :: 45 | RETRO_ENVIRONMENT_EXPERIMENTAL
ENV_GET_CURRENT_SOFTWARE_FRAMEBUFFER :: 40 | RETRO_ENVIRONMENT_EXPERIMENTAL

VFS_FILE_ACCESS_READ            :: 1 << 0
VFS_FILE_ACCESS_WRITE           :: 1 << 1
VFS_FILE_ACCESS_UPDATE_EXISTING :: 1 << 2

VFS_SEEK_POSITION_START   :: 0
VFS_SEEK_POSITION_CURRENT :: 1
VFS_SEEK_POSITION_END     :: 2

VFS_STAT_IS_VALID     :: 1 << 0
VFS_STAT_IS_DIRECTORY :: 1 << 1

Vfs_Interface :: struct {
	// v1
	get_path:        proc "c" (stream: rawptr) -> cstring,
	open:            proc "c" (path: cstring, mode: c.uint, hints: c.uint) -> rawptr,
	close:           proc "c" (stream: rawptr) -> c.int,
	size:            proc "c" (stream: rawptr) -> i64,
	tell:            proc "c" (stream: rawptr) -> i64,
	seek:            proc "c" (stream: rawptr, offset: i64, seek_position: c.int) -> i64,
	read:            proc "c" (stream: rawptr, s: rawptr, len: u64) -> i64,
	write:           proc "c" (stream: rawptr, s: rawptr, len: u64) -> i64,
	flush:           proc "c" (stream: rawptr) -> c.int,
	remove:          proc "c" (path: cstring) -> c.int,
	rename:          proc "c" (old_path, new_path: cstring) -> c.int,
	// v2
	truncate:        proc "c" (stream: rawptr, length: i64) -> i64,
	// v3
	stat:            proc "c" (path: cstring, size: ^i32) -> c.int,
	mkdir:           proc "c" (dir: cstring) -> c.int,
	opendir:         proc "c" (dir: cstring, include_hidden: bool) -> rawptr,
	readdir:         proc "c" (dirstream: rawptr) -> bool,
	dirent_get_name: proc "c" (dirstream: rawptr) -> cstring,
	dirent_is_dir:   proc "c" (dirstream: rawptr) -> bool,
	closedir:        proc "c" (dirstream: rawptr) -> c.int,
}

Vfs_Interface_Info :: struct {
	required_interface_version: u32,
	iface:                      ^Vfs_Interface,
}

// ======== retro_hw ========

// Hardware-rendered cores (PSP, PS2...), ported from SimpRetro. The core gets its own
// OpenGL context sharing objects with raylib's, so neither side tramples the other's
// cached GL state; it draws into an FBO whose colour texture raylib then presents.
// The core's context is current only while it runs (context_reset / retro_run / destroy).
// The contexts themselves (WGL / GLX) are in platforms (hw_gl_*).

// The few GL entry points used here, loaded from the core's context (the whole
// vendor:OpenGL loader cost ~40 KB of exe for these).
Hw_Gl_Api :: struct {
	GenFramebuffers, GenTextures, GenRenderbuffers:          proc "system" (n: i32, ids: ^u32),
	DeleteFramebuffers, DeleteTextures, DeleteRenderbuffers: proc "system" (n: i32, ids: ^u32),
	BindTexture, BindFramebuffer, BindRenderbuffer:          proc "system" (target, id: u32),
	TexImage2D:              proc "system" (target: u32, level, ifmt, w, h, border: i32, fmt, type: u32, px: rawptr),
	TexParameteri:           proc "system" (target, name: u32, v: i32),
	TexParameteriv:          proc "system" (target, name: u32, v: [^]i32),
	FramebufferTexture2D:    proc "system" (target, attach, textarget, tex: u32, level: i32),
	RenderbufferStorage:     proc "system" (target, fmt: u32, w, h: i32),
	FramebufferRenderbuffer: proc "system" (target, attach, rbtarget, rb: u32),
	ClearColor:              proc "system" (r, g, b, a: f32),
	Clear:                   proc "system" (mask: u32),
	Flush:                   proc "system" (),
}

GL_TEXTURE_2D :: 0x0DE1
GL_FRAMEBUFFER :: 0x8D40
GL_RENDERBUFFER :: 0x8D41

gl: Hw_Gl_Api

hw_gl_load :: proc() -> bool {
	names := [?]cstring{"glGenFramebuffers", "glGenTextures", "glGenRenderbuffers", "glDeleteFramebuffers", "glDeleteTextures", "glDeleteRenderbuffers", "glBindTexture", "glBindFramebuffer", "glBindRenderbuffer", "glTexImage2D", "glTexParameteri", "glTexParameteriv", "glFramebufferTexture2D", "glRenderbufferStorage", "glFramebufferRenderbuffer", "glClearColor", "glClear", "glFlush"}
	#assert(len(names) * size_of(rawptr) == size_of(Hw_Gl_Api))
	slots := ([^]rawptr)(&gl)
	for n, i in names {
		slots[i] = platforms.hw_gl_proc_address(&rhw.ctx, n)
		if slots[i] == nil do return false
	}
	return true
}

Retro_Hw :: struct {
	enabled:  bool,
	cb:       HW_Render_Callback,
	ready:    bool,
	ctx:      platforms.Hw_Gl,    // raylib's context and the core's
	fbo:      u32,      // lives in the core's context (FBOs aren't shared)
	rb:       u32,
	tex:      u32,      // shared colour texture
	w, h:     i32,
	frame:    bool,     // the core presented a frame (RETRO_HW_FRAME_BUFFER_VALID)
	depth:    int,      // nested retro_hw_begin calls (e.g. SET_SYSTEM_AV_INFO from inside retro_run)
}

rhw: Retro_Hw

// ENV_SET_HW_RENDER
retro_hw_request :: proc(cb: ^HW_Render_Callback) -> bool {
	#partial switch cb.context_type {
	case .OPENGL, .OPENGL_CORE:
	case:
		return false
	}
	cb.get_current_framebuffer = retro_hw_get_framebuffer
	cb.get_proc_address = retro_hw_get_proc_address
	rhw.cb = cb^
	rhw.enabled = true
	return true
}

retro_hw_get_framebuffer :: proc "c" () -> uintptr {
	return uintptr(rhw.fbo)
}

retro_hw_get_proc_address :: proc "c" (sym: cstring) -> rawptr {
	return platforms.hw_gl_proc_address(&rhw.ctx, sym)
}

// After load_game: creates the core's context + framebuffer and calls context_reset.
retro_hw_start :: proc(max_w, max_h: i32) -> bool {
	if !rhw.enabled do return true
	if !platforms.hw_gl_bind_main(&rhw.ctx) do return false

	core := rhw.cb.context_type == .OPENGL_CORE
	versions := [?][2]i32{{4, 6}, {4, 5}, {4, 4}, {4, 3}, {4, 2}, {4, 1}, {4, 0}, {3, 3}, {3, 2}}
	created := false
	for v in versions {
		if core && (v[0] < i32(rhw.cb.version_major) || (v[0] == i32(rhw.cb.version_major) && v[1] < i32(rhw.cb.version_minor))) do continue
		if platforms.hw_gl_create(&rhw.ctx, v[0], v[1], core) {
			retro_log_line("[hw] core GL context %d.%d %s", v[0], v[1], core ? "core" : "compat")
			created = true
			break
		}
	}
	if !created do return false

	// GL entry points of the core's context (the same driver serves raylib's)
	platforms.hw_gl_use_core(&rhw.ctx)
	if !hw_gl_load() {
		platforms.hw_gl_use_main(&rhw.ctx)
		return false
	}
	rhw.ready = true
	retro_hw_resize(max_w, max_h)
	if rhw.cb.context_reset != nil do rhw.cb.context_reset()
	platforms.hw_gl_use_main(&rhw.ctx)
	return true
}

// (Re)allocates the framebuffer; call with the core's context current.
retro_hw_resize :: proc(max_w, max_h: i32) {
	w, h := max(max_w, 1), max(max_h, 1)
	if rhw.fbo == 0 {
		gl.GenFramebuffers(1, &rhw.fbo)
		gl.GenTextures(1, &rhw.tex)
		gl.GenRenderbuffers(1, &rhw.rb)
	}
	if w == rhw.w && h == rhw.h do return
	rhw.w, rhw.h = w, h
	gl.BindTexture(GL_TEXTURE_2D, rhw.tex)
	gl.TexImage2D(GL_TEXTURE_2D, 0, 0x8058 /*RGBA8*/, w, h, 0, 0x1908 /*RGBA*/, 0x1401 /*UNSIGNED_BYTE*/, nil)
	gl.TexParameteri(GL_TEXTURE_2D, 0x2801 /*MIN_FILTER*/, 0x2601 /*LINEAR*/)
	gl.TexParameteri(GL_TEXTURE_2D, 0x2800 /*MAG_FILTER*/, 0x2601)
	gl.TexParameteri(GL_TEXTURE_2D, 0x2802 /*WRAP_S*/, 0x812F /*CLAMP_TO_EDGE*/)
	gl.TexParameteri(GL_TEXTURE_2D, 0x2803 /*WRAP_T*/, 0x812F)
	swizzle := [4]i32{0x1903, 0x1904, 0x1905, 1} // RGB + ONE: cores leave junk in alpha
	gl.TexParameteriv(GL_TEXTURE_2D, 0x8E46 /*SWIZZLE_RGBA*/, &swizzle[0])
	gl.BindTexture(GL_TEXTURE_2D, 0)
	gl.BindFramebuffer(GL_FRAMEBUFFER, rhw.fbo)
	gl.FramebufferTexture2D(GL_FRAMEBUFFER, 0x8CE0 /*COLOR_ATTACHMENT0*/, GL_TEXTURE_2D, rhw.tex, 0)
	if rhw.cb.depth || rhw.cb.stencil {
		gl.BindRenderbuffer(GL_RENDERBUFFER, rhw.rb)
		gl.RenderbufferStorage(GL_RENDERBUFFER, 0x88F0 /*DEPTH24_STENCIL8*/, w, h)
		gl.FramebufferRenderbuffer(GL_FRAMEBUFFER, 0x821A /*DEPTH_STENCIL_ATTACHMENT*/, GL_RENDERBUFFER, rhw.rb)
		gl.BindRenderbuffer(GL_RENDERBUFFER, 0)
	}
	gl.ClearColor(0, 0, 0, 1)
	gl.Clear(0x4000 | 0x100 | 0x400) // colour | depth | stencil
	gl.BindFramebuffer(GL_FRAMEBUFFER, 0)
}

// Wraps retro_run (and anything else that may touch GL) in the core's context.
retro_hw_begin :: proc() {
	if !rhw.ready do return
	rhw.depth += 1
	if rhw.depth == 1 do platforms.hw_gl_use_core(&rhw.ctx)
}

retro_hw_end :: proc() {
	if !rhw.ready do return
	rhw.depth -= 1
	if rhw.depth > 0 do return
	gl.Flush() // the shared texture must be complete before raylib samples it
	platforms.hw_gl_use_main(&rhw.ctx)
}

// The frame as a raylib texture + the source rect (flipped: GL rows start at the bottom).
retro_hw_texture :: proc() -> (tex: rl.Texture2D, src: rl.Rectangle, ok: bool) {
	if !rhw.ready || !rhw.frame do return
	tex = rl.Texture2D{id = rhw.tex, width = rhw.w, height = rhw.h, mipmaps = 1, format = .UNCOMPRESSED_R8G8B8A8}
	fw, fh := f32(retro.frame_w), f32(retro.frame_h)
	// the core renders its frame into rows 0..fh with GL's bottom-left origin: show it flipped
	src = rl.Rectangle{0, 0, fw, -fh}
	return tex, src, true
}

retro_hw_stop :: proc() {
	if rhw.ready {
		platforms.hw_gl_use_core(&rhw.ctx)
		if rhw.cb.context_destroy != nil do rhw.cb.context_destroy()
		gl.DeleteFramebuffers(1, &rhw.fbo)
		gl.DeleteRenderbuffers(1, &rhw.rb)
		gl.DeleteTextures(1, &rhw.tex)
		platforms.hw_gl_use_main(&rhw.ctx)
	}
	platforms.hw_gl_destroy(&rhw.ctx)
	rhw = {}
}
