package saber

import "base:runtime"
import "core:bytes"
import "core:c"
import "core:compress/zlib"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:unicode/utf8"
import mz "../minizip"
import rl "vendor:raylib"
import "platforms"

// Lua plugins: every APP/plugins/<name>/plugin.lua (plus optional icon.png) is run in its own Lua state and must return a table.
//
//   return {
//     name     = "PlayStation Info",   -- shown in logs/UI
//     platform = "ps1",                -- optional: only consulted for games of this platform
//     system   = { name=, manufacturer=, released= },        -- optional platform facts
//     games    = { ["SLUS-00892"] = { title=, year=, developer=, publisher=, genre=, disc=, discs= } },
//     on_game  = function(game) return { ...same fields as a games entry... } end,  -- optional
//     actions  = { id = { name=, description=, online=, Do=function() end } },  -- Plugins tab
//     game_actions = function(game) return { { name=, Do=function() end } } end,  -- a card's actions menu (plugin_hooks.odin)
//     settings = { ... }, on_disc = function(game) end   -- see plugin_hooks.odin
//   on_game / games entries may also return box = "<image path>" (cover art).
//   }
//
// `game` passed to on_game: { serial, platform, label, title }.
// Lua API: saber.log(msg), saber.version, plus globals PLUGIN_DIR, SAVE_DIR (APP/savedata/plugins/<folder>/, for the plugin's data), Dialog_Info / Dialog_Process / Dialog_Menu (plugin_dialogs.odin), UI_Open / UI_SearchBar / UI_Grid... + Play_Rom (plugin_ui.odin), Online / Http_Get / Http_Download / Http_Pending (online.odin). Errors go to APP/plugins/plugins.log.
// Earlier sources win: games table first, then on_game, plugins in file-name order.

Plugin :: struct {
	name:        string,
	file:        string, // folder name
	dir:         string,
	icon:        rl.Texture2D, // dir/icon.png
	has_icon:    bool,
	platform:    string,
	version:     string,
	author:      string,
	description: string,
	game_count:  int,
	system:      [dynamic]Meta_Line, // string/number fields of the `system` table
	actions:     [dynamic]Plugin_Action,
	settings:    [dynamic]Plugin_Setting,
	L:           ^lua_State, // nil = turned off (not loaded this run)
	enabled:     bool,       // the saved choice; differs from L != nil until Saber restarts
	downloaded:  bool,       // installed by the plugin store (plugin_is_downloaded)
}

// An entry of the plugin's `actions` table: id = { name=, description=, Do=function() }.
// `Do` (or `run`) may return a string, shown as the status message.
Plugin_Action :: struct {
	id:          string,
	name:        string,
	description: string,
	runnable:    bool,
	fn:          cstring, // "Do" (or the older "run")
	online:      bool,    // needs Online Mode; disabled while it's off
}

Meta_Line :: struct {
	label: string,
	value: string,
}

plugins: [dynamic]Plugin
plugin_log: ^os.File

// Loads APP/plugins, then every folder in Saber.ini `plugin_dirs=` (';'-separated, relative
// to the exe). A plugin whose folder name was already loaded from an earlier directory is skipped.
plugins_init :: proc() {
	dir := path_join({app.exe_dir, "plugins"})
	os.make_directory_all(dir)
	if f, ferr := os.open(tjoin({dir, "plugins.log"}), {.Write, .Create, .Trunc}); ferr == nil do plugin_log = f
	dirs := plugin_dir_list()
	loaded := make(map[string]bool, allocator = context.temp_allocator)
	for d in dirs {
		fis, err := os.read_all_directory_by_path(d, context.allocator)
		if err != nil {
			plugin_logf("plugin_dirs: can't read %s", d)
			continue
		}
		defer os.file_info_slice_delete(fis, context.allocator)
		slice.sort_by(fis, proc(a, b: os.File_Info) -> bool { return ascii_lower(a.name, context.temp_allocator) < ascii_lower(b.name, context.temp_allocator) })
		for fi in fis {
			if fi.type != .Directory do continue
			main := path_join({fi.fullpath, "plugin.lua"})
			if !os.exists(main) do continue
			key := ascii_lower(fi.name, context.temp_allocator)
			if loaded[key] {
				plugin_logf("%s: skipped, a plugin named %s is already loaded", fi.fullpath, fi.name)
				continue
			}
			loaded[key] = true
			if plugin_disabled(fi.name) {
				p := Plugin{name = strings.clone(fi.name), file = strings.clone(fi.name), dir = strings.clone(fi.fullpath)}
				p.icon, p.has_icon = load_texture_smooth(tjoin({fi.fullpath, "icon.png"}), 256)
				plugin_check_downloaded(&p)
				append(&plugins, p)
				plugin_logf("%s: turned off", fi.name)
				continue
			}
			plugin_load(main, fi.name, fi.fullpath)
		}
	}
	plugin_logf("%d plugin(s) loaded", len(plugins))
}

// APP/plugins, then the Saber.ini `plugin_dirs=` folders (temp allocated).
plugin_dir_list :: proc() -> []string {
	dirs := make([dynamic]string, context.temp_allocator)
	append(&dirs, path_join({app.exe_dir, "plugins"}))
	for d in strings.split(app.settings.plugin_dirs, ";", context.temp_allocator) {
		d := strings.trim(strings.trim_space(d), `"`)
		if d == "" do continue
		append(&dirs, filepath.is_abs(d) ? d : path_join({app.exe_dir, d}))
	}
	return dirs[:]
}

plugin_disabled :: proc(file: string) -> bool {
	for name in strings.split(app.settings.plugins_off, ";", context.temp_allocator) {
		if eq_fold(strings.trim_space(name), file) do return true
	}
	return false
}

// Saves the on/off choice; it takes effect when Saber restarts.
plugin_set_enabled :: proc(p: ^Plugin, on: bool) {
	p.enabled = on
	off := make([dynamic]string, context.temp_allocator)
	for &q in plugins do if !q.enabled do append(&off, q.file)
	delete(app.settings.plugins_off)
	app.settings.plugins_off = strings.join(off[:], ";")
	save_settings()
	if on == (p.L != nil) {
		set_status("%s %s", p.name, on ? "on" : "off")
	} else {
		set_status("%s turns %s after Saber restarts (Settings > Restart Saber)", p.name, on ? "on" : "off")
	}
}

plugins_shutdown :: proc() {
	for &d in plugin_dialogs do dialog_free(&d)
	clear(&plugin_dialogs)
	for p in plugins {
		if p.L != nil do plugin_view_forget(p.L)
		if p.L != nil do lua_close(p.L)
		if p.has_icon do rl.UnloadTexture(p.icon)
	}
	clear(&plugins)
	if plugin_log != nil do os.close(plugin_log)
	plugin_log = nil
}

plugin_logf :: proc(format: string, args: ..any) {
	if plugin_log == nil do return
	fmt.fprintfln(plugin_log, format, ..args)
}

// The globals Saber gives every plugin (besides `saber`, PLUGIN_DIR and SABER_DIR).
PLUGIN_API := [?]struct {
	name: cstring,
	fn:   lua_CFunction,
} {
	{"Dialog_Info", lua_dialog_info},
	{"Dialog_Process", lua_dialog_process},
	{"Dialog_Menu", lua_dialog_menu},
	{"Setting", lua_setting},
	{"Plugins_GetSetting", lua_plugins_get_setting},
	{"Set_Art", lua_set_art},
	{"Set_Platform_Icon", lua_set_platform_icon},
	{"Disc_Games", lua_disc_games},
	{"Library_Games", lua_library_games},
	{"Drive_Games", lua_drive_games},
	{"Set_Box", lua_set_box},
	{"List_Dir", lua_list_dir},
	{"Unzip", lua_unzip},
	{"Online", lua_online},
	{"Http_Get", lua_http_get},
	{"Http_Download", lua_http_download},
	{"Http_Pending", lua_http_pending},
	{"Ws_Exchange", lua_ws_exchange},
	{"Register_App", lua_register_app},
	{"Unregister_App", lua_unregister_app},
	{"UI_Open", lua_ui_open},
	{"UI_Close", lua_ui_close},
	{"UI_Title", lua_ui_title},
	{"UI_Text", lua_ui_text},
	{"UI_SearchBar", lua_ui_search_bar},
	{"UI_Grid", lua_ui_grid},
	{"UI_Hints", lua_ui_hints},
	{"UI_Button", lua_ui_button},
	{"UI_Tabs", lua_ui_tabs},
	{"UI_Sidebar", lua_ui_sidebar},
	{"UI_Image", lua_ui_image},
	{"UI_Progress", lua_ui_progress},
	{"UI_Back", lua_ui_back},
	{"Download", lua_download},
	{"Download_Status", lua_download_status},
	{"Download_Cancel", lua_download_cancel},
	{"Batch_Download", lua_batch_download},
	{"Batch_Status", lua_batch_status},
	{"Batch_Cancel", lua_batch_cancel},
	{"Json_Decode", lua_json_decode},
	{"Inflate", lua_inflate},
	{"Make_Dir", lua_make_dir},
	{"List_Dirs", lua_list_dirs},
	{"Exists", lua_exists},
	{"Rescan_Library", lua_rescan_library},
	{"Rescan_Channels", lua_rescan_channels},
	{"Remove_Dir", lua_remove_dir},
	{"Open_Url", lua_open_url},
	{"Clipboard", lua_clipboard},
	{"Play_Rom", lua_play_rom},
	{"Ini_Get", lua_ini_get},
	{"Ini_Set", lua_ini_set},
	{"Send_Keys", lua_send_keys},
	{"Link_Dir", lua_link_dir},
	{"Link_Target", lua_link_target},
	{"Unlink_Dir", lua_unlink_dir},
	{"Link_File", lua_link_file},
	{"Run", lua_run},
	{"Run_Status", lua_run_status},
	{"Ensure_Memory", lua_ensure_memory},
	{"Set_Env", lua_set_env},
	{"VirtualCursor_SetEnabled", lua_vcursor_set_enabled},
	{"VirtualCursor_IsEnabled", lua_vcursor_is_enabled},
}

lua_set_global_string :: proc(L: ^lua_State, name: cstring, value: string) {
	lua_pushstring(L, text_cs(value))
	lua_setglobal(L, name)
}

