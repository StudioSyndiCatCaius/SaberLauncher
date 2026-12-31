package saber

import "base:runtime"
import "core:c"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import "core:time"
import rl "vendor:raylib"
import "vendor:raylib/rlgl"
import "consoles"
import "platforms"

// Game mods: Lua scripts that run alongside an emulated game (any libretro core).
//
//   APP/mods/<platform>/<Game>/gameids.txt     serials (SCUS-94163) or ROM names, one per line
//   APP/mods/<platform>/<Game>/<Mod>/mod.lua   returns {name, on_start(), on_frame(), on_draw_game(game_w, game_h, k),
//                                               on_draw(w, h), on_stop(), on_save_state() -> string,
//                                               on_load_state(string | nil)}
// on_draw_game draws in the game's own pixels (k = canvas pixels per game pixel; fractions of a game
// pixel are drawn sharply in steps of 1/k): a canvas the size of the game picture, scaled onto the
// screen exactly like it (use this to look like part of the game); on_draw draws in screen pixels.
//
// Every mod of every <Game> folder whose gameids.txt lists the running game loads at start
// (folders starting with "_" or "." are skipped). Saving mod.lua reloads it live. A mod that
// errors stops until its file changes again (log: APP/mods/mods.log).
//
// Lua API (global MOD = the returned table, MOD_DIR = its folder, GAME_ID = the serial
// ("SCES-00867") or ROM name that matched, GAME_TITLE):
//   Mem_Size() -> bytes of system RAM (0: the core exposes none)
//   Mem_Read8/16/32(addr), Mem_Write8/16/32(addr, value)   little-endian, addr = RAM offset;
//       addresses past the end are masked to the RAM size (PS1 0x8007173C -> 0x07173C)
//   Pad_Down(button [, port]) / Pad_Pressed(button [, port])   what the player holds / just pressed
//   Pad_Block(button [, port])   hides a button from the game this frame (on_frame only)
//   Draw_Rect(x, y, w, h [, color [, radius]]), Draw_Text(text, x, y [, size [, color]]),
//   Draw_Image(path, x, y, w, h [, alpha]), Text_Width(text [, size])   on_draw only
//   Cheat_Set(index, enabled, code), Cheat_Reset()   the core's own cheat engine (retro_cheat_set):
//       codes as in libretro .cht files ("D00ABBD2+A422+800ABBD2+A420"); use it for code patches,
//       which direct RAM writes can miss (recompiling cores cache translated code). Indexes are
//       shared by all mods; a mod that set cheats resets them all when it stops / reloads.
//   Mem_Read(addr, count) -> bytes   Disc_Read(path) -> bytes | nil, err (a file of the game's own disc)
//   Inflate(data [, raw]), Image_Create(id, w, h, rgba), Draw_Gradient(x, y, w, h, tl, tr, br, bl),
//   Game_Rect() -> x, y, w, h, game_w, game_h (the game picture on screen + its own resolution)
//   Osd(text), Time()
// Buttons: A B X Y (SNES layout) or cross circle square triangle, L R L2 R2 L3 R3, start select,
// up down left right.

MOD_RELOAD_CHECK :: 0.5

Game_Mod :: struct {
	name:    string,
	dir:     string,
	script:  string,
	L:       ^lua_State,
	mtime:   time.Time,
	failed:  bool, // errored: idle until the file changes
	cheats:  bool, // called Cheat_Set: Cheat_Reset when it stops
}

Mods :: struct {
	list:      [dynamic]Game_Mod,
	prev_joy:  [4]u16,
	pressed:   [4]u16,
	drawing:   bool,
	framing:   bool,
	check_at:  f64,
	images:    map[string]rl.Texture2D,
	canvas:    rl.RenderTexture2D, // on_draw_game target, the game's own resolution
	has_canvas: bool,
	game_id:   string,
	title:     string,
	log:       ^os.File,
}

mods: Mods

mods_logf :: proc(format: string, args: ..any) {
	if mods.log == nil do return
	fmt.fprintfln(mods.log, format, ..args)
}

MOD_API := [?]struct {
	name: cstring,
	fn:   lua_CFunction,
} {
	{"Mem_Size", lua_mod_mem_size},
	{"Mem_Read8", lua_mod_read8},
	{"Mem_Read16", lua_mod_read16},
	{"Mem_Read32", lua_mod_read32},
	{"Mem_Write8", lua_mod_write8},
	{"Mem_Write16", lua_mod_write16},
	{"Mem_Write32", lua_mod_write32},
	{"Pad_Down", lua_mod_pad_down},
	{"Pad_Pressed", lua_mod_pad_pressed},
	{"Pad_Block", lua_mod_pad_block},
	{"Draw_Rect", lua_mod_draw_rect},
	{"Draw_Text", lua_mod_draw_text},
	{"Draw_Image", lua_mod_draw_image},
	{"Text_Width", lua_ch_text_width},
	{"Mem_Read", lua_mod_mem_read},
	{"Disc_Read", lua_mod_disc_read},
	{"Inflate", lua_inflate},
	{"Image_Create", lua_mod_image_create},
	{"Draw_Gradient", lua_mod_draw_gradient},
	{"Game_Rect", lua_mod_game_rect},
	{"Cheat_Set", lua_mod_cheat_set},
	{"Cheat_Reset", lua_mod_cheat_reset},
	{"Osd", lua_mod_osd},
	{"Time", lua_mod_time},
}

// Does this <Game> folder's gameids.txt list the game? Serial or ROM name; PC games: the exe's file
// name with or without .exe (swkotor2.exe / swkotor2), the title or the game's folder name.
mods_folder_matches :: proc(dir: string, g: ^Game) -> bool {
	data, err := os.read_entire_file(tjoin({dir, "gameids.txt"}), context.temp_allocator)
	if err != nil do return false
	pc := game_is_pc(g)
	exe := pc ? filepath.base(strings.trim_space(g.exe_name)) : ""
	folder := pc ? filepath.base(strings.trim_right(g.root, "/\\")) : ""
	text := string(data)
	for line in strings.split_lines_iterator(&text) {
		id := strings.trim_space(line)
		if id == "" || id[0] == '#' do continue
		if g.disc_serial != "" && eq_fold(id, g.disc_serial) do return true
		if g.rom_name != "" && eq_fold(id, g.rom_name) do return true
		if !pc do continue
		if exe != "" && (eq_fold(id, exe) || eq_fold(id, filepath.stem(exe))) do return true
		if eq_fold(id, g.title) || (folder != "" && eq_fold(id, folder)) do return true
	}
	return false
}

// The <Game> folders of APP/mods/<platform> whose gameids.txt lists g (temp).
mods_game_folders :: proc(g: ^Game) -> []string {
	plat := mods_platform_dir(g)
	if plat == "" do return nil
	games, ok := list_dir(tjoin({app.exe_dir, "mods", plat}))
	if !ok do return nil
	out := make([dynamic]string, context.temp_allocator)
	for gf in games do if gf.type == .Directory && mods_folder_matches(gf.fullpath, g) do append(&out, gf.fullpath)
	return out[:]
}

// The mods of a <Game> folder (temp): sub-folders with a mod.lua, or for games played by an external
// emulator (`files`) every sub-folder (file mods: romfs / exefs / cheats... the emulator loads itself,
// see ext_emu_mods). "_" / "." folders are skipped.
mods_in_folder :: proc(dir: string, files := false) -> []os.File_Info {
	entries, ok := list_dir(dir)
	if !ok do return nil
	out := make([dynamic]os.File_Info, context.temp_allocator)
	for mf in entries {
		if mf.type != .Directory || strings.has_prefix(mf.name, "_") || strings.has_prefix(mf.name, ".") do continue
		if files || os.exists(tjoin({mf.fullpath, "mod.lua"})) do append(&out, mf)
	}
	return out[:]
}

// Mods on / in total for g (the actions menu's "Mods" row). Of a PC game's launcher mods only the
// first one on counts (mods_pc_launcher).
mods_count :: proc(g: ^Game) -> (on, total: int) {
	pc := game_is_pc(g)
	launcher := false
	for gdir in mods_game_folders(g) {
		off, _ := mods_state_load(mods_state_path(g, gdir))
		for mf in mods_in_folder(gdir, mods_files(g)) {
			total += 1
			if mods_name_in(off[:], mf.name) do continue
			if pc {
				if _, is := mod_launcher_read(mf.fullpath); is {
					if launcher do continue
					launcher = true
				}
			}
			on += 1
		}
	}
	return
}

mods_start :: proc(g: ^Game) {
	mods_stop()
	root := tjoin({app.exe_dir, "mods"})
	for gdir in mods_game_folders(g) {
		off, _ := mods_state_load(mods_state_path(g, gdir)) // switched off in the Mods menu
		for mf in mods_in_folder(gdir) {
			if mods_name_in(off[:], mf.name) do continue
			script := tjoin({mf.fullpath, "mod.lua"})
			if mods.log == nil {
				if f, err := os.open(tjoin({root, "mods.log"}), {.Write, .Create, .Trunc}); err == nil do mods.log = f
			}
			append(&mods.list, Game_Mod{name = strings.clone(mf.name), dir = strings.clone(mf.fullpath), script = strings.clone(script)})
		}
	}
	if len(mods.list) == 0 do return
	mod_image_src.letter = g.rom_path == "" ? g.disc_letter : 0
	mod_image_src.path = strings.clone(g.rom_path)
	mods.game_id = strings.clone(g.disc_serial != "" ? g.disc_serial : g.rom_name)
	mods.title = strings.clone(g.title)
	mods.prev_joy = retro.joy
	mods.check_at = rl.GetTime() + MOD_RELOAD_CHECK
	for &m in mods.list do mod_load(&m)
}

mod_load :: proc(m: ^Game_Mod) {
	mod_close(m)
	m.mtime, _ = file_mtime(m.script)
	m.failed = false
	L := lua_new_state()
	luaL_openlibs(L)
	lua_set_global_string(L, "MOD_DIR", m.dir)
	lua_set_global_string(L, "SABER_DIR", app.exe_dir)
	lua_set_global_string(L, "GAME_ID", mods.game_id)
	lua_set_global_string(L, "GAME_TITLE", mods.title)
	for f in MOD_API do lua_register(L, f.name, f.fn)
	lua_sethook(L, lua_watch_hook, LUA_MASKCOUNT, LUA_WATCH_COUNT)
	err := ""
	lua_watch_begin(L, always = true)
	if luaL_loadfilex(L, text_cs(m.script), nil) != LUA_OK || lua_pcall(L, 0, 1, 0) != LUA_OK {
		err = strings.clone(lua_string(L, -1), context.temp_allocator)
	} else if lua_type(L, -1) != LUA_TTABLE {
		err = "mod.lua must return a table"
	}
	lua_watch_end()
	if err != "" {
		lua_close(L)
		mod_fail(m, err)
		return
	}
	lua_setglobal(L, "MOD")
	m.L = L
	mods_logf("%s: loaded", m.name)
	mod_call(m, "on_start")
}

mod_close :: proc(m: ^Game_Mod) {
	if m.L == nil do return
	mod_call(m, "on_stop")
	if m.L != nil do lua_close(m.L)
	m.L = nil
	mod_drop_cheats(m)
}

mod_drop_cheats :: proc(m: ^Game_Mod) {
	if !m.cheats do return
	m.cheats = false
	if retro.core.cheat_reset != nil do retro.core.cheat_reset()
}

mod_for_state :: proc(L: ^lua_State) -> ^Game_Mod {
	for &m in mods.list do if m.L == L do return &m
	return nil
}

mod_fail :: proc(m: ^Game_Mod, msg: string) {
	mods_logf("%s: %s", m.name, msg)
	retro_osd("Mod %s: %s", m.name, msg)
	if m.L != nil do lua_close(m.L)
	m.L = nil
	m.failed = true
	mod_drop_cheats(m)
}

