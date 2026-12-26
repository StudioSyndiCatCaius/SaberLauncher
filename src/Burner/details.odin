package burner

import "base:runtime"
import "core:c"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:thread"
import rl "vendor:raylib"

// On-demand details: when a game card becomes visible and its source has details(), the game
// is queued here. Two workers run details(self, game) in a Lua state kept per source (so the
// script and its requires load once per worker), newest request first. Results are merged into
// every copy of the game (library list + search results) and saved in the games cache, so each
// game is fetched once.

DETAIL_WORKERS :: 2
DETAIL_QUEUE_MAX :: 64

details_mu: sync.Mutex
details_sema: sync.Sema
details_queue: [dynamic]^Task // pending, newest last (workers pop from the end)
details_done: [dynamic]^Task
details_quit: bool
details_started: bool
details_requested: map[string]bool // main thread: source + id already queued / tried this session

detail_key :: proc(source, id: string) -> string {
	return fmt.tprintf("%s\x00%s", source, id)
}

// Main thread: queue details() for g unless it already has them or was tried.
request_details :: proc(g: ^Game) {
	if g.detailed || g.id == "" do return
	s := source_by_id(g.source)
	if s == nil || !s.has_details || s.load_error != "" do return
	key := detail_key(g.source, g.id)
	if key in details_requested do return
	details_requested[strings.clone(key)] = true
	if !details_started {
		details_started = true
		for _ in 0 ..< DETAIL_WORKERS do thread.create_and_start(details_worker, self_cleanup = true)
	}
	t := new(Task)
	t.src = s
	t.kind = .Details
	t.script = strings.clone(s.script)
	t.game = game_clone(g)
	for p in s.props do append(&t.props, [2]string{strings.clone(p.key), strings.clone(prop_value(p))})
	sync.guard(&details_mu)
	append(&details_queue, t)
	if len(details_queue) > DETAIL_QUEUE_MAX {
		// scrolled past long ago: drop it (it can be requested again when it shows up)
		old := details_queue[0]
		ordered_remove(&details_queue, 0)
		if k, ok := delete_key(&details_requested, detail_key(old.src.id, old.game.id)); ok do delete(k)
		task_free(old)
	} else {
		sync.sema_post(&details_sema)
	}
}

// Is a details() call queued or running for g?
details_pending :: proc(g: ^Game) -> bool {
	return !g.detailed && detail_key(g.source, g.id) in details_requested
}

Detail_State :: struct {
	L:      ^lua_State,
	script: string,
	ok:     bool,
}

details_worker :: proc() {
	context = runtime.default_context()
	states: map[string]Detail_State
	defer {
		for _, st in states do lua_close(st.L)
		delete(states)
	}
	for !details_quit {
		sync.sema_wait(&details_sema)
		if details_quit do break
		t: ^Task
		{
			sync.guard(&details_mu)
			if len(details_queue) > 0 do t = pop(&details_queue)
		}
		if t == nil do continue
		run_details(&states, t)
		free_all(context.temp_allocator)
		sync.guard(&details_mu)
		append(&details_done, t)
	}
}

run_details :: proc(states: ^map[string]Detail_State, t: ^Task) {
	cur_task = t
	defer cur_task = nil
	st, found := &states[t.src.id]
	if !found || st.script != t.script {
		if found {
			lua_close(st.L)
			delete(st.script)
		}
		states[t.src.id] = {}
		st = &states[t.src.id]
		st.L = new_lua(t.src.id)
		st.script = strings.clone(t.script) // the task is freed long before this state
		if load_script(st.L, t.script, t.src.id) {
			lua_setglobal(st.L, "__source")
			st.ok = true
		} else {
			t.err = strings.clone(lua_string(st.L, -1))
			lua_settop(st.L, 0)
		}
	}
	if !st.ok {
		if t.err == "" do t.err = strings.clone("script failed to load")
		return
	}
	L := st.L
	lua_settop(L, 0)
	lua_getglobal(L, "__source")
	mod := lua_gettop(L)
	lua_createtable(L, 0, c.int(len(t.props)))
	for kv in t.props do lua_set_str(L, -1, cs(kv[0]), kv[1])
	lua_setfield(L, mod, "props")
	if lua_getfield(L, mod, "details") != LUA_TFUNCTION {
		lua_settop(L, 0)
		return
	}
	lua_pushvalue(L, mod)
	push_game(L, t.game)
	if call_lua(L, 2, 1) && lua_type(L, -1) == LUA_TTABLE {
		append(&t.games, game_from_lua(L, -1, t.src.id))
	}
	lua_settop(L, 0)
}