// A fresh Lua state with the plugin API (plus the channel API and globals for a channel) that ran
// `script`: its returned table is left on the stack. nil + the error when it failed (state closed).
lua_saber_state :: proc(script, dir: string, channel := false, save_kind := "") -> (L: ^lua_State, err: string) {
	L = lua_new_state()
	luaL_openlibs(L)
	lua_createtable(L, 0, 4)
	lua_pushcclosure(L, lua_saber_log, 0)
	lua_setfield(L, -2, "log")
	push_field(L, "version", saber_version())
	lua_setglobal(L, "saber")
	lua_set_global_string(L, "PLUGIN_DIR", dir)
	lua_set_global_string(L, "SABER_DIR", app.exe_dir)
	lua_set_global_string(L, "GAMES_DIR", app.games_dir)
	lua_set_global_string(L, "ROMS_DIR", app.roms_dir)
	save := save_kind != "" ? tjoin({app.exe_dir, "savedata", save_kind, filepath.base(strings.trim_right(dir, "/\\"))}) : save_dir(dir, channel)
	os.make_directory_all(save)
	lua_set_global_string(L, "SAVE_DIR", save)
	for f in PLUGIN_API do lua_register(L, f.name, f.fn)
	if channel {
		lua_set_global_string(L, "CHANNEL_DIR", dir)
		lua_set_global_string(L, "WALLPAPER_DIR", theme.bkg_dir)
		lua_set_global_string(L, "MUSIC_DIR", theme.bgm_dir)
		lua_set_global_string(L, "THEMES_DIR", themes_dir_make())
		for f in CHANNEL_API do lua_register(L, f.name, f.fn)
		if luaL_loadbufferx(L, raw_data(GUI_LUA), c.size_t(len(GUI_LUA)), "=gui.lua", nil) != LUA_OK || lua_pcall(L, 0, 0, 0) != LUA_OK {
			channel_logf("gui.lua: %s", lua_string(L, -1))
			lua_pop(L, 1)
		}
	}
	if luaL_loadfilex(L, text_cs(script), nil) != LUA_OK || lua_pcall(L, 0, 1, 0) != LUA_OK {
		err = strings.clone(lua_string(L, -1), context.temp_allocator)
	} else if lua_type(L, -1) != LUA_TTABLE {
		err = fmt.tprintf("%smust return a table", channel ? "channel.lua " : "")
	}
	if err != "" {
		lua_close(L)
		return nil, err
	}
	return L, ""
}

plugin_load :: proc(path, file, dir: string) {
	L, err := lua_saber_state(path, dir)
	if L == nil {
		plugin_logf("%s: %s", file, err)
		return
	}
	lua_setglobal(L, "PLUGIN")

	p := Plugin{L = L, enabled = true, file = strings.clone(file), dir = strings.clone(dir)}
	p.icon, p.has_icon = load_texture_smooth(tjoin({dir, "icon.png"}), 256)
	lua_getglobal(L, "PLUGIN")
	p.name = strings.clone(lua_field_string(L, -1, "name"))
	if p.name == "" do p.name = strings.clone(file)
	p.platform = ascii_lower(lua_field_string(L, -1, "platform"))
	p.version = strings.clone(lua_field_string(L, -1, "version"))
	p.author = strings.clone(lua_field_string(L, -1, "author"))
	p.description = strings.clone(lua_field_string(L, -1, "description"))
	if lua_getfield(L, -1, "system") == LUA_TTABLE {
		for key in lua_table_keys(L) {
			v := lua_field_string(L, -1, text_cs(key))
			if v != "" do append(&p.system, Meta_Line{strings.clone(key), strings.clone(v)})
		}
	}
	lua_pop(L, 1)
	if lua_getfield(L, -1, "games") == LUA_TTABLE {
		lua_pushnil(L)
		for lua_next(L, -2) != 0 {
			p.game_count += 1
			lua_pop(L, 1)
		}
	}
	lua_pop(L, 1)
	if lua_getfield(L, -1, "actions") == LUA_TTABLE {
		for key in lua_table_keys(L) {
			a := Plugin_Action{id = strings.clone(key)}
			ckey := text_cs(key)
			if lua_getfield(L, -1, ckey) == LUA_TTABLE {
				a.name = strings.clone(lua_field_string(L, -1, "name"))
				if lua_getfield(L, -1, "online") == LUA_TBOOLEAN do a.online = lua_toboolean(L, -1) != 0
				lua_pop(L, 1)
				a.description = strings.clone(lua_field_string(L, -1, "description"))
				a.fn = "Do"
				if lua_getfield(L, -1, "Do") != LUA_TFUNCTION {
					lua_pop(L, 1)
					a.fn = "run"
					lua_getfield(L, -1, "run")
				}
				a.runnable = lua_type(L, -1) == LUA_TFUNCTION
				lua_pop(L, 1)
			}
			lua_pop(L, 1)
			if a.name == "" do a.name = a.id
			append(&p.actions, a)
		}
	}
	lua_pop(L, 1)
	plugin_load_settings(&p)
	lua_pop(L, 1)
	plugin_check_downloaded(&p)
	append(&plugins, p)
	plugin_logf("loaded %s (%s)", p.name, file)
}

// Sorted string keys of the table on top of the stack.
lua_table_keys :: proc(L: ^lua_State) -> []string {
	keys := make([dynamic]string, context.temp_allocator)
	lua_pushnil(L)
	for lua_next(L, -2) != 0 {
		if lua_type(L, -2) == LUA_TSTRING do append(&keys, strings.clone(lua_string(L, -2), context.temp_allocator))
		lua_pop(L, 1)
	}
	slice.sort(keys[:])
	return keys[:]
}

// Calls PLUGIN.actions[id].run(); returns its message (or the Lua error).
plugin_run_action :: proc(p: ^Plugin, a: ^Plugin_Action) -> string {
	if a.online && !online_enabled() do return fmt.tprintf("\"%s\" needs Online Mode (Settings)", a.name)
	if !a.runnable do return fmt.tprintf("%s: \"%s\" isn't implemented yet", p.name, a.name)
	L := p.L
	top := lua_gettop(L)
	defer lua_settop(L, top)
	lua_getglobal(L, "PLUGIN")
	lua_getfield(L, -1, "actions")
	lua_getfield(L, -1, text_cs(a.id))
	lua_getfield(L, -1, a.fn)
	if lua_pcall(L, 0, 1, 0) != LUA_OK {
		msg := lua_string(L, -1)
		plugin_logf("%s: %s: %s", p.name, a.id, msg)
		return fmt.tprintf("%s failed: %s", a.name, msg)
	}
	if lua_type(L, -1) == LUA_TSTRING do return strings.clone(lua_string(L, -1), context.temp_allocator)
	if plugin_dialog_open() do return "" // the action opened a dialog; it reports for itself
	return fmt.tprintf("%s: done", a.name)
}

lua_saber_log :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	plugin_logf("[lua] %s", lua_string(L, 1))
	return 0
}

saber_version :: proc() -> string {
	data, err := os.read_entire_file(tjoin({app.exe_dir, "version.ini"}), context.temp_allocator)
	if err != nil do return "dev"
	if v, ok := ini_get(string(data), "version"); ok do return v
	return strings.trim_space(string(data))
}

// t[key] (t at idx) as a number, `def` when it isn't one; the stack is left as it was.
lua_field_num :: proc(L: ^lua_State, idx: c.int, key: cstring, def: f64) -> f64 {
	v := def
	if lua_getfield(L, idx, key) == LUA_TNUMBER do v = lua_tonumberx(L, -1, nil)
	lua_pop(L, 1)
	return v
}

lua_field_bool :: proc(L: ^lua_State, idx: c.int, key: cstring) -> bool {
	lua_getfield(L, idx, key)
	defer lua_pop(L, 1)
	return lua_toboolean(L, -1) != 0
}

// Reads t[key] as a string (numbers are formatted) from the table at idx; "" if missing.
lua_field_string :: proc(L: ^lua_State, idx: c.int, key: cstring) -> string {
	t := lua_getfield(L, idx, key)
	defer lua_pop(L, 1)
	if t == LUA_TSTRING || t == LUA_TNUMBER {
		if t == LUA_TNUMBER {
			n := lua_tonumberx(L, -1, nil)
			if n == f64(i64(n)) do return fmt.tprintf("%d", i64(n))
		}
		return strings.clone(lua_string(L, -1), context.temp_allocator)
	}
	return ""
}

// Fields a plugin can fill, in display order.
GAME_META_FIELDS := [?]struct{ key: cstring, label: string } {
	{"developer", "Developer"},
	{"publisher", "Publisher"},
	{"year", "Released"},
	{"genre", "Genre"},
	{"players", "Players"},
	{"region", "Region"},
}

Game_Meta :: struct {
	title:    string,
	box:      string, // cover image path
	disc:     string,
	discs:    string,
	system:   string,
	fields:   [len(GAME_META_FIELDS)]string,
}

// Copies the fields of the table on top of the stack into `m`, keeping values already set.
read_game_meta :: proc(L: ^lua_State, m: ^Game_Meta) {
	fill :: proc(dst: ^string, v: string) {
		if dst^ == "" && v != "" do dst^ = v
	}
	fill(&m.title, lua_field_string(L, -1, "title"))
	fill(&m.box, lua_field_string(L, -1, "box"))
	fill(&m.disc, lua_field_string(L, -1, "disc"))
	fill(&m.discs, lua_field_string(L, -1, "discs"))
	for f, i in GAME_META_FIELDS do fill(&m.fields[i], lua_field_string(L, -1, f.key))
}