// Calls MOD[name](args...) if it exists; a Lua error stops the mod.
mod_call :: proc(m: ^Game_Mod, name: cstring, args: ..f64) {
	L := m.L
	if L == nil do return
	top := lua_gettop(L)
	lua_getglobal(L, "MOD")
	if lua_getfield(L, -1, name) != LUA_TFUNCTION {
		lua_settop(L, top)
		return
	}
	for a in args do lua_pushnumber(L, a)
	lua_watch_begin(L, always = true)
	status := lua_pcall(L, c.int(len(args)), 0, 0)
	lua_watch_end()
	if status != LUA_OK {
		mod_fail(m, fmt.tprintf("%s: %s", name, lua_string(L, -1)))
		return
	}
	lua_settop(L, top)
}

mods_stop :: proc() {
	for &m in mods.list {
		mod_close(&m)
		delete(m.name)
		delete(m.dir)
		delete(m.script)
	}
	delete(mods.list)
	mods.list = nil
	for k, tex in mods.images {
		rl.UnloadTexture(tex)
		delete(k)
	}
	delete(mods.images)
	mods.images = nil
	if mods.has_canvas do rl.UnloadRenderTexture(mods.canvas)
	mods.has_canvas = false
	delete(mods.game_id)
	delete(mods.title)
	mods.game_id, mods.title = "", ""
	if mods.log != nil do os.close(mods.log)
	mods.log = nil
	game_image_close()
}

// Before retro_run: input is final, mods may read / poke memory and block buttons.
mods_frame :: proc() {
	if len(mods.list) == 0 do return
	for p in 0 ..< 4 {
		mods.pressed[p] = retro.joy[p] &~ mods.prev_joy[p]
		mods.prev_joy[p] = retro.joy[p]
	}
	if now := rl.GetTime(); now >= mods.check_at {
		mods.check_at = now + MOD_RELOAD_CHECK
		for &m in mods.list {
			if t, ok := file_mtime(m.script); ok && t != m.mtime {
				mod_load(&m)
				if m.L != nil do retro_osd("Mod reloaded: %s", m.name)
			}
		}
	}
	mods.framing = true
	for &m in mods.list do mod_call(&m, "on_frame")
	mods.framing = false
}

// After the game picture is drawn.
mods_draw :: proc(w, h: f32) {
	if len(mods.list) == 0 do return
	mods.drawing = true
	defer mods.drawing = false
	// game-pixel pass: on_draw_game(game_w, game_h) draws into a canvas the size of the game
	// picture, scaled onto the screen exactly like the game (so it looks like part of it)
	if _, src, dst, ok := retro_frame_layout(w, h); ok {
		gw, gh := i32(abs(src.width)), i32(abs(src.height))
		// rendered at the whole-number screen scale, so mods can draw below one game pixel
		k := i32(max(1, int(dst.height / f32(max(gh, 1)))))
		if gw > 0 && gh > 0 {
			if mods.has_canvas && (mods.canvas.texture.width != gw * k || mods.canvas.texture.height != gh * k) {
				rl.UnloadRenderTexture(mods.canvas)
				mods.has_canvas = false
			}
			if !mods.has_canvas {
				mods.canvas = rl.LoadRenderTexture(gw * k, gh * k)
				rl.SetTextureFilter(mods.canvas.texture, .POINT)
				mods.has_canvas = true
			}
			rl.BeginTextureMode(mods.canvas)
			rl.ClearBackground({})
			rlgl.PushMatrix()
			rlgl.Scalef(f32(k), f32(k), 1)
			for &m in mods.list do mod_call(&m, "on_draw_game", f64(gw), f64(gh), f64(k))
			rlgl.PopMatrix()
			rl.EndTextureMode()
			rl.DrawTexturePro(mods.canvas.texture, {0, 0, f32(gw * k), -f32(gh * k)}, dst, {}, 0, rl.WHITE)
		}
	}
	for &m in mods.list do mod_call(&m, "on_draw", f64(w), f64(h))
}

// ---------------------------------------------------------------------------
// Save states: mod state lives in Lua, outside the emulated machine, so it's kept next to the
// state file (<state>.mods): on_save_state() -> string, on_load_state(string | nil). nil = the
// state has nothing for this mod (made without it, or an older state).

mods_save_state :: proc(state_path: string) {
	mods_path := fmt.tprintf("%s.mods", state_path)
	b := strings.builder_make(context.temp_allocator)
	for &m in mods.list {
		data, ok := mod_call_string(&m, "on_save_state")
		if !ok do continue
		fmt.sbprintf(&b, "%s\n%d\n%s", m.name, len(data), data)
	}
	if strings.builder_len(b) == 0 {
		os.remove(mods_path)
		return
	}
	_ = os.write_entire_file(mods_path, b.buf[:])
}

mods_load_state :: proc(state_path: string) {
	saved := make(map[string]string, context.temp_allocator)
	if data, err := os.read_entire_file(fmt.tprintf("%s.mods", state_path), context.temp_allocator); err == nil {
		rest := string(data)
		for len(rest) > 0 {
			name, _, after := strings.partition(rest, "\n")
			num, _, body := strings.partition(after, "\n")
			n, nok := strconv.parse_int(num)
			if !nok || n < 0 || n > len(body) do break
			saved[name] = body[:n]
			rest = body[n:]
		}
	}
	for &m in mods.list {
		L := m.L
		if L == nil do continue
		top := lua_gettop(L)
		lua_getglobal(L, "MOD")
		if lua_getfield(L, -1, "on_load_state") != LUA_TFUNCTION {
			lua_settop(L, top)
			continue
		}
		if v, found := saved[m.name]; found {
			lua_pushlstring(L, raw_data(v), c.size_t(len(v)))
		} else {
			lua_pushnil(L)
		}
		lua_watch_begin(L, always = true)
		status := lua_pcall(L, 1, 0, 0)
		lua_watch_end()
		if status != LUA_OK {
			mod_fail(&m, fmt.tprintf("on_load_state: %s", lua_string(L, -1)))
			continue
		}
		lua_settop(L, top)
	}
}

// MOD[name]() -> string; ok = false if missing, not a string, or it errored (the mod stops).
mod_call_string :: proc(m: ^Game_Mod, name: cstring) -> (s: string, ok: bool) {
	L := m.L
	if L == nil do return
	top := lua_gettop(L)
	defer if m.L != nil do lua_settop(L, top)
	lua_getglobal(L, "MOD")
	if lua_getfield(L, -1, name) != LUA_TFUNCTION do return
	lua_watch_begin(L, always = true)
	status := lua_pcall(L, 0, 1, 0)
	lua_watch_end()
	if status != LUA_OK {
		mod_fail(m, fmt.tprintf("%s: %s", name, lua_string(L, -1)))
		return
	}
	if lua_type(L, -1) != LUA_TSTRING do return
	return strings.clone(lua_string(L, -1), context.temp_allocator), true
}

// ---------------------------------------------------------------------------
// Lua bindings

mod_ram :: proc() -> []byte {
	ptr := retro.core.get_memory_data(RETRO_MEMORY_SYSTEM_RAM)
	size := int(retro.core.get_memory_size(RETRO_MEMORY_SYSTEM_RAM))
	if ptr == nil || size <= 0 do return nil
	return ([^]byte)(ptr)[:size]
}

// The RAM bytes [addr, addr+n), or nil (raises a Lua error message on the stack).
mod_mem :: proc(L: ^lua_State, n: int) -> []byte {
	ram := mod_ram()
	if ram == nil {
		lua_pushstring(L, "this emulator core doesn't expose system RAM")
		return nil
	}
	addr := int(u64(lua_tonumberx(L, 1, nil)))
	size := len(ram)
	if addr + n > size && size & (size - 1) == 0 do addr &= size - 1
	if addr < 0 || addr + n > size {
		lua_pushstring(L, text_cs(fmt.tprintf("address 0x%X is outside RAM (0x%X bytes)", addr, size)))
		return nil
	}
	return ram[addr:addr + n]
}

mod_read :: proc(L: ^lua_State, n: int) -> c.int {
	b := mod_mem(L, n)
	if b == nil do return lua_error(L)
	v: u32
	for i in 0 ..< n do v |= u32(b[i]) << uint(8 * i)
	lua_pushinteger(L, i64(v))
	return 1
}

mod_write :: proc(L: ^lua_State, n: int) -> c.int {
	b := mod_mem(L, n)
	if b == nil do return lua_error(L)
	v := u32(i64(lua_tonumberx(L, 2, nil)))
	for i in 0 ..< n do b[i] = u8(v >> uint(8 * i))
	return 0
}

lua_mod_mem_size :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	lua_pushinteger(L, i64(len(mod_ram())))
	return 1
}
lua_mod_read8 :: proc "c" (L: ^lua_State) -> c.int {context = runtime.default_context(); return mod_read(L, 1)}
lua_mod_read16 :: proc "c" (L: ^lua_State) -> c.int {context = runtime.default_context(); return mod_read(L, 2)}
lua_mod_read32 :: proc "c" (L: ^lua_State) -> c.int {context = runtime.default_context(); return mod_read(L, 4)}
lua_mod_write8 :: proc "c" (L: ^lua_State) -> c.int {context = runtime.default_context(); return mod_write(L, 1)}
lua_mod_write16 :: proc "c" (L: ^lua_State) -> c.int {context = runtime.default_context(); return mod_write(L, 2)}
lua_mod_write32 :: proc "c" (L: ^lua_State) -> c.int {context = runtime.default_context(); return mod_write(L, 4)}

MOD_BUTTONS := [?]struct {
	name: string,
	id:   u16,
} {
	{"b", RETRO_DEVICE_ID_JOYPAD_B}, {"cross", RETRO_DEVICE_ID_JOYPAD_B},
	{"y", RETRO_DEVICE_ID_JOYPAD_Y}, {"square", RETRO_DEVICE_ID_JOYPAD_Y},
	{"select", RETRO_DEVICE_ID_JOYPAD_SELECT}, {"start", RETRO_DEVICE_ID_JOYPAD_START},
	{"up", RETRO_DEVICE_ID_JOYPAD_UP}, {"down", RETRO_DEVICE_ID_JOYPAD_DOWN},
	{"left", RETRO_DEVICE_ID_JOYPAD_LEFT}, {"right", RETRO_DEVICE_ID_JOYPAD_RIGHT},
	{"a", RETRO_DEVICE_ID_JOYPAD_A}, {"circle", RETRO_DEVICE_ID_JOYPAD_A},
	{"x", RETRO_DEVICE_ID_JOYPAD_X}, {"triangle", RETRO_DEVICE_ID_JOYPAD_X},
	{"l", RETRO_DEVICE_ID_JOYPAD_L}, {"l1", RETRO_DEVICE_ID_JOYPAD_L},
	{"r", RETRO_DEVICE_ID_JOYPAD_R}, {"r1", RETRO_DEVICE_ID_JOYPAD_R},
	{"l2", RETRO_DEVICE_ID_JOYPAD_L2}, {"r2", RETRO_DEVICE_ID_JOYPAD_R2},
	{"l3", RETRO_DEVICE_ID_JOYPAD_L3}, {"r3", RETRO_DEVICE_ID_JOYPAD_R3},
}

// (bit mask of the named button, port 0..3); ok = false leaves an error message on the stack.
mod_button :: proc(L: ^lua_State) -> (mask: u16, port: int, ok: bool) {
	name := lua_string(L, 1)
	port = lua_type(L, 2) == LUA_TNUMBER ? clamp(int(lua_tonumberx(L, 2, nil)), 1, 4) - 1 : 0
	for b in MOD_BUTTONS do if eq_fold(b.name, name) do return 1 << b.id, port, true
	lua_pushstring(L, text_cs(fmt.tprintf("unknown button \"%s\"", name)))
	return 0, 0, false
}