// Main thread (from poll_sources): merge finished details into the catalog.
poll_details :: proc() {
	done: [dynamic]^Task
	done.allocator = context.temp_allocator
	{
		sync.guard(&details_mu)
		for t in details_done do append(&done, t)
		clear(&details_done)
	}
	for t in done {
		defer task_free(t)
		s := t.src
		if len(t.prop_updates) > 0 {
			for kv in t.prop_updates {
				if p := source_prop(s, kv[0]); p != nil do prop_set_value(p, kv[1])
			}
			save_source_settings()
		}
		if t.err != "" {
			s.detail_errors += 1
			if s.detail_errors <= 3 do source_log(s, fmt.tprintf("details (%s): %s", t.game.title, first_line(t.err)))
			continue
		}
		d := len(t.games) > 0 ? t.games[0] : nil
		for list, li in ([2][]^Game{s.games[:], s.results[:]}) {
			for g in list {
				if g.id != t.game.id do continue
				if d != nil do merge_details(g, d)
				g.detailed = true
				if li == 0 do s.cache_dirty = true
			}
		}
		catalog_gen += 1
	}
}

// details() results fill in art / metadata; what the list said about the local install stays.
merge_details :: proc(g, d: ^Game) {
	take :: proc(dst: ^string, src: string) {
		if src == "" do return
		delete(dst^)
		dst^ = strings.clone(src)
	}
	take(&g.cover, d.cover); take(&g.logo, d.logo); take(&g.icon, d.icon); take(&g.tags, d.tags)
	take(&g.year, d.year); take(&g.description, d.description)
	if d.pad != .Unknown do g.pad = d.pad
	if g.platform == "" do take(&g.platform, d.platform)
	if g.path == "" {
		take(&g.path, d.path); take(&g.exe, d.exe); take(&g.args, d.args)
	}
	if len(g.roms) == 0 do for r in d.roms do append(&g.roms, strings.clone(r))
	if len(g.patches) == 0 do for p in d.patches do append(&g.patches, strings.clone(p))
}

// A fresh list() result for a game that already had details: keep them.
keep_details :: proc(g, old: ^Game) {
	take :: proc(dst: ^string, src: string) {
		if src == "" do return
		delete(dst^)
		dst^ = strings.clone(src)
	}
	// art that's on this PC now beats what was looked up before
	if g.cover == "" || is_url(g.cover) do take(&g.cover, old.cover)
	if g.logo == "" || is_url(g.logo) do take(&g.logo, old.logo)
	take(&g.icon, old.icon); take(&g.tags, old.tags)
	take(&g.year, old.year); take(&g.description, old.description)
	if g.pad == .Unknown do g.pad = old.pad
	g.detailed = true
}

IDLE_DETAILS_SEC :: 0.4

// Main thread, every frame: with nothing on screen waiting, fetch the details of installed games one
// by one, so filtering and sorting know them all. everything: the store games too (Browse filters them).
details_idle :: proc(everything: bool) {
	@(static) next: f64
	now := rl.GetTime()
	if now < next do return
	next = now + IDLE_DETAILS_SEC
	{
		sync.guard(&details_mu)
		if len(details_queue) > 0 do return
	}
	for s in sources {
		if !s.enabled || !s.has_details || source_busy(s) do continue
		for g in s.games {
			if g.detailed || !(everything || game_installed(g)) || detail_key(g.source, g.id) in details_requested do continue
			request_details(g)
			return
		}
	}
}