// Fills title / tags / info of a disc game from the plugins.
// from_ini: a _Saber game; its own title, tags and box art win over the plugins'.
plugins_apply :: proc(g: ^Game, from_ini := false) {
	if scan_deferred {
		// Lua lives on the main thread; game_finish_scan runs this later
		g.pending_apply = true
		g.pending_from_ini = from_ini
		return
	}
	plat := RETRO_PLATFORM_DIR[g.meta_platform]
	m: Game_Meta
	for &p in plugins {
		if p.L == nil || (p.platform != "" && p.platform != plat) do continue
		L := p.L
		top := lua_gettop(L)
		lua_getglobal(L, "PLUGIN")

		if lua_getfield(L, -1, "system") == LUA_TTABLE && m.system == "" {
			name := lua_field_string(L, -1, "name")
			maker := lua_field_string(L, -1, "manufacturer")
			year := lua_field_string(L, -1, "released")
			switch {
			case name == "":
			case maker != "" && year != "": m.system = fmt.tprintf("%s (%s, %s)", name, maker, year)
			case maker != "":               m.system = fmt.tprintf("%s (%s)", name, maker)
			case:                           m.system = name
			}
		}
		lua_pop(L, 1)

		if lua_getfield(L, -1, "games") == LUA_TTABLE {
			key := text_cs(g.disc_serial)
			if lua_getfield(L, -1, key) == LUA_TTABLE do read_game_meta(L, &m)
			lua_pop(L, 1)
		}
		lua_pop(L, 1)

		if lua_getfield(L, -1, "on_game") == LUA_TFUNCTION {
			lua_createtable(L, 0, 4)
			push_field(L, "serial", g.disc_serial)
			push_field(L, "platform", plat)
			push_field(L, "label", g.drive_label)
			push_field(L, "title", g.title)
			push_rom_fields(L, g)
			if lua_pcall(L, 1, 1, 0) != LUA_OK {
				plugin_logf("%s: on_game: %s", p.name, lua_string(L, -1))
			} else if lua_type(L, -1) == LUA_TTABLE {
				read_game_meta(L, &m)
			}
		}
		lua_settop(L, top)
	}

	// a picture named like the ROM beside it ("Game.gba" + "Game.png") beats plugin art
	if side := rom_side_cover(g.rom_path); side != "" {
		if !g.custom_box || g.box_file != side do game_set_box(g, side)
		g.custom_box = true
	} else if m.box != "" && os.exists(m.box) && !g.custom_box {
		game_set_box(g, m.box)
	}
	if !from_ini {
		if m.title != "" {
			delete(g.title)
			g.title = strings.clone(m.title)
		}
		tags := make([dynamic]string, context.temp_allocator)
		append(&tags, RETRO_PLATFORM_NAME[g.meta_platform])
		if year := m.fields[2]; year != "" do append(&tags, year)
		if m.disc != "" && m.discs != "" && m.discs != "1" do append(&tags, fmt.tprintf("Disc %s of %s", m.disc, m.discs))
		if g.rom_path == "" do append(&tags, g.disc_serial)
		delete(g.tags)
		g.tags = strings.join(tags[:], "  ·  ")
	}

	// plugin game data (disc=, discs=) knows physical discs that carry no name hint
	if g.disc_tag == "" do game_set_disc(g, atoi_or0(m.disc), atoi_or0(m.discs))

	clear(&g.info)
	for f, i in GAME_META_FIELDS {
		if m.fields[i] != "" do append(&g.info, Meta_Line{f.label, strings.clone(m.fields[i])})
	}
	if m.system != "" do append(&g.info, Meta_Line{"System", strings.clone(m.system)})
	if g.rom_path == "" {
		append(&g.info, Meta_Line{"Serial", strings.clone(g.disc_serial)})
	} else {
		append(&g.info, Meta_Line{"File", strings.clone(filepath.base(g.rom_path))})
		if g.rom_crc != "" do append(&g.info, Meta_Line{"CRC32", strings.clone(g.rom_crc)})
		if g.rom_crc == "" && g.disc_serial != g.rom_name do append(&g.info, Meta_Line{"Serial", strings.clone(g.disc_serial)}) // disc image
	}
}

push_field :: proc(L: ^lua_State, key: cstring, value: string) {
	lua_pushstring(L, text_cs(value))
	lua_setfield(L, -2, key)
}

// ======== plugin_hooks ========

// Plugin settings, the disc-inserted hook, and the art / game / file globals.
//
// Settings (declared by the plugin, saved to APP/savedata/plugins/<folder>/settings.ini, edited on the Plugins tab):
//   settings = {
//     auto  = { name = "Download on disc insert", description = "...", type = "boolean", default = true, order = 1 },
//     style = { name = "Cover style", type = "enum", options = { "Flat", "3D" }, default = 1 },  -- index or text
//   }
//   Setting("style") -> "Flat"      Plugins_GetSetting("EasyGameCovers", "auto") -> true
//   ("bool"/"boolean" and "choice"/"enum" are both accepted)
//
// Hooks:   on_disc = function(game) end           -- a disc (or identified _Saber game) appeared; also at startup
//          on_scan = function(games) end          -- after every drive scan: all identified games present now
//          on_online = function(enabled) end      -- Online Mode switched
//          on_setting = function(key, value) end  -- one of this plugin's settings changed
//          game = { serial, platform, title, label, letter, root, kind = "disc" | "folder" }
// Globals: Set_Art(serial, path)           -- use `path` as the cover of every game with that serial (nil clears)
//          Disc_Games()                    -> array of game tables for the discs inserted right now
//          List_Dir(path)                  -> array of file names (relative paths = the plugin's folder)

Plugin_Setting_Kind :: enum {
	Bool,
	Choice,
}

Plugin_Setting :: struct {
	key:         string,
	name:        string,
	description: string,
	kind:        Plugin_Setting_Kind,
	options:     [dynamic]string, // Choice
	value:       int,             // Bool: 0/1, Choice: option index
	order:       int,
}

// Reads PLUGIN.settings (table on top of the stack is PLUGIN) and the saved values.
plugin_load_settings :: proc(p: ^Plugin) {
	L := p.L
	if lua_getfield(L, -1, "settings") != LUA_TTABLE {
		lua_pop(L, 1)
		return
	}
	for key in lua_table_keys(L) {
		ckey := text_cs(key)
		if lua_getfield(L, -1, ckey) != LUA_TTABLE {
			lua_pop(L, 1)
			continue
		}
		s := Plugin_Setting{key = strings.clone(key)}
		s.name = strings.clone(lua_field_string(L, -1, "name"))
		if s.name == "" do s.name = strings.clone(key)
		s.order = strconv.parse_int(lua_field_string(L, -1, "order")) or_else 0
		s.description = strings.clone(lua_field_string(L, -1, "description"))
		kind := ascii_lower(lua_field_string(L, -1, "type"), context.temp_allocator)
		if kind == "choice" || kind == "enum" {
			s.kind = .Choice
			if lua_getfield(L, -1, "options") == LUA_TTABLE {
				for i in 1 ..= int(lua_rawlen(L, -1)) {
					lua_rawgeti(L, -1, i64(i))
					append(&s.options, strings.clone(lua_string(L, -1)))
					lua_pop(L, 1)
				}
			}
			lua_pop(L, 1)
			if len(s.options) == 0 do append(&s.options, strings.clone("-"))
			// default: option text, or a 1-based option index
			lua_getfield(L, -1, "default")
			if lua_type(L, -1) == LUA_TNUMBER {
				s.value = clamp(int(lua_tonumberx(L, -1, nil)) - 1, 0, len(s.options) - 1)
			} else {
				def := lua_string(L, -1)
				for o, i in s.options do if o == def do s.value = i
			}
			lua_pop(L, 1)
		} else {
			lua_getfield(L, -1, "default")
			s.value = lua_toboolean(L, -1) != 0 ? 1 : 0
			lua_pop(L, 1)
		}
		lua_pop(L, 1)
		append(&p.settings, s)
	}
	lua_pop(L, 1)
	slice.sort_by(p.settings[:], proc(a, b: Plugin_Setting) -> bool {
		if a.order != b.order do return a.order < b.order
		return a.key < b.key
	})

	settings_path := tjoin({save_dir(p.dir), "settings.ini"})
	if old := tjoin({p.dir, "settings.ini"}); !os.exists(settings_path) && os.exists(old) {
		os.make_directory_all(save_dir(p.dir))
		_ = os.rename(old, settings_path) // pre-savedata location
	}
	data, err := os.read_entire_file(settings_path, context.temp_allocator)
	if err != nil do return
	for &s in p.settings {
		v, found := ini_get(string(data), s.key)
		if !found do continue
		switch s.kind {
		case .Bool: s.value = v == "1" || eq_fold(v, "true") ? 1 : 0
		case .Choice:
			for o, i in s.options do if o == v do s.value = i
		}
	}
}

setting_value_label :: proc(s: ^Plugin_Setting) -> string {
	switch s.kind {
	case .Bool:   return s.value != 0 ? "On" : "Off"
	case .Choice: return s.options[s.value]
	}
	return ""
}

plugin_change_setting :: proc(p: ^Plugin, s: ^Plugin_Setting, step: int) {
	switch s.kind {
	case .Bool:   s.value = 1 - s.value
	case .Choice: s.value = cycle(s.value, step, len(s.options))
	}
	sb := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&sb, "[settings]\n")
	for &o in p.settings do fmt.sbprintf(&sb, "%s=%s\n", o.key, o.kind == .Bool ? (o.value != 0 ? "1" : "0") : o.options[o.value])
	os.make_directory_all(save_dir(p.dir))
	_ = os.write_entire_file(tjoin({save_dir(p.dir), "settings.ini"}), strings.to_string(sb))
	sfx_click()
	changed_setting = s
	plugin_call_hook(p, "on_setting", 2, proc(L: ^lua_State) {
		s := changed_setting
		lua_pushstring(L, text_cs(s.key))
		switch s.kind {
		case .Bool:   lua_pushboolean(L, c.int(s.value))
		case .Choice: lua_pushstring(L, text_cs(s.options[s.value]))
		}
	})
}

// Setting(key) -> bool / string / nil, for the calling plugin
lua_setting :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	return push_setting(L, plugin_for_state(L), lua_string(L, 1))
}

// Plugins_GetSetting(plugin, key): plugin = folder name or display name
lua_plugins_get_setting :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	name := lua_string(L, 1)
	for &p in plugins {
		if eq_fold(p.file, name) || eq_fold(p.name, name) do return push_setting(L, &p, lua_string(L, 2))
	}
	lua_pushnil(L)
	return 1
}

push_setting :: proc(L: ^lua_State, p: ^Plugin, key: string) -> c.int {
	if p != nil {
		for &s in p.settings {
			if s.key != key do continue
			switch s.kind {
			case .Bool:   lua_pushboolean(L, c.int(s.value))
			case .Choice: lua_pushstring(L, text_cs(s.options[s.value]))
			}
			return 1
		}
	}
	lua_pushnil(L)
	return 1
}

