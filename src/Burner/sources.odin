package burner

import "base:runtime"
import "core:c"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:thread"
import win "core:sys/windows"
import plat "../saber/platforms"
import rl "vendor:raylib"

// Game sources: `sources/*.lua` (embedded) + `APP\burner\sources\*.lua` (same name overrides).
// A script returns a table: name, description, properties, actions, and optional hooks
// list(self) / search(self, query) / details(self, game). Every call runs on a worker thread in
// a fresh Lua state; the API is in SOURCES.md. Property values live in APP\burner\sources.ini
// (secrets encrypted for the current Windows user).

BUILTIN_SOURCES := #load_directory("sources")
BUILTIN_LIBS := #load_directory("sources/lib") // require("name") from any source

Prop_Kind :: enum {
	String,
	Secret,
	Folder,
	File,
	Bool,
	Number,
	Choice,
	Info,   // read-only text the script sets with Prop_Set (e.g. "Logged in as ...")
	Hidden, // not shown; saved encrypted (tokens)
}

Prop :: struct {
	key, label, hint, def: string,
	kind:                  Prop_Kind,
	options:               [dynamic]string,
	field:                 Field,
	on:                    bool,
	choice:                int,
	info:                  string,
}

Source :: struct {
	id, name, description: string,
	origin:                string, // "built-in" or the override file
	script:                string,
	props:                 [dynamic]^Prop,
	actions:               [dynamic]string,
	has_list:              bool,
	has_search:            bool,
	has_details:           bool,
	color:                 rl.Color, // of its label on the cards
	store:                 bool, // has its own entry in Browse (Steam, GOG); else its games sit under their console
	has_install:           bool,
	mods:                  bool, // ports, ROM hacks and mods: they have their own tab (tab_mods.odin)
	connect_prop, connect_label, connect_text: string, // Browse asks to set the source up while this property is empty
	enabled:               bool,
	load_error:            string,
	games:                 [dynamic]^Game, // last list()
	results:               [dynamic]^Game, // last search()
	listed:                bool, // list() ran (or came from cache)
	cache_dirty:           bool, // on-demand details arrived; saved a few seconds later
	cache_saved:           f64,
	detail_errors:         int,
	// worker side, guarded by mu
	mu:                    sync.Mutex,
	busy:                  bool,
	task_name:             string,
	status:                string,
	error:                 string,
	log:                   [dynamic]string,
	done:                  ^Task,
}

sources: [dynamic]^Source

Task_Kind :: enum {
	List,
	Search,
	Action,
	Add,     // details() + art download for a game getting a saved setup
	Remove,  // remove(): takes an installed port or mod off this PC again
	Install, // install(): downloads and runs the game's installer, or hands over to the store's app
	Details, // on-demand details() for a game on screen (details queue)
}

Task :: struct {
	src:          ^Source,
	kind:         Task_Kind,
	script:       string,
	query:        string,
	action:       int,
	game:         ^Game,
	dir:          string, // Add: My_Game folder for the art
	props:        [dynamic][2]string,
	games:        [dynamic]^Game,
	art:          [3]string, // Add: cover, logo, icon files
	err:          string,
	prop_updates: [dynamic][2]string,
	library:      [dynamic]^Game, // for a source of mods: the games on this PC (Library())
	external:     bool, // Install: the store's own app does it from here
}

@(thread_local)
cur_task: ^Task

adds_mu: sync.Mutex
adds_done: [dynamic]^Task

source_by_id :: proc(id: string) -> ^Source {
	for s in sources do if s.id == id do return s
	return nil
}

// ======== loading ========

load_sources :: proc() {
	scripts: map[string][2]string // id -> {script, origin}
	defer delete(scripts)
	// files starting with "_" are parked (not loaded)
	for f in BUILTIN_SOURCES {
		if ext_lower(f.name) != ".lua" || strings.has_prefix(f.name, "_") do continue
		scripts[filepath.stem(f.name)] = {string(f.data), "built-in"}
	}
	user_dir := data_path("sources")
	for e in list_dir(user_dir) {
		if e.is_dir || ext_lower(e.name) != ".lua" || strings.has_prefix(e.name, "_") do continue
		p := fmt.tprintf("%s\\%s", user_dir, e.name)
		data, err := os.read_entire_file(p, context.temp_allocator)
		if err == nil do scripts[filepath.stem(e.name)] = {string(data), p}
	}
	ids: [dynamic]string
	defer delete(ids)
	for id in scripts do append(&ids, id)
	slice.sort(ids[:])
	for id in ids {
		s := new(Source)
		s.id = strings.clone(id)
		s.script = strings.clone(scripts[id][0])
		s.origin = strings.clone(scripts[id][1])
		s.enabled = true
		read_source_meta(s)
		append(&sources, s)
	}
	load_source_settings()
	for s in sources do load_games_cache(s)
}