lua_mod_pad_down :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	mask, port, ok := mod_button(L)
	if !ok do return lua_error(L)
	lua_pushboolean(L, c.int(b32(mods.prev_joy[port] & mask != 0)))
	return 1
}

lua_mod_pad_pressed :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	mask, port, ok := mod_button(L)
	if !ok do return lua_error(L)
	lua_pushboolean(L, c.int(b32(mods.pressed[port] & mask != 0)))
	return 1
}

lua_mod_pad_block :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	mask, port, ok := mod_button(L)
	if !ok do return lua_error(L)
	if mods.framing do retro.joy[port] &~= mask
	return 0
}

mod_in_draw :: proc(L: ^lua_State, name: string) -> bool {
	if mods.drawing do return true
	lua_pushstring(L, text_cs(fmt.tprintf("%s: only works inside on_draw", name)))
	return false
}

lua_mod_draw_rect :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	if !mod_in_draw(L, "Draw_Rect") do return lua_error(L)
	r := rl.Rectangle{ch_num(L, 1), ch_num(L, 2), ch_num(L, 3), ch_num(L, 4)}
	col := ch_color(L, 5, rl.WHITE)
	if rad := ch_num(L, 6); rad > 0 {
		rl.DrawRectangleRounded(r, roundness(r, rad), 10, col)
	} else {
		rl.DrawRectangleRec(r, col)
	}
	return 0
}

lua_mod_draw_text :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	if !mod_in_draw(L, "Draw_Text") do return lua_error(L)
	text := strings.clone(lua_string(L, 1), context.temp_allocator)
	draw_t(text, ch_num(L, 2), ch_num(L, 3), clamp(ch_num(L, 4, 20), 6, 400), ch_color(L, 5, rl.WHITE))
	return 0
}

// Draw_Image(path | image id, x, y, w, h [, alpha | {alpha, tint, src = {x, y, w, h}}]) -> drawn
// Relative paths are inside the mod's folder; src picks a part of the picture (sprite sheets).
lua_mod_draw_image :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	if !mod_in_draw(L, "Draw_Image") do return lua_error(L)
	tex := mod_image(L, lua_string(L, 1))
	if tex.id != 0 {
		src := rl.Rectangle{0, 0, f32(tex.width), f32(tex.height)}
		tint := rl.WHITE
		alpha: f32 = 1
		if lua_type(L, 6) == LUA_TNUMBER {
			alpha = ch_num(L, 6, 1)
		} else if lua_type(L, 6) == LUA_TTABLE {
			alpha = f32(lua_field_num(L, 6, "alpha", 1))
			lua_getfield(L, 6, "tint")
			tint = ch_color(L, -1, rl.WHITE)
			lua_pop(L, 1)
			if lua_getfield(L, 6, "src") == LUA_TTABLE {
				v: [4]f32
				for k in 0 ..< 4 {
					lua_rawgeti(L, -1, i64(k + 1))
					v[k] = ch_num(L, -1)
					lua_pop(L, 1)
				}
				src = {v[0], v[1], v[2], v[3]}
			}
			lua_pop(L, 1)
		}
		tint.a = u8(f32(tint.a) * clamp(alpha, 0, 1))
		rl.DrawTexturePro(tex, src, {ch_num(L, 2), ch_num(L, 3), ch_num(L, 4), ch_num(L, 5)}, {}, 0, tint)
	}
	lua_pushboolean(L, c.int(b32(tex.id != 0)))
	return 1
}

// Cached texture (id 0 = missing / not a picture).
mod_image :: proc(L: ^lua_State, path: string) -> rl.Texture2D {
	if path == "" do return {}
	if tex, found := mods.images[fmt.tprintf("#%s", path)]; found do return tex // Image_Create
	lua_getglobal(L, "MOD_DIR")
	full := tjoin({lua_string(L, -1), path})
	lua_pop(L, 1)
	if !os.exists(full) && os.exists(path) do full = path
	if tex, found := mods.images[full]; found do return tex
	tex, ok := load_texture_smooth(full, 1024)
	if !ok do tex = {}
	mods.images[strings.clone(full)] = tex
	return tex
}

// Cheat_Set(index, enabled, code)
lua_mod_cheat_set :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	if retro.core.cheat_set == nil do return lua_fail(L, "this emulator core has no cheat support")
	idx := max(int(lua_tonumberx(L, 1, nil)), 0)
	code := strings.clone_to_cstring(lua_string(L, 3), context.temp_allocator)
	if m := mod_for_state(L); m != nil do m.cheats = true
	retro.core.cheat_set(c.uint(idx), lua_toboolean(L, 2) != 0, code)
	return 0
}

lua_mod_cheat_reset :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	if retro.core.cheat_reset != nil do retro.core.cheat_reset()
	return 0
}

lua_mod_osd :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	retro_osd("%s", lua_string(L, 1))
	return 0
}

lua_mod_time :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	lua_pushnumber(L, rl.GetTime())
	return 1
}

// ---------------------------------------------------------------------------
// The running game's disc, for mods that use the game's own assets (Disc_Read).
// Sources: a live drive (read through its mounted file system), .cue/.bin, .iso / raw .bin,
// .ecm (random access through checkpoints taken while decoding) and the first disc of an .m3u.

ECM_CHECK_EVERY :: 256 * 2352 // raw bytes between ECM checkpoints

Game_Image_Kind :: enum {
	None,
	Drive,
	Raw,
	Ecm,
}

Ecm_State :: struct {
	in_pos: i64, // file offset of the next record / item byte
	kind:   u8,
	left:   i64, // items left in the current record
	out:    i64, // raw .bin offset of the next decoded byte
}

Game_Image :: struct {
	kind:   Game_Image_Kind,
	tried:  bool,
	root:   string, // Drive: "F:\"
	f:      ^os.File,
	sector: i64, // Raw: bytes per sector
	user:   i64, // Raw: offset of the 2048 user bytes in a sector
	checks: [dynamic]Ecm_State,
	buf:    [64 * 1024]u8,
	base:   i64, // file offset of buf[0]
	n, at:  int,
}

mod_image_src: struct {
	letter: u8,
	path:   string,
}

game_image: Game_Image

game_image_close :: proc() {
	if game_image.f != nil do os.close(game_image.f)
	delete(game_image.root)
	delete(game_image.checks)
	game_image = {}
	delete(mod_image_src.path)
	mod_image_src = {}
}

// Opens the running game's image the first time a mod asks for a file.
game_image_open :: proc() -> bool {
	img := &game_image
	if img.tried do return img.kind != .None
	img.tried = true
	if mod_image_src.path == "" {
		if mod_image_src.letter == 0 do return false
		img.root = strings.clone(fmt.tprintf("%c:\\", mod_image_src.letter))
		img.kind = .Drive
		return true
	}
	path := mod_image_src.path
	if has_ext(path, ".m3u") { // first disc
		data, err := os.read_entire_file(path, context.temp_allocator)
		if err != nil do return false
		text := string(data)
		first := ""
		for line in strings.split_lines_iterator(&text) {
			l := strings.trim_space(line)
			if l != "" && l[0] != '#' {
				first = l
				break
			}
		}
		if first == "" do return false
		path = filepath.is_abs(first) ? first : tjoin({filepath.dir(path), first})
	}
	kind: Game_Image_Kind
	img.sector, img.user = 2352, 24
	switch {
	case has_ext(path, ".cue"):
		data, err := os.read_entire_file(path, context.temp_allocator)
		if err != nil do return false
		files := consoles.cue_file_names(string(data))
		if len(files) == 0 do return false
		it := string(data)
		for line in strings.split_lines_iterator(&it) {
			fields := strings.fields(ascii_upper(strings.trim_space(line), context.temp_allocator), context.temp_allocator)
			if len(fields) < 3 || fields[0] != "TRACK" do continue
			switch fields[2] {
			case "MODE1/2352":               img.user = 16
			case "MODE1/2048", "MODE2/2048": img.sector, img.user = 2048, 0
			}
			break
		}
		path = filepath.is_abs(files[0]) ? files[0] : tjoin({filepath.dir(path), files[0]})
		kind = .Raw
	case has_ext(path, ".ecm"):
		kind = .Ecm
	case has_ext(path, ".iso"):
		img.sector, img.user = 2048, 0
		kind = .Raw
	case has_ext(path, ".bin", ".img"):
		kind = .Raw
	case:
		return false
	}
	f, err := os.open(path)
	if err != nil do return false
	img.f = f
	img.kind = kind
	if kind == .Ecm {
		magic: [4]u8
		if n, _ := os.read_at(f, magic[:], 0); n != 4 || magic != {'E', 'C', 'M', 0} {
			img.kind = .None
			return false
		}
		append(&img.checks, Ecm_State{in_pos = 4})
	}
	return true
}

game_image_read :: proc(ctx: rawptr, lba: u32, dst: []byte) -> bool {
	img := (^Game_Image)(ctx)
	switch img.kind {
	case .None, .Drive: return false
	case .Raw:
		for i in 0 ..< len(dst) / ISO_SECTOR {
			n, err := os.read_at(img.f, dst[i * ISO_SECTOR:][:ISO_SECTOR], (i64(lba) + i64(i)) * img.sector + img.user)
			if err != nil || n != ISO_SECTOR do return false
		}
		return true
	case .Ecm:
		lo := i64(lba) * 2352
		return ecm_decode(img, lo, lo + i64(len(dst) / ISO_SECTOR) * 2352, dst)
	}
	return false
}

ecm_next :: proc(img: ^Game_Image) -> (u8, bool) {
	if img.at >= img.n {
		img.base += i64(img.n)
		n, _ := os.read_at(img.f, img.buf[:], img.base)
		if n <= 0 do return 0, false
		img.n, img.at = n, 0
	}
	img.at += 1
	return img.buf[img.at - 1], true
}

ecm_take :: proc(img: ^Game_Image, dst: []u8) -> bool {
	for i in 0 ..< len(dst) {
		b, ok := ecm_next(img)
		if !ok do return false
		dst[i] = b
	}
	return true
}

// User data (Mode 2 Form 1, offset 24) of the raw sectors in [lo, hi) into dst.
ecm_decode :: proc(img: ^Game_Image, lo, hi: i64, dst: []u8) -> bool {
	ci := 0 // resume from the last checkpoint at or before lo
	for i in 0 ..< len(img.checks) {
		if img.checks[i].out > lo do break
		ci = i
	}
	st := img.checks[ci]
	img.base, img.n, img.at = st.in_pos, 0, 0
	sector: [2352]u8
	for st.out < hi {
		if st.left == 0 {
			c, ok := ecm_next(img)
			if !ok do return false
			st.kind = c & 3
			num := u32(c >> 2) & 0x1F
			bits: uint = 5
			for c & 0x80 != 0 {
				if c, ok = ecm_next(img); !ok do return false
				num |= u32(c & 0x7F) << bits
				bits += 7
			}
			if num == 0xFFFFFFFF do return false
			st.left = i64(num) + 1
		}
		chunk: []u8
		switch st.kind {
		case 0:
			b, ok := ecm_next(img)
			if !ok do return false
			sector[0] = b
			chunk = sector[:1]
		case 1:
			if !ecm_take(img, sector[12:15]) || !ecm_take(img, sector[16:16 + 2048]) do return false
			chunk = sector[:]
		case:
			n := st.kind == 2 ? 2048 : 2324
			if !ecm_take(img, sector[4:8]) || !ecm_take(img, sector[8:8 + n]) do return false
			copy(sector[0:4], sector[4:8])
			chunk = sector[:2336]
		}
		if st.out + i64(len(chunk)) > lo {
			for b, i in chunk {
				pos := st.out + i64(i) - lo
				if pos < 0 do continue
				sec, in_sec := pos / 2352, pos % 2352
				if in_sec < 24 || in_sec >= 24 + ISO_SECTOR do continue
				if d := int(sec) * ISO_SECTOR + int(in_sec - 24); d < len(dst) do dst[d] = b
			}
		}
		st.left -= 1
		st.out += i64(len(chunk))
		if st.out >= img.checks[len(img.checks) - 1].out + ECM_CHECK_EVERY {
			cp := st
			cp.in_pos = img.base + i64(img.at)
			append(&img.checks, cp)
		}
	}
	return true
}