// ---------------------------------------------------------------------------
// Discs

push_game_table :: proc(L: ^lua_State, g: ^Game) {
	lua_createtable(L, 0, 5)
	push_field(L, "serial", g.disc_serial)
	push_field(L, "platform", RETRO_PLATFORM_DIR[g.meta_platform])
	push_field(L, "title", g.title)
	push_field(L, "label", g.drive_label)
	push_field(L, "letter", g.disc_letter != 0 ? fmt.tprintf("%c", g.disc_letter) : "")
	push_field(L, "root", g.root)
	// folder = a _Saber game on a drive, rom = a ROM file on a drive
	push_field(L, "kind", g.rom_path != "" ? "rom" : g.platform != .None ? "disc" : "folder")
	push_rom_fields(L, g)
	// cover collection (covers.odin): its folder ("" = a disc, none) and the picture shown now ("" = none on disk)
	push_field(L, "covers", game_covers_dir(g))
	push_field(L, "box", game_box_on_disk(g))
	// PC games: the exe's file name (saber.ini exe=, "swkotor2.exe"), what mods' gameids.txt name them by
	if game_is_pc(g) do push_field(L, "exe", filepath.base(strings.trim_space(g.exe_name)))
}

// ROMs: file = file name without extension, crc = CRC32 hex ("" when not hashed), rom = full path
push_rom_fields :: proc(L: ^lua_State, g: ^Game) {
	if g.rom_path == "" do return
	push_field(L, "rom", g.rom_path)
	push_field(L, "file", g.rom_name)
	push_field(L, "crc", g.rom_crc)
}

seen_discs: [dynamic]string // "F:SLUS-00892" of the discs present at the last scan

// Calls on_disc for every disc that wasn't there at the previous scan.
plugins_discs_changed :: proc() {
	now := make([dynamic]string, context.temp_allocator)
	for &g in app.drive_games {
		if !game_identified(&g) do continue
		key := fmt.tprintf("%s|%s", g.root, g.disc_serial)
		append(&now, key)
		if slice.contains(seen_discs[:], key) do continue
		plugin_logf("disc inserted: %s (%s)", g.title, key)
		plat := RETRO_PLATFORM_DIR[g.meta_platform]
		hook_game = &g
		for &p in plugins do if p.platform == "" || p.platform == plat {
			plugin_call_hook(&p, "on_disc", 1, proc(L: ^lua_State) { push_game_table(L, hook_game) })
		}
	}
	for s in seen_discs do delete(s)
	clear(&seen_discs)
	for k in now do append(&seen_discs, strings.clone(k))

	// on_scan(games): every identified game present right now, after every scan
	plugins_broadcast("on_scan", 1, proc(L: ^lua_State) { lua_disc_games(L) })
}

// Discs, and _Saber games that declare serial= and platform=.
game_identified :: proc(g: ^Game) -> bool {
	return g.disc_serial != "" && g.meta_platform != .None
}

hook_game: ^Game // the game a hook's push proc sends (procs can't capture)

// Calls PLUGIN.<hook>(args...) on every plugin that defines it. `push` pushes the arguments.
plugins_broadcast :: proc(hook: cstring, nargs: c.int, push: proc(L: ^lua_State)) {
	for &p in plugins do plugin_call_hook(&p, hook, nargs, push)
}

plugin_call_hook :: proc(p: ^Plugin, hook: cstring, nargs: c.int, push: proc(L: ^lua_State)) {
	L := p.L
	if L == nil do return
	top := lua_gettop(L)
	defer lua_settop(L, top)
	lua_getglobal(L, "PLUGIN")
	if lua_getfield(L, -1, hook) != LUA_TFUNCTION do return
	push(L)
	if lua_pcall(L, nargs, 0, 0) != LUA_OK do plugin_logf("%s: %s: %s", p.name, hook, lua_string(L, -1))
}

changed_setting: ^Plugin_Setting

// Set_Art(serial, path)
lua_set_art :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	serial := lua_string(L, 1)
	path := lua_type(L, 2) == LUA_TSTRING ? lua_string(L, 2) : ""
	n := 0
	for list in ([2][]Game{app.drive_games[:], app.library_games[:]}) {
		for &g in list {
			if !game_identified(&g) || !eq_fold(g.disc_serial, serial) do continue
			if g.custom_box do continue // the drive's / game's own cover wins over plugin art
			game_set_box(&g, path)
			n += 1
		}
	}
	lua_pushinteger(L, i64(n))
	return 1
}

game_set_box :: proc(g: ^Game, path: string) {
	if scan_deferred {
		if g.box_img.data != nil do rl.UnloadImage(g.box_img)
		delete(g.box_file)
		g.box_file = strings.clone(path)
		g.box_img, _ = load_image_smooth(path)
		return
	}
	if scan_no_art { // the vault: only which cover it is
		delete(g.box_file)
		g.box_file = strings.clone(path)
		return
	}
	unload_tex(&g.box, &g.has_box)
	delete(g.box_file)
	g.box_file = strings.clone(path)
	if path != "" do g.box, g.has_box = load_texture_smooth(path)
}

// Disc_Games()
lua_disc_games :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	lua_createtable(L, 0, 0)
	i: i64 = 1
	for &g in app.drive_games {
		if !game_identified(&g) do continue
		push_game_table(L, &g)
		lua_rawseti(L, -2, i)
		i += 1
	}
	return 1
}

// Library_Games() -> the GAMES tab's games (a multi-disc card's other discs included), each the
// Disc_Games table plus `saber` (its _Saber folder, "" for a loose ROM file) and `disc` (1, 2...
// for a disc of a multi-disc set, else 0). A loose ROM has root == rom.
lua_library_games :: proc "c" (L: ^lua_State) -> c.int {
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
	for &g in app.library_games {
		if g.bios_dir != "" do continue
		push(L, &g, &i)
		for &d in g.discs do push(L, &d, &i)
	}
	return 1
}

// List_Dir(path) / List_Dirs(path) -> { names of its files / folders }
lua_list_dir :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	return push_dir_names(L, .Regular)
}

lua_list_dirs :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	return push_dir_names(L, .Directory)
}

push_dir_names :: proc(L: ^lua_State, type: os.File_Type) -> c.int {
	lua_createtable(L, 0, 0)
	fis, _ := list_dir(lua_plugin_path(L, lua_string(L, 1)))
	i: i64 = 1
	for fi in fis do if fi.type == type {
		lua_pushstring(L, text_cs(fi.name))
		lua_rawseti(L, -2, i)
		i += 1
	}
	return 1
}

// Unzip(zip, dest_dir) -> true | nil, error. Extracts every file into dest_dir, keeping folders
// (relative paths = plugin folder). Runs on the main thread: meant for a few MB at a time.
lua_unzip :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	src, dest := lua_plugin_path(L, lua_string(L, 1)), lua_plugin_path(L, lua_string(L, 2))
	if src == "" || dest == "" do return lua_fail(L, "Unzip: missing zip or destination")
	// stored entries alias `data`, inflated ones are fresh buffers: all on the frame arena
	context.allocator = context.temp_allocator
	data, err := os.read_entire_file(src, context.allocator)
	if err != nil do return lua_fail(L, fmt.tprintf("can't read %s", src))
	files, zerr := mz.extract(data, nil)
	if zerr != "" do return lua_fail(L, zerr)
	if bad := mz.write_files(files, dest); bad != "" do return lua_fail(L, fmt.tprintf("can't write %s (in use?)", bad))
	lua_pushboolean(L, 1)
	return 1
}

// ---------------------------------------------------------------------------
// Per-game actions: rows a plugin adds to a card's actions menu (X / right-click).
//
//   game_actions = function(game)          -- game: same table as Disc_Games() entries
//       return { { name = "Download Box Art", description = "...", Do = function() ... end } }
//   end
//
// Asked again every time the menu opens, so a plugin can name the row after the game's state
// ("Download" / "Re-download"). Do may return a string, shown as the status message.

Plugin_Game_Action :: struct {
	plugin: int,   // index into plugins
	ref:    c.int, // Do, held in the plugin state's registry
	name:   string,
}

plugin_game_actions: [dynamic]Plugin_Game_Action

plugins_game_actions_clear :: proc() {
	for a in plugin_game_actions {
		if a.plugin < len(plugins) && plugins[a.plugin].L != nil do luaL_unref(plugins[a.plugin].L, LUA_REGISTRYINDEX, a.ref)
		delete(a.name)
	}
	clear(&plugin_game_actions)
}

plugins_game_actions_collect :: proc(g: ^Game) {
	plugins_game_actions_clear()
	if !game_identified(g) do return
	for &p, pi in plugins {
		L := p.L
		if L == nil do continue
		top := lua_gettop(L)
		defer lua_settop(L, top)
		lua_getglobal(L, "PLUGIN")
		if lua_type(L, -1) != LUA_TTABLE || lua_getfield(L, -1, "game_actions") != LUA_TFUNCTION do continue
		push_game_table(L, g)
		if lua_pcall(L, 1, 1, 0) != LUA_OK {
			plugin_logf("%s: game_actions: %s", p.name, lua_string(L, -1))
			continue
		}
		if lua_type(L, -1) != LUA_TTABLE do continue
		list := lua_gettop(L)
		for i in 1 ..= i64(lua_rawlen(L, list)) {
			lua_rawgeti(L, list, i)
			if lua_type(L, -1) == LUA_TTABLE {
				name := lua_field_string(L, -1, "name")
				if name != "" && lua_getfield(L, -1, "Do") == LUA_TFUNCTION {
					ref := luaL_ref(L, LUA_REGISTRYINDEX) // pops Do
					append(&plugin_game_actions, Plugin_Game_Action{plugin = pi, ref = ref, name = strings.clone(name)})
				} else {
					lua_pop(L, 1)
				}
			}
			lua_pop(L, 1)
		}
	}
}

// Runs a collected action; returns the status message ("" = the plugin opened a dialog).
plugins_game_action_run :: proc(i: int) -> string {
	if i < 0 || i >= len(plugin_game_actions) do return ""
	a := plugin_game_actions[i]
	p := &plugins[a.plugin]
	L := p.L
	if L == nil do return ""
	top := lua_gettop(L)
	defer lua_settop(L, top)
	lua_rawgeti(L, LUA_REGISTRYINDEX, i64(a.ref))
	if lua_pcall(L, 0, 1, 0) != LUA_OK {
		msg := lua_string(L, -1)
		plugin_logf("%s: %s: %s", p.name, a.name, msg)
		return fmt.tprintf("%s failed: %s", a.name, msg)
	}
	if lua_type(L, -1) == LUA_TSTRING do return strings.clone(lua_string(L, -1), context.temp_allocator)
	return ""
}

