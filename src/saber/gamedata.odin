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

// Game data: Saber-specific files about single games, kept per game in the plugin repos so
// everything about a game lives in one folder (SaberLauncherPlugins/Games/):
//
//   Games/<platform>/<Game>/gameids.txt    which games this is (same format as a mods folder's:
//                                          serials, ROM names without extension, or titles)
//   Games/<platform>/<Game>/game.ini       name, description, image (channels: ModHack...)
//   Games/<platform>/<Game>/preconfig.lua  run before the game starts (below)
//   Games/<platform>/<Game>/mods/...       ModHack's catalog (not synced here: ModHack reads it)
//
// Sync: the small text files at the top of each game folder (.lua .ini .txt .toml .json .cfg) are
// mirrored into APP/gamedata/<platform>/<Game>/. Each repo's tree comes from the store's refresh
// (store_on_tree) or, at most every GAMEDATA_SYNC_HOURS, from gamedata_sync at startup. Only files
// whose git sha changed are downloaded; APP/gamedata/.manifest records where each came from, so a
// file deleted upstream is deleted here too, and an earlier repo in public/pluginrepos.lua wins a
// game folder two repos have. Files put in APP/gamedata by hand aren't in the manifest: never touched.
//
// preconfig.lua returns a table (any field optional):
//
//   core_options = { dolphin_shader_compilation_mode = "2", dolphin_fastmem = true, ... }
//       libretro core options for this game only (true / false = "enabled" / "disabled"). They win
//       over the global ones (options.ini, the emulation menu) for this game's sessions.
//   preconfig = function(ctx) end
//       runs before the game starts, with the plugin API (Ini_Set on an emulator's config...) plus
//       Core_Option_Set(key, value). ctx = { platform, title, serial, rom, emulator ("retroarch" for
//       Saber's built-in emulation, else the external emulator: "Eden", "xemu"), core (the libretro
//       core's file), exe / exe_dir (external emulators), game_dir (this folder) }. It runs after the
//       emulator's own app.lua preconfig, so it can override what that set.
//   restore = function(ctx) end
//       after the game ends: undo changes to an emulator's shared config.
//
// SAVE_DIR = APP/savedata/games/<platform>/<Game>/. Runs under the Lua watchdog.

GAMEDATA_SYNC_HOURS :: 12
GAMEDATA_MAX_FILE :: 256 * 1024
GAMEDATA_EXTS :: [?]string{".lua", ".ini", ".txt", ".toml", ".json", ".cfg"}

Gamedata_Entry :: struct {
	repo, sha: string, // heap
}

Gamedata_Fetch :: struct {
	rel, repo, sha: string, // heap
}

gamedata: struct {
	manifest:  map[string]Gamedata_Entry, // rel ("wii/Mario Kart Wii/preconfig.lua") -> source
	loaded:    bool,
	gen:       int, // bumped by gamedata_sync; stale tree replies are ignored
	repos:     [dynamic]Store_Repo, // gamedata_sync's own list
	pending:   int, // its tree requests still running
	failed:    bool,
	fetches:   [dynamic]Gamedata_Fetch,
	// the running game's preconfig.lua
	L:         ^lua_State,
	ctx_ref:   c.int,
	title:     string,
	core_opts: map[string]string, // its core options for this session (retro_load_overrides)
}

gamedata_dir :: proc() -> string {
	return tjoin({app.exe_dir, "gamedata"})
}

// ---------------------------------------------------------------------------
// Manifest: "<rel>\t<owner/repo>\t<sha>" lines

gamedata_manifest_load :: proc() {
	if gamedata.loaded do return
	gamedata.loaded = true
	data, err := os.read_entire_file(tjoin({gamedata_dir(), ".manifest"}), context.temp_allocator)
	if err != nil do return
	text := string(data)
	for line in strings.split_lines_iterator(&text) {
		parts := strings.split(strings.trim_right(line, "\r"), "\t", context.temp_allocator)
		if len(parts) != 3 || parts[0] == "" do continue
		gamedata_manifest_put(parts[0], parts[1], parts[2])
	}
}

gamedata_manifest_put :: proc(rel, repo, sha: string) {
	gamedata_manifest_drop(rel)
	gamedata.manifest[strings.clone(rel)] = {strings.clone(repo), strings.clone(sha)}
}

gamedata_manifest_drop :: proc(rel: string) {
	if k, v := delete_key(&gamedata.manifest, rel); k != "" {
		delete(k)
		delete(v.repo)
		delete(v.sha)
	}
}