// Disc_Read(path) -> bytes | nil, err   e.g. Disc_Read("MENU/CLOUD.TIM")
lua_mod_disc_read :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	path, _ := strings.replace_all(strings.trim_left(lua_string(L, 1), "/\\"), "\\", "/", context.temp_allocator)
	if path == "" do return lua_fail(L, "Disc_Read: missing path")
	if !game_image_open() do return lua_fail(L, "Disc_Read: this game's disc can't be read (only discs, .cue/.bin, .iso, .ecm, .m3u)")
	data: []byte
	ok: bool
	if game_image.kind == .Drive {
		win, _ := strings.replace_all(path, "/", "\\", context.temp_allocator)
		d, err := os.read_entire_file(tjoin({game_image.root, win}), context.temp_allocator)
		data, ok = d, err == nil
	} else {
		data, ok = consoles.iso_find_file(game_image_read, &game_image, path, 64 * 1024 * 1024, context.temp_allocator)
	}
	if !ok do return lua_fail(L, fmt.tprintf("Disc_Read: %s not found", path))
	lua_pushlstring(L, raw_data(data), c.size_t(len(data)))
	return 1
}

// Mem_Read(addr, count) -> bytes (a string)
lua_mod_mem_read :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	n := clamp(int(lua_tonumberx(L, 2, nil)), 0, 1 << 20)
	b := mod_mem(L, n)
	if b == nil do return lua_error(L)
	lua_pushlstring(L, raw_data(b), c.size_t(n))
	return 1
}

// Image_Create(id, w, h, rgba) -> id   a texture from RGBA8 bytes, drawn with Draw_Image(id, ...)
// (pixel-exact filtering, for game art).
lua_mod_image_create :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	id := fmt.tprintf("#%s", lua_string(L, 1))
	w, h := int(lua_tonumberx(L, 2, nil)), int(lua_tonumberx(L, 3, nil))
	px := lua_bytes(L, 4)
	if w <= 0 || h <= 0 || w > 4096 || h > 4096 || len(px) < w * h * 4 do return lua_fail(L, "Image_Create: needs w * h * 4 bytes of RGBA")
	img := rl.Image{data = raw_data(px), width = i32(w), height = i32(h), mipmaps = 1, format = .UNCOMPRESSED_R8G8B8A8}
	tex := rl.LoadTextureFromImage(img)
	rl.SetTextureFilter(tex, .POINT)
	if old, found := mods.images[id]; found {
		rl.UnloadTexture(old)
		mods.images[id] = tex
	} else {
		mods.images[strings.clone(id)] = tex
	}
	lua_pushvalue(L, 1)
	return 1
}

// Draw_Gradient(x, y, w, h, top_left, top_right, bottom_right, bottom_left)
lua_mod_draw_gradient :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	if !mod_in_draw(L, "Draw_Gradient") do return lua_error(L)
	tl := ch_color(L, 5, rl.BLACK)
	tr := ch_color(L, 6, tl)
	br := ch_color(L, 7, tr)
	bl := ch_color(L, 8, tl)
	rl.DrawRectangleGradientEx({ch_num(L, 1), ch_num(L, 2), ch_num(L, 3), ch_num(L, 4)}, tl, bl, br, tr)
	return 0
}

// Game_Rect() -> x, y, w, h, game_w, game_h   where the game picture is on screen and its own
// resolution (draw in game pixels: screen x = x + gx * w / game_w).
lua_mod_game_rect :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	_, src, dst, ok := retro_frame_layout(f32(rl.GetScreenWidth()), f32(rl.GetScreenHeight()))
	if !ok do return 0
	for v in ([]f32{dst.x, dst.y, dst.width, dst.height, abs(src.width), abs(src.height)}) do lua_pushnumber(L, f64(v))
	return 6
}

// ======== mods_wii ========

// Wii mods: Riivolution patches, applied by Dolphin's libretro core when the game boots.
//
//   APP/mods/wii/<Game>/gameids.txt              the game's disc IDs (RMCE01, RMCP01...: 6 characters)
//   APP/mods/wii/<Game>/<Mod>/riivolution/*.xml   a Riivolution patch. <Mod>/ is its SD card root, so
//                                                the XML's external paths ("/mkwsp/...") are read from
//                                                inside the mod folder (also: *.xml right in <Mod>/)
//   APP/mods/wii/<Game>/<Mod>/textures/          a Dolphin texture pack (also GameCube: see below)
//   APP/mods/wii/<Game>/<Mod>/mod.ini            optional: name, author, description... and
//                                                `choice=<option name or id>=<n>` (0 = off)
//
// File mods like Switch's (mods_file_platform): every sub-folder is a mod and the Mods menu turns
// them on / off. When a Wii game starts with mods on, wii_mods_boot writes a Dolphin game mod
// descriptor (APP/savedata/mods/wii/<id>.json: base-file = the game image, one riivolution patch per
// XML with root = its mod folder) and the core boots that instead of the image. Dolphin builds the
// patched disc in memory (file replacements, memory patches): nothing is copied or changed on disk,
// and the game keeps its own ID, so saves / states are shared with the unmodded game.
//
// Riivolution options are off unless chosen, so every option of every XML gets a choice: mod.ini's
// `choice=` first, else the XML's own default="n", else its first choice.

// Riivolution XML parsing and the descriptor format are in consoles/wii.odin.

// Platforms whose mods are files handed to the emulator (no mod.lua needed): external emulators,
// Switch (Eden, core or app), Wii (Riivolution + texture packs -> Dolphin core) and GameCube (texture packs).
mods_file_platform :: proc(p: Retro_Platform) -> bool {
	return platform_external(p) || p == .SWITCH || p == .WII || p == .GC
}

// mod.ini's `choice=<option>=<n>` lines: option name / id -> choice (temp).
wii_mod_choices :: proc(dir: string) -> map[string]int {
	out := make(map[string]int, allocator = context.temp_allocator)
	data, err := os.read_entire_file(tjoin({dir, "mod.ini"}), context.temp_allocator)
	if err != nil do return out
	it := string(data)
	for k, v in ini_next(&it) {
		if !eq_fold(k, "choice") do continue
		eq := strings.last_index_byte(v, '=')
		if eq < 0 do continue
		n, ok := strconv.parse_int(strings.trim_space(v[eq + 1:]))
		if !ok do continue
		out[ascii_lower(strings.trim_space(v[:eq]), context.temp_allocator)] = n
	}
	return out
}

// The path the Dolphin core should boot for g (temp): a game mod descriptor when g has Riivolution
// mods switched on, else "" (boot the image itself).
wii_mods_boot :: proc(g: ^Game) -> string {
	if g.platform != .WII || g.rom_path == "" do return ""
	patches := make([dynamic]consoles.Dolphin_Mod_Patch, context.temp_allocator)
	names := make([dynamic]string, context.temp_allocator)
	for gdir in mods_game_folders(g) {
		off, _ := mods_state_load(mods_state_path(g, gdir))
		for mf in mods_in_folder(gdir, true) {
			if mods_name_in(off[:], mf.name) do continue
			xmls := consoles.wii_mod_xmls(mf.fullpath)
			if len(xmls) == 0 do continue
			picks := wii_mod_choices(mf.fullpath)
			for x in xmls {
				data, err := os.read_entire_file(x, context.temp_allocator)
				if err != nil || !strings.contains(string(data), "wiidisc") do continue // not a Riivolution patch
				opts := make([dynamic]consoles.Dolphin_Mod_Option, context.temp_allocator)
				for o in consoles.riiv_options(string(data)) {
					if o.choices == 0 do continue
					choice := o.default_choice > 0 ? o.default_choice : 1
					if n, ok := picks[ascii_lower(o.name, context.temp_allocator)]; ok {
						choice = n
					} else if n2, ok2 := picks[ascii_lower(o.id, context.temp_allocator)]; ok2 && o.id != "" {
						choice = n2
					}
					append(&opts, consoles.Dolphin_Mod_Option{section_name = o.section, option_id = o.id, option_name = o.name, choice = clamp(choice, 0, o.choices)})
				}
				append(&patches, consoles.Dolphin_Mod_Patch{xml = consoles.wii_abs(x), root = consoles.wii_abs(mf.fullpath), options = opts[:]})
			}
			append(&names, mf.name)
		}
	}
	if len(patches) == 0 do return ""
	id := g.disc_serial != "" ? g.disc_serial : filepath.stem(g.rom_path)
	desc := consoles.Dolphin_Mod_Descriptor {
		type         = "dolphin-game-mod-descriptor",
		version      = 1,
		base_file    = consoles.wii_abs(g.rom_path),
		display_name = strings.concatenate({g.title, " + ", strings.join(names[:], ", ", context.temp_allocator)}, context.temp_allocator),
		riivolution  = {patches = patches[:]},
	}
	text, merr := json.marshal(desc, {pretty = true, use_spaces = true, spaces = 2}, context.temp_allocator)
	if merr != nil do return ""
	path := tjoin({app.exe_dir, "savedata", "mods", "wii", strings.concatenate({id, ".json"}, context.temp_allocator)})
	_ = os.make_directory_all(filepath.dir(path))
	if os.write_entire_file(path, text) != nil {
		set_status("Couldn't write the Wii mods file, starting without mods")
		return ""
	}
	return path
}

// ---------------------------------------------------------------------------
// Dolphin texture packs (Wii and GameCube): a mod's textures/ folder (tex1_*.png / .dds, any layout
// inside) is linked into the core's User/Load/Textures/<game id>/ as "Saber - <mod>" when the game
// starts (an NTFS junction, nothing copied), and the core's custom textures option is turned on.
// Links of mods switched off are taken away; folders put there by hand are never touched.

WII_TEX_LINK_PREFIX :: "Saber - "

// Links the "on" texture mods of g, unlinks the others. true = some texture mod is on.
dolphin_texture_mods :: proc(g: ^Game) -> bool {
	if (g.platform != .WII && g.platform != .GC) || g.disc_serial == "" do return false
	want := make(map[string]string, allocator = context.temp_allocator) // link name -> textures folder
	for gdir in mods_game_folders(g) {
		off, _ := mods_state_load(mods_state_path(g, gdir))
		for mf in mods_in_folder(gdir, true) {
			tex := tjoin({mf.fullpath, "textures"})
			if mods_name_in(off[:], mf.name) || !os.is_dir(tex) do continue
			want[strings.concatenate({WII_TEX_LINK_PREFIX, mf.name}, context.temp_allocator)] = consoles.wii_abs_native(tex)
		}
	}
	root := retro_dir("saves", RETRO_PLATFORM_DIR[g.platform], "User", "Load", "Textures", g.disc_serial)
	have := make(map[string]bool, allocator = context.temp_allocator) // our links already right
	if entries, ok := list_dir(root); ok {
		for e in entries {
			if !strings.has_prefix(e.name, WII_TEX_LINK_PREFIX) do continue
			target, is_link := platforms.dir_link_target(e.fullpath)
			if !is_link do continue // a real folder: someone's own, leave it
			if t, ok2 := want[e.name]; ok2 && eq_fold(strings.trim_right(target, "\\"), strings.trim_right(t, "\\")) {
				have[e.name] = true
				continue
			}
			platforms.dir_unlink(e.fullpath)
		}
	}
	if len(want) == 0 do return false
	_ = os.make_directory_all(root)
	for name, target in want {
		if have[name] do continue
		if !platforms.dir_link(tjoin({root, name}), target) do set_status("Couldn't link the textures of %s", name[len(WII_TEX_LINK_PREFIX):])
	}
	return true
}