// ======== plugin_dialogs ========

// Dialogs for Lua plugins. Non-blocking: the call returns immediately, the dialog is drawn
// over Saber by the main loop, and the plugin hears back through callbacks.
//
//   Dialog_Info(text, options, on_select)
//       options:   list of button labels (default {"OK"})
//       on_select: function(index) -- 1-based button index, or nil when dismissed with B
//
//   Dialog_Process(text, progress, on_end)
//       progress:  called every frame; returns 0..1 (and optionally a new text line).
//                  Do one small step of work per call. Reaching 1.0 closes the dialog.
//       on_end:    function(cancelled) -- cancelled = true when the user pressed Cancel / B
//
//   Dialog_Menu(text, items, on_cancel)
//       items:     list of { name = "Label", description = "optional", Do = function() end };
//                  picking one calls its Do (a returned string becomes the status message).
//                  A Cancel row is added at the end; long lists scroll.
//       on_cancel: optional function() -- Cancel picked or dismissed with B
//
// Dialogs queue up: a Dialog_Info opened from on_end shows after the process closes.
//
// Saber's own messages use the same queue: alert(title, text, level) is an Info dialog with one OK
// button and no plugin behind it (L = nil), titled with a colored badge: an error, a warning or a
// note the player should not miss (unlike set_status, it waits until it is dismissed).

Alert_Level :: enum {
	None,    // a plugin's dialog: titled with the plugin's name
	Info,
	Warning,
	Error,
}

Plugin_Dialog_Kind :: enum {
	Info,
	Process,
	Menu,
}

Plugin_Dialog :: struct {
	kind:      Plugin_Dialog_Kind,
	L:         ^lua_State,  // nil: one of Saber's own alerts
	level:     Alert_Level, // alerts: the badge before the title
	title:     string, // plugin name
	text:      string,
	options:   [dynamic]string,
	sel:       int,
	on_select: c.int, // registry refs (LUA_NOREF when absent)
	progress:  c.int,
	on_end:    c.int,
	items:     c.int,          // Menu: the items table
	item_idx:  [dynamic]int,   // Menu: options[i] is items[item_idx[i]] (the last option is Cancel)
	descs:     [dynamic]string, // Menu: description per option
	scroll:    f32,            // Menu: first visible row, eased
	value:     f32,
	shown:     f32, // eased bar
	t:         f32,
	opened:    bool, // first frame drawn: ignore the press that opened it
	clicked:   bool, // a button was clicked while drawing; acted on by the next input pass
}

plugin_dialogs: [dynamic]Plugin_Dialog

// A dialog is up. In the Channel scene only the channel's own dialogs show (moved to the
// front); plugins' dialogs wait for the Menu.
plugin_dialog_open :: proc() -> bool {
	if len(plugin_dialogs) == 0 do return false
	if scene != .Channel do return true
	for d, i in plugin_dialogs {
		if d.L != chan.L && d.L != nil do continue // Saber's own alerts show over a channel too
		if i > 0 {
			ordered_remove(&plugin_dialogs, i)
			inject_at(&plugin_dialogs, 0, d)
		}
		return true
	}
	return false
}

plugin_for_state :: proc(L: ^lua_State) -> ^Plugin {
	for &p in plugins do if p.L == L do return &p
	return nil
}

dialog_ref_arg :: proc(L: ^lua_State, idx: c.int) -> c.int {
	if lua_type(L, idx) != LUA_TFUNCTION do return LUA_NOREF
	lua_pushvalue(L, idx)
	return luaL_ref(L, LUA_REGISTRYINDEX)
}

dialog_free :: proc(d: ^Plugin_Dialog) {
	for ref in ([]c.int{d.on_select, d.progress, d.on_end, d.items}) {
		if ref != LUA_NOREF do luaL_unref(d.L, LUA_REGISTRYINDEX, ref)
	}
	for o in d.options do delete(o)
	delete(d.options)
	for s in d.descs do delete(s)
	delete(d.descs)
	delete(d.item_idx)
	delete(d.text)
	delete(d.title)
}

// Shows one of Saber's own messages in a dialog with an OK button, after any dialog already up.
// The same message twice in a row is shown once.
alert :: proc(title, text: string, level := Alert_Level.Error) {
	if n := len(plugin_dialogs); n > 0 {
		last := plugin_dialogs[n - 1]
		if last.L == nil && last.title == title && last.text == text do return
	}
	d := Plugin_Dialog{kind = .Info, level = level, on_select = LUA_NOREF, progress = LUA_NOREF, on_end = LUA_NOREF, items = LUA_NOREF}
	d.title = strings.clone(title)
	d.text = strings.clone(text)
	append(&d.options, strings.clone("OK"))
	append(&plugin_dialogs, d)
	if level == .Error do sfx_back()
}

// Calls the callback `ref` with one argument pushed by `push`; logs Lua errors.
dialog_call :: proc(d: ^Plugin_Dialog, ref: c.int, push: proc(L: ^lua_State, d: ^Plugin_Dialog), nresults: c.int = 0) -> bool {
	if ref == LUA_NOREF do return false
	L := d.L
	lua_rawgeti(L, LUA_REGISTRYINDEX, i64(ref))
	push(L, d)
	if lua_pcall(L, 1, nresults, 0) != LUA_OK {
		msg := lua_string(L, -1)
		plugin_logf("%s: dialog callback: %s", d.title, msg)
		set_status("%s: %s", d.title, msg)
		lua_pop(L, 1)
		return false
	}
	return true
}

// Closes the front dialog. `index` (1-based, 0 = dismissed) goes to on_select;
// `cancelled` goes to on_end.
dialog_finish :: proc(index: int, cancelled: bool) {
	d := plugin_dialogs[0]
	ordered_remove(&plugin_dialogs, 0)
	eat_input()
	@(static) pick: int
	@(static) cancel: bool
	pick, cancel = index, cancelled
	switch d.kind {
	case .Info:
		dialog_call(&d, d.on_select, proc(L: ^lua_State, d: ^Plugin_Dialog) {
			if pick > 0 do lua_pushinteger(L, i64(pick))
			else do lua_pushnil(L)
		})
	case .Process:
		dialog_call(&d, d.on_end, proc(L: ^lua_State, d: ^Plugin_Dialog) {
			lua_pushboolean(L, cancel ? 1 : 0)
		})
	case .Menu:
		if index >= 1 && index <= len(d.item_idx) {
			menu_run_item(&d, d.item_idx[index - 1])
		} else if d.on_select != LUA_NOREF {
			dialog_call(&d, d.on_select, proc(L: ^lua_State, d: ^Plugin_Dialog) { lua_pushnil(L) })
		}
	}
	dialog_free(&d)
}

// Calls items[i].Do(); a returned string becomes the status message.
menu_run_item :: proc(d: ^Plugin_Dialog, i: int) {
	L := d.L
	top := lua_gettop(L)
	defer lua_settop(L, top)
	lua_rawgeti(L, LUA_REGISTRYINDEX, i64(d.items))
	lua_rawgeti(L, -1, i64(i))
	if lua_getfield(L, -1, "Do") != LUA_TFUNCTION do return
	if lua_pcall(L, 0, 1, 0) != LUA_OK {
		msg := lua_string(L, -1)
		plugin_logf("%s: menu item %d: %s", d.title, i, msg)
		set_status("%s: %s", d.title, msg)
		return
	}
	if lua_type(L, -1) == LUA_TSTRING do set_status("%s", lua_string(L, -1))
}

// Input + progress polling for the front dialog. Called from handle_app_input.
handle_plugin_dialog_input :: proc() {
	d := &plugin_dialogs[0]
	if !d.opened do return
	switch d.kind {
	case .Info, .Menu:
		if step := int(input.down || input.right) - int(input.up || input.left); step != 0 {
			d.sel = cycle(d.sel, step, len(d.options))
			sfx_click()
		}
		if input.confirm || d.clicked {
			if !d.clicked do sfx_click() // ui_button already clicked
			dialog_finish(d.sel + 1, false)
		} else if input.cancel || input.power {
			sfx_back()
			dialog_finish(0, false)
		}
	case .Process:
		if input.cancel || input.power || d.clicked {
			sfx_back()
			dialog_finish(0, true)
			return
		}
		poll_process(d)
	}
}

poll_process :: proc(d: ^Plugin_Dialog) {
	if d.progress == LUA_NOREF {
		dialog_finish(0, false)
		return
	}
	L := d.L
	top := lua_gettop(L)
	lua_rawgeti(L, LUA_REGISTRYINDEX, i64(d.progress))
	if lua_pcall(L, 0, 2, 0) != LUA_OK {
		msg := strings.clone(lua_string(L, -1), context.temp_allocator)
		lua_settop(L, top)
		plugin_logf("%s: progress: %s", d.title, msg)
		set_status("%s failed: %s", d.title, msg)
		dialog_finish(0, true)
		return
	}
	d.value = clamp(f32(lua_tonumberx(L, -2, nil)), 0, 1)
	if lua_type(L, -1) == LUA_TSTRING {
		delete(d.text)
		d.text = strings.clone(lua_string(L, -1))
	}
	lua_settop(L, top)
	if d.value >= 1 do dialog_finish(0, false)
}

draw_plugin_dialog :: proc(w, h: f32) {
	if !plugin_dialog_open() do return
	d := &plugin_dialogs[0]
	d.t = smooth_to(d.t, 1, 12)
	switch d.kind {
	case .Info:
		draw_info_dialog(d, w, h)
		if d.L == nil do draw_hints(w, h, []Hint{{"A", "OK"}, {"B", "Close"}})
		else do draw_hints(w, h, []Hint{{"A", "Select"}, {"B", "Close"}})
	case .Process:
		draw_process_dialog(d, w, h)
		draw_hints(w, h, []Hint{{"B", "Cancel"}})
	case .Menu:
		draw_menu_dialog(d, w, h)
		draw_hints(w, h, []Hint{{"A", "Select"}, {"B", "Cancel"}})
	}
	d.opened = true
}

