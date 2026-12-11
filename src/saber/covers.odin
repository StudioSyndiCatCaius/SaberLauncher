package saber

import "base:runtime"
import "core:c"
import "core:os"
import "core:path/filepath"
import "core:strings"

// Cover collections: the pictures a game instance can switch between (the Cover Browser channel
// downloads them; nothing here knows where they came from).
//
//   _Saber game:  <game>\_Saber\covers\*.png|jpg     active one = saber.ini box=covers\<file>
//                 (box= empty = the game's own box.png, which is never touched)
//   loose ROM:    <rom dir>\covers\<rom stem>\*       active one = copied beside the ROM as
//                 "<rom stem>.<ext>" (the side cover, rom_side_cover); a side cover that was there
//                 first is kept as covers\<stem>\Original.<ext>; `.active` names the copied file
//   discs:        none (read-only media)
//
// Install to Device offers every picture of the collection (device_art_collect) and copies only the
// chosen one: `_Saber\covers` itself stays behind (install_skip).

COVERS_DIR :: "covers"
COVERS_ACTIVE :: ".active" // loose ROMs: name of the collection file the side cover is a copy of

// g's collection folder ("" = none: a disc) (temp). It may not exist yet.
game_covers_dir :: proc(g: ^Game) -> string {
	if g.bios_dir != "" do return ""
	if g.saber_dir != "" do return tjoin({g.saber_dir, COVERS_DIR})
	if g.rom_path != "" {
		stem := filepath.stem(g.rom_path)
		if strings.has_suffix(ascii_lower(stem, context.temp_allocator), ".bin") do stem = filepath.stem(stem) // Game.bin.ecm
		return tjoin({g.rom_path[:max(strings.last_index_any(g.rom_path, `\/`), 0)], COVERS_DIR, stem}) // the ROM's folder
	}
	return ""
}

// The picture g shows now, if it is a file ("" = none / plugin art not on disk).
game_box_on_disk :: proc(g: ^Game) -> string {
	if g.box_file != "" && os.is_file(g.box_file) do return g.box_file
	return ""
}

// Re-reads g's own cover after its files changed (Set_Box): saber.ini box=, else the side cover /
// plugin art via plugins_apply, as a scan would.
game_reload_box :: proc(g: ^Game) {
	unload_tex(&g.box, &g.has_box)
	g.custom_box = false
	delete(g.box_file)
	g.box_file = ""
	if g.saber_dir != "" {
		box := ""
		if text, e := os.read_entire_file(tjoin({g.saber_dir, "saber.ini"}), context.temp_allocator); e == nil {
			box, _ = ini_get(string(text), "box")
		}
		g.box_file = path_join({g.saber_dir, box != "" ? box : "box.png"})
		g.box, g.has_box = load_texture_smooth(g.box_file)
		g.custom_box = g.has_box
		if !g.custom_box && g.disc_serial != "" && g.meta_platform != .None do plugins_apply(g, from_ini = true)
		return
	}
	g.box_file = strings.clone("")
	plugins_apply(g) // a ROM's side cover, else plugin art
}

// Every copy of the game at `root` (Home and GAMES, a multi-disc card's discs too).
games_at_root :: proc(root: string) -> []^Game {
	out := make([dynamic]^Game, context.temp_allocator)
	for list in ([2][]Game{app.drive_games[:], app.library_games[:]}) {
		for &g in list {
			if eq_fold(g.root, root) do append(&out, &g)
			for &d in g.discs do if eq_fold(d.root, root) do append(&out, &d)
		}
	}
	return out[:]
}

copy_small_file :: proc(src, dst: string) -> bool {
	data, e := os.read_entire_file(src, context.temp_allocator)
	if e != nil do return false
	return os.write_entire_file(dst, data) == nil
}