// Runs the script once on the main thread to read its declarations.
read_source_meta :: proc(s: ^Source) {
	L := new_lua(s.id)
	defer lua_close(L)
	if !load_script(L, s.script, s.id) {
		s.load_error = strings.clone(lua_string(L, -1))
		s.name = strings.clone(s.id)
		return
	}
	s.name = lua_field_str(L, -1, "name")
	if s.name == "" do s.name = strings.clone(s.id)
	s.description = lua_field_str(L, -1, "description")
	s.color = color_from_hex(lua_field_str(L, -1, "color", context.temp_allocator))
	s.has_list = lua_field_type(L, -1, "list") == LUA_TFUNCTION
	s.has_search = lua_field_type(L, -1, "search") == LUA_TFUNCTION
	s.has_details = lua_field_type(L, -1, "details") == LUA_TFUNCTION
	s.has_install = lua_field_type(L, -1, "install") == LUA_TFUNCTION
	if lua_getfield(L, -1, "connect") == LUA_TTABLE {
		s.connect_prop = lua_field_str(L, -1, "prop")
		s.connect_label = lua_field_str(L, -1, "label")
		s.connect_text = lua_field_str(L, -1, "text")
	}
	lua_pop(L, 1)
	lua_getfield(L, -1, "store")
	s.store = lua_toboolean(L, -1) != 0
	lua_pop(L, 1)
	lua_getfield(L, -1, "mods")
	s.mods = lua_toboolean(L, -1) != 0
	lua_pop(L, 1)
	if lua_getfield(L, -1, "properties") == LUA_TTABLE {
		n := i64(lua_rawlen(L, -1))
		for i in 1 ..= n {
			if lua_rawgeti(L, -1, i) == LUA_TTABLE {
				p := new(Prop)
				p.key = lua_field_str(L, -1, "key")
				p.label = lua_field_str(L, -1, "label")
				if p.label == "" do p.label = strings.clone(p.key)
				p.hint = lua_field_str(L, -1, "hint")
				kind := lua_field_str(L, -1, "type", context.temp_allocator)
				switch kind {
				case "secret", "password": p.kind = .Secret
				case "folder": p.kind = .Folder
				case "file": p.kind = .File
				case "bool": p.kind = .Bool
				case "number": p.kind = .Number
				case "choice": p.kind = .Choice
				case "info": p.kind = .Info
				case "hidden": p.kind = .Hidden
				case: p.kind = .String
				}
				p.field.secret = p.kind == .Secret
				// default: string, number or bool
				switch lua_getfield(L, -1, "default") {
				case LUA_TBOOLEAN: p.def = strings.clone(lua_toboolean(L, -1) != 0 ? "1" : "0")
				case LUA_TSTRING, LUA_TNUMBER: p.def = strings.clone(lua_string(L, -1))
				}
				lua_pop(L, 1)
				if lua_getfield(L, -1, "options") == LUA_TTABLE {
					for j in 1 ..= i64(lua_rawlen(L, -1)) {
						lua_rawgeti(L, -1, j)
						append(&p.options, strings.clone(lua_string(L, -1)))
						lua_pop(L, 1)
					}
				}
				lua_pop(L, 1)
				prop_set_value(p, p.def)
				if p.key != "" do append(&s.props, p)
			}
			lua_pop(L, 1)
		}
	}
	lua_pop(L, 1)
	if lua_getfield(L, -1, "actions") == LUA_TTABLE {
		for i in 1 ..= i64(lua_rawlen(L, -1)) {
			if lua_rawgeti(L, -1, i) == LUA_TTABLE do append(&s.actions, lua_field_str(L, -1, "label"))
			lua_pop(L, 1)
		}
	}
	lua_pop(L, 1)
}

// "#8a4fd0"; anything else = the muted text colour
color_from_hex :: proc(s: string) -> rl.Color {
	v, ok := strconv.parse_u64_of_base(strings.trim_prefix(s, "#"), 16)
	if !ok || len(s) != 7 do return COL_MUTED
	return {u8(v >> 16), u8(v >> 8), u8(v), 255}
}

prop_value :: proc(p: ^Prop) -> string {
	switch p.kind {
	case .Bool: return p.on ? "1" : "0"
	case .Choice: return p.choice >= 0 && p.choice < len(p.options) ? p.options[p.choice] : ""
	case .Info: return p.info
	case .String, .Secret, .Folder, .File, .Number, .Hidden: return field_str(&p.field)
	}
	return ""
}

prop_set_value :: proc(p: ^Prop, v: string) {
	switch p.kind {
	case .Bool:
		p.on = v == "1" || v == "true"
	case .Choice:
		p.choice = 0
		for o, i in p.options do if o == v do p.choice = i
	case .Info:
		delete(p.info)
		p.info = strings.clone(v)
	case .String, .Secret, .Folder, .File, .Number, .Hidden:
		field_set(&p.field, v)
	}
}

source_prop :: proc(s: ^Source, key: string) -> ^Prop {
	for p in s.props do if p.key == key do return p
	return nil
}

// ======== settings ========

load_source_settings :: proc() {
	secs, ok := ini_load(data_path("sources.ini"))
	if !ok {
		migrate_old_settings()
		return
	}
	for &sec in secs {
		s := source_by_id(sec.name)
		if s == nil do continue
		s.enabled = ini_get(&sec, "_enabled", "1") == "1"
		for pair in sec.pairs {
			if p := source_prop(s, pair.key); p != nil {
				prop_set_value(p, p.kind == .Secret || p.kind == .Hidden ? unprotect_secret(pair.value) : pair.value)
			}
		}
	}
}

// First run after the rewrite: carry over the old Flasher's GOG folder / preconfig source.
migrate_old_settings :: proc() {
	secs, ok := ini_load(fmt.tprintf("%s\\SaberFlasher.ini", app_dir))
	if !ok do return
	for &sec in secs {
		for pair in sec.pairs {
			if pair.key == "gog_dir" && pair.value != "" {
				if s := source_by_id("gog"); s != nil {
					if p := source_prop(s, "games_dir"); p != nil do prop_set_value(p, pair.value)
				}
			}
			if pair.key == "source" && pair.value != "" {
				if s := source_by_id("preconfigs"); s != nil {
					if p := source_prop(s, "folder"); p != nil do prop_set_value(p, pair.value)
				}
			}
		}
	}
	save_source_settings()
}

save_source_settings :: proc() {
	sb := strings.builder_make(context.temp_allocator)
	for s in sources {
		fmt.sbprintf(&sb, "[%s]\n", s.id)
		ini_kv(&sb, "_enabled", s.enabled ? "1" : "0")
		for p in s.props {
			if p.kind == .Info && p.info == "" do continue
			v := prop_value(p)
			ini_kv(&sb, p.key, p.kind == .Secret || p.kind == .Hidden ? protect_secret(v) : v)
		}
		strings.write_byte(&sb, '\n')
	}
	make_dirs(data_dir)
	write_file(data_path("sources.ini"), transmute([]u8)strings.to_string(sb))
}