// Like the Info dialog, but rows past the screen scroll and the selected row's description shows.
draw_menu_dialog :: proc(d: ^Plugin_Dialog, w, h: f32) {
	lines := wrap_text(d.text, DIALOG_TEXT, DIALOG_W - 56)
	desc := wrap_text(d.descs[d.sel], 15, DIALOG_W - 56)
	bh: f32 = 54
	gap: f32 = 10
	head := 76 + f32(len(lines)) * DIALOG_LINE + 12 + 2 * 20 + 14
	n := len(d.options)
	rows := clamp(int((h * 0.86 - head - 14) / (bh + gap)), 1, n)
	ph := head + f32(rows) * (bh + gap) + 14
	// keep the selection on screen
	first := clamp(int(d.scroll + 0.5), 0, n - rows)
	scroll_follow(&first, d.sel, rows, n)
	d.scroll = smooth_to(d.scroll, f32(first), 16)

	r := modal_panel({0, 0, w, h}, DIALOG_W, ph, d.t)
	if d.t < 0.5 do return
	y := draw_dialog_head(d, r, lines) - 8
	for line, i in desc {
		if i >= 2 do break
		draw_t(line, r.x + 28, y + f32(i) * 20, 15, COL_MUTED)
	}
	y += 2 * 20 + 14

	list := rl.Rectangle{r.x, y, r.width, f32(rows) * (bh + gap) - gap}
	rl.BeginScissorMode(i32(list.x), i32(list.y), i32(list.width), i32(list.height))
	for label, i in d.options {
		by := y + (f32(i) - d.scroll) * (bh + gap)
		if by + bh < list.y || by > list.y + list.height do continue
		br := rl.Rectangle{r.x + 24, by, r.width - 48, bh}
		if ui_button(fmt.tprintf("pmenu-%d", i), br, label, i == d.sel, true) && d.opened && by >= list.y && by + bh <= list.y + list.height + 1 {
			d.sel = i
			d.clicked = true
		}
	}
	rl.EndScissorMode()
	draw_scrollbar({r.x + r.width - 14, list.y, 4, list.height}, d.scroll, rows, n, COL_ACCENT)
}

DIALOG_W :: 520
DIALOG_TEXT :: 17
DIALOG_LINE :: 24

COL_ERROR :: rl.Color{230, 72, 72, 255}

alert_color :: proc(level: Alert_Level) -> rl.Color {
	#partial switch level {
	case .Warning: return COL_WARN
	case .Error:   return COL_ERROR
	}
	return COL_ACCENT
}

// Plugin name (or an alert's badge and title) and the wrapped text; returns the y under them.
draw_dialog_head :: proc(d: ^Plugin_Dialog, r: rl.Rectangle, lines: []string) -> f32 {
	if d.level != .None {
		col := alert_color(d.level)
		c := rl.Vector2{r.x + 28 + 14, r.y + 26 + 12}
		rl.DrawCircleV(c, 15, col)
		mark := d.level == .Info ? "i" : "!"
		draw_t(mark, c.x - measure_t(mark, 22) / 2, c.y - 12, 22, {255, 255, 255, 255})
		draw_t_fit(d.title, r.x + 28 + 40, r.y + 26, r.width - 56 - 40, 22, col, false)
	} else {
		draw_t_fit(d.title, r.x + 28, r.y + 26, r.width - 56, 22, COL_ACCENT, false)
	}
	y := r.y + 70
	for line in lines {
		draw_t(line, r.x + 28, y, DIALOG_TEXT, COL_TEXT)
		y += DIALOG_LINE
	}
	return y + 20
}

draw_info_dialog :: proc(d: ^Plugin_Dialog, w, h: f32) {
	lines := wrap_text(d.text, DIALOG_TEXT, DIALOG_W - 56)
	labels := d.options[:]
	bh: f32 = 54
	gap: f32 = 10
	ph := 76 + f32(len(lines)) * DIALOG_LINE + 20 + f32(len(labels)) * (bh + gap) + 14
	r := modal_panel({0, 0, w, h}, DIALOG_W, ph, d.t)
	if d.t < 0.5 do return
	y := draw_dialog_head(d, r, lines)
	for label, i in labels {
		br := rl.Rectangle{r.x + 24, y + f32(i) * (bh + gap), r.width - 48, bh}
		if ui_button(fmt.tprintf("pdlg-%d", i), br, label, i == d.sel, true) && d.opened {
			d.sel = i
			d.clicked = true
		}
	}
}

draw_process_dialog :: proc(d: ^Plugin_Dialog, w, h: f32) {
	d.shown = smooth_to(d.shown, d.value, 14)
	r := modal_panel({0, 0, w, h}, 560, 230, d.t)
	draw_t_fit(d.title, r.x + 28, r.y + 26, r.width - 56, 22, COL_ACCENT, false)
	draw_t_fit(d.text, r.x + 28, r.y + 66, r.width - 56 - 64, DIALOG_TEXT, COL_TEXT, false)
	draw_t_right(fmt.tprintf("%d%%", int(d.value * 100 + 0.5)), r.x + r.width - 28, r.y + 66, 17, COL_TEXT)
	bar := rl.Rectangle{r.x + 28, r.y + 104, r.width - 56, 10}
	draw_progress_bar(bar, d.shown)
	if ui_button("pdlg-cancel", {r.x + 24, r.y + 146, r.width - 48, 54}, "Cancel", true, true) && d.opened do d.clicked = true
}

// Greedy word wrap; explicit newlines are kept. A word wider than a line (a file's path) is broken, after
// a slash if there is one.
wrap_text :: proc(text: string, size, max_w: f32) -> []string {
	lines := make([dynamic]string, context.temp_allocator)
	para_it := text
	for para in strings.split_lines_iterator(&para_it) {
		line := ""
		words := para
		for word in strings.fields_iterator(&words) {
			try := line == "" ? word : fmt.tprintf("%s %s", line, word)
			if line != "" && measure_t(try, size) > max_w {
				append(&lines, line)
				line = word
			} else {
				line = try
			}
			for measure_t(line, size) > max_w { // only ever a single word
				fits, slash := 0, 0
				for r, i in line {
					end := i + utf8.rune_size(r)
					if fits > 0 && measure_t(line[:end], size) > max_w do break
					fits = end
					if r == '\\' || r == '/' do slash = end
				}
				if fits >= len(line) do break // one wide character
				cut := slash if slash > fits / 2 else fits
				append(&lines, line[:cut])
				line = line[cut:]
			}
		}
		append(&lines, line)
	}
	return lines[:]
}

// ---------------------------------------------------------------------------
// Lua globals

// The state's main thread: a dialog opened from a coroutine (a channel's install task) belongs
// to the channel or plugin that owns it, and its callbacks must not run on a suspended coroutine.
lua_main_state :: proc(L: ^lua_State) -> ^lua_State {
	lua_rawgeti(L, LUA_REGISTRYINDEX, 1) // LUA_RIDX_MAINTHREAD
	m := lua_tothread(L, -1)
	lua_settop(L, -2)
	return m != nil ? m : L
}

dialog_new :: proc(L: ^lua_State, kind: Plugin_Dialog_Kind) -> Plugin_Dialog {
	d := Plugin_Dialog{kind = kind, L = lua_main_state(L), on_select = LUA_NOREF, progress = LUA_NOREF, on_end = LUA_NOREF, items = LUA_NOREF}
	d.title = strings.clone(lua_owner_name(d.L))
	d.text = strings.clone(lua_string(L, 1))
	return d
}

// Dialog_Info(text, options, on_select)
lua_dialog_info :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	d := dialog_new(L, .Info)
	if lua_type(L, 2) == LUA_TTABLE {
		n := int(lua_rawlen(L, 2))
		for i in 1 ..= n {
			lua_rawgeti(L, 2, i64(i))
			if lua_type(L, -1) == LUA_TSTRING || lua_type(L, -1) == LUA_TNUMBER do append(&d.options, strings.clone(lua_string(L, -1)))
			lua_pop(L, 1)
		}
	}
	if len(d.options) == 0 do append(&d.options, strings.clone("OK"))
	d.on_select = dialog_ref_arg(L, 3)
	append(&plugin_dialogs, d)
	sfx_click()
	return 0
}

// Dialog_Process(text, progress, on_end)
lua_dialog_process :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	d := dialog_new(L, .Process)
	d.progress = dialog_ref_arg(L, 2)
	d.on_end = dialog_ref_arg(L, 3)
	append(&plugin_dialogs, d)
	return 0
}

// Dialog_Menu(text, items, on_cancel)
lua_dialog_menu :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	if lua_type(L, 2) != LUA_TTABLE {
		plugin_logf("%s: Dialog_Menu: items must be a table", lua_owner_name(L))
		return 0
	}
	d := dialog_new(L, .Menu)
	n := int(lua_rawlen(L, 2))
	for i in 1 ..= n {
		lua_rawgeti(L, 2, i64(i))
		if lua_type(L, -1) == LUA_TTABLE {
			name := lua_field_string(L, -1, "name")
			if name != "" {
				append(&d.options, strings.clone(name))
				append(&d.descs, strings.clone(lua_field_string(L, -1, "description")))
				append(&d.item_idx, i)
			}
		}
		lua_pop(L, 1)
	}
	append(&d.options, strings.clone("Cancel"))
	append(&d.descs, strings.clone(""))
	lua_pushvalue(L, 2)
	d.items = luaL_ref(L, LUA_REGISTRYINDEX)
	d.on_select = dialog_ref_arg(L, 3)
	append(&plugin_dialogs, d)
	sfx_click()
	return 0
}

// ======== lua ========

// Minimal Lua 5.4 bindings against the static lib built by lua/build_lua.bat
// (shared with the Burner; vendor:lua only ships a DLL on Windows, which would break the single-exe build).
// Elsewhere the system's Lua 5.4 is linked (foreign imports can't be supplied from another file).

when ODIN_OS == .Windows {
	foreign import liblua "../Burner/lua/lua54_static.lib"
} else {
	foreign import liblua "system:lua5.4"
}

lua_State :: struct {}
lua_CFunction :: #type proc "c" (L: ^lua_State) -> c.int
lua_Hook :: #type proc "c" (L: ^lua_State, ar: rawptr)