gamedata_manifest_save :: proc() {
	b := strings.builder_make(context.temp_allocator)
	for rel, e in gamedata.manifest do fmt.sbprintf(&b, "%s\t%s\t%s\n", rel, e.repo, e.sha)
	os.make_directory_all(gamedata_dir())
	_ = os.write_entire_file(tjoin({gamedata_dir(), ".manifest"}), b.buf[:])
}

// ---------------------------------------------------------------------------
// Sync

// Position of a repo in public/pluginrepos.lua (earlier wins), max(int) when it isn't listed.
gamedata_repo_rank :: proc(id: string) -> int {
	rank := 0
	for line in public_string_list("pluginrepos.lua", "") {
		r, ok := store_parse_repo(line)
		if !ok do continue
		match := eq_fold(fmt.tprintf("%s/%s", r.owner, r.name), id)
		delete(r.owner)
		delete(r.name)
		delete(r.branch)
		if match do return rank
		rank += 1
	}
	return max(int)
}

gamedata_wanted :: proc(name: string) -> bool {
	if name == "" || name[0] == '.' || name[0] == '_' do return false
	for e in GAMEDATA_EXTS do if has_ext(name, e) do return true
	return false
}

// A repo's git tree (GitHub's recursive tree reply): fetches the game data files that changed and
// deletes the ones this repo no longer has.
gamedata_from_tree :: proc(repo: ^Store_Repo, nodes: json.Array) {
	gamedata_manifest_load()
	id := fmt.tprintf("%s/%s", repo.owner, repo.name)
	rank := gamedata_repo_rank(id)
	seen := make(map[string]bool, allocator = context.temp_allocator)
	changed := false
	for n in nodes {
		o, _ := n.(json.Object)
		kind, _ := o["type"].(json.String)
		path, _ := o["path"].(json.String)
		sha, _ := o["sha"].(json.String)
		if kind != "blob" do continue
		parts := strings.split(path, "/", context.temp_allocator)
		if len(parts) != 4 || !eq_fold(parts[0], "games") do continue
		plat, game, file := ascii_lower(parts[1], context.temp_allocator), parts[2], parts[3]
		if plat == "" || plat[0] == '_' || plat[0] == '.' || game == "" || game[0] == '_' || game[0] == '.' do continue
		if !gamedata_wanted(file) do continue
		size: f64
		#partial switch v in o["size"] {
		case json.Float:   size = v
		case json.Integer: size = f64(v)
		}
		if size > GAMEDATA_MAX_FILE do continue
		rel := fmt.tprintf("%s/%s/%s", plat, game, file)
		if have, ok := gamedata.manifest[rel]; ok {
			if !eq_fold(have.repo, id) && gamedata_repo_rank(have.repo) < rank do continue // an earlier repo's
			if eq_fold(have.repo, id) && have.sha == sha && os.exists(tjoin({gamedata_dir(), rel})) {
				seen[rel] = true
				continue
			}
		} else if os.exists(tjoin({gamedata_dir(), rel})) {
			continue // put there by hand: the player's
		}
		seen[rel] = true
		gamedata_fetch(repo, path, rel, id, sha)
	}
	// files this repo had and doesn't any more
	gone := make([dynamic]string, context.temp_allocator)
	for rel, e in gamedata.manifest do if eq_fold(e.repo, id) && !seen[rel] do append(&gone, rel)
	for rel in gone {
		os.remove(tjoin({gamedata_dir(), rel}))
		gamedata_manifest_drop(rel)
		changed = true
	}
	if changed do gamedata_manifest_save()
}

gamedata_fetch :: proc(repo: ^Store_Repo, path, rel, id, sha: string) {
	for f in gamedata.fetches do if f.rel == rel do return // already coming (startup sync + store refresh)
	dest := tjoin({gamedata_dir(), rel})
	os.make_directory_all(filepath.dir(dest))
	append(&gamedata.fetches, Gamedata_Fetch{strings.clone(rel), strings.clone(id), strings.clone(sha)})
	http_start_native(store_raw_url(repo, path), fmt.tprintf("%s.part", dest), gamedata_on_file, {0, len(gamedata.fetches) - 1})
}