source_fields_changed :: proc(s: ^Source) -> bool {
	changed := false
	for p in s.props {
		if p.field.changed do changed = true
		p.field.changed = false
	}
	return changed
}

// ======== game cache (so the grids fill instantly on start) ========

games_cache_path :: proc(s: ^Source) -> string {
	return data_path("cache", fmt.tprintf("%s.games.ini", s.id))
}

load_games_cache :: proc(s: ^Source) {
	secs, ok := ini_load(games_cache_path(s))
	if !ok do return
	for &sec in secs {
		if sec.name != "game" do continue
		g := new(Game)
		g.source = strings.clone(s.id)
		next: for pair in sec.pairs {
			v := strings.clone(pair.value)
			for f in GAME_STRINGS do if string(f.key) == pair.key {
				dst := game_str(g, f)
				delete(dst^)
				dst^ = v
				continue next
			}
			switch pair.key {
			case "drm":
				g.drm = drm_from_key(v)
				delete(v)
			case "bytes":
				g.bytes, _ = strconv.parse_i64(v)
				delete(v)
			case "rom": append(&g.roms, v)
			case "patch": append(&g.patches, v)
			case "controller":
				g.pad = pad_from_key(v)
				delete(v)
			case "download":
				g.download, _ = strconv.parse_i64(v)
				delete(v)
			case "update":
				g.update = v == "1"
				delete(v)
			case "detailed":
				g.detailed = v == DETAILS_VERSION
				delete(v)
			case: delete(v)
			}
		}
		append(&s.games, g)
	}
	s.listed = len(s.games) > 0
}

// Bumped when details() learns to bring something new: every game is asked about once more.
DETAILS_VERSION :: "3"

save_games_cache :: proc(s: ^Source) {
	sb := strings.builder_make(context.temp_allocator)
	for g in s.games {
		strings.write_string(&sb, "[game]\n")
		for f in GAME_STRINGS do if v := game_str(g, f)^; v != "" do ini_kv(&sb, string(f.key), v)
		if g.drm != .Unknown do ini_kv(&sb, "drm", DRM_KEYS[g.drm])
		if g.bytes > 0 do ini_kv(&sb, "bytes", fmt.tprintf("%d", g.bytes))
		if g.download > 0 do ini_kv(&sb, "download", fmt.tprintf("%d", g.download))
		if g.update do ini_kv(&sb, "update", "1")
		for r in g.roms do ini_kv(&sb, "rom", r)
		for p in g.patches do ini_kv(&sb, "patch", p)
		if g.pad != .Unknown do ini_kv(&sb, "controller", PAD_KEYS[g.pad])
		if g.detailed do ini_kv(&sb, "detailed", DETAILS_VERSION)
	}
	s.cache_dirty = false
	make_dirs(data_path("cache"))
	write_file(games_cache_path(s), transmute([]u8)strings.to_string(sb))
}

// ======== tasks ========

source_busy :: proc(s: ^Source) -> bool {
	return sync.atomic_load(&s.busy)
}

task_beside :: proc(k: Task_Kind) -> bool {
	return k == .Add || k == .Install || k == .Remove
}

// .Add, .Install and .Remove tasks run beside the others (they don't take the source's busy slot).
start_task :: proc(s: ^Source, kind: Task_Kind, query := "", action := 0, game: ^Game = nil, dir := "") -> bool {
	if s.load_error != "" do return false
	if !task_beside(kind) && source_busy(s) do return false
	t := new(Task)
	t.src = s
	t.kind = kind
	t.script = strings.clone(s.script)
	t.query = strings.clone(query)
	t.action = action
	t.game = game != nil ? game_clone(game) : nil
	t.dir = strings.clone(dir)
	if s.mods do t.library = library_snapshot()
	for p in s.props do append(&t.props, [2]string{strings.clone(p.key), strings.clone(prop_value(p))})
	name: string
	switch kind {
	case .List: name = "Loading games"
	case .Search: name = fmt.tprintf("Searching \"%s\"", query)
	case .Action: name = action < len(s.actions) ? s.actions[action] : "Action"
	case .Add, .Details: name = "Fetching game details"
	case .Install: name = "Installing"
	case .Remove: name = "Removing"
	}
	if !task_beside(kind) {
		sync.guard(&s.mu)
		delete(s.task_name)
		s.task_name = strings.clone(name)
		delete(s.error)
		s.error = ""
		sync.atomic_store(&s.busy, true)
	}
	thread.create_and_start_with_data(t, run_task, self_cleanup = true)
	return true
}

task_free :: proc(t: ^Task) {
	delete(t.script); delete(t.query); delete(t.dir); delete(t.err)
	if t.game != nil do game_free(t.game)
	for kv in t.props {
		delete(kv[0]); delete(kv[1])
	}
	delete(t.props)
	for kv in t.prop_updates {
		delete(kv[0]); delete(kv[1])
	}
	delete(t.prop_updates)
	for g in t.games do game_free(g)
	delete(t.games)
	for g in t.library do game_free(g)
	delete(t.library)
	for a in t.art do delete(a)
	free(t)
}

source_log :: proc(s: ^Source, msg: string) {
	sync.guard(&s.mu)
	append(&s.log, strings.clone(msg))
	if len(s.log) > 300 {
		delete(s.log[0])
		ordered_remove(&s.log, 0)
	}
}