// Makes `path` (a picture in the game's collection folder, or nil / "" = the game's own cover again)
// the cover of the game at `root`. Returns ok, or "" + why.
game_set_cover :: proc(root, path: string) -> string {
	games := games_at_root(root)
	if len(games) == 0 do return "That game isn't in the library or on a drive any more"
	g := games[0]
	dir := game_covers_dir(g)
	if dir == "" do return "This game's cover can't be changed (a disc)"
	if path != "" && (!path_inside(path, dir) || !os.is_file(path)) do return "The picture must be in the game's covers folder"
	if g.saber_dir != "" {
		ini := tjoin({g.saber_dir, "saber.ini"})
		text := ""
		if old, e := os.read_entire_file(ini, context.temp_allocator); e == nil do text = string(old)
		rel := ""
		if path != "" do rel = tjoin({COVERS_DIR, filepath.base(path)})
		if os.write_entire_file(ini, ini_set(text, "box", rel)) != nil do return "Couldn't write the game's saber.ini"
	} else {
		os.make_directory_all(dir)
		marker := tjoin({dir, COVERS_ACTIVE})
		side := rom_side_cover(g.rom_path)
		if side != "" {
			// the player's own picture: keep it in the collection before it is replaced
			if !os.exists(marker) {
				keep := tjoin({dir, strings.concatenate({"Original", ascii_lower(filepath.ext(side), context.temp_allocator)}, context.temp_allocator)})
				if !os.exists(keep) && !copy_small_file(side, keep) do return "Couldn't keep the ROM's own picture"
			}
			if os.remove(side) != nil do return "Couldn't replace the picture beside the ROM"
		}
		if path != "" {
			base := g.rom_path[:len(g.rom_path) - len(filepath.ext(g.rom_path))]
			if has_ext(g.rom_path, ".ecm") do base = base[:len(base) - len(filepath.ext(base))]
			dst := strings.concatenate({base, ascii_lower(filepath.ext(path), context.temp_allocator)}, context.temp_allocator)
			if !copy_small_file(path, dst) do return "Couldn't copy the picture beside the ROM"
			_ = os.write_entire_file(marker, transmute([]u8)filepath.base(path))
		} else {
			// back to the player's own picture, if there was one
			for ext in ([]string{".png", ".jpg", ".jpeg"}) {
				keep := tjoin({dir, strings.concatenate({"Original", ext}, context.temp_allocator)})
				if !os.exists(keep) do continue
				base := g.rom_path[:len(g.rom_path) - len(filepath.ext(g.rom_path))]
				copy_small_file(keep, strings.concatenate({base, ext}, context.temp_allocator))
				break
			}
			os.remove(marker)
		}
	}
	for x in games do game_reload_box(x)
	return ""
}

// Set_Box(root, path | nil) -> true | nil, err
// root = a game's `root` (Library_Games / Drive_Games); path = a picture inside its `covers` folder,
// nil = its own cover again. Generic: what the picture is and where it came from is the caller's.
lua_set_box :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	path := lua_type(L, 2) == LUA_TSTRING ? lua_string(L, 2) : ""
	if err := game_set_cover(lua_string(L, 1), path); err != "" do return lua_fail(L, err)
	lua_pushboolean(L, 1)
	return 1
}

// Drive_Games() -> every game on Home (inserted discs, drive ROMs, _Saber games on drives): the
// Disc_Games table plus `saber` and `disc`, like Library_Games.
lua_drive_games :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	lua_createtable(L, 0, 0)
	i: i64 = 1
	push :: proc(L: ^lua_State, g: ^Game, i: ^i64) {
		push_game_table(L, g)
		push_field(L, "saber", g.saber_dir)
		lua_pushinteger(L, i64(g.disc_n))
		lua_setfield(L, -2, "disc")
		lua_rawseti(L, -2, i^)
		i^ += 1
	}
	for &g in app.drive_games {
		if g.bios_dir != "" do continue
		push(L, &g, &i)
		for &d in g.discs do push(L, &d, &i)
	}
	return 1
}