// ======== mods_pc ========

// PC game mods (games started from an exe: _Saber folders, platform .None).
//
//   APP/mods/pc/<Game>/gameids.txt    the game's exe file name (swkotor2.exe, or swkotor2), its title, its
//                                     folder name or saber.ini serial=
//   APP/mods/pc/<Game>/<Mod>/         every sub-folder is a mod (like file mods), in the same Mods menu
//   APP/mods/pc/<Game>/<Mod>/mod.ini  name=, author=, version=, description=, and for a launcher mod:
//       exe=      the mod's own program (relative to <Mod>, or absolute): with the mod on, PLAY starts it
//                 in place of the game's exe (engine mods / total conversions that ship a launcher)
//       args=     its arguments: {game_dir} = the folder of the game's exe, {game_exe}, {mod_dir}
//       workdir=  where it starts (relative to <Mod>); default: the exe's folder
//       console=show  keep a console program's console window (hidden by default)
//   APP/mods/pc/<Game>/<Mod>/app.lua  optional app script (library.md), run like an emulator's around
//       the session: preconfig(ctx) may return this start's arguments (in place of args=) and set
//       environment variables for it (Set_Env, put back afterwards), boot_error(ctx) explains a start
//       that failed; ctx adds game_exe / game_dir; SAVE_DIR = APP/savedata/mods/pc/<Mod>/.
// Only one launcher mod runs: turning one on in the Mods menu turns the game's other ones off, and
// with several on the first wins. The session (playtime, overlay, splash) is the game's.

MODS_PC_DIR :: "pc"

game_is_pc :: proc(g: ^Game) -> bool {
	return g.platform == .None && g.bios_dir == "" && !game_is_steam(g)
}

// The game's folder in APP/mods (and APP/savedata/mods): its platform's, "pc" for PC games.
mods_platform_dir :: proc(g: ^Game) -> string {
	return game_is_pc(g) ? MODS_PC_DIR : RETRO_PLATFORM_DIR[g.platform]
}

// Is every sub-folder of the game's <Game> folders a mod (no mod.lua needed)?
mods_files :: proc(g: ^Game) -> bool {
	return game_is_pc(g) || mods_file_platform(g.platform)
}

// A launcher mod's mod.ini (temp).
Mod_Launcher :: struct {
	dir, title:         string,
	exe, args, workdir: string,
	console:            bool, // console=show: keep a console program's window (hidden by default)
}

mod_launcher_read :: proc(dir: string) -> (l: Mod_Launcher, ok: bool) {
	data, err := os.read_entire_file(tjoin({dir, "mod.ini"}), context.temp_allocator)
	if err != nil do return
	it := string(data)
	for k, v in ini_next(&it) {
		switch {
		case eq_fold(k, "exe"):     l.exe = strings.trim_space(v)
		case eq_fold(k, "args"):    l.args = v
		case eq_fold(k, "workdir"): l.workdir = strings.trim_space(v)
		case eq_fold(k, "name"):    l.title = v
		case eq_fold(k, "console"): l.console = eq_fold(v, "show")
		}
	}
	l.dir = dir
	if l.title == "" do l.title = filepath.base(dir)
	return l, l.exe != ""
}

// The launcher mod PLAY starts for a PC game: the first one on (temp).
mods_pc_launcher :: proc(g: ^Game) -> (l: Mod_Launcher, ok: bool) {
	if !game_is_pc(g) do return
	for gdir in mods_game_folders(g) {
		off, _ := mods_state_load(mods_state_path(g, gdir))
		for mf in mods_in_folder(gdir, true) {
			if mods_name_in(off[:], mf.name) do continue
			if l, ok = mod_launcher_read(mf.fullpath); ok do return
		}
	}
	return {}, false
}

// Plays a PC game through its launcher mod: the mod's app.lua (if any) prepares the start, then its
// exe runs as the game's session.
pc_mod_play :: proc(g: ^Game, l: Mod_Launcher) -> (ok: bool, err: string) {
	mod_dir := win_abs(l.dir)
	exe, found := resolve_exe(l.exe, {mod_dir})
	if !found do return false, fmt.tprintf("%s: %s is missing from %s", l.title, l.exe, mod_dir)
	exe = win_abs(exe)
	game_exe := ""
	if p, has := resolve_launch_exe(g); has do game_exe = win_abs(p)
	game_dir := game_exe != "" ? filepath.dir(game_exe) : win_abs(g.root)
	work := filepath.dir(exe)
	if l.workdir != "" {
		wd := filepath.is_abs(l.workdir) ? l.workdir : tjoin({mod_dir, l.workdir})
		if os.is_dir(wd) do work = wd
	}
	return pc_session(g, {title = l.title, exe = exe, args = l.args, work = work, script_dir = mod_dir, home = mod_dir,
		save_kind = "mods/pc", hide_console = !l.console,
		vars = {{"{game_dir}", game_dir}, {"{game_exe}", game_exe}, {"{mod_dir}", mod_dir}}})
}

// ======== mods_menu ========

// Mods menu: a full-screen page opened from a game's actions menu ("Mods"). Its own header bar
// (MODS, the ACTIVE MODS / PRESETS tabs, the game), the list on the left, the focused entry's
// details on the right. B goes back to the actions menu.
//   ACTIVE MODS    every mod with an on / off switch (mods start on)
//   PRESETS        pick one: turns on exactly the mods it lists, the rest off
//   UPDATES & DLC  Switch games only, when they have any (library.odin switch_addons): an on / off
//                  switch per update / DLC file, saved in APP/savedata/content/switch/<title id>.ini
//                  (`off=<file name>`) and handed to the core (switch_prepare) or, as ctx.content,
//                  to the app's script
// Each mod folder may carry (all optional):
//   thumbnail.png / .jpg / .webp (or preview.*)   a 16:9 picture for the list and the details
//   mod.ini   name=, author=, version=, description= (several description= lines = paragraphs);
//             without a description, the comment block at the top of mod.lua is shown
// Presets ship with the mods: APP/mods/<platform>/<Game>/presets.ini, one [Preset Name] section per
// preset listing its mod folder names one per line (+ an optional description= line).
// Choices are saved per <Game> folder in APP/savedata/mods/<platform>/<Game>.ini (`off=<mod>`
// lines, `preset=<name>`) and read by mods_start: changes apply the next time the game starts.
// Toggling a mod by hand drops the preset.

Mod_Folder :: struct {
	dir:    string,
	state:  string, // its savedata .ini
	preset: string, // "" = none / hand-picked
}

Mod_Entry :: struct {
	folder:    int, // index into mods_menu.folders
	name:      string, // folder name: what presets.ini and the savedata list
	title:     string, // mod.ini name=, else the folder name
	author:    string,
	version:   string,
	desc:      string,
	path:      string, // "mods/ps1/Final Fantasy 7/advanced ui", for mod authors
	thumb:     rl.Texture2D,
	has_thumb: bool,
	off:       bool,
	knob:      f32, // the switch's eased position: 0 off .. 1 on
	launcher:  bool, // a PC launcher mod (mod.ini exe=): only one is on at a time
}

Mod_Preset :: struct {
	folder: int,
	name:   string,
	desc:   string,
	mods:   [dynamic]string,
}

// A Switch game's update / DLC file (Switch_Addon) in the UPDATES & DLC tab.
Content_Entry :: struct {
	file:     string, // file name: what the savedata lists
	path:     string,
	title:    string, // the file name without its [tags] / extension
	title_id: string,
	kind:     consoles.Switch_Kind,
	version:  int,
	size:     i64,
	off:      bool,
	knob:     f32,
}

MODS_TAB_CONTENT :: 2
MODS_MENU_TABS := []string{"ACTIVE MODS", "PRESETS"}
MODS_MENU_TABS_CONTENT := []string{"ACTIVE MODS", "PRESETS", "UPDATES & DLC"}
MOD_THUMB_NAMES :: []string{"thumbnail", "preview"}
MODS_ROW_H :: 92
MODS_ROW_GAP :: 10

mods_menu: struct {
	open:         bool,
	from_menu:    bool, // opened from the actions menu: B goes back to it
	t:            f32,
	tab:          int, // 0 active mods, 1 presets, 2 updates & DLC (MODS_TAB_CONTENT)
	sel, first:   [3]int,
	follow:       bool, // keep the selection in view (pad moves; the mouse wheel scrolls freely)
	tab_x, tab_w: f32,
	game:         string,
	platform:     string,
	folders:      [dynamic]Mod_Folder,
	list:         [dynamic]Mod_Entry,
	presets:      [dynamic]Mod_Preset,
	content:      [dynamic]Content_Entry,
	content_state: string, // its savedata .ini (content_state_path)
}

mods_menu_tabs :: proc() -> []string {
	return len(mods_menu.content) > 0 ? MODS_MENU_TABS_CONTENT : MODS_MENU_TABS
}

mods_name_in :: proc(names: []string, name: string) -> bool {
	for n in names do if eq_fold(n, name) do return true
	return false
}

// Where the player's choices for a <Game> folder live (temp).
mods_state_path :: proc(g: ^Game, game_dir: string) -> string {
	name := fmt.tprintf("%s.ini", filepath.base(strings.trim_right(game_dir, "/\\")))
	return tjoin({app.exe_dir, "savedata", "mods", mods_platform_dir(g), name})
}

// The mods switched off in a <Game> folder + its preset (temp).
mods_state_load :: proc(path: string) -> (off: [dynamic]string, preset: string) {
	off = make([dynamic]string, context.temp_allocator)
	data, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil do return
	it := string(data)
	for k, v in ini_next(&it) {
		if eq_fold(k, "off") {
			append(&off, v)
		} else if eq_fold(k, "preset") {
			preset = v
		}
	}
	return
}

mods_menu_save :: proc(fi: int) {
	f := &mods_menu.folders[fi]
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintfln(&b, "; Saber Mods menu: %s", filepath.base(f.dir))
	if f.preset != "" do fmt.sbprintfln(&b, "preset=%s", f.preset)
	for m in mods_menu.list do if m.folder == fi && m.off do fmt.sbprintfln(&b, "off=%s", m.name)
	_ = os.make_directory_all(filepath.dir(f.state))
	if os.write_entire_file(f.state, strings.to_string(b)) != nil do set_status("Couldn't save the mod choices")
}

// The comment block at the top of a mod.lua as text: comment lines join into paragraphs, a blank
// comment line separates them, "*" / "-" lines are list items.
mod_lua_header :: proc(path: string, b: ^strings.Builder) {
	f, err := os.open(path)
	if err != nil do return
	defer os.close(f)
	buf: [4096]u8
	n, _ := os.read(f, buf[:])
	if n <= 0 do return
	text := string(buf[:n])
	para, gap := false, false
	for line in strings.split_lines_iterator(&text) {
		l := strings.trim_space(line)
		if !strings.has_prefix(l, "--") {
			if l == "" && strings.builder_len(b^) == 0 do continue
			break
		}
		if strings.has_prefix(l, "--[[") || strings.has_prefix(l, "----") do continue
		c := strings.trim_space(l[2:])
		if c == "" {
			gap = para
			para = false
			continue
		}
		if gap {
			strings.write_string(b, "\n\n")
		} else if para {
			strings.write_byte(b, c[0] == '*' || c[0] == '-' ? '\n' : ' ')
		}
		strings.write_string(b, c)
		para, gap = true, false
	}
}