run_task :: proc(data: rawptr) {
	context = runtime.default_context()
	t := (^Task)(data)
	cur_task = t
	defer {
		free_all(context.temp_allocator)
		if task_beside(t.kind) {
			sync.guard(&adds_mu)
			append(&adds_done, t)
		} else {
			sync.guard(&t.src.mu)
			t.src.done = t
			sync.atomic_store(&t.src.busy, false)
		}
	}
	L := new_lua(t.src.id)
	defer lua_close(L)
	if !load_script(L, t.script, t.src.id) {
		t.err = strings.clone(lua_string(L, -1))
		return
	}
	mod := lua_gettop(L)
	// self.props
	lua_createtable(L, 0, c.int(len(t.props)))
	for kv in t.props do lua_set_str(L, -1, cs(kv[0]), kv[1])
	lua_setfield(L, mod, "props")

	switch t.kind {
	case .List, .Search:
		lua_getfield(L, mod, t.kind == .List ? "list" : "search")
		lua_pushvalue(L, mod)
		nargs: c.int = 1
		if t.query != "" { // list: "refresh" = the user asked, don't trust a cache
			lua_push_str(L, t.query)
			nargs = 2
		}
		if !call_lua(L, nargs, 1) do return
		if lua_type(L, -1) == LUA_TTABLE {
			for i in 1 ..= i64(lua_rawlen(L, -1)) {
				if lua_rawgeti(L, -1, i) == LUA_TTABLE {
					g := game_from_lua(L, -1, t.src.id)
					if g.title != "" {
						g.search_hit = t.kind == .Search
						append(&t.games, g)
					} else {
						game_free(g)
					}
				}
				lua_pop(L, 1)
			}
		}
	case .Action:
		lua_getfield(L, mod, "actions")
		if lua_type(L, -1) != LUA_TTABLE || lua_rawgeti(L, -1, i64(t.action) + 1) != LUA_TTABLE {
			t.err = strings.clone("action not found")
			return
		}
		if lua_getfield(L, -1, "run") != LUA_TFUNCTION {
			t.err = strings.clone("action has no run function")
			return
		}
		lua_pushvalue(L, mod)
		if !call_lua(L, 1, 0) do return
	case .Add:
		g := t.game
		if !g.detailed && lua_field_type(L, mod, "details") == LUA_TFUNCTION {
			lua_getfield(L, mod, "details")
			lua_pushvalue(L, mod)
			push_game(L, g)
			if call_lua(L, 2, 1) && lua_type(L, -1) == LUA_TTABLE {
				d := game_from_lua(L, -1, t.src.id)
				game_merge(g, d)
				game_free(d)
			}
			if t.err != "" {
				// details failing isn't fatal: add what we have
				source_log(t.src, fmt.tprintf("details: %s", first_line(t.err)))
				delete(t.err)
				t.err = ""
			}
		}
		make_dirs(t.dir)
		srcs := [3]string{g.cover, g.logo, g.icon}
		names := [3]string{"cover", "logo", "icon"}
		for src, i in srcs {
			if src == "" do continue
			base := fmt.tprintf("%s\\%s", t.dir, names[i])
			if is_url(src) {
				url := strings.has_prefix(src, "//") ? fmt.tprintf("https:%s", src) : src
				if p, err := download_image(url, base); err == "" {
					t.art[i] = strings.clone(p)
				} else {
					source_log(t.src, fmt.tprintf("%s: %s", names[i], err))
				}
			} else if os.exists(src) {
				dst := fmt.tprintf("%s%s", base, ext_lower(src))
				if copy_file(src, dst) do t.art[i] = strings.clone(dst)
			}
		}
	case .Install, .Remove:
		if lua_getfield(L, mod, t.kind == .Install ? "install" : "remove") != LUA_TFUNCTION {
			t.err = strings.clone("this source can't do that")
			return
		}
		lua_pushvalue(L, mod)
		push_game(L, t.game)
		if !call_lua(L, 2, 1) do return
		t.external = lua_type(L, -1) == LUA_TSTRING && lua_string(L, -1) == "external"
	case .Details: // runs on the details workers (details_worker)
	}
}

// A Lua state with the standard libs, the API, require-able libs and the globals.
new_lua :: proc(source_id: string) -> ^lua_State {
	L := luaL_newstate()
	luaL_openlibs(L)
	register_api(L)
	install_libs(L)
	lua_push_str(L, app_dir)
	lua_setglobal(L, "APP_DIR")
	lua_push_str(L, source_id)
	lua_setglobal(L, "SOURCE_ID")
	lua_push_str(L, download_dir(source_id))
	lua_setglobal(L, "DOWNLOAD_DIR")
	return L
}

// sources/lib/*.lua (embedded) + APP\burner\sources\lib\*.lua (override / add) -> package.preload
install_libs :: proc(L: ^lua_State) {
	libs: map[string]string
	libs.allocator = context.temp_allocator
	for f in BUILTIN_LIBS do if ext_lower(f.name) == ".lua" do libs[filepath.stem(f.name)] = string(f.data)
	user := data_path("sources", "lib")
	for e in list_dir(user) {
		if e.is_dir || ext_lower(e.name) != ".lua" do continue
		data, err := os.read_entire_file(fmt.tprintf("%s\\%s", user, e.name), context.temp_allocator)
		if err == nil do libs[filepath.stem(e.name)] = string(data)
	}
	lua_getglobal(L, "package")
	lua_getfield(L, -1, "preload")
	for name, code in libs {
		if luaL_loadbufferx(L, raw_data(code), c.size_t(len(code)), cs(fmt.tprintf("=lib/%s.lua", name)), nil) == LUA_OK {
			lua_setfield(L, -2, cs(name))
		} else {
			lua_pop(L, 1)
		}
	}
	lua_pop(L, 2)
}

load_script :: proc(L: ^lua_State, script, name: string) -> bool {
	if luaL_loadbufferx(L, raw_data(script), c.size_t(len(script)), cs(fmt.tprintf("=%s.lua", name)), nil) != LUA_OK do return false
	if lua_pcall(L, 0, 1, 0) != LUA_OK do return false
	if lua_type(L, -1) != LUA_TTABLE {
		lua_pop(L, 1)
		lua_pushstring(L, "the script must return a table")
		return false
	}
	return true
}

