package saber

import "base:runtime"
import "core:c"
import "core:dynlib"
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
	.VITA  = "PlayStation Vita",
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
	.VITA  = "psvita",
}

// First core found wins. An empty list = an external emulator platform (platform_external).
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
	.SWITCH = {},
	.XBOX  = {},
	.VITA  = {},
}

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

Retro_Option :: struct {
	key:     cstring,
	desc:    string, // shown in the emulation menu
	values:  [dynamic]cstring,
	current: int,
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
	options_dirty:   bool,
	overrides:       map[string]string,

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
}

retro_audio_buffered :: proc() -> u64 {
	return sync.atomic_load(&raudio.write_pos) - sync.atomic_load(&raudio.read_pos)
}

retro_audio_push :: proc(data: [^]i16, frames: int) {
	if !raudio.ok || frames <= 0 do return
	if emu.speed != EMU_SPEED_DEFAULT do return // slow motion / fast forward: silent, paced by the clock
	if retro.boot_skip do return
	raudio.produced = true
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

// The core picked in the emulation menu wins; otherwise the first installed candidate.
find_retro_core :: proc(p: Retro_Platform) -> (string, bool) {
	emu_init()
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
	core_path, has_core := find_retro_core(g.platform)
	if !has_core {
		return false, fmt.tprintf("No %s core: put %s in APP\\libretro\\cores", RETRO_PLATFORM_NAME[g.platform], platforms.core_file_name(RETRO_CORES[g.platform][0]))
	}
	is_rom := g.rom_path != ""
	// PS1 gets raw sectors behind a generated .cue; PSP and PS2 (DVD and CD alike) a plain .iso
	retro_iso := g.platform == .PSP || g.platform == .PS2
	cue: string
	if is_rom {
		if !os.exists(g.rom_path) do return false, fmt.tprintf("Couldn't find %s", g.rom_path)
		if g.platform == .PS3 && has_ext(g.rom_path, ".iso") {
			// RPCS3 can't open .iso images: boot an extracted copy (made on first play)
			ps3_ok: bool
			ps3_err: string
			if cue, ps3_ok, ps3_err = ps3_prepare(g); !ps3_ok do return false, ps3_err
		} else if boot := wii_mods_boot(g); boot != "" {
			cue = strings.clone(boot) // Wii mods on: Dolphin boots a game mod descriptor (mods_wii.odin)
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
	if g.platform == .PS3 {
		// RPCS3 installs the PS3 firmware from system/rpcs3/firmware/PS3UPDAT.PUP on first start
		os.make_directory(retro_dir("system", "rpcs3"))
		os.make_directory(retro_dir("system", "rpcs3", "firmware"))
	}
	retro.system_dir_c = strings.clone_to_cstring(retro_dir("system"))
	retro.saves_dir_c = strings.clone_to_cstring(saves)
	retro.assets_dir_c = strings.clone_to_cstring(retro_dir())
	retro.core_path_c = strings.clone_to_cstring(core_path)
	save_key, cart := retro_save_key(g)
	emu_game_begin(g, save_key)
	defer emu_game_end()
	switch {
	case cart:             retro.sram_path = path_join({saves, fmt.tprintf("%s.srm", save_key)})
	case g.mod_name != "": retro.sram_path = path_join({saves, fmt.tprintf("Memory Card-%s.srm", save_key)})
	case:                  retro.sram_path = path_join({saves, "Memory Card.srm"})
	}
	retro.state_base = path_join({saves, save_key})
	retro.save_mode = app.settings.save_mode
	retro_log_open()
	retro.wii_pad = wii_pad_device(g)
	// the game's preconfig.lua (gamedata.odin): its core options go into the overrides below
	gamedata_begin(g, "retroarch", filepath.base(core_path), "")
	defer gamedata_end()
	retro_load_overrides()
	// Dolphin texture packs among the game's mods (mods_wii.odin): linked in, custom textures on
	if dolphin_texture_mods(g) do retro_set_override("dolphin_load_custom_textures", "enabled")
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
	if is_rom {
		sys: System_Info
		retro.core.get_system_info(&sys)
		// RPCS3 says need_fullpath = false but only uses the path (and g.rom_path is the whole .iso)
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
		if g.platform == .PS3 do return false, "RPCS3 couldn't load this game (needs PS3UPDAT.PUP in APP\\libretro\\system\\rpcs3\\firmware)"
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
	retro_audio_open(retro.av.timing.sample_rate)
	rl.SetTargetFPS(0) // paced by audio + vsync instead
	guide_reset()
	started := rl.GetTime()
	platforms.crash_note("retro: running %s", g.title)
	retro_run_loop(g)
	g.playtime_seconds += int(rl.GetTime() - started)
	g.suspend_checked = 0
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
	return true, ""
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
	for &o in retro.options {
		delete(o.key)
		delete(o.desc)
		for v in o.values do delete(v)
		delete(o.values)
	}
	delete(retro.options)
	for k, v in retro.overrides {
		delete(k)
		delete(v)
	}
	delete(retro.overrides)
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
		retro_update_input()
		retro_boot_skip_check()
		mods_frame()
		retro_run_frame()
		if !resume_checked {
			// after one frame: some cores can't take a state straight after load_game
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
		if retro.has_run && !retro.boot_skip do usec = i64(time.tick_diff(retro.last_run, now) / time.Microsecond)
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
	retro_boot_watch()
}

// Cores that emulate on their own threads in real time (RPCS3): retro_run only polls input and
// hands over the latest frame and the audio made meanwhile, so they're paced by the clock.
// Waiting on their audio (bursty, on the emulator's clock) stalled retro_run, and input with it.
retro_free_running :: proc() -> bool {
	return boot_platform == .PS3
}

retro_pace :: proc(next_frame: ^time.Tick) {
	if raudio.ok && raudio.produced && !retro_free_running() {
		// Audio-driven: wait until the device has drained down to the target latency.
		target := u64(raudio.rate * emu_audio_target_sec())
		start := time.tick_now()
		for retro_audio_buffered() > target && time.tick_since(start) < 100 * time.Millisecond do platforms.sleep_ms(1)
		next_frame^ = time.tick_now()
		return
	}
	fps := retro.av.timing.fps > 0 ? retro.av.timing.fps : 60
	fps *= emu_speed()
	next_frame^ = time.tick_add(next_frame^, time.Duration(f64(time.Second) / fps))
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
	if emu_filter_tex == tex.id && emu_filter_smooth == emu.smooth do return
	rl.SetTextureFilter(tex, emu.smooth ? .BILINEAR : .POINT)
	emu_filter_tex, emu_filter_smooth = tex.id, emu.smooth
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
	switch emu.aspect {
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
	if integer_scale && emu.integer_scale && emu.aspect != .Stretch {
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
	if emu.scanlines > 0 {
		lines := int(abs(src.height))
		if pitch := dst.height / f32(max(lines, 1)); pitch >= 2 {
			col := rl.Color{0, 0, 0, emu.scanlines == 1 ? 55 : 120}
			for i in 0 ..< lines do rl.DrawRectangleRec({dst.x, dst.y + f32(i) * pitch + pitch * 0.5, dst.width, pitch * 0.5}, col)
		}
	}
}

retro_osd :: proc(format: string, args: ..any) {
	retro.osd = fmt.bprintf(retro.osd_buf[:], format, ..args)
	retro.osd_until = rl.GetTime() + 3
}

retro_draw_osd :: proc(w, h: f32) {
	if emu.show_fps {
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
	.Emu_Settings = "Emulation Settings",
	.Quit         = "Quit Game",
}

// What the pause menu offers in each Save_Mode.
PAUSE_ITEMS_NONE := [?]Pause_Item{.Resume, .Emu_Settings, .Quit}
PAUSE_ITEMS_SUSPEND := [?]Pause_Item{.Resume, .Suspend, .Emu_Settings, .Quit}
PAUSE_ITEMS_QUICK := [?]Pause_Item{.Resume, .Quick_Save, .Quick_Load, .Suspend, .Emu_Settings, .Quit}
PAUSE_ITEMS_FREE := [?]Pause_Item{.Resume, .Save_State, .Load_State, .Suspend, .Emu_Settings, .Quit}

retro_pause_items :: proc() -> []Pause_Item {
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
	sfx_click()
	app.pause_sel = 0
	app.pause_t = 0
	sub := emu.speed != EMU_SPEED_DEFAULT ? retro_speed_label() : g.tags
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
		// LB / RB: slower / faster (slow motion, normal, fast forward), same setting as Emulation speed
		if !first && (input.menu_l || input.menu_r) {
			if next := clamp(emu.speed + (input.menu_r ? 1 : -1), 0, len(EMU_SPEEDS) - 1); next != emu.speed {
				emu.speed = next
				retro.has_run = false
				emu_save()
				sfx_click()
			}
			sub = retro_speed_label()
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
					sub = "Couldn't save state"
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
				sub = "Couldn't suspend this game"
				sfx_back()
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
		draw_hints(w, h, []Hint{{"A", "Select"}, {"Y", "Settings"}, {"LB / RB", "Speed"}, {"B", "Resume"}})
		retro_overlay_end()
		first = false
	}
}

// Static buffer: the overlay loop frees the temp allocator every frame.
retro_speed_label :: proc() -> string {
	@(static) buf: [48]u8
	v := EMU_SPEEDS[emu.speed]
	kind := v < 100 ? "Slow motion" : v > 100 ? "Fast forward" : "Normal speed"
	return fmt.bprintf(buf[:], "%s (%d%%)", kind, v)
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
			msg = "Couldn't save state"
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
	port := 0
	for p in 0 ..< i32(MAX_PADS) {
		if vcursor.on || !rl.IsGamepadAvailable(p) do continue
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

retro_save_state_file :: proc(path: string) -> bool {
	size := int(retro.core.serialize_size())
	if size <= 0 do return false
	buf := make([]byte, size)
	defer delete(buf)
	retro_hw_begin()
	ok := retro.core.serialize(raw_data(buf), c.size_t(size))
	retro_hw_end()
	if !ok || os.write_entire_file(path, buf) != nil do return false
	mods_save_state(path)
	return true
}

retro_load_state_file :: proc(path: string) -> bool {
	data, err := os.read_entire_file(path, context.allocator)
	if err != nil do return false
	defer delete(data)
	retro_hw_begin()
	defer retro_hw_end()
	if !retro.core.unserialize(raw_data(data), c.size_t(len(data))) do return false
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

retro_set_override :: proc(k, v: string) {
	if old_k, old_v := delete_key(&retro.overrides, k); old_k != "" {
		delete(old_k)
		delete(old_v)
	}
	retro.overrides[strings.clone(k)] = strings.clone(v)
}

retro_clear_overrides :: proc() {
	for k, v in retro.overrides {
		delete(k)
		delete(v)
	}
	clear(&retro.overrides)
}

// Defaults, then options.ini, then whatever was chosen in the emulation menu, then the running game's
// own (its preconfig.lua, gamedata.odin).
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
}

retro_option_matches :: proc(have, want: string) -> bool {
	if have == want do return true
	for a in RETRO_OPTION_ALIASES {
		if (have == a[0] && want == a[1]) || (have == a[1] && want == a[0]) do return true
	}
	return false
}

// Selects the value an override asks for, else the core's default (the first one).
retro_pick_override :: proc(opt: ^Retro_Option) {
	opt.current = 0
	if want, ok := retro.overrides[string(opt.key)]; ok {
		for v, idx in opt.values do if retro_option_matches(string(v), want) do opt.current = idx
	}
}

// RETRO_ENVIRONMENT_SET_VARIABLES entries: "Description; default|b|c".
retro_set_variables :: proc(vars: [^]Retro_Variable) {
	for i := 0; vars[i].key != nil; i += 1 {
		key := string(vars[i].key)
		spec := string(vars[i].value)
		opt := Retro_Option{key = strings.clone_to_cstring(key)}
		if semi := strings.index(spec, "; "); semi >= 0 {
			opt.desc = strings.clone(spec[:semi])
			spec = spec[semi + 2:]
		}
		for v in strings.split_iterator(&spec, "|") do append(&opt.values, strings.clone_to_cstring(v))
		if len(opt.values) == 0 do append(&opt.values, strings.clone_to_cstring(""))
		retro_pick_override(&opt)
		append(&retro.options, opt)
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
		retro_osd("%s", string(m.msg))
	case ENV_SET_MESSAGE_EXT:
		m := (^Retro_Message_Ext)(data)
		if m.target != 2 do retro_osd("%s", string(m.msg)) // 2 = log only
	case ENV_GET_MESSAGE_INTERFACE_VERSION: (^c.uint)(data)^ = 1
	case ENV_SHUTDOWN: retro.quit = true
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
	case ENV_GET_CURRENT_SOFTWARE_FRAMEBUFFER, ENV_GET_RUMBLE_INTERFACE: return false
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
	case ENV_GET_CORE_OPTIONS_VERSION: (^c.uint)(data)^ = 0 // makes cores fall back to SET_VARIABLES
	case ENV_SET_CORE_OPTIONS_DISPLAY, ENV_SET_CORE_OPTIONS_UPDATE_DISPLAY_CB:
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
	case ENV_GET_THROTTLE_STATE: (^Throttle_State)(data)^ = {mode = 0, rate = f32(retro.av.timing.fps)}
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
ENV_SET_CORE_OPTIONS_DISPLAY              :: 55
ENV_GET_PREFERRED_HW_RENDER               :: 56
ENV_GET_DISK_CONTROL_INTERFACE_VERSION    :: 57
ENV_SET_DISK_CONTROL_EXT_INTERFACE        :: 58
ENV_GET_MESSAGE_INTERFACE_VERSION         :: 59
ENV_SET_MESSAGE_EXT                       :: 60
ENV_GET_INPUT_MAX_USERS                   :: 61
ENV_SET_CONTENT_INFO_OVERRIDE             :: 65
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