mod_entry_load :: proc(fi: int, plat: string, game_dir: string, mf: os.File_Info, off: bool) -> Mod_Entry {
	title, author, version, exe := mf.name, "", "", ""
	desc := strings.builder_make(context.temp_allocator)
	if data, err := os.read_entire_file(tjoin({mf.fullpath, "mod.ini"}), context.temp_allocator); err == nil {
		it := string(data)
		for k, v in ini_next(&it) {
			switch {
			case eq_fold(k, "name") && v != "": title = v
			case eq_fold(k, "author"):          author = v
			case eq_fold(k, "version"):         version = v
			case eq_fold(k, "exe"):             exe = strings.trim_space(v)
			case eq_fold(k, "description"):
				if strings.builder_len(desc) > 0 do strings.write_string(&desc, "\n\n")
				strings.write_string(&desc, v)
			}
		}
	}
	if strings.builder_len(desc) == 0 && exe != "" do fmt.sbprintf(&desc, "Starts %s in place of the game.", filepath.base(exe))
	if strings.builder_len(desc) == 0 do mod_lua_header(tjoin({mf.fullpath, "mod.lua"}), &desc)
	if strings.builder_len(desc) == 0 do mod_files_summary(mf.fullpath, &desc)
	if strings.builder_len(desc) == 0 do consoles.wii_mod_summary(mf.fullpath, &desc)
	e := Mod_Entry {
		folder  = fi,
		name    = strings.clone(mf.name),
		title   = strings.clone(title),
		author  = strings.clone(author),
		version = strings.clone(version),
		desc    = strings.clone(strings.to_string(desc)),
		path    = fmt.aprintf("mods/%s/%s/%s", plat, filepath.base(game_dir), mf.name),
		off      = off,
		knob     = off ? 0 : 1,
		launcher = exe != "",
	}
	find: for base in MOD_THUMB_NAMES {
		for ext in IMG_EXTS {
			p := tjoin({mf.fullpath, fmt.tprintf("%s%s", base, ext)})
			if !os.exists(p) do continue
			e.thumb, e.has_thumb = load_texture_smooth(p, 640)
			if e.has_thumb do break find
		}
	}
	return e
}

// A file mod's description when it has no mod.ini one: what it changes, from its folders.
mod_files_summary :: proc(dir: string, b: ^strings.Builder) {
	PARTS :: [?][2]string{{"romfs", "game files (romfs)"}, {"romfs_ext", "extra game files (romfs_ext)"}, {"exefs", "code patches (exefs)"}, {"cheats", "cheats"}}
	n := 0
	for part in PARTS {
		if !os.is_dir(tjoin({dir, part[0]})) do continue
		strings.write_string(b, n == 0 ? "Changes " : ", ")
		strings.write_string(b, part[1])
		n += 1
	}
	if n > 0 do strings.write_string(b, ". The emulator loads it when the game starts.")
}

// presets.ini of a <Game> folder: [Name] sections listing mod folder names (+ description=).
mods_presets_load :: proc(fi: int, dir: string) {
	data, err := os.read_entire_file(tjoin({dir, "presets.ini"}), context.temp_allocator)
	if err != nil do return
	text := string(data)
	cur := -1
	for line in strings.split_lines_iterator(&text) {
		l := strings.trim_space(line)
		if l == "" || l[0] == ';' || l[0] == '#' do continue
		if len(l) >= 2 && l[0] == '[' && l[len(l) - 1] == ']' {
			append(&mods_menu.presets, Mod_Preset{folder = fi, name = strings.clone(strings.trim_space(l[1:len(l) - 1]))})
			cur = len(mods_menu.presets) - 1
			continue
		}
		if cur < 0 do continue
		p := &mods_menu.presets[cur]
		if eq := strings.index_byte(l, '='); eq > 0 && eq_fold(strings.trim_space(l[:eq]), "description") {
			delete(p.desc)
			p.desc = strings.clone(strings.trim_space(l[eq + 1:]))
		} else {
			append(&p.mods, strings.clone(l))
		}
	}
}

mods_menu_clear :: proc() {
	for f in mods_menu.folders {
		delete(f.dir)
		delete(f.state)
		delete(f.preset)
	}
	for &m in mods_menu.list {
		delete(m.name)
		delete(m.title)
		delete(m.author)
		delete(m.version)
		delete(m.desc)
		delete(m.path)
		unload_tex(&m.thumb, &m.has_thumb)
	}
	for p in mods_menu.presets {
		delete(p.name)
		delete(p.desc)
		for n in p.mods do delete(n)
		delete(p.mods)
	}
	for e in mods_menu.content {
		delete(e.file)
		delete(e.path)
		delete(e.title)
		delete(e.title_id)
	}
	clear(&mods_menu.folders)
	clear(&mods_menu.list)
	clear(&mods_menu.presets)
	clear(&mods_menu.content)
	delete(mods_menu.game)
	delete(mods_menu.content_state)
	mods_menu.game, mods_menu.content_state = "", ""
}

mods_menu_open :: proc(g: ^Game, from_menu := true, tab := 0) {
	mods_menu_clear()
	mods_menu.game = strings.clone(g.title)
	mods_menu.platform = platform_name(g.platform)
	plat := mods_platform_dir(g)
	for gdir in mods_game_folders(g) {
		fi := len(mods_menu.folders)
		path := mods_state_path(g, gdir)
		off, preset := mods_state_load(path)
		append(&mods_menu.folders, Mod_Folder{dir = strings.clone(gdir), state = strings.clone(path), preset = strings.clone(preset)})
		for mf in mods_in_folder(gdir, mods_files(g)) do append(&mods_menu.list, mod_entry_load(fi, plat, gdir, mf, mods_name_in(off[:], mf.name)))
		mods_presets_load(fi, gdir)
	}
	// one launcher mod at a time: with several on (new mods start on), the first keeps it
	launcher := false
	for &m in mods_menu.list do if m.launcher && !m.off {
		if launcher {
			m.off, m.knob = true, 0
			mods_menu_save(m.folder)
		}
		launcher = true
	}
	if addons := switch_addons(g); len(addons) > 0 {
		mods_menu.content_state = strings.clone(content_state_path(g))
		off, _ := mods_state_load(mods_menu.content_state)
		for a in addons {
			is_off := mods_name_in(off[:], a.name)
			append(&mods_menu.content, Content_Entry{
				file = strings.clone(a.name), path = strings.clone(a.path), title = strings.clone(content_title(a.name)),
				title_id = strings.clone(a.title_id), kind = a.kind, version = a.version, size = a.size,
				off = is_off, knob = is_off ? 0 : 1,
			})
		}
	}
	mods_menu.open = true
	mods_menu.from_menu = from_menu
	mods_menu.t = 0
	mods_menu.tab = clamp(tab, 0, len(mods_menu_tabs()) - 1)
	mods_menu.sel, mods_menu.first = {}, {}
	mods_menu.follow = true
	mods_menu.tab_w = 0
	sfx_click()
}

// back: return to the game's actions menu (when it came from there).
mods_menu_close :: proc(back: bool) {
	mods_menu.open = false
	sfx_back()
	if !back || !mods_menu.from_menu do return
	if g := game_menu_game(); g != nil {
		game_menu.mods_on, game_menu.mods_total = mods_count(g)
		game_menu.content_on, game_menu.content_total = content_count(g)
		game_menu.armed, game_menu.del_armed = false, false
		game_menu.open = true
	}
}

mods_menu_count :: proc(tab: int) -> int {
	switch tab {
	case 0:                return len(mods_menu.list)
	case MODS_TAB_CONTENT: return len(mods_menu.content)
	}
	return len(mods_menu.presets)
}

mods_menu_content_on :: proc() -> int {
	on := 0
	for e in mods_menu.content do if !e.off do on += 1
	return on
}

// A dump's name for the list: "Mario Kart 8 Deluxe [0100...800][v196608].nsp" -> "Mario Kart 8 Deluxe".
content_title :: proc(file: string) -> string {
	stem := strings.trim_suffix(file, filepath.ext(file))
	if i := strings.index_byte(stem, '['); i > 0 do stem = stem[:i]
	stem = strings.trim_space(stem)
	return stem != "" ? stem : file
}

// "Update  ·  v196608 (3rd update)" / "DLC  ·  0100152000023001".
content_byline :: proc(e: Content_Entry) -> string {
	kind := consoles.SWITCH_KIND_NAME[e.kind]
	if e.kind == .Update && e.version > 0 {
		n := e.version / 65536
		if n > 0 && e.version % 65536 == 0 do return fmt.tprintf("%s  ·  v%d (release %d)", kind, e.version, n)
		return fmt.tprintf("%s  ·  v%d", kind, e.version)
	}
	if e.title_id != "" do return fmt.tprintf("%s  ·  %s", kind, e.title_id)
	return kind
}

mods_menu_content_toggle :: proc(i: int) {
	if i < 0 || i >= len(mods_menu.content) do return
	mods_menu.content[i].off = !mods_menu.content[i].off
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintfln(&b, "; Saber Mods menu: updates / DLC of %s", mods_menu.game)
	for e in mods_menu.content do if e.off do fmt.sbprintfln(&b, "off=%s", e.file)
	_ = os.make_directory_all(filepath.dir(mods_menu.content_state))
	if os.write_entire_file(mods_menu.content_state, strings.to_string(b)) != nil do set_status("Couldn't save the update / DLC choices")
	sfx_click()
}

mods_menu_on :: proc() -> int {
	on := 0
	for m in mods_menu.list do if !m.off do on += 1
	return on
}

mods_menu_set_tab :: proc(tab: int) {
	if tab == mods_menu.tab do return
	mods_menu.tab = tab
	mods_menu.follow = true
	sfx_click()
}

// The installed mod a preset names, -1 if missing.
mods_menu_find :: proc(folder: int, name: string) -> int {
	for m, i in mods_menu.list do if m.folder == folder && eq_fold(m.name, name) do return i
	return -1
}

mods_preset_active :: proc(p: Mod_Preset) -> bool {
	f := mods_menu.folders[p.folder]
	return f.preset != "" && eq_fold(f.preset, p.name)
}

mods_menu_toggle :: proc(i: int) {
	if i < 0 || i >= len(mods_menu.list) do return
	m := &mods_menu.list[i]
	m.off = !m.off
	f := &mods_menu.folders[m.folder]
	delete(f.preset) // hand-picked now
	f.preset = ""
	mods_menu_save(m.folder)
	// a launcher mod replaces the game's exe: turning one on turns the others off
	if m.launcher && !m.off {
		for &o, j in mods_menu.list do if j != i && o.launcher && !o.off {
			o.off = true
			mods_menu_save(o.folder)
		}
	}
	sfx_click()
}

mods_menu_apply_preset :: proc(i: int) {
	if i < 0 || i >= len(mods_menu.presets) do return
	p := mods_menu.presets[i]
	missing := len(p.mods)
	for &m in mods_menu.list do if m.folder == p.folder {
		m.off = !mods_name_in(p.mods[:], m.name)
		if !m.off do missing -= 1
	}
	f := &mods_menu.folders[p.folder]
	delete(f.preset)
	f.preset = strings.clone(p.name)
	mods_menu_save(p.folder)
	if missing > 0 {
		set_status("Preset %s in use  ·  %d of its mods aren't installed", p.name, missing)
	} else {
		set_status("Preset %s in use  ·  starts with the game next time", p.name)
	}
	sfx_click()
}

mods_menu_input :: proc() {
	if input.cancel || (!input.using_pad && rl.IsMouseButtonPressed(.RIGHT)) {
		mods_menu_close(true)
		return
	}
	if input.power || input.action {
		mods_menu_close(false)
		return
	}
	ntabs := len(mods_menu_tabs())
	if input.menu_l do mods_menu_set_tab(max(mods_menu.tab - 1, 0))
	if input.menu_r do mods_menu_set_tab(min(mods_menu.tab + 1, ntabs - 1))
	tab := mods_menu.tab
	n := mods_menu_count(tab)
	if n == 0 do return
	if nav_list(&mods_menu.sel[tab], n) do mods_menu.follow = true
	sel := clamp(mods_menu.sel[tab], 0, n - 1)
	if tab == 0 {
		off := mods_menu.list[sel].off
		if input.confirm || (input.right && off) || (input.left && !off) do mods_menu_toggle(sel)
	} else if tab == MODS_TAB_CONTENT {
		off := mods_menu.content[sel].off
		if input.confirm || (input.right && off) || (input.left && !off) do mods_menu_content_toggle(sel)
	} else if input.confirm {
		mods_menu_apply_preset(sel)
	}
}