gamedata_on_file :: proc(req: ^Http_Request) {
	f := &gamedata.fetches[req.user[1]]
	defer {
		delete(f.rel)
		delete(f.repo)
		delete(f.sha)
		f^ = {}
		// all answered: the list can start over
		idle := true
		for x in gamedata.fetches do if x.rel != "" do idle = false
		if idle do clear(&gamedata.fetches)
	}
	if f.rel == "" do return
	dest := tjoin({gamedata_dir(), f.rel})
	if !req.ok {
		os.remove(req.path)
		plugin_logf("gamedata: %s: %s", f.rel, req.err)
		return
	}
	os.remove(dest)
	if os.rename(req.path, dest) != nil {
		plugin_logf("gamedata: couldn't write %s", dest)
		return
	}
	gamedata_manifest_put(f.rel, f.repo, f.sha)
	gamedata_manifest_save()
	plugin_logf("gamedata: %s from %s", f.rel, f.repo)
}

// At startup: refreshes the game data from every repo in public/pluginrepos.lua when the last full
// sync is older than GAMEDATA_SYNC_HOURS (one GitHub API call per repo). The store's Refresh also
// syncs, whenever it runs.
gamedata_sync :: proc(force := false) {
	if !online_enabled() || gamedata.pending > 0 do return
	stamp := tjoin({gamedata_dir(), ".synced"})
	now := time.to_unix_seconds(time.now())
	if !force {
		if data, err := os.read_entire_file(stamp, context.temp_allocator); err == nil {
			if last, ok := strconv.parse_i64(strings.trim_space(string(data))); ok && now - last < GAMEDATA_SYNC_HOURS * 3600 do return
		}
	}
	for r in gamedata.repos {
		delete(r.owner)
		delete(r.name)
		delete(r.branch)
		delete(r.err)
	}
	clear(&gamedata.repos)
	for line in public_string_list("pluginrepos.lua", "") {
		if r, ok := store_parse_repo(line); ok do append(&gamedata.repos, r)
	}
	if len(gamedata.repos) == 0 do return
	gamedata.gen += 1
	gamedata.pending = len(gamedata.repos)
	gamedata.failed = false
	for &r, i in gamedata.repos {
		url := fmt.tprintf("https://api.github.com/repos/%s/%s/git/trees/%s?recursive=1", r.owner, r.name, r.branch)
		http_start_native(url, "", gamedata_on_tree, {gamedata.gen, i})
	}
}

gamedata_on_tree :: proc(req: ^Http_Request) {
	if req.user[0] != gamedata.gen do return
	gamedata.pending -= 1
	defer if gamedata.pending == 0 && !gamedata.failed {
		os.make_directory_all(gamedata_dir())
		_ = os.write_entire_file(tjoin({gamedata_dir(), ".synced"}), transmute([]u8)fmt.tprintf("%d\n", time.to_unix_seconds(time.now())))
	}
	repo := &gamedata.repos[req.user[1]]
	root, perr := json.parse(req.body, allocator = context.temp_allocator)
	nodes, _ := root.(json.Object)["tree"].(json.Array)
	if !req.ok || perr != nil || nodes == nil {
		gamedata.failed = true
		plugin_logf("gamedata: %s/%s: %s", repo.owner, repo.name, req.ok ? "unexpected reply from GitHub" : req.err)
		return
	}
	gamedata_from_tree(repo, nodes)
}

// ---------------------------------------------------------------------------
// Matching a game to its folder

// Does this <Game> folder's gameids.txt list the game (serial, ROM name or title)?
gamedata_folder_matches :: proc(dir: string, g: ^Game) -> bool {
	if mods_folder_matches(dir, g) do return true
	if g.title == "" do return false
	data, err := os.read_entire_file(tjoin({dir, "gameids.txt"}), context.temp_allocator)
	if err != nil do return false
	text := string(data)
	for line in strings.split_lines_iterator(&text) {
		id := strings.trim_space(line)
		if id != "" && id[0] != '#' && eq_fold(id, g.title) do return true
	}
	return false
}

// The game's APP/gamedata/<platform>/<Game> folder, "" = none (temp).
gamedata_folder :: proc(g: ^Game) -> string {
	plat := RETRO_PLATFORM_DIR[g.platform]
	if plat == "" do return ""
	games, ok := list_dir(tjoin({gamedata_dir(), plat}))
	if !ok do return ""
	for gf in games do if gf.type == .Directory && gamedata_folder_matches(gf.fullpath, g) do return gf.fullpath
	return ""
}

// ---------------------------------------------------------------------------
// preconfig.lua