lua_msgh :: proc "c" (L: ^lua_State) -> c.int {
	luaL_traceback(L, L, lua_tolstring(L, 1, nil), 1)
	return 1
}

// pcall with a traceback; on error stores it in cur_task.err.
call_lua :: proc(L: ^lua_State, nargs, nres: c.int) -> bool {
	base := lua_gettop(L) - nargs
	lua_pushcclosure(L, lua_msgh, 0)
	// move the handler below the function
	lua_rotate(L, base, 1)
	rc := lua_pcall(L, nargs, nres, base)
	lua_rotate(L, base, -1)
	lua_pop(L, 1)
	if rc != LUA_OK {
		cur_task.err = strings.clone(lua_string(L, -1))
		lua_pop(L, 1)
		return false
	}
	return true
}

game_from_lua :: proc(L: ^lua_State, idx: c.int, source: string) -> ^Game {
	t := lua_absindex(L, idx)
	g := new(Game)
	g.source = strings.clone(source)
	for f in GAME_STRINGS do if f.key != "tags" do game_str(g, f)^ = lua_field_str(L, t, f.key)
	g.drm = drm_from_key(lua_field_str(L, t, "drm", context.temp_allocator))
	g.pad = pad_from_key(lua_field_str(L, t, "controller", context.temp_allocator))
	g.bytes, _ = strconv.parse_i64(lua_field_str(L, t, "bytes", context.temp_allocator))
	g.download, _ = strconv.parse_i64(lua_field_str(L, t, "download", context.temp_allocator))
	lua_getfield(L, t, "update")
	g.update = lua_toboolean(L, -1) != 0
	lua_pop(L, 1)
	if g.id == "" {
		delete(g.id)
		g.id = strings.clone(g.title)
	}
	// tags: "a, b" or {"a", "b"}
	if lua_getfield(L, t, "tags") == LUA_TTABLE {
		parts: [dynamic]string
		parts.allocator = context.temp_allocator
		for i in 1 ..= i64(lua_rawlen(L, -1)) {
			lua_rawgeti(L, -1, i)
			append(&parts, strings.clone(lua_string(L, -1), context.temp_allocator))
			lua_pop(L, 1)
		}
		g.tags = strings.join(parts[:], ", ")
	} else if lua_type(L, -1) == LUA_TSTRING {
		g.tags = strings.clone(lua_string(L, -1))
	}
	lua_pop(L, 1)
	for key, i in ([2]cstring{"roms", "patches"}) {
		if lua_getfield(L, t, key) == LUA_TTABLE {
			for j in 1 ..= i64(lua_rawlen(L, -1)) {
				lua_rawgeti(L, -1, j)
				s := strings.clone(lua_string(L, -1))
				append(i == 0 ? &g.roms : &g.patches, s)
				lua_pop(L, 1)
			}
		}
		lua_pop(L, 1)
	}
	return g
}

push_game :: proc(L: ^lua_State, g: ^Game) {
	lua_createtable(L, 0, i32(len(GAME_STRINGS) + 5))
	lua_set_str(L, -1, "source", g.source)
	for f in GAME_STRINGS do lua_set_str(L, -1, f.key, game_str(g, f)^)
	lua_set_str(L, -1, "drm", DRM_KEYS[g.drm])
	lua_pushinteger(L, g.bytes)
	lua_setfield(L, -2, "bytes")
	for list, i in ([2][]string{g.roms[:], g.patches[:]}) {
		lua_createtable(L, c.int(len(list)), 0)
		for v, j in list {
			lua_push_str(L, v)
			lua_rawseti(L, -2, i64(j + 1))
		}
		lua_setfield(L, -2, i == 0 ? "roms" : "patches")
	}
	lua_set_str(L, -1, "controller", PAD_KEYS[g.pad])
}

// Non-empty fields of d replace g's.
game_merge :: proc(g, d: ^Game) {
	take :: proc(dst: ^string, src: string) {
		if src == "" do return
		delete(dst^)
		dst^ = strings.clone(src)
	}
	take(&g.title, d.title); take(&g.platform, d.platform); take(&g.cover, d.cover)
	take(&g.logo, d.logo); take(&g.icon, d.icon); take(&g.path, d.path); take(&g.exe, d.exe)
	take(&g.args, d.args); take(&g.tags, d.tags); take(&g.year, d.year); take(&g.description, d.description)
	if d.pad != .Unknown do g.pad = d.pad
	for r in d.roms do append(&g.roms, strings.clone(r))
	for p in d.patches do append(&g.patches, strings.clone(p))
}

// Main thread, every frame: apply finished tasks.
poll_sources :: proc() {
	{
		sync.guard(&adds_mu)
		for t in adds_done {
			if len(t.prop_updates) > 0 {
				for kv in t.prop_updates do if p := source_prop(t.src, kv[0]); p != nil do prop_set_value(p, kv[1])
				save_source_settings()
			}
			if t.kind != .Add do finish_install(t)
			else do finish_add(t)
			task_free(t)
		}
		clear(&adds_done)
	}
	for s in sources {
		t: ^Task
		{
			sync.guard(&s.mu)
			t = s.done
			s.done = nil
		}
		if t == nil do continue
		defer task_free(t)
		if len(t.prop_updates) > 0 {
			for kv in t.prop_updates {
				if p := source_prop(s, kv[0]); p != nil do prop_set_value(p, kv[1])
			}
			save_source_settings()
		}
		if t.err != "" {
			{
				sync.guard(&s.mu)
				delete(s.error)
				s.error = strings.clone(t.err)
			}
			source_log(s, fmt.tprintf("error: %s", t.err))
			set_status(fmt.tprintf("%s: %s", s.name, first_line(t.err)), COL_DANGER)
			if t.kind != .Add do continue
		}
		switch t.kind {
		case .List:
			// keep what on-demand details already fetched for games still listed
			old: map[string]^Game
			old.allocator = context.temp_allocator
			for g in s.games do old[g.id] = g
			for g in t.games do if o, ok := old[g.id]; ok && o.detailed do keep_details(g, o)
			for g in s.games do game_free(g)
			clear(&s.games)
			for g in t.games do append(&s.games, g)
			clear(&t.games)
			sort_games(s.games[:])
			s.listed = true
			save_games_cache(s)
			source_log(s, fmt.tprintf("%d games", len(s.games)))
			catalog_gen += 1
		case .Search:
			for g in s.results do game_free(g)
			clear(&s.results)
			for g in t.games do append(&s.results, g)
			clear(&t.games)
			source_log(s, fmt.tprintf("search \"%s\": %d results", t.query, len(s.results)))
			catalog_gen += 1
		case .Action:
			set_status(fmt.tprintf("%s: %s done", s.name, s.actions[t.action]), COL_OK)
		case .Add, .Install, .Remove, .Details:
		}
	}
	poll_details()
	now := rl.GetTime()
	for s in sources {
		if s.cache_dirty && now - s.cache_saved > 3 {
			save_games_cache(s)
			s.cache_saved = now
		}
	}
}