LUA_OK :: 0
LUA_REGISTRYINDEX :: -1000000 - 1000 // -LUAI_MAXSTACK - 1000
LUA_NOREF :: -2
LUA_MULTRET :: -1
LUA_TNIL :: 0
LUA_TBOOLEAN :: 1
LUA_TNUMBER :: 3
LUA_TSTRING :: 4
LUA_TTABLE :: 5
LUA_TFUNCTION :: 6

@(default_calling_convention = "c")
foreign liblua {
	luaL_newstate :: proc() -> ^lua_State ---
	luaL_openlibs :: proc(L: ^lua_State) ---
	lua_close :: proc(L: ^lua_State) ---
	lua_atpanic :: proc(L: ^lua_State, panicf: lua_CFunction) -> lua_CFunction ---
	lua_sethook :: proc(L: ^lua_State, f: lua_Hook, mask, count: c.int) ---
	luaL_loadfilex :: proc(L: ^lua_State, filename: cstring, mode: cstring) -> c.int ---
	luaL_loadbufferx :: proc(L: ^lua_State, buf: [^]u8, size: c.size_t, name: cstring, mode: cstring) -> c.int ---
	lua_rawgeti :: proc(L: ^lua_State, idx: c.int, n: i64) -> c.int ---
	lua_tothread :: proc(L: ^lua_State, idx: c.int) -> ^lua_State ---
	lua_pcallk :: proc(L: ^lua_State, nargs, nresults, errfunc: c.int, ctx: c.intptr_t, k: rawptr) -> c.int ---
	lua_callk :: proc(L: ^lua_State, nargs, nresults: c.int, ctx: c.intptr_t, k: rawptr) ---
	lua_gettop :: proc(L: ^lua_State) -> c.int ---
	lua_settop :: proc(L: ^lua_State, idx: c.int) ---
	lua_pushvalue :: proc(L: ^lua_State, idx: c.int) ---
	lua_type :: proc(L: ^lua_State, idx: c.int) -> c.int ---
	lua_tolstring :: proc(L: ^lua_State, idx: c.int, len: ^c.size_t) -> cstring ---
	lua_tonumberx :: proc(L: ^lua_State, idx: c.int, isnum: ^c.int) -> f64 ---
	lua_toboolean :: proc(L: ^lua_State, idx: c.int) -> c.int ---
	lua_pushnil :: proc(L: ^lua_State) ---
	lua_pushnumber :: proc(L: ^lua_State, n: f64) ---
	lua_pushinteger :: proc(L: ^lua_State, n: i64) ---
	lua_pushstring :: proc(L: ^lua_State, s: cstring) -> cstring ---
	lua_pushlstring :: proc(L: ^lua_State, s: [^]u8, len: c.size_t) -> cstring ---
	lua_pushboolean :: proc(L: ^lua_State, b: c.int) ---
	lua_pushcclosure :: proc(L: ^lua_State, fn: lua_CFunction, n: c.int) ---
	lua_getglobal :: proc(L: ^lua_State, name: cstring) -> c.int ---
	lua_setglobal :: proc(L: ^lua_State, name: cstring) ---
	lua_getfield :: proc(L: ^lua_State, idx: c.int, k: cstring) -> c.int ---
	lua_setfield :: proc(L: ^lua_State, idx: c.int, k: cstring) ---
	lua_createtable :: proc(L: ^lua_State, narr, nrec: c.int) ---
	lua_error :: proc(L: ^lua_State) -> c.int ---
	lua_next :: proc(L: ^lua_State, idx: c.int) -> c.int ---
	lua_rawseti :: proc(L: ^lua_State, idx: c.int, n: i64) ---
	luaL_ref :: proc(L: ^lua_State, t: c.int) -> c.int ---
	luaL_unref :: proc(L: ^lua_State, t: c.int, ref: c.int) ---
	lua_rawlen :: proc(L: ^lua_State, idx: c.int) -> u64 ---
	luaL_checklstring :: proc(L: ^lua_State, arg: c.int, l: ^c.size_t) -> cstring ---
	luaL_traceback :: proc(L, L1: ^lua_State, msg: cstring, level: c.int) ---
}

lua_pop :: proc(L: ^lua_State, n: c.int) {
	lua_settop(L, -n - 1)
}

lua_pcall :: proc(L: ^lua_State, nargs, nresults, errfunc: c.int) -> c.int {
	return lua_pcallk(L, nargs, nresults, errfunc, 0, nil)
}


lua_register :: proc(L: ^lua_State, name: cstring, fn: lua_CFunction) {
	lua_pushcclosure(L, fn, 0)
	lua_setglobal(L, name)
}

// Where a plugin's / channel's own data goes (settings, caches, tokens, downloads), kept apart
// from its code: APP/savedata/<plugins|channels>/<folder name>/. Lua global SAVE_DIR. Temp.
save_dir :: proc(dir: string, channel := false) -> string {
	return tjoin({app.exe_dir, "savedata", channel ? "channels" : "plugins", filepath.base(strings.trim_right(dir, "/\\"))})
}

// A path a plugin passed in; relative ones are inside its folder (PLUGIN_DIR is set before
// the plugin's code runs, so this works during load too). Temp-allocated.
lua_plugin_path :: proc(L: ^lua_State, p: string) -> string {
	if p == "" || filepath.is_abs(p) || is_url(p) do return p
	lua_getglobal(L, "PLUGIN_DIR")
	defer lua_pop(L, 1)
	return tjoin({lua_string(L, -1), p})
}

lua_string :: proc(L: ^lua_State, idx: c.int) -> string {
	n: c.size_t
	s := lua_tolstring(L, idx, &n)
	if s == nil do return ""
	return string((cast([^]u8)s)[:n])
}

// A Lua error outside any pcall ends the process (abort); this at least records why.
lua_panic_log :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	platforms.crash_log_line("Lua panic (%s): %s", lua_owner_name(L), lua_string(L, -1))
	return 0
}

// luaL_newstate + the panic logger: every Lua state Saber makes.
lua_new_state :: proc() -> ^lua_State {
	L := luaL_newstate()
	if L != nil do lua_atpanic(L, lua_panic_log)
	return L
}

// ======== lua_util ========

// General Lua helpers for plugins and channels (nothing service-specific):
//
//   Json_Decode(text) -> value | nil, err     objects -> tables, arrays -> 1-based tables, null -> nil
//   Inflate(data [, raw]) -> string | nil, err  zlib (raw = true: bare deflate)
//   Make_Dir(path) -> true | nil, err          creates every missing folder
//   List_Dirs(dir) -> { "name", ... }          sub-folder names (List_Dir lists files)
//   Exists(path) -> bool                       file or folder
//   Rescan_Library()                           re-reads GAMES (after adding a game folder)
//   Rescan_Channels()                          re-reads CHANNELS (deferred until no channel runs)
//   Remove_Dir(path) -> true | nil, err        deletes a folder and everything in it (only inside SABER_DIR or a theme in THEMES_DIR)
//   Ini_Get(path, section, key) -> value | nil   sectioned ini files (other programs' configs), value raw
//   Ini_Set(path, section, key, value | {k = v, ...}) -> true | nil, err   value nil removes; keeps the rest
//   Send_Keys("Ctrl+P") -> bool                presses keys in the foreground program (app in_app_actions: after the overlay closes)
//   Relative paths = the plugin's / channel's folder.

lua_push_json :: proc(L: ^lua_State, v: json.Value, depth: int) {
	if depth > 200 {
		lua_pushnil(L)
		return
	}
	switch x in v {
	case json.Null:    lua_pushnil(L)
	case json.Boolean: lua_pushboolean(L, x ? 1 : 0)
	case json.Integer: lua_pushinteger(L, i64(x))
	case json.Float:
		if f64(i64(x)) == f64(x) && abs(f64(x)) < 1e15 {
			lua_pushinteger(L, i64(x))
		} else {
			lua_pushnumber(L, f64(x))
		}
	case json.String:
		s := string(x)
		lua_pushlstring(L, raw_data(s), c.size_t(len(s)))
	case json.Array:
		lua_createtable(L, c.int(len(x)), 0)
		for e, i in x {
			lua_push_json(L, e, depth + 1)
			lua_rawseti(L, -2, i64(i + 1))
		}
	case json.Object:
		lua_createtable(L, 0, c.int(len(x)))
		for k, e in x {
			if _, is_null := e.(json.Null); is_null do continue
			lua_push_json(L, e, depth + 1)
			lua_setfield(L, -2, text_cs(k))
		}
	}
}

// nil, msg: the usual "failed" return of a Lua API call.
lua_fail :: proc(L: ^lua_State, msg: string) -> c.int {
	lua_pushnil(L)
	lua_pushstring(L, text_cs(msg))
	return 2
}

lua_bytes :: proc(L: ^lua_State, idx: c.int) -> []u8 {
	n: c.size_t
	s := lua_tolstring(L, idx, &n)
	if s == nil do return nil
	return (cast([^]u8)s)[:n]
}

lua_json_decode :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	data := lua_bytes(L, 1)
	if data == nil do return lua_fail(L, "Json_Decode: expects a string")
	v, err := json.parse(data, parse_integers = true, allocator = context.temp_allocator)
	if err != nil do return lua_fail(L, "Json_Decode: not valid JSON")
	lua_push_json(L, v, 0)
	return 1
}

lua_inflate :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	data := lua_bytes(L, 1)
	if data == nil do return lua_fail(L, "Inflate: expects a string")
	out: bytes.Buffer
	defer bytes.buffer_destroy(&out)
	if zlib.inflate_from_byte_array(data, &out, raw = lua_toboolean(L, 2) != 0) != nil do return lua_fail(L, "Inflate: not zlib data")
	res := bytes.buffer_to_bytes(&out)
	lua_pushlstring(L, raw_data(res), c.size_t(len(res)))
	return 1
}

lua_make_dir :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	path := lua_plugin_path(L, lua_string(L, 1))
	if path == "" do return lua_fail(L, "Make_Dir: missing path")
	if err := os.make_directory_all(path); err != nil && !os.exists(path) do return lua_fail(L, "Make_Dir: couldn't create the folder")
	lua_pushboolean(L, 1)
	return 1
}