// Before a game starts: runs its preconfig.lua (if it has one). `emulator` = "retroarch" for Saber's
// built-in emulation (with the core's file in `core`), else the external emulator's name and `exe`.
gamedata_begin :: proc(g: ^Game, emulator, core, exe: string) {
	gamedata_end()
	dir := gamedata_folder(g)
	if dir == "" do return
	script := tjoin({dir, "preconfig.lua"})
	if !os.exists(script) do return
	plat := RETRO_PLATFORM_DIR[g.platform]
	L, err := lua_saber_state(script, dir, save_kind = fmt.tprintf("games/%s", plat))
	if L == nil {
		gamedata_fail(g.title, "preconfig.lua", err)
		return
	}
	lua_watch_install(L)
	lua_register(L, "Core_Option_Set", lua_core_option_set)
	lua_setglobal(L, "GAME") // the returned table
	gamedata.L = L
	gamedata.title = strings.clone(g.title)

	// core_options = { key = value }
	lua_getglobal(L, "GAME")
	if lua_getfield(L, -1, "core_options") == LUA_TTABLE {
		lua_pushnil(L)
		for lua_next(L, -2) != 0 {
			if lua_type(L, -2) == LUA_TSTRING do gamedata_core_opt(lua_string(L, -2), L, -1)
			lua_pop(L, 1)
		}
	}
	lua_pop(L, 2)

	// ctx, kept for restore
	lua_createtable(L, 0, 10)
	push_field(L, "platform", plat)
	push_field(L, "title", g.title)
	push_field(L, "serial", g.disc_serial)
	push_field(L, "rom", g.rom_path)
	push_field(L, "emulator", emulator)
	push_field(L, "core", core)
	push_field(L, "exe", exe)
	push_field(L, "exe_dir", exe != "" ? filepath.dir(exe) : "")
	push_field(L, "game_dir", dir)
	gamedata.ctx_ref = luaL_ref(L, LUA_REGISTRYINDEX)
	gamedata_call("preconfig")
	plugin_logf("gamedata: %s: preconfig.lua ran (%d core option(s))", g.title, len(gamedata.core_opts))
}

// After the game: its restore(ctx), then the state goes.
gamedata_end :: proc() {
	if gamedata.L != nil {
		gamedata_call("restore")
		lua_state_forget(gamedata.L)
		lua_close(gamedata.L)
		gamedata.L = nil
	}
	delete(gamedata.title)
	gamedata.title = ""
	for k, v in gamedata.core_opts {
		delete(k)
		delete(v)
	}
	clear(&gamedata.core_opts)
}

// GAME[name](ctx), if it's a function.
gamedata_call :: proc(name: cstring) {
	L := gamedata.L
	if L == nil do return
	top := lua_gettop(L)
	defer lua_settop(L, top)
	lua_getglobal(L, "GAME")
	if lua_type(L, -1) != LUA_TTABLE || lua_getfield(L, -1, name) != LUA_TFUNCTION do return
	lua_rawgeti(L, LUA_REGISTRYINDEX, i64(gamedata.ctx_ref))
	lua_watch_begin(L, always = true)
	ok := lua_pcall(L, 1, 0, 0) == LUA_OK
	lua_watch_end()
	if !ok do gamedata_fail(gamedata.title, string(name), lua_string(L, -1))
}

gamedata_fail :: proc(title, what, err: string) {
	plugin_logf("gamedata: %s: %s: %s", title, what, err)
	set_status("%s: game setup failed (%s)", title, err)
}

// The Lua value at idx as a core option value (true / false = "enabled" / "disabled").
gamedata_core_opt :: proc(key: string, L: ^lua_State, idx: c.int) {
	value: string
	switch lua_type(L, idx) {
	case LUA_TBOOLEAN: value = lua_toboolean(L, idx) != 0 ? "enabled" : "disabled"
	case LUA_TSTRING:  value = lua_string(L, idx)
	case LUA_TNUMBER:
		n := lua_tonumberx(L, idx, nil)
		value = n == f64(i64(n)) ? fmt.tprintf("%d", i64(n)) : fmt.tprintf("%v", n)
	case:
		return
	}
	if old_k, old_v := delete_key(&gamedata.core_opts, key); old_k != "" {
		delete(old_k)
		delete(old_v)
	}
	gamedata.core_opts[strings.clone(key)] = strings.clone(value)
}

// Core_Option_Set(key, value): a libretro core option for this game's session.
lua_core_option_set :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	if lua_type(L, 1) != LUA_TSTRING do return 0
	gamedata_core_opt(lua_string(L, 1), L, 2)
	return 0
}