first_line :: proc(s: string) -> string {
	if i := strings.index_byte(s, '\n'); i >= 0 do return s[:i]
	return s
}

sort_games :: proc(gs: []^Game) {
	slice.sort_by(gs, proc(a, b: ^Game) -> bool {
		return strings.to_lower(a.title, context.temp_allocator) < strings.to_lower(b.title, context.temp_allocator)
	})
}

// ======== Lua API (worker thread; cur_task is the running task) ========

register_api :: proc(L: ^lua_State) {
	lua_register(L, "Http_Get", lua_Http_Get)
	lua_register(L, "Http_Post", lua_Http_Post)
	lua_register(L, "Json_Decode", lua_Json_Decode)
	lua_register(L, "Json_Encode", lua_Json_Encode)
	lua_register(L, "Url_Encode", lua_Url_Encode)
	lua_register(L, "Open_Url", lua_Open_Url)
	lua_register(L, "Log", lua_Log)
	lua_register(L, "print", lua_Log)
	lua_register(L, "Status", lua_Status)
	lua_register(L, "Prop", lua_Prop)
	lua_register(L, "Prop_Set", lua_Prop_Set)
	lua_register(L, "Dir_List", lua_Dir_List)
	lua_register(L, "File_Read", lua_File_Read)
	lua_register(L, "File_Exists", lua_File_Exists)
	lua_register(L, "Dir_Exists", lua_Dir_Exists)
	lua_register(L, "Ini_Read", lua_Ini_Read)
	lua_register(L, "Path_Join", lua_Path_Join)
	lua_register(L, "Env", lua_Env)
	lua_register(L, "Reg_Read", lua_Reg_Read)
	lua_register(L, "Reg_Keys", lua_Reg_Keys)
	lua_register(L, "Cache_Read", lua_Cache_Read)
	lua_register(L, "Cache_Write", lua_Cache_Write)
	lua_register(L, "Game_Scan", lua_Game_Scan)
	register_install_api(L)
	register_mods_api(L)
}

// Per-source scratch files: APP\burner\cache\src\<source>\<name>; "~name" is shared by all sources.
cache_file :: proc(name: string) -> string {
	if strings.has_prefix(name, "~") do return data_path("cache", "src", "_shared", sanitize_name(name[1:]))
	id := cur_task != nil ? cur_task.src.id : "_"
	return data_path("cache", "src", id, sanitize_name(name))
}

// Cache_Read(name): text or nil
lua_Cache_Read :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	data, err := os.read_entire_file(cache_file(opt_str(L, 1)), context.temp_allocator)
	if err != nil {
		lua_pushnil(L)
	} else {
		lua_pushlstring(L, raw_data(data), c.size_t(len(data)))
	}
	return 1
}

// Cache_Write(name, text): bool
lua_Cache_Write :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	p := cache_file(opt_str(L, 1))
	make_dirs(filepath.dir(p))
	lua_pushboolean(L, write_file(p, transmute([]u8)opt_str(L, 2)) ? 1 : 0)
	return 1
}

opt_str :: proc(L: ^lua_State, i: c.int) -> string {
	if lua_type(L, i) != LUA_TSTRING && lua_type(L, i) != LUA_TNUMBER do return ""
	return lua_string(L, i)
}

// headers from a Lua table {Name = "value"} at idx.
headers_from_lua :: proc(L: ^lua_State, idx: c.int) -> string {
	if lua_type(L, idx) != LUA_TTABLE do return ""
	t := lua_absindex(L, idx)
	sb := strings.builder_make(context.temp_allocator)
	lua_pushnil(L)
	for lua_next(L, t) != 0 {
		if lua_type(L, -2) == LUA_TSTRING do fmt.sbprintf(&sb, "%s: %s\r\n", lua_string(L, -2), lua_string(L, -1))
		lua_pop(L, 1)
	}
	return strings.to_string(sb)
}

push_http_result :: proc(L: ^lua_State, status: int, data: []u8, err: string) -> c.int {
	if err != "" {
		lua_pushnil(L)
		lua_pushinteger(L, i64(status))
		lua_push_str(L, err)
		return 3
	}
	lua_pushlstring(L, raw_data(data), c.size_t(len(data)))
	lua_pushinteger(L, i64(status))
	return 2
}

// body, status = Http_Get(url, [headers])
lua_Http_Get :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	status, data, err := http_request("GET", opt_str(L, 1), headers_from_lua(L, 2))
	defer delete(data)
	return push_http_result(L, status, data, err)
}

// body, status = Http_Post(url, body, [headers])
lua_Http_Post :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	body := opt_str(L, 2)
	hdr := headers_from_lua(L, 3)
	if hdr == "" || !strings.contains(strings.to_lower(hdr, context.temp_allocator), "content-type") {
		hdr = fmt.tprintf("%sContent-Type: application/x-www-form-urlencoded\r\n", hdr)
	}
	status, data, err := http_request("POST", opt_str(L, 1), hdr, transmute([]u8)body)
	defer delete(data)
	return push_http_result(L, status, data, err)
}