// ---------------------------------------------------------------------------
// Mods menu drawing

draw_mods_menu :: proc(w, h: f32) {
	if !modal_fade(&mods_menu.t, mods_menu.open, 14) {
		if len(mods_menu.folders) > 0 || mods_menu.game != "" do mods_menu_clear() // textures go once it's gone
		return
	}
	t := mods_menu.t
	open := mods_menu.open
	// the page covers everything down to the footer (hints and status stay readable)
	rl.DrawRectangle(0, 0, i32(w), i32(h - FOOTER_H), with_alpha(COL_SHADE, u8(230 * t)))
	if t < 0.25 do return
	k := clamp((t - 0.25) / 0.75, 0, 1)
	mods_menu_header(w, k, open)

	body := rl.Rectangle{PAD, HEADER_H + 28 + (1 - k) * 30, w - PAD * 2, h - FOOTER_H - HEADER_H - 52}
	tab := mods_menu.tab
	n := mods_menu_count(tab)
	if n == 0 {
		cy := body.y + body.height * 0.4
		if tab == 0 {
			draw_t_center("No mods for this game yet", w * 0.5, cy, 26, COL_TEXT)
			draw_t_center(len(mods_menu.content) > 0 ? "Its updates and DLC are in the UPDATES & DLC tab (RB)" : "Mods go in APP/mods/<platform>/<Game>/<Mod>/mod.lua", w * 0.5, cy + 42, 16, COL_MUTED)
		} else {
			draw_t_center("No presets", w * 0.5, cy, 26, COL_TEXT)
			draw_t_center("This game's mods come without presets (presets.ini in its mods folder)", w * 0.5, cy + 42, 16, COL_MUTED)
		}
		return
	}
	sel := &mods_menu.sel[tab]
	sel^ = clamp(sel^, 0, n - 1)
	list_w := clamp(body.width * 0.4, 420, 640)
	mods_menu_list({body.x, body.y, list_w, body.height}, tab, open)
	detail := rl.Rectangle{body.x + list_w + 24, body.y, body.width - list_w - 24, body.height}
	switch tab {
	case 0:                mods_detail_mod(detail, sel^, open)
	case MODS_TAB_CONTENT: mods_detail_content(detail, sel^, open)
	case:                  mods_detail_preset(detail, sel^, open)
	}
}

mods_menu_header :: proc(w, k: f32, open: bool) {
	draw_soft_shadow({0, 0, w, HEADER_H}, 0, 0.8 * k)
	draw_glass({-60, -60, w + 120, HEADER_H + 60}, 0, COL_PANEL_SOLID, ui_theme_light ? 0.40 : 0.28, alpha = k, refract = 10, fx = .Bar)
	rl.DrawRectangleRounded({PAD, 28, 4, 28}, 1, 4, COL_ACCENT)
	draw_t("MODS", PAD + 16, 24, 32, COL_TEXT)
	tabs := mods_menu_tabs()
	draw_tab_row(tabs, mods_menu.tab, w * 0.5, 33, &mods_menu.tab_x, &mods_menu.tab_w)
	if open && rl.IsMouseButtonPressed(.LEFT) {
		if hit := tab_row_hover(tabs, w * 0.5, 33); hit >= 0 do mods_menu_set_tab(hit)
	}
	// the game, at the right
	room := w * 0.5 - 220 - PAD
	tw := min(measure_t(mods_menu.game, 20), room)
	draw_t_fit(mods_menu.game, w - PAD - tw, 20, tw, 20, COL_TEXT, false)
	counts := mods_menu.tab == MODS_TAB_CONTENT ? fmt.tprintf("%d of %d updates / DLC on", mods_menu_content_on(), len(mods_menu.content)) : fmt.tprintf("%d of %d mods on", mods_menu_on(), len(mods_menu.list))
	draw_t_right(fmt.tprintf("%s  ·  %s", mods_menu.platform, counts), w - PAD, 48, 15, COL_MUTED)
}

mods_menu_list :: proc(r: rl.Rectangle, tab: int, open: bool) {
	n := mods_menu_count(tab)
	step := f32(MODS_ROW_H + MODS_ROW_GAP)
	vis := max(1, int((r.height + MODS_ROW_GAP) / step))
	first := &mods_menu.first[tab]
	sel := &mods_menu.sel[tab]
	if open && mouse_over(r, true) {
		if wheel := rl.GetMouseWheelMove(); wheel != 0 do first^ -= wheel > 0 ? 1 : -1
	}
	if mods_menu.follow {
		mods_menu.follow = false
		scroll_follow(first, sel^, vis, n)
	}
	first^ = clamp(first^, 0, max(n - vis, 0))
	rw := r.width - (n > vis ? 16 : 0)
	for i in first^ ..< min(n, first^ + vis) {
		rr := rl.Rectangle{r.x, r.y + f32(i - first^) * step, rw, MODS_ROW_H}
		clicked := open && list_row_mouse(tab == 0 ? "modrow" : tab == MODS_TAB_CONTENT ? "modcontent" : "modpreset", i, rr, sel)
		focused := i == sel^
		draw_panel(rr, focused)
		th := rl.Rectangle{rr.x + 12, rr.y + 12, (MODS_ROW_H - 24) * 16.0 / 9.0, MODS_ROW_H - 24}
		tx := th.x + th.width + 16
		tw := rr.x + rr.width - tx - 92
		ctl := rl.Rectangle{rr.x + rr.width - 76, rr.y + (MODS_ROW_H - 30) * 0.5, 56, 30}
		hit := clicked && rl.CheckCollisionPointRec(rl.GetMousePosition(), {ctl.x - 10, rr.y, ctl.width + 20, rr.height})
		name_col := focused ? COL_TEXT : with_alpha(COL_TEXT, 215)
		if tab == 0 {
			e := &mods_menu.list[i]
			e.knob = smooth_to(e.knob, e.off ? 0 : 1, 18)
			draw_mod_thumb(e, th)
			draw_t_fit(e.title, tx, rr.y + 14, tw, 20, name_col, focused)
			draw_t_fit(mod_byline(e^, "Mod"), tx, rr.y + 41, tw, 14, COL_MUTED, false)
			draw_t_fit(first_line(e.desc), tx, rr.y + 62, tw, 14, with_alpha(COL_MUTED, 170), false)
			draw_switch(ctl, e.knob, focused)
			if hit do mods_menu_toggle(i)
		} else if tab == MODS_TAB_CONTENT {
			e := &mods_menu.content[i]
			e.knob = smooth_to(e.knob, e.off ? 0 : 1, 18)
			draw_content_thumb(e^, th)
			draw_t_fit(e.title, tx, rr.y + 14, tw, 20, name_col, focused)
			draw_t_fit(content_byline(e^), tx, rr.y + 41, tw, 14, COL_MUTED, false)
			draw_t_fit(e.file, tx, rr.y + 62, tw, 14, with_alpha(COL_MUTED, 170), false)
			draw_switch(ctl, e.knob, focused)
			if hit do mods_menu_content_toggle(i)
		} else {
			p := mods_menu.presets[i]
			active := mods_preset_active(p)
			draw_preset_thumb(p, th)
			draw_t_fit(p.name, tx, rr.y + 14, tw, 20, name_col, focused)
			draw_t_fit(mods_count_label(len(p.mods)), tx, rr.y + 41, tw, 14, COL_MUTED, false)
			if active {
				draw_t("In use", tx, rr.y + 62, 14, COL_ACCENT)
			} else {
				draw_t_fit(first_line(p.desc), tx, rr.y + 62, tw, 14, with_alpha(COL_MUTED, 170), false)
			}
			draw_radio({ctl.x + ctl.width - 30, ctl.y, 30, 30}, active, focused)
			if hit do mods_menu_apply_preset(i)
		}
	}
	draw_scrollbar({r.x + r.width - 6, r.y, 5, r.height - MODS_ROW_GAP}, f32(first^), vis, n, COL_ACCENT)
}

mods_detail_mod :: proc(r: rl.Rectangle, i: int, open: bool) {
	e := &mods_menu.list[i]
	inner := mods_detail_panel(r)
	hero := mods_hero(inner)
	draw_mod_thumb(e, hero)
	y := hero.y + hero.height + 22
	pill_w := mods_pill(e.off ? "OFF" : "ON", inner.x + inner.width, y + 4, e.off ? COL_MUTED : COL_ACCENT)
	draw_t_fit(e.title, inner.x, y, inner.width - pill_w - 16, 30, COL_TEXT, true)
	y += 42
	draw_t_fit(mod_byline(e^, ""), inner.x, y, inner.width, 16, COL_MUTED, false)
	y += 32
	bar_y := inner.y + inner.height - 54
	mods_draw_text_block(e.desc != "" ? e.desc : "No description.", inner.x, y, inner.width, bar_y - 20)
	br := rl.Rectangle{inner.x, bar_y, 260, 54}
	if open && ui_button("mod-toggle", br, e.off ? "Turn On" : "Turn Off", true, true) do mods_menu_toggle(i)
	draw_t_fit(e.path, br.x + br.width + 20, bar_y + 9, inner.width - br.width - 20, 14, COL_MUTED, false)
	note := e.launcher ? "Starts in place of the game  ·  one such mod at a time" : "Changes apply the next time the game starts"
	draw_t_fit(note, br.x + br.width + 20, bar_y + 30, inner.width - br.width - 20, 14, with_alpha(COL_MUTED, 170), false)
}

mods_detail_content :: proc(r: rl.Rectangle, i: int, open: bool) {
	e := &mods_menu.content[i]
	inner := mods_detail_panel(r)
	hero := mods_hero(inner, 0.34)
	draw_content_thumb(e^, hero)
	y := hero.y + hero.height + 22
	pill_w := mods_pill(e.off ? "OFF" : "ON", inner.x + inner.width, y + 4, e.off ? COL_MUTED : COL_ACCENT)
	draw_t_fit(e.title, inner.x, y, inner.width - pill_w - 16, 30, COL_TEXT, true)
	y += 42
	draw_t_fit(content_byline(e^), inner.x, y, inner.width, 16, COL_MUTED, false)
	y += 32
	desc := e.kind == .Update ? "An update of the game. The emulator loads it from this file when the game starts, without installing anything. Turned off, the game starts at its own version (or another update that is on)." : "Downloadable content for the game. The emulator loads it from this file when the game starts, without installing anything. Turned off, the game starts without it."
	bar_y := inner.y + inner.height - 54
	mods_draw_text_block(fmt.tprintf("%s\n\n%s  ·  %s", desc, e.file, fmt_bytes(e.size)), inner.x, y, inner.width, bar_y - 20)
	br := rl.Rectangle{inner.x, bar_y, 260, 54}
	if open && ui_button("content-toggle", br, e.off ? "Turn On" : "Turn Off", true, true) do mods_menu_content_toggle(i)
	draw_t_fit(filepath.dir(e.path), br.x + br.width + 20, bar_y + 9, inner.width - br.width - 20, 14, COL_MUTED, false)
	draw_t_fit("Changes apply the next time the game starts", br.x + br.width + 20, bar_y + 30, inner.width - br.width - 20, 14, with_alpha(COL_MUTED, 170), false)
}

// An update / DLC's picture: its kind written large on the placeholder gradient (dimmed when off).
draw_content_thumb :: proc(e: Content_Entry, r: rl.Rectangle) {
	draw_mod_placeholder("", r)
	label := e.kind == .Update ? "UPDATE" : "DLC"
	size := clamp(r.height * 0.3, 11, 64)
	draw_t_center(label, r.x + r.width * 0.5, r.y + (r.height - size) * 0.5, size, with_alpha(COL_TEXT, 210))
	if e.off do rl.DrawRectangleRec(r, with_alpha(COL_SHADE, 120))
}