lua_exists :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	path := lua_plugin_path(L, lua_string(L, 1))
	lua_pushboolean(L, path != "" && os.exists(path) ? 1 : 0)
	return 1
}

// Ensure_Memory(mb) -> bool: makes sure Windows can commit `mb` MiB right now (it grows a too-small
// page file), for a program about to reserve that much in one go (platforms.ensure_commit).
lua_ensure_memory :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	lua_pushboolean(L, platforms.ensure_commit(int(lua_tonumberx(L, 1, nil))) ? 1 : 0)
	return 1
}

// Set_Env(name, value | nil): an environment variable of Saber's, so every program it starts after
// gets it (nil removes it). Set by an app script, it is undone when that app's session ends
// (app_script_end), so it reaches only that app.
lua_set_env :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	name := strings.clone(lua_string(L, 1), context.temp_allocator)
	if name == "" || strings.contains_rune(name, '=') do return lua_fail(L, "Set_Env: bad name")
	value, has := "", lua_type(L, 2) > LUA_TNIL
	if has do value = strings.clone(lua_string(L, 2), context.temp_allocator)
	if L == app_script.L && app_script.live != "" {
		seen := false
		for e in app_script.env do if e.name == name do seen = true
		if !seen {
			old, was := os.lookup_env(name, context.temp_allocator)
			append(&app_script.env, App_Script_Env{strings.clone(name), strings.clone(old), was})
		}
	}
	ok := has ? os.set_env(name, value) == nil : os.unset_env(name)
	lua_pushboolean(L, ok ? 1 : 0)
	return 1
}

lua_rescan_library :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	rescan_library()
	update_scan_message()
	return 0
}

lua_rescan_channels :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	chan.rescan_req = true
	return 0
}

// Ini_Get(path, section, key) -> raw value (quotes kept) | nil. Section "" = before the first header.
lua_ini_get :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	path := lua_plugin_path(L, lua_string(L, 1))
	data, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil {
		lua_pushnil(L)
		return 1
	}
	v, found := ini_section_get(string(data), lua_string(L, 2), lua_string(L, 3))
	if !found {
		lua_pushnil(L)
		return 1
	}
	lua_pushlstring(L, raw_data(v), c.size_t(len(v)))
	return 1
}

// Ini_Set(path, section, key, value) or Ini_Set(path, section, {key = value, ...}) -> true | nil, err.
// value nil removes the key; booleans / numbers are written as text. The file (and section) is
// created when missing; other lines and the line endings are kept.
lua_ini_set :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	path := lua_plugin_path(L, lua_string(L, 1))
	if path == "" do return lua_fail(L, "Ini_Set: missing path")
	section := strings.clone(lua_string(L, 2), context.temp_allocator)
	data, _ := os.read_entire_file(path, context.temp_allocator)
	text := string(data)
	value_text :: proc(L: ^lua_State, idx: c.int) -> (string, bool) {
		switch lua_type(L, idx) {
		case LUA_TNIL:     return "", false
		case LUA_TBOOLEAN: return lua_toboolean(L, idx) != 0 ? "true" : "false", true
		case LUA_TNUMBER:
			n := lua_tonumberx(L, idx, nil)
			if n == f64(i64(n)) do return fmt.tprintf("%d", i64(n)), true
		}
		return strings.clone(lua_string(L, idx), context.temp_allocator), true
	}
	if lua_type(L, 3) == LUA_TTABLE {
		for key in lua_table_keys_at(L, 3) {
			lua_getfield(L, 3, text_cs(key))
			v, set := value_text(L, -1)
			lua_pop(L, 1)
			text = ini_section_set(text, section, key, v, remove = !set)
		}
	} else {
		key := lua_string(L, 3)
		if key == "" do return lua_fail(L, "Ini_Set: missing key")
		v, set := value_text(L, 4)
		text = ini_section_set(text, section, key, v, remove = !set)
	}
	os.make_directory_all(filepath.dir(path))
	if os.write_entire_file(path, transmute([]u8)text) != nil do return lua_fail(L, fmt.tprintf("Ini_Set: couldn't write %s", path))
	lua_pushboolean(L, 1)
	return 1
}

lua_table_keys_at :: proc(L: ^lua_State, idx: c.int) -> []string {
	lua_pushvalue(L, idx)
	defer lua_pop(L, 1)
	return lua_table_keys(L)
}

// Send_Keys("Ctrl+P") -> bool: presses a key combination in the foreground program. From an app's
// in_app_actions (the Home-button overlay is up) it's pressed once the overlay has closed and the app
// has its focus back; several calls press in order.
lua_send_keys :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	seq := lua_string(L, 1)
	if app_script.in_overlay {
		append(&app_script.keys, strings.clone(seq))
		lua_pushboolean(L, 1)
		return 1
	}
	lua_pushboolean(L, platforms.send_keys(seq) ? 1 : 0)
	return 1
}

// Link_Dir(link, target) -> true | nil, err: makes the folder `link` show the folder `target`'s files
// (a directory junction: nothing is copied). An existing link at `link` is replaced; a real folder or
// file there is left alone (error). The parent of `link` must exist.
lua_link_dir :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	link := lua_plugin_path(L, lua_string(L, 1))
	target := lua_plugin_path(L, lua_string(L, 2))
	if link == "" || target == "" do return lua_fail(L, "Link_Dir: missing path")
	if !os.is_dir(target) do return lua_fail(L, "Link_Dir: the target folder doesn't exist")
	if _, is_link := platforms.dir_link_target(link); is_link {
		if !platforms.dir_unlink(link) do return lua_fail(L, "Link_Dir: couldn't replace the old link")
	} else if os.exists(link) {
		return lua_fail(L, "Link_Dir: a folder or file is already there")
	}
	if !platforms.dir_link(link, target) do return lua_fail(L, "Link_Dir: couldn't create the link")
	lua_pushboolean(L, 1)
	return 1
}

// Link_Target(path) -> the folder a link made by Link_Dir (or any junction / folder symlink) points
// to, nil for anything else.
lua_link_target :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	target, ok := platforms.dir_link_target(lua_plugin_path(L, lua_string(L, 1)))
	if !ok {
		lua_pushnil(L)
		return 1
	}
	lua_pushstring(L, text_cs(target))
	return 1
}

// Unlink_Dir(path) -> bool: removes a link only; never a real folder, never the files it showed.
lua_unlink_dir :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	lua_pushboolean(L, platforms.dir_unlink(lua_plugin_path(L, lua_string(L, 1))) ? 1 : 0)
	return 1
}

// Link_File(link, target) -> true | nil, err: a hard link, so `link` is the file `target` under a
// second name (instant, nothing copied; NTFS, same drive only). Never replaces an existing file.
lua_link_file :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	link := lua_plugin_path(L, lua_string(L, 1))
	target := lua_plugin_path(L, lua_string(L, 2))
	if link == "" || target == "" do return lua_fail(L, "Link_File: missing path")
	if !os.is_file(target) do return lua_fail(L, "Link_File: the target file doesn't exist")
	if os.exists(link) do return lua_fail(L, "Link_File: a file is already there")
	if !platforms.file_link(link, target) do return lua_fail(L, "Link_File: couldn't create the link (it needs the same NTFS drive)")
	lua_pushboolean(L, 1)
	return 1
}

// Programs started by Run, by id (closed once Run_Status has reported their exit).
lua_runs: map[i64]platforms.Proc_Info
lua_run_last: i64

// Run(exe, args [, dir]) -> id | nil, err: starts a program with no window and returns at once (an
// unpacker, a converter...). args = the rest of its command line (quote paths yourself); dir = its
// working folder (default: the exe's). Poll Run_Status(id).
lua_run :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	exe := lua_plugin_path(L, lua_string(L, 1))
	if exe == "" || !os.exists(exe) do return lua_fail(L, fmt.tprintf("Run: %s doesn't exist", exe))
	dir := lua_plugin_path(L, lua_string(L, 3))
	if dir == "" do dir = filepath.dir(exe)
	pi, ok := platforms.spawn_hidden(exe, platforms.exe_command(exe, lua_string(L, 2)), dir)
	if !ok do return lua_fail(L, fmt.tprintf("Run: couldn't start %s", filepath.base(exe)))
	lua_run_last += 1
	lua_runs[lua_run_last] = pi
	lua_pushinteger(L, lua_run_last)
	return 1
}

// Run_Status(id) -> "running" | its exit code (once; the id is forgotten after) | nil (unknown id).
lua_run_status :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	id := i64(lua_tonumberx(L, 1, nil))
	pi, ok := lua_runs[id]
	if !ok {
		lua_pushnil(L)
		return 1
	}
	code, done := platforms.proc_exit_code(platforms.proc_handle(pi))
	if !done {
		lua_pushstring(L, "running")
		return 1
	}
	platforms.proc_release(pi)
	delete_key(&lua_runs, id)
	lua_pushinteger(L, i64(code))
	return 1
}

// Only below the APP folder or a theme folder in themes/ (dev: ../themes; never themes/default), never
// the folder itself, never the running channel's own folder.
lua_remove_dir :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	path := lua_plugin_path(L, lua_string(L, 1))
	full, err := filepath.abs(path, context.temp_allocator)
	below :: proc(dir, full: string) -> (rel: string, ok: bool) {
		if dir == "" do return
		root, _ := filepath.abs(dir, context.temp_allocator)
		r, rerr := filepath.rel(root, full, context.temp_allocator)
		if rerr != nil || r == "." || strings.has_prefix(r, "..") || filepath.is_abs(r) do return
		return r, true
	}
	_, in_app := below(app.exe_dir, full)
	theme_rel, in_themes := below(themes_dir(), full)
	top := theme_rel
	if i := strings.index_any(top, `\/`); i >= 0 do top = top[:i]
	bad := path == "" || err != nil || !(in_app || in_themes) || (in_themes && eq_fold(top, UI_FX_DEFAULT))
	if !bad && channel_running() && chan.running < len(chan.list) {
		own, _ := filepath.abs(chan.list[chan.running].dir, context.temp_allocator)
		if eq_fold(own, full) do bad = true
	}
	if bad do return lua_fail(L, "not allowed")
	if !os.exists(full) {
		lua_pushboolean(L, 1)
		return 1
	}
	if e := os.remove_all(full); e != nil do return lua_fail(L, os.error_string(e))
	lua_pushboolean(L, 1)
	return 1
}