lua_Json_Decode :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	v, err := json.parse_string(opt_str(L, 1), parse_integers = true, allocator = context.temp_allocator)
	if err != nil {
		lua_pushnil(L)
		lua_push_str(L, fmt.tprintf("%v", err))
		return 2
	}
	push_json(L, v)
	return 1
}

push_json :: proc(L: ^lua_State, v: json.Value) {
	switch x in v {
	case json.Null: lua_pushnil(L)
	case json.Integer: lua_pushinteger(L, x)
	case json.Float: lua_pushnumber(L, x)
	case json.Boolean: lua_pushboolean(L, x ? 1 : 0)
	case json.String: lua_push_str(L, x)
	case json.Array:
		lua_createtable(L, c.int(len(x)), 0)
		for e, i in x {
			push_json(L, e)
			lua_rawseti(L, -2, i64(i + 1))
		}
	case json.Object:
		lua_createtable(L, 0, c.int(len(x)))
		for k, e in x {
			push_json(L, e)
			lua_setfield(L, -2, cs(k))
		}
	}
}

lua_Json_Encode :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	sb := strings.builder_make(context.temp_allocator)
	json_from_lua(L, 1, &sb, 0)
	lua_push_str(L, strings.to_string(sb))
	return 1
}

json_from_lua :: proc(L: ^lua_State, idx: c.int, sb: ^strings.Builder, depth: int) {
	i := lua_absindex(L, idx)
	switch lua_type(L, i) {
	case LUA_TBOOLEAN:
		strings.write_string(sb, lua_toboolean(L, i) != 0 ? "true" : "false")
	case LUA_TNUMBER:
		if lua_isinteger(L, i) != 0 {
			fmt.sbprintf(sb, "%d", lua_tointegerx(L, i, nil))
		} else {
			fmt.sbprintf(sb, "%v", lua_tonumberx(L, i, nil))
		}
	case LUA_TSTRING:
		json_quote(sb, lua_string(L, i))
	case LUA_TTABLE:
		if depth > 32 {
			strings.write_string(sb, "null")
			return
		}
		n := lua_rawlen(L, i)
		if n > 0 {
			strings.write_byte(sb, '[')
			for k in 1 ..= i64(n) {
				if k > 1 do strings.write_byte(sb, ',')
				lua_rawgeti(L, i, k)
				json_from_lua(L, -1, sb, depth + 1)
				lua_pop(L, 1)
			}
			strings.write_byte(sb, ']')
		} else {
			strings.write_byte(sb, '{')
			first := true
			lua_pushnil(L)
			for lua_next(L, i) != 0 {
				if lua_type(L, -2) == LUA_TSTRING {
					if !first do strings.write_byte(sb, ',')
					first = false
					json_quote(sb, lua_string(L, -2))
					strings.write_byte(sb, ':')
					json_from_lua(L, -1, sb, depth + 1)
				}
				lua_pop(L, 1)
			}
			strings.write_byte(sb, '}')
		}
	case:
		strings.write_string(sb, "null")
	}
}

json_quote :: proc(sb: ^strings.Builder, s: string) {
	strings.write_byte(sb, '"')
	for r in s {
		switch r {
		case '"': strings.write_string(sb, "\\\"")
		case '\\': strings.write_string(sb, "\\\\")
		case '\n': strings.write_string(sb, "\\n")
		case '\r': strings.write_string(sb, "\\r")
		case '\t': strings.write_string(sb, "\\t")
		case:
			if r < 0x20 {
				fmt.sbprintf(sb, "\\u%04x", r)
			} else {
				strings.write_rune(sb, r)
			}
		}
	}
	strings.write_byte(sb, '"')
}

lua_Url_Encode :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	lua_push_str(L, url_encode(opt_str(L, 1)))
	return 1
}

lua_Open_Url :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	u := opt_str(L, 1)
	for scheme in ([]string{"http://", "https://", "steam://"}) do if strings.has_prefix(u, scheme) do plat.open_url(u)
	return 0
}

lua_Log :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	parts: [dynamic]string
	parts.allocator = context.temp_allocator
	for i in 1 ..= lua_gettop(L) {
		switch lua_type(L, i) {
		case LUA_TSTRING, LUA_TNUMBER: append(&parts, strings.clone(lua_string(L, i), context.temp_allocator))
		case LUA_TBOOLEAN: append(&parts, lua_toboolean(L, i) != 0 ? "true" : "false")
		case LUA_TNIL: append(&parts, "nil")
		case: append(&parts, "<table>")
		}
	}
	if cur_task != nil do source_log(cur_task.src, strings.join(parts[:], " ", context.temp_allocator))
	return 0
}

lua_Status :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	if cur_task == nil do return 0
	s := cur_task.src
	sync.guard(&s.mu)
	delete(s.status)
	s.status = strings.clone(opt_str(L, 1))
	return 0
}

lua_Prop :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	if cur_task == nil do return 0
	key := opt_str(L, 1)
	for kv in cur_task.props {
		if kv[0] == key {
			lua_push_str(L, kv[1])
			return 1
		}
	}
	lua_pushnil(L)
	return 1
}

// Prop_Set(key, value): saved when the task ends (tokens, "Logged in as ...").
lua_Prop_Set :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	if cur_task == nil do return 0
	key := strings.clone(opt_str(L, 1))
	val := ""
	switch lua_type(L, 2) {
	case LUA_TBOOLEAN: val = lua_toboolean(L, 2) != 0 ? "1" : "0"
	case LUA_TSTRING, LUA_TNUMBER: val = lua_string(L, 2)
	}
	append(&cur_task.prop_updates, [2]string{key, strings.clone(val)})
	for &kv in cur_task.props {
		if kv[0] == key {
			delete(kv[1])
			kv[1] = strings.clone(val)
			return 0
		}
	}
	append(&cur_task.props, [2]string{strings.clone(key), strings.clone(val)})
	return 0
}