mods_detail_preset :: proc(r: rl.Rectangle, i: int, open: bool) {
	p := mods_menu.presets[i]
	active := mods_preset_active(p)
	inner := mods_detail_panel(r)
	hero := mods_hero(inner, 0.34)
	draw_preset_thumb(p, hero)
	y := hero.y + hero.height + 22
	pill_w: f32 = 0
	if active do pill_w = mods_pill("IN USE", inner.x + inner.width, y + 4, COL_ACCENT)
	draw_t_fit(p.name, inner.x, y, inner.width - pill_w - 16, 30, COL_TEXT, true)
	y += 42
	bar_y := inner.y + inner.height - 54
	if p.desc != "" {
		lines := wrap_text(p.desc, 17, inner.width)
		for line in lines[:min(len(lines), 2)] {
			draw_t(line, inner.x, y, 17, with_alpha(COL_TEXT, 220))
			y += 25
		}
		y += 8
	}

	// what it turns on, then what it turns off
	draw_t("TURNS ON", inner.x, y, 13, COL_MUTED)
	y += 24
	ROW :: 46
	if len(p.mods) == 0 {
		draw_t("Nothing: the game as it shipped", inner.x, y + 4, 16, COL_MUTED)
		y += 32
	}
	for name, k in p.mods {
		if y + ROW > bar_y - 40 {
			draw_t(fmt.tprintf("+ %d more", len(p.mods) - k), inner.x, y + 4, 15, COL_MUTED)
			y += 28
			break
		}
		idx := mods_menu_find(p.folder, name)
		th := rl.Rectangle{inner.x, y, (ROW - 8) * 16.0 / 9.0, ROW - 8}
		if idx >= 0 {
			draw_mod_thumb(&mods_menu.list[idx], th, dim = false)
			draw_t_fit(mods_menu.list[idx].title, th.x + th.width + 14, y + 9, inner.width - th.width - 150, 18, COL_TEXT, false)
		} else {
			draw_mod_placeholder(name, th)
			draw_t_fit(name, th.x + th.width + 14, y + 9, inner.width - th.width - 150, 18, COL_MUTED, false)
			draw_t_right("Not installed", inner.x + inner.width, y + 11, 15, COL_WARN)
		}
		y += ROW
	}
	offs := make([dynamic]string, context.temp_allocator)
	for m in mods_menu.list do if m.folder == p.folder && !mods_name_in(p.mods[:], m.name) do append(&offs, m.title)
	if len(offs) > 0 && y + 44 < bar_y - 8 {
		y += 8
		draw_t("TURNS OFF", inner.x, y, 13, COL_MUTED)
		draw_t_fit(strings.join(offs[:], ",  ", context.temp_allocator), inner.x, y + 22, inner.width, 16, with_alpha(COL_TEXT, 200), false)
	}

	br := rl.Rectangle{inner.x, bar_y, 260, 54}
	if open && ui_button("mod-preset", br, active ? "In Use" : "Use Preset", !active, true) && !active do mods_menu_apply_preset(i)
	draw_t_fit("Changes apply the next time the game starts", br.x + br.width + 20, bar_y + 19, inner.width - br.width - 20, 14, with_alpha(COL_MUTED, 170), false)
}

// The details panel; returns its inside.
mods_detail_panel :: proc(r: rl.Rectangle) -> rl.Rectangle {
	draw_panel(r, false, with_alpha(COL_PANEL_SOLID, 236))
	return {r.x + 28, r.y + 28, r.width - 56, r.height - 56}
}

// The 16:9 picture at the top of the details, at most `frac` of their height.
mods_hero :: proc(inner: rl.Rectangle, frac: f32 = 0.45) -> rl.Rectangle {
	hh := min(inner.width * 9 / 16, inner.height * frac)
	return {inner.x, inner.y, inner.width, hh}
}

// Wrapped paragraphs, cut (with "…") at bottom.
mods_draw_text_block :: proc(text: string, x, y, w, bottom: f32) {
	SIZE :: 17
	LINE :: 25
	lines := wrap_text(text, SIZE, w)
	y := y
	for line, k in lines {
		if y + LINE > bottom {
			if k > 0 do draw_t("…", x, y - 6, SIZE, COL_MUTED)
			return
		}
		draw_t(line, x, y, SIZE, with_alpha(COL_TEXT, 215))
		y += LINE
	}
}

// "by Ana  ·  v1.2"; `fallback` when the mod.ini names neither.
mod_byline :: proc(e: Mod_Entry, fallback: string) -> string {
	switch {
	case e.author != "" && e.version != "": return fmt.tprintf("by %s  ·  v%s", e.author, e.version)
	case e.author != "":                    return fmt.tprintf("by %s", e.author)
	case e.version != "":                   return fmt.tprintf("Version %s", e.version)
	}
	return fallback
}

mods_count_label :: proc(n: int) -> string {
	return n == 0 ? "No mods (vanilla)" : n == 1 ? "1 mod" : fmt.tprintf("%d mods", n)
}

first_line :: proc(s: string) -> string {
	if i := strings.index_byte(s, '\n'); i >= 0 do return s[:i]
	return s
}

// A mod's thumbnail (or a placeholder from its name); switched-off mods are dimmed.
draw_mod_thumb :: proc(e: ^Mod_Entry, r: rl.Rectangle, dim := true) {
	if !e.has_thumb {
		draw_mod_placeholder(e.title, r)
	} else {
		draw_texture_cover(e.thumb, r)
		rl.DrawRectangleLinesEx(r, 1, COL_FAINT)
	}
	if dim && e.off do rl.DrawRectangleRec(r, with_alpha(COL_SHADE, 120))
}

draw_mod_placeholder :: proc(name: string, r: rl.Rectangle) {
	rl.DrawRectangleGradientV(i32(r.x), i32(r.y), i32(r.width), i32(r.height), mix_color(COL_PANEL_HI, COL_ACCENT, 0.45), mix_color(COL_PANEL_SOLID, COL_ACCENT, 0.12))
	rl.DrawRectangleLinesEx(r, 1, COL_FAINT)
	if name == "" do return
	size := clamp(r.height * 0.46, 12, 120)
	letter := ascii_upper_first(name)
	draw_t_center(letter, r.x + r.width * 0.5, r.y + (r.height - size) * 0.5, size, with_alpha(COL_TEXT, 200))
}

ascii_upper_first :: proc(s: string) -> string {
	c := s[0]
	if c >= 'a' && c <= 'z' do c -= 32
	if c >= 0x80 do return s[:1] // multi-byte: leave it whole-ish
	return fmt.tprintf("%c", rune(c))
}

// Up to four of the preset's mod thumbnails tiled; its initial when none have one.
draw_preset_thumb :: proc(p: Mod_Preset, r: rl.Rectangle) {
	ids := make([dynamic]int, context.temp_allocator)
	for name in p.mods {
		if idx := mods_menu_find(p.folder, name); idx >= 0 && mods_menu.list[idx].has_thumb do append(&ids, idx)
		if len(ids) == 4 do break
	}
	if len(ids) == 0 {
		draw_mod_placeholder(p.name, r)
		return
	}
	cols := len(ids) >= 3 ? 2 : len(ids)
	rows := len(ids) >= 3 ? 2 : 1
	cw, ch := r.width / f32(cols), r.height / f32(rows)
	for c in 0 ..< cols * rows {
		cell := rl.Rectangle{r.x + f32(c % cols) * cw, r.y + f32(c / cols) * ch, cw, ch}
		if c < len(ids) {
			draw_texture_cover(mods_menu.list[ids[c]].thumb, cell)
		} else {
			draw_mod_placeholder("", cell)
		}
	}
	rl.DrawRectangleLinesEx(r, 1, COL_FAINT)
}

// On / off switch; k = knob position (0 off .. 1 on, eased by the caller).
draw_switch :: proc(r: rl.Rectangle, k: f32, focused: bool) {
	fill := mix_color(COL_PANEL, mix_color(COL_PANEL_HI, COL_ACCENT, 0.75), k)
	draw_glass(r, r.height * 0.5, fill, 0.25 + 0.4 * k, COL_ACCENT, focused ? 0.7 : 0.35 * k, refract = 4)
	d := r.height - 8
	c := rl.Vector2{r.x + 4 + d * 0.5 + (r.width - 8 - d) * k, r.y + r.height * 0.5}
	rl.DrawCircleV({c.x, c.y + 1.5}, d * 0.5, with_alpha(COL_SHADE, 70))
	rl.DrawCircleV(c, d * 0.5, rl.Color{246, 247, 250, 255})
}

// A preset's round "in use" mark (draw_checkbox's radio twin), in box r.
draw_radio :: proc(box: rl.Rectangle, on, focused: bool) {
	size := box.height
	if on {
		draw_glass(box, size * 0.5, mix_color(COL_PANEL_HI, COL_ACCENT, 0.55), 0.6, COL_ACCENT, focused ? 0.7 : 0.4, refract = 4)
		rl.DrawCircleV({box.x + size * 0.5, box.y + size * 0.5}, size * 0.2, COL_TEXT)
	} else {
		draw_glass(box, size * 0.5, COL_PANEL, 0.2, COL_ACCENT, focused ? 0.5 : 0, refract = 4)
	}
}

// A small status pill whose right edge is at `right`; returns its width.
mods_pill :: proc(text: string, right, y: f32, col: rl.Color) -> f32 {
	tw := measure_t(text, 13)
	r := rl.Rectangle{right - tw - 26, y, tw + 26, 26}
	rl.DrawRectangleRounded(r, 1, 8, with_alpha(col, 46))
	rl.DrawRectangleRoundedLinesEx(r, 1, 8, 1.5, with_alpha(col, 190))
	draw_t(text, r.x + 13, y + 6, 13, col)
	return r.width
}

// mods_count for a card, re-read every few seconds (it lists folders: not every frame).
game_mods :: proc(g: ^Game) -> (on, total: int) {
	now := rl.GetTime()
	if g.mods_checked == 0 || now - g.mods_checked > 3 || mods_menu.open {
		g.mods_checked = now
		g.mods_on, g.mods_total = mods_count(g)
	}
	return g.mods_on, g.mods_total
}

// The info panel's "Mods installed" card: a puzzle-piece badge, the count, how to open the menu.
draw_mods_notice :: proc(r: rl.Rectangle, on, total: int) {
	draw_glass(r, 14, mix_color(COL_PANEL_HI, COL_ACCENT, 0.25), 0.35, COL_ACCENT, 0.45, refract = 6)
	c := rl.Vector2{r.x + 32, r.y + r.height * 0.5}
	rl.DrawCircleV(c, 19, on > 0 ? COL_ACCENT : COL_FAINT)
	// puzzle piece: a square with a knob on top and on the right
	rl.DrawRectangleRounded({c.x - 8, c.y - 6, 15, 15}, 0.3, 4, rl.WHITE)
	rl.DrawCircleV({c.x - 0.5, c.y - 7}, 4, rl.WHITE)
	rl.DrawCircleV({c.x + 8, c.y + 1.5}, 4, rl.WHITE)
	tx := r.x + 64
	tw := r.width - 64 - 14
	draw_t_fit(total == 1 ? "Mod installed" : fmt.tprintf("%d mods installed", total), tx, r.y + 12, tw, 18, COL_TEXT, false)
	sub := on == total ? "All on" : on == 0 ? "All off" : fmt.tprintf("%d of %d on", on, total)
	draw_t_fit(fmt.tprintf("%s  ·  X  ›  Mods to manage", sub), tx, r.y + 37, tw, 14, COL_MUTED, false)
}