// {drm=, reason=, exe=, bytes=, files=} for an installed game's folder (scan.odin)
lua_Game_Scan :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	s := scan_game(opt_str(L, 1), opt_str(L, 2))
	lua_createtable(L, 0, 5)
	lua_set_str(L, -1, "drm", DRM_KEYS[s.drm])
	lua_set_str(L, -1, "reason", s.reason)
	lua_set_str(L, -1, "exe", s.exe)
	lua_pushinteger(L, s.bytes)
	lua_setfield(L, -2, "bytes")
	lua_pushinteger(L, i64(s.files))
	lua_setfield(L, -2, "files")
	return 1
}

// { {name=, dir=, size=}, ... }
lua_Dir_List :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	entries := list_dir(opt_str(L, 1))
	lua_createtable(L, c.int(len(entries)), 0)
	for e, i in entries {
		lua_createtable(L, 0, 3)
		lua_set_str(L, -1, "name", e.name)
		lua_pushboolean(L, e.is_dir ? 1 : 0)
		lua_setfield(L, -2, "dir")
		lua_pushinteger(L, e.size)
		lua_setfield(L, -2, "size")
		lua_rawseti(L, -2, i64(i + 1))
	}
	return 1
}

lua_File_Read :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	data, err := os.read_entire_file(opt_str(L, 1), context.temp_allocator)
	if err != nil {
		lua_pushnil(L)
	} else {
		lua_pushlstring(L, raw_data(data), c.size_t(len(data)))
	}
	return 1
}

lua_File_Exists :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	p := opt_str(L, 1)
	lua_pushboolean(L, os.exists(p) && !os.is_dir(p) ? 1 : 0)
	return 1
}

lua_Dir_Exists :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	lua_pushboolean(L, os.is_dir(opt_str(L, 1)) ? 1 : 0)
	return 1
}

// { [section] = {key = value} }, keys before any section under "".
lua_Ini_Read :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	secs, ok := ini_load(opt_str(L, 1))
	if !ok {
		lua_pushnil(L)
		return 1
	}
	lua_createtable(L, 0, c.int(len(secs)))
	for &s in secs {
		lua_createtable(L, 0, c.int(len(s.pairs)))
		for p in s.pairs do lua_set_str(L, -1, cs(p.key), p.value)
		lua_setfield(L, -2, cs(s.name))
	}
	return 1
}

lua_Path_Join :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	sb := strings.builder_make(context.temp_allocator)
	for i in 1 ..= lua_gettop(L) {
		part := opt_str(L, i)
		if part == "" do continue
		if strings.builder_len(sb) > 0 {
			strings.write_byte(&sb, '\\')
			part = strings.trim_left(part, "\\/")
		}
		strings.write_string(&sb, strings.trim_right(part, "\\/"))
	}
	lua_push_str(L, strings.to_string(sb))
	return 1
}

lua_Env :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	lua_push_str(L, os.get_env(opt_str(L, 1), context.temp_allocator))
	return 1
}

// "HKLM\SOFTWARE\..." -> root + subkey
reg_split :: proc(path: string) -> (root: win.HKEY, sub: string, ok: bool) {
	head, _, rest := strings.partition(path, "\\")
	switch strings.to_upper(head, context.temp_allocator) {
	case "HKLM", "HKEY_LOCAL_MACHINE": return win.HKEY_LOCAL_MACHINE, rest, true
	case "HKCU", "HKEY_CURRENT_USER": return win.HKEY_CURRENT_USER, rest, true
	}
	return nil, "", false
}

KEY_WOW64_64KEY :: 0x0100
RRF_SUBKEY_WOW6464KEY :: 0x00010000
RRF_SUBKEY_WOW6432KEY :: 0x00020000

// Reg_Read("HKLM\\SOFTWARE\\...", "value"): string (64-bit view, then 32-bit) or nil
lua_Reg_Read :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	root, sub, ok := reg_split(opt_str(L, 1))
	if !ok {
		lua_pushnil(L)
		return 1
	}
	for view in ([2]u32{RRF_SUBKEY_WOW6464KEY, RRF_SUBKEY_WOW6432KEY}) {
		buf: [2048]u16
		size := u32(size_of(buf))
		if win.RegGetValueW(root, win.utf8_to_wstring(sub), win.utf8_to_wstring(opt_str(L, 2)), win.RRF_RT_REG_SZ | 0x4 | view, nil, raw_data(buf[:]), &size) == 0 {
			lua_push_str(L, w2s(buf[:]))
			return 1
		}
	}
	lua_pushnil(L)
	return 1
}

// Reg_Keys("HKLM\\SOFTWARE\\GOG.com\\Games"): subkey names (both views, no duplicates)
lua_Reg_Keys :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	lua_createtable(L, 0, 0)
	root, sub, ok := reg_split(opt_str(L, 1))
	if !ok do return 1
	seen: map[string]bool
	seen.allocator = context.temp_allocator
	n: i64 = 0
	for view in ([2]u32{KEY_WOW64_64KEY, win.KEY_WOW64_32KEY}) {
		key: win.HKEY
		if win.RegOpenKeyExW(root, win.utf8_to_wstring(sub), 0, win.KEY_READ | view, &key) != 0 do continue
		for i: u32 = 0; ; i += 1 {
			name: [256]u16
			nlen := u32(len(name))
			if win.RegEnumKeyExW(key, i, raw_data(name[:]), &nlen, nil, nil, nil, nil) != 0 do break
			s := w2s(name[:nlen])
			if seen[s] do continue
			seen[s] = true
			n += 1
			lua_push_str(L, s)
			lua_rawseti(L, -2, n)
		}
		win.RegCloseKey(key)
	}
	return 1
}
