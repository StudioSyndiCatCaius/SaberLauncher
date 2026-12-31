package saber

import "base:runtime"
import "core:bytes"
import "core:c"
import "core:compress/zlib"
import "core:crypto/legacy/md5"
import "core:encoding/hex"
import "core:fmt"
import "core:math"
import "core:mem/virtual"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import rl "vendor:raylib"
import "platforms"

// Online Mode: the single switch for everything that touches the network (off by default).
// Plugins only get internet through these functions, and only while it's on:
//
//   Online()                                  -> true when Online Mode is on
//   Http_Get(url, function(ok, body, status) end [, headers])            -- body = error text when not ok
//   Http_Download(url, path, function(ok, err, status) end [, headers])  -- relative paths = the plugin's folder
//   headers: { ["Authorization"] = "Bearer ...", ... } sent with the request
//   Http_Pending()                            -> requests still running (handy for Dialog_Process)
//   Ws_Exchange(url, send, function(ok, replies | err, partial) end [, opts])   -- WebSockets, see below
//
// Requests run on worker threads; callbacks fire from the main loop. Turning Online Mode
// off is a killswitch: new requests fail at once, running transfers stop at the next chunk
// and report "Online mode was turned off", and actions marked `online = true` are disabled.

// The transfer itself is http_fetch below, over the OS transport in platforms (http_open...).

HTTP_MAX_BYTES :: 256 * 1024 * 1024

// Read by worker threads between chunks; bumped every time Online Mode turns off.
online_gen: u64

online_enabled :: proc() -> bool {
	return app.settings.online_mode
}

set_online_mode :: proc(on: bool) {
	if app.settings.online_mode == on do return
	app.settings.online_mode = on
	if !on do sync.atomic_add(&online_gen, 1)
	save_settings()
	plugins_broadcast("on_online", 1, proc(L: ^lua_State) { lua_pushboolean(L, online_enabled() ? 1 : 0) })
	set_status(on ? "Online Mode on: plugins may use the internet" : "Online Mode off: all online activity stopped")
	sfx_click()
}

Http_Request :: struct {
	// set by the main thread
	L:        ^lua_State,
	callback: c.int,
	url:      string,
	path:     string, // "" = keep the body in memory (Http_Get)
	headers:  string, // extra request headers, "Name: value" CRLF lines
	gen:      u64,
	on_done:  proc(r: ^Http_Request), // Odin callers (plugin store): called instead of a Lua callback
	user:     [2]int,
	// set by the worker
	ok:       bool,
	status:   int,
	body:     []u8,
	err:      string,
	done:     bool, // atomic
	got:      i64,  // atomic: bytes received so far
	total:    i64,  // atomic: Content-Length, 0 = unknown
	worker:   ^thread.Thread,
}

http_requests: [dynamic]^Http_Request

http_pending :: proc() -> int {
	return len(http_requests)
}

http_start :: proc(L: ^lua_State, url, path: string, callback: c.int, headers := "") {
	r := new(Http_Request)
	r.L = L != nil ? lua_main_state(L) : nil // a request made in a coroutine still answers on the state itself
	r.callback = callback
	r.url = strings.clone(url)
	r.path = strings.clone(path)
	r.headers = strings.clone(headers)
	r.gen = sync.atomic_load(&online_gen)
	append(&http_requests, r)
	if !online_enabled() {
		r.err = strings.clone("Online Mode is off (Settings)")
		sync.atomic_store(&r.done, true)
		return
	}
	r.worker = thread.create_and_start_with_data(r, http_worker)
}

// Same as http_start, for Odin code: on_done runs on the main loop (r is freed afterwards).
// The request stays valid until on_done returns (progress: atomic r.got / r.total).
http_start_native :: proc(url, path: string, on_done: proc(r: ^Http_Request), user: [2]int) -> ^Http_Request {
	http_start(nil, url, path, LUA_NOREF)
	r := http_requests[len(http_requests) - 1]
	r.on_done = on_done
	r.user = user
	return r
}

// Online Mode went off (or was toggled) since the request started.
http_killed :: proc(r: ^Http_Request) -> bool {
	return sync.atomic_load(&online_gen) != r.gen
}

// Downloads r.url into body and sets r.status. On failure sets r.err and returns false.
http_fetch :: proc(r: ^Http_Request, body: ^[dynamic]u8) -> bool {
	conn, err := platforms.http_open(r.url, r.headers)
	if err != "" {
		r.err = strings.clone(err)
		return false
	}
	defer platforms.http_close(conn)
	r.status = platforms.http_status(conn)
	if length := platforms.http_length(conn); length > 0 do sync.atomic_store(&r.total, length)

	buf: [16 * 1024]u8
	for {
		if http_killed(r) {
			r.err = strings.clone("Online Mode was turned off")
			return false
		}
		got, ok := platforms.http_read(conn, buf[:])
		if !ok {
			r.err = strings.clone("Connection dropped")
			return false
		}
		if got == 0 do break
		append(body, ..buf[:got])
		sync.atomic_store(&r.got, i64(len(body)))
		if len(body) > HTTP_MAX_BYTES {
			r.err = strings.clone("Response too large")
			return false
		}
	}
	return true
}

http_worker :: proc(data: rawptr) {
	r := (^Http_Request)(data)
	context = runtime.default_context()
	defer sync.atomic_store(&r.done, true)
	defer free_all(context.temp_allocator)

	body := make([dynamic]u8)
	if !http_fetch(r, &body) { // sets r.err
		delete(body)
		return
	}
	status := r.status
	if status != 200 {
		delete(body)
		r.err = fmt.aprintf("HTTP %d", status)
		return
	}
	if r.path != "" {
		os.make_directory_all(filepath.dir(r.path))
		if os.write_entire_file(r.path, body[:]) != nil {
			r.err = fmt.aprintf("Couldn't write %s", r.path)
			delete(body)
			return
		}
		delete(body)
	} else {
		r.body = body[:]
	}
	r.ok = true
}

// Delivers finished requests to their Lua callbacks. Called once per frame.
online_update :: proc() {
	url_images_update()
	ws_update()
	for i := 0; i < len(http_requests); {
		r := http_requests[i]
		if !sync.atomic_load(&r.done) {
			i += 1
			continue
		}
		ordered_remove(&http_requests, i)
		thread_end(&r.worker)
		if r.ok && sync.atomic_load(&online_gen) != r.gen {
			r.ok = false // finished just as the killswitch flipped
			r.err = strings.clone("Online Mode was turned off")
		}
		if r.on_done != nil do r.on_done(r)
		else do http_deliver(r)
		http_free(r)
	}
}

http_deliver :: proc(r: ^Http_Request) {
	if r.callback == LUA_NOREF do return
	L := r.L
	lua_rawgeti(L, LUA_REGISTRYINDEX, i64(r.callback))
	lua_pushboolean(L, r.ok ? 1 : 0)
	switch {
	case !r.ok: lua_pushstring(L, text_cs(r.err))
	case r.path != "": lua_pushstring(L, text_cs(r.path))
	case:
		lua_pushlstring(L, raw_data(r.body), c.size_t(len(r.body)))
	}
	lua_pushinteger(L, i64(r.status))
	if lua_pcall(L, 3, 0, 0) != LUA_OK {
		name := lua_owner_name(L)
		msg := lua_string(L, -1)
		plugin_logf("%s: http callback: %s", name, msg)
		set_status("%s: %s", name, msg)
		lua_pop(L, 1)
	}
}

http_free :: proc(r: ^Http_Request) {
	if r.callback != LUA_NOREF do luaL_unref(r.L, LUA_REGISTRYINDEX, r.callback)
	delete(r.url)
	delete(r.path)
	delete(r.headers)
	delete(r.body)
	delete(r.err)
	free(r)
}

// Waits for workers on exit; with Online Mode forced off they stop at the next chunk.
online_shutdown :: proc() {
	sync.atomic_add(&online_gen, 1)
	for r in http_requests {
		thread_end(&r.worker)
		r.callback = LUA_NOREF // Lua states are about to close
		http_free(r)
	}
	clear(&http_requests)
	ws_shutdown()
}

// ---------------------------------------------------------------------------
// Lua globals

lua_online :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	lua_pushboolean(L, online_enabled() ? 1 : 0)
	return 1
}

lua_http_pending :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	lua_pushinteger(L, i64(http_pending()))
	return 1
}

// Http_Get(url, callback)
lua_http_get :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	http_start(L, lua_string(L, 1), "", dialog_ref_arg(L, 2), lua_headers_arg(L, 3))
	return 0
}

// Http_Download(url, path, callback); relative paths land in the plugin's folder.
lua_http_download :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	path := lua_string(L, 2)
	if path == "" {
		lua_pushstring(L, "Http_Download: missing path")
		return lua_error(L)
	}
	http_start(L, lua_string(L, 1), lua_plugin_path(L, path), dialog_ref_arg(L, 3), lua_headers_arg(L, 4))
	return 0
}

// A { name = value } table as "name: value" CRLF lines (temp); "" when absent.
lua_headers_arg :: proc(L: ^lua_State, idx: c.int) -> string {
	if lua_type(L, idx) != LUA_TTABLE do return ""
	b := strings.builder_make(context.temp_allocator)
	lua_pushnil(L)
	for lua_next(L, idx) != 0 {
		if lua_type(L, -2) == LUA_TSTRING {
			k := lua_string(L, -2)
			v := lua_string(L, -1)
			if strings.index_any(k, "\r\n:") < 0 && strings.index_any(v, "\r\n") < 0 do fmt.sbprintf(&b, "%s: %s\r\n", k, v)
		}
		lua_pop(L, 1)
	}
	return strings.to_string(b)
}

// ======== websockets ========

// Ws_Exchange(url, send, callback [, { stop = "text" | {"text", ...}, count = 1, timeout = 15 }])
//   Opens a ws:// / wss:// socket, sends `send` (a string or a list of strings, as text messages) and
//   collects the text messages the server sends back. It ends when `count` of them contained one of
//   the `stop` strings (plain text, not patterns), when the server closes the socket, or when
//   `timeout` seconds pass with no message (60 s in all at most).
//   callback(true, { message, ... }) when it ended by `stop` or a close (no `stop`: a timeout too);
//   callback(false, err, { message, ... }) otherwise, with what did arrive.
// Made for request / answer protocols (Nostr relays: send a REQ, stop = '["EOSE"'). Needs Online Mode.

WS_MAX_BYTES :: 64 * 1024 * 1024
WS_MAX_SECONDS :: 60

Ws_Request :: struct {
	L:        ^lua_State,
	callback: c.int,
	url:      string,
	sends:    [dynamic]string,
	stop:     [dynamic]string,
	count:    int,
	timeout:  u32, // ms, per message
	gen:      u64,
	// set by the worker
	ok:       bool,
	err:      string,
	replies:  [dynamic]string,
	done:     bool, // atomic
	worker:   ^thread.Thread,
	// the socket, shared with the main loop's watchdog (ws_update) under lock
	lock:     sync.Mutex,
	conn:     platforms.Ws_Conn,
	open:     bool,
	aborted:  bool,
	started:  time.Tick,
	last:     i64, // atomic: tick (ns) of the last message / the connect
}

ws_requests: [dynamic]^Ws_Request

// Closes the socket of a stalled exchange from the main loop (see platforms.ws_abort).
ws_watchdog :: proc(r: ^Ws_Request) {
	if !sync.atomic_load(&r.open) do return
	idle := time.duration_seconds(time.tick_diff(time.Tick{sync.atomic_load(&r.last)}, time.tick_now()))
	total := time.duration_seconds(time.tick_since(r.started))
	if idle < f64(r.timeout) / 1000 && total < WS_MAX_SECONDS && sync.atomic_load(&online_gen) == r.gen do return
	sync.mutex_lock(&r.lock)
	defer sync.mutex_unlock(&r.lock)
	if r.open && !r.aborted {
		r.aborted = true
		platforms.ws_abort(r.conn)
	}
}

ws_worker :: proc(data: rawptr) {
	r := (^Ws_Request)(data)
	context = runtime.default_context()
	defer sync.atomic_store(&r.done, true)
	defer free_all(context.temp_allocator)

	conn, err := platforms.ws_open(r.url, r.timeout)
	if err != "" {
		r.err = strings.clone(err)
		return
	}
	sync.mutex_lock(&r.lock)
	r.conn = conn
	sync.atomic_store(&r.last, time.tick_now()._nsec)
	sync.atomic_store(&r.open, true)
	sync.mutex_unlock(&r.lock)
	defer {
		sync.mutex_lock(&r.lock)
		if r.aborted do conn.socket = nil // the watchdog closed it
		platforms.ws_close(conn)
		sync.atomic_store(&r.open, false)
		sync.mutex_unlock(&r.lock)
	}
	for m in r.sends {
		if !platforms.ws_send(conn, m) {
			r.err = strings.clone("Couldn't send the request")
			return
		}
	}
	start := r.started
	hits, total := 0, 0
	msg := make([dynamic]u8)
	defer delete(msg)
	for {
		if sync.atomic_load(&online_gen) != r.gen {
			r.err = strings.clone("Online Mode was turned off")
			return
		}
		if time.duration_seconds(time.tick_since(start)) > WS_MAX_SECONDS {
			r.err = strings.clone("Took too long")
			return
		}
		clear(&msg)
		closed, rerr := platforms.ws_receive(conn, &msg, WS_MAX_BYTES - total)
		sync.atomic_store(&r.last, time.tick_now()._nsec)
		sync.mutex_lock(&r.lock)
		aborted := r.aborted
		sync.mutex_unlock(&r.lock)
		if aborted { // the watchdog gave up on it
			if sync.atomic_load(&online_gen) != r.gen do rerr = "Online Mode was turned off"
			else if time.duration_seconds(time.tick_since(start)) > WS_MAX_SECONDS do rerr = "Took too long"
			else do rerr = "Timed out"
			closed = false
		}
		if closed {
			r.ok = true
			return
		}
		if rerr != "" {
			r.ok = len(r.stop) == 0 && rerr == "Timed out" // no end marker: silence is the end
			if !r.ok do r.err = strings.clone(rerr)
			return
		}
		total += len(msg)
		text := string(msg[:])
		append(&r.replies, strings.clone(text))
		for u in r.stop {
			if strings.contains(text, u) {
				hits += 1
				break
			}
		}
		if len(r.stop) > 0 && hits >= r.count {
			r.ok = true
			return
		}
	}
}

ws_update :: proc() {
	for i := 0; i < len(ws_requests); {
		r := ws_requests[i]
		if !sync.atomic_load(&r.done) {
			ws_watchdog(r)
			i += 1
			continue
		}
		ordered_remove(&ws_requests, i)
		thread_end(&r.worker)
		if r.ok && sync.atomic_load(&online_gen) != r.gen {
			r.ok = false
			r.err = strings.clone("Online Mode was turned off")
		}
		ws_deliver(r)
		ws_free(r)
	}
}

ws_deliver :: proc(r: ^Ws_Request) {
	if r.callback == LUA_NOREF do return
	L := r.L
	lua_rawgeti(L, LUA_REGISTRYINDEX, i64(r.callback))
	lua_pushboolean(L, r.ok ? 1 : 0)
	push_replies :: proc(L: ^lua_State, r: ^Ws_Request) {
		lua_createtable(L, c.int(len(r.replies)), 0)
		for m, k in r.replies {
			lua_pushlstring(L, raw_data(m), c.size_t(len(m)))
			lua_rawseti(L, -2, i64(k + 1))
		}
	}
	nargs: c.int = 2
	if r.ok {
		push_replies(L, r)
	} else {
		lua_pushstring(L, text_cs(r.err))
		push_replies(L, r)
		nargs = 3
	}
	if lua_pcall(L, nargs, 0, 0) != LUA_OK {
		name := lua_owner_name(L)
		msg := lua_string(L, -1)
		plugin_logf("%s: Ws_Exchange callback: %s", name, msg)
		set_status("%s: %s", name, msg)
		lua_pop(L, 1)
	}
}

ws_free :: proc(r: ^Ws_Request) {
	if r.callback != LUA_NOREF do luaL_unref(r.L, LUA_REGISTRYINDEX, r.callback)
	delete(r.url)
	for m in r.sends do delete(m)
	delete(r.sends)
	for m in r.stop do delete(m)
	delete(r.stop)
	for m in r.replies do delete(m)
	delete(r.replies)
	delete(r.err)
	free(r)
}

// A Lua state is closing: its exchanges finish unheard.
ws_forget :: proc(L: ^lua_State) {
	for r in ws_requests {
		if r.L != L || r.callback == LUA_NOREF do continue
		luaL_unref(r.L, LUA_REGISTRYINDEX, r.callback)
		r.callback = LUA_NOREF
	}
}

// On exit: finished workers are joined; one still waiting on a quiet server (up to its timeout) is
// left to the process exit rather than holding Saber open.
ws_shutdown :: proc() {
	for r in ws_requests {
		r.callback = LUA_NOREF
		if sync.atomic_load(&r.done) {
			thread_end(&r.worker)
			ws_free(r)
		}
	}
	clear(&ws_requests)
}

// Lua strings at idx: a string or a list of them.
ws_string_list :: proc(L: ^lua_State, idx: c.int, out: ^[dynamic]string) {
	switch lua_type(L, idx) {
	case LUA_TSTRING:
		append(out, strings.clone(lua_string(L, idx)))
	case LUA_TTABLE:
		n := int(lua_rawlen(L, idx))
		for k in 1 ..= n {
			if lua_rawgeti(L, idx, i64(k)) == LUA_TSTRING do append(out, strings.clone(lua_string(L, -1)))
			lua_pop(L, 1)
		}
	}
}

lua_ws_exchange :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	r := new(Ws_Request)
	r.L = lua_main_state(L)
	r.url = strings.clone(lua_string(L, 1))
	ws_string_list(L, 2, &r.sends)
	r.callback = dialog_ref_arg(L, 3)
	r.count = 1
	r.timeout = 15000
	if lua_type(L, 4) == LUA_TTABLE {
		lua_getfield(L, 4, "stop")
		ws_string_list(L, -1, &r.stop)
		lua_pop(L, 1)
		r.count = max(1, int(lua_field_num(L, 4, "count", 1)))
		r.timeout = u32(clamp(lua_field_num(L, 4, "timeout", 15), 1, WS_MAX_SECONDS) * 1000)
	}
	r.gen = sync.atomic_load(&online_gen)
	r.started = time.tick_now()
	append(&ws_requests, r)
	if !online_enabled() {
		r.err = strings.clone("Online Mode is off (Settings)")
		sync.atomic_store(&r.done, true)
		return 0
	}
	r.worker = thread.create_and_start_with_data(r, ws_worker)
	return 0
}

// ======== downloads ========

// Big downloads (game installers): streamed to disk, resumable, one at a time, owned by Saber
// (not by the Lua state that asked), so they keep going after a channel / plugin view closes.
// Keyed by destination path. Everything goes to `<path>.part` and is renamed when complete; a
// later Download() of the same path resumes the .part with an HTTP Range request.
//
//   Download(url, path [, headers]) -> true | nil, err     queue it (relative path = plugin / channel folder)
//   Download_Status(path) -> { state, got, total, error } | nil
//       state: "queued" | "downloading" | "done" | "failed" | "partial" (a .part left from before) ; nil = nothing
//   Download_Cancel(path)                                   stops it, keeping the .part for a resume
//
// Online Mode off stops them like any other transfer. A card bottom-right shows the progress.

// State of a download / batch (batches change it atomically, hence i32).
Job_State :: enum i32 {
	Queued,
	Running,
	Done,
	Failed,
}

DOWNLOAD_STATE_NAMES := [Job_State]string {
	.Queued  = "queued",
	.Running = "downloading",
	.Done    = "done",
	.Failed  = "failed",
}

Download_Job :: struct {
	url:      string,
	path:     string,
	headers:  string,
	name:     string, // file name, for the card
	state:    Job_State,
	err:      string,
	gen:      u64,
	worker:   ^thread.Thread,
	ended_at: f64,
	// shared with the worker
	got:      i64, // atomic: bytes on disk so far (including a resumed .part)
	total:    i64, // atomic: whole file size, 0 = unknown
	cancel:   bool, // atomic
	finished: bool, // atomic
	ok:       bool,
	w_err:    string, // worker's error (heap)
}

downloads: [dynamic]^Download_Job

dl_card: struct {
	t:     f32,
	meter: Speed_Meter,
}

DOWNLOAD_CARD_SEC :: 5.0

download_find :: proc(path: string) -> ^Download_Job {
	for d in downloads do if paths_equal(d.path, path) do return d
	return nil
}

download_start :: proc(url, path, headers: string) -> (ok: bool, err: string) {
	if !online_enabled() do return false, "Online Mode is off (Settings)"
	if d := download_find(path); d != nil {
		if d.state == .Queued || d.state == .Running do return true, ""
		// finished / failed before: start over (resumes from the .part)
		download_remove(d)
	}
	d := new(Download_Job)
	d.url = strings.clone(url)
	d.path = strings.clone(path)
	d.headers = strings.clone(headers)
	d.name = strings.clone(filepath.base(path))
	append(&downloads, d)
	return true, ""
}

download_remove :: proc(d: ^Download_Job) {
	for x, i in downloads do if x == d {
		ordered_remove(&downloads, i)
		break
	}
	thread_end(&d.worker)
	delete(d.url)
	delete(d.path)
	delete(d.headers)
	delete(d.name)
	delete(d.err)
	delete(d.w_err)
	free(d)
}

download_running :: proc() -> ^Download_Job {
	for d in downloads do if d.state == .Running do return d
	return nil
}

// Main loop, every scene: finishes jobs and starts the next queued one.
downloads_update :: proc() {
	for d in downloads {
		if d.state != .Running || !sync.atomic_load(&d.finished) do continue
		thread_end(&d.worker)
		d.state = d.ok ? .Done : .Failed
		delete(d.err)
		d.err = strings.clone(d.w_err)
		d.ended_at = rl.GetTime()
		if d.ok {
			set_status("Downloaded %s", d.name)
		} else if !sync.atomic_load(&d.cancel) {
			set_status("Download failed: %s (%s)", d.name, d.err)
		}
	}
	// cancelled jobs vanish once their worker is done
	for i := len(downloads) - 1; i >= 0; i -= 1 {
		d := downloads[i]
		if d.state != .Running && sync.atomic_load(&d.cancel) do download_remove(d)
	}
	if download_running() != nil do return
	for d in downloads {
		if d.state != .Queued do continue
		d.state = .Running
		d.gen = sync.atomic_load(&online_gen)
		speed_reset(&dl_card.meter)
		d.worker = thread.create_and_start_with_data(d, download_worker)
		break
	}
}

download_killed :: proc(d: ^Download_Job) -> bool {
	return sync.atomic_load(&d.cancel) || sync.atomic_load(&online_gen) != d.gen
}

// Streams d.url into `part`, resuming at `offset` (a Range request; a server that answers 200
// instead restarts the file). Returns "" on success, else the error.
download_fetch :: proc(d: ^Download_Job, part: string, offset: i64) -> string {
	headers := d.headers
	if offset > 0 do headers = fmt.tprintf("%sRange: bytes=%d-\r\n", headers, offset)
	conn, err := platforms.http_open(d.url, headers)
	if err != "" do return err
	defer platforms.http_close(conn)
	offset := offset
	switch status := platforms.http_status(conn); status {
	case 206:
	case 200: offset = 0 // no resume: start over
	case 416:
		if offset > 0 { // the .part is already whole
			sync.atomic_store(&d.got, offset)
			sync.atomic_store(&d.total, offset)
			return ""
		}
		return "HTTP 416"
	case: return fmt.tprintf("HTTP %d", status)
	}
	if length := platforms.http_length(conn); length > 0 do sync.atomic_store(&d.total, offset + length)
	sync.atomic_store(&d.got, offset)

	flags: os.File_Flags = {.Write, .Create}
	flags += offset > 0 ? {.Append} : {.Trunc}
	f, ferr := os.open(part, flags)
	if ferr != nil do return fmt.tprintf("Couldn't write %s", part)
	defer os.close(f)
	buf := make([]u8, 256 * 1024, context.temp_allocator)
	got := offset
	for {
		if download_killed(d) do return sync.atomic_load(&d.cancel) ? "Cancelled" : "Online Mode was turned off"
		n, ok := platforms.http_read(conn, buf)
		if !ok do return "Connection dropped (it resumes next time)"
		if n == 0 do break
		if _, werr := os.write(f, buf[:n]); werr != nil do return "Couldn't write to disk (full?)"
		got += i64(n)
		sync.atomic_store(&d.got, got)
	}
	if t := sync.atomic_load(&d.total); t > 0 && got < t do return "Connection dropped (it resumes next time)"
	return ""
}

download_worker :: proc(data: rawptr) {
	d := (^Download_Job)(data)
	context = runtime.default_context()
	defer sync.atomic_store(&d.finished, true)
	defer free_all(context.temp_allocator)
	fail :: proc(d: ^Download_Job, msg: string) {
		d.w_err = strings.clone(msg)
	}
	if !online_enabled() {
		fail(d, "Online Mode is off")
		return
	}
	part := strings.concatenate({d.path, ".part"}, context.temp_allocator)
	os.make_directory_all(filepath.dir(d.path)) // dir() is a view into the path: nothing to free
	offset: i64 = 0
	if fi, err := os.stat(part, context.temp_allocator); err == nil do offset = fi.size
	if err := download_fetch(d, part, offset); err != "" {
		fail(d, err)
		return
	}
	os.remove(d.path)
	if os.rename(part, d.path) != nil {
		fail(d, "Couldn't rename the finished download")
		return
	}
	d.ok = true
}

// Main loop, before the session ends.
downloads_shutdown :: proc() {
	for d in downloads do sync.atomic_store(&d.cancel, true)
	for len(downloads) > 0 do download_remove(downloads[len(downloads) - 1])
}

// ---------------------------------------------------------------------------
// Card

draw_download_card :: proc(w, h: f32) {
	now := rl.GetTime()
	d := download_running()
	queued := 0
	for x in downloads do if x.state == .Queued do queued += 1
	last: ^Download_Job
	if d == nil {
		for x in downloads do if (x.state == .Done || x.state == .Failed) && now - x.ended_at < DOWNLOAD_CARD_SEC do last = x
	}
	show := d != nil || last != nil
	if !modal_fade(&dl_card.t, show, 14) do return
	t := dl_card.t
	r := toast_card(w, h, 440, 104, t, last != nil && last.state == .Failed)
	if t < 0.5 do return

	// arrow into a tray
	icon := rl.Vector2{r.x + 52, r.y + r.height * 0.5}
	bob: f32 = d != nil ? 3 * math.sin(f32(rl.GetTime()) * 5) : 0
	col := COL_ACCENT
	rl.DrawRectangleRounded({icon.x - 4, icon.y - 22 + bob, 8, 22}, 0.5, 4, col)
	rl.DrawTriangle({icon.x - 12, icon.y - 2 + bob}, {icon.x, icon.y + 12 + bob}, {icon.x + 12, icon.y - 2 + bob}, col)
	rl.DrawRectangleRounded({icon.x - 20, icon.y + 16, 40, 5}, 1, 4, col)
	tx := r.x + 100
	tw := r.width - (tx - r.x) - 22

	if d == nil {
		if last == nil do return // fading out: the job is gone
		ok := last.state == .Done
		draw_t(ok ? "Download complete" : "Download failed", tx, r.y + 24, 21, COL_TEXT)
		draw_t_fit(ok ? last.name : last.err, tx, r.y + 56, tw, 15, COL_MUTED, false)
		return
	}
	draw_transfer_progress(r, tx, tw, queued, d.name, sync.atomic_load(&d.got), sync.atomic_load(&d.total), &dl_card.meter, false)
}

// A running download / batch: "Downloading · N more queued", its name, progress line and bar.
draw_transfer_progress :: proc(r: rl.Rectangle, tx, tw: f32, queued: int, name: string, got, total: i64, m: ^Speed_Meter, batch: bool) {
	draw_t_fit(queued > 0 ? fmt.tprintf("Downloading  ·  %d more queued", queued) : "Downloading", tx, r.y + 14, tw, 15, COL_MUTED, false)
	draw_t_fit(name, tx, r.y + 34, tw, 18, COL_TEXT, false)
	line, frac := progress_line(got, total, speed_step(m, got), batch ? "Starting…" : fmt_bytes(got))
	draw_t_fit(line, tx, r.y + 58, tw, 14, COL_MUTED, false)
	draw_progress_bar({tx, r.y + r.height - 22, tw, 8}, frac)
}

// ---------------------------------------------------------------------------
// Lua

// Download(url, path [, headers]) -> true | nil, err
lua_download :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	url := lua_string(L, 1)
	path := lua_plugin_path(L, lua_string(L, 2))
	if !strings.has_prefix(url, "https://") && !strings.has_prefix(url, "http://") || path == "" {
		return lua_fail(L, "Download: needs an http(s) url and a path")
	}
	ok, err := download_start(url, path, lua_headers_arg(L, 3))
	if !ok do return lua_fail(L, err)
	lua_pushboolean(L, 1)
	return 1
}

// Download_Status(path) -> { state, got, total, error } | nil
lua_download_status :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	path := lua_plugin_path(L, lua_string(L, 1))
	state, err: string
	got, total: i64
	if d := download_find(path); d != nil && !sync.atomic_load(&d.cancel) {
		state = DOWNLOAD_STATE_NAMES[d.state]
		err = d.err
		got, total = sync.atomic_load(&d.got), sync.atomic_load(&d.total)
		if d.state == .Done do got = total
	} else if fi, e := os.stat(path, context.temp_allocator); e == nil && fi.type != .Directory {
		state = "done"
		got, total = fi.size, fi.size
	} else if fi, e := os.stat(strings.concatenate({path, ".part"}, context.temp_allocator), context.temp_allocator); e == nil {
		state = "partial"
		got = fi.size
	} else {
		lua_pushnil(L)
		return 1
	}
	lua_createtable(L, 0, 4)
	push_field(L, "state", state)
	lua_pushnumber(L, f64(got))
	lua_setfield(L, -2, "got")
	lua_pushnumber(L, f64(total))
	lua_setfield(L, -2, "total")
	if err != "" do push_field(L, "error", err)
	return 1
}

lua_download_cancel :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	if d := download_find(lua_plugin_path(L, lua_string(L, 1))); d != nil {
		sync.atomic_store(&d.cancel, true)
		if d.state != .Running do d.state = .Failed // the update loop drops it
	}
	return 0
}

// ======== batch_download ========

// Batch downloads: many pieces fetched in parallel and written into files at given offsets, each
// optionally zlib-inflated and md5-checked. A generic engine for content-delivery systems that
// split files into chunks (the Lua side knows the service; Saber only moves bytes).
//
//   Batch_Download(id, tasks, opts) -> true | nil, err
//       tasks: { { url =, path =, offset = 0, size =, md5 = <hex of the written data>, zlib = false, optional = false }, ... }
//              optional: a piece that can't be fetched is skipped (counted in status.skipped) instead of failing the batch.
//              size = bytes written (progress); parent folders are created.
//       opts:  { title = "shown on the card", workers = 6, headers = {...},
//                journal = <path>, resume_key = "...",
//                mirrors = { { from_prefix =, from_suffix = "", to_prefix =, to_suffix = "" }, ... } }
//              A piece that fails on its url is retried on each mirror whose from_prefix / from_suffix
//              frame the url (the middle part is kept): other servers of the same content.
//              With a journal, finished pieces are recorded; a later batch with the same journal and
//              resume_key skips them (if their file still exists): stopped batches resume.
//   Batch_Status(id) -> { state = "queued" | "running" | "done" | "failed", got, total, skipped, error, url } | nil
//       url = the address of the piece that failed
//   Batch_Cancel(id)
//
// One batch runs at a time (queued); Online Mode off stops it. Batches belong to Saber, not to the
// Lua state, so they keep going when a channel closes. A card shows the running one.

BATCH_STATE_NAMES := [Job_State]string {
	.Queued  = "queued",
	.Running = "running",
	.Done    = "done",
	.Failed  = "failed",
}

Batch_Task :: struct {
	url:    string,
	path:   string,
	offset: i64,
	size:   i64,
	md5:    string,
	zlib:   bool,
	optional: bool,
}

Batch_Job :: struct {
	id:         string,
	title:      string,
	headers:    string,
	journal:    string,
	resume_key: string,
	workers:    int,
	mirrors:    [dynamic][4]string, // from_prefix, from_suffix, to_prefix, to_suffix (arena)
	arena:      virtual.Arena, // tasks and their strings
	tasks:      []Batch_Task,
	done:       []bool,
	controller: ^thread.Thread,
	ended_at:   f64,
	gen:        u64,
	// shared
	state:      Job_State, // atomic
	got:        i64, // atomic
	skipped:    int, // atomic: optional pieces that failed
	total:      i64, // atomic
	next:       int, // atomic
	cancel:     bool, // atomic: Batch_Cancel / shutdown
	stop:       bool, // atomic: a piece failed, the other workers stop
	finished:   bool, // atomic
	lock:       sync.Mutex,
	journal_f:  ^os.File,
	err:        string, // first error (under lock)
	err_url:    string, // the piece that failed (logged by batches_update)
}

batches: [dynamic]^Batch_Job

batch_card: struct {
	t:     f32,
	meter: Speed_Meter,
}

batch_find :: proc(id: string) -> ^Batch_Job {
	for b in batches do if b.id == id do return b
	return nil
}

batch_state :: proc(b: ^Batch_Job) -> Job_State {
	return Job_State(sync.atomic_load(cast(^i32)&b.state))
}

batch_running :: proc() -> ^Batch_Job {
	for b in batches do if batch_state(b) == .Running do return b
	return nil
}

batch_free :: proc(b: ^Batch_Job) {
	for x, i in batches do if x == b {
		ordered_remove(&batches, i)
		break
	}
	thread_end(&b.controller)
	virtual.arena_destroy(&b.arena)
	delete(b.id)
	delete(b.title)
	delete(b.headers)
	delete(b.journal)
	delete(b.resume_key)
	delete(b.err)
	delete(b.err_url)
	free(b)
}

batch_killed :: proc(b: ^Batch_Job) -> bool {
	return sync.atomic_load(&b.cancel) || sync.atomic_load(&b.stop) || sync.atomic_load(&online_gen) != b.gen
}

batch_fail :: proc(b: ^Batch_Job, msg: string, url := "") {
	sync.mutex_lock(&b.lock)
	if b.err == "" {
		b.err = strings.clone(msg, runtime.default_allocator())
		b.err_url = strings.clone(url, runtime.default_allocator())
	}
	sync.mutex_unlock(&b.lock)
	sync.atomic_store(&b.stop, true)
}

// Main loop, every scene.
batches_update :: proc() {
	for b in batches {
		if b.controller == nil || !sync.atomic_load(&b.finished) do continue
		thread_end(&b.controller)
		b.ended_at = rl.GetTime()
		if batch_state(b) == .Failed && !sync.atomic_load(&b.cancel) {
			set_status("%s: %s", b.title, b.err)
			plugin_logf("batch %s failed: %s  (%s)", b.id, b.err, b.err_url)
		}
	}
	for i := len(batches) - 1; i >= 0; i -= 1 {
		b := batches[i]
		if b.controller == nil && sync.atomic_load(&b.cancel) do batch_free(b)
	}
	if batch_running() != nil do return
	for b in batches {
		if batch_state(b) != .Queued do continue
		sync.atomic_store(cast(^i32)&b.state, i32(Job_State.Running))
		b.gen = sync.atomic_load(&online_gen)
		speed_reset(&batch_card.meter)
		b.controller = thread.create_and_start_with_data(b, batch_controller)
		break
	}
}

batches_shutdown :: proc() {
	for b in batches do sync.atomic_store(&b.cancel, true)
	for len(batches) > 0 do batch_free(batches[len(batches) - 1])
}

batch_controller :: proc(data: rawptr) {
	b := (^Batch_Job)(data)
	context = runtime.default_context()
	defer sync.atomic_store(&b.finished, true)
	defer free_all(context.temp_allocator)
	defer {
		s: Job_State = b.err == "" && !batch_killed(b) ? .Done : .Failed
		if s == .Failed && b.err == "" do b.err = strings.clone(sync.atomic_load(&b.cancel) ? "Stopped" : "Online Mode was turned off")
		sync.atomic_store(cast(^i32)&b.state, i32(s))
	}

	b.done = make([]bool, len(b.tasks))
	// resume from the journal
	if b.journal != "" {
		if old, err := os.read_entire_file(b.journal, context.allocator); err == nil {
			defer delete(old)
			lines := strings.split_lines(string(old), context.temp_allocator)
			if len(lines) > 0 && lines[0] == b.resume_key {
				for l in lines[1:] {
					if n, ok := strconv.parse_int(l); ok && n >= 0 && n < len(b.tasks) && os.exists(b.tasks[n].path) do b.done[n] = true
				}
			}
		}
		os.make_directory_all(filepath.dir(b.journal)) // dir() is a view into the path: nothing to free
		f, err := os.open(b.journal, {.Write, .Create, .Trunc})
		if err != nil {
			batch_fail(b, fmt.tprintf("Can't write %s", b.journal))
			return
		}
		b.journal_f = f
		fmt.fprintln(f, b.resume_key)
	}
	total, got: i64
	{
		context.allocator = context.temp_allocator // this thread's own temp arena: dir strings
		made := make(map[string]bool)
		for t, i in b.tasks {
			total += t.size
			if b.done[i] {
				got += t.size
				if b.journal_f != nil do fmt.fprintln(b.journal_f, i)
			}
			dir := filepath.dir(t.path)
			if !made[dir] {
				made[dir] = true
				os.make_directory_all(dir)
			}
		}
	}
	sync.atomic_store(&b.total, total)
	sync.atomic_store(&b.got, got)

	workers := make([]^thread.Thread, clamp(b.workers, 1, 16), context.temp_allocator)
	for &w in workers do w = thread.create_and_start_with_data(b, batch_worker)
	for &w in workers do thread_end(&w)
	if b.journal_f != nil {
		os.close(b.journal_f)
		b.journal_f = nil
	}
}

batch_md5_is :: proc(data: []u8, want: string) -> bool {
	ctx: md5.Context
	md5.init(&ctx)
	md5.update(&ctx, data)
	sum: [md5.DIGEST_SIZE]u8
	md5.final(&ctx, sum[:])
	return eq_fold(string(hex.encode(sum[:], context.temp_allocator)), want)
}

batch_worker :: proc(data: rawptr) {
	b := (^Batch_Job)(data)
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	open_path := ""
	fh: ^os.File
	defer if fh != nil do os.close(fh)
	for {
		if batch_killed(b) do return
		i := sync.atomic_add(&b.next, 1)
		if i >= len(b.tasks) do return
		if b.done[i] do continue
		t := b.tasks[i]
		piece: []u8
		err := ""
		// the piece's url, then the same middle part on each mirror
		urls := make([dynamic]string, context.temp_allocator)
		append(&urls, t.url)
		for m in b.mirrors {
			if strings.has_prefix(t.url, m[0]) && strings.has_suffix(t.url, m[1]) && len(t.url) >= len(m[0]) + len(m[1]) {
				append(&urls, strings.concatenate({m[2], t.url[len(m[0]):len(t.url) - len(m[1])], m[3]}, context.temp_allocator))
			}
		}
		for attempt in 0 ..< max(3, len(urls) * 2) {
			if batch_killed(b) do return
			r: Http_Request
			r.url = urls[min(attempt / 2, len(urls) - 1)] // two tries per server
			r.headers = b.headers
			r.gen = b.gen
			buf := make([dynamic]u8)
			fetched := http_fetch(&r, &buf)
			status := r.status
			if !fetched || status != 200 {
				err = !fetched && r.err != "" ? fmt.tprintf("%s", r.err) : fmt.tprintf("HTTP %d", status)
				delete(r.err)
				delete(buf)
				if (status == 401 || status == 403 || status == 404) && attempt / 2 >= len(urls) - 1 do break // no server has it
				continue
			}
			delete(r.err)
			if t.zlib {
				out: bytes.Buffer
				if zlib.inflate_from_byte_array(buf[:], &out, expected_output_size = int(t.size)) != nil {
					delete(buf)
					bytes.buffer_destroy(&out)
					err = "a piece didn't unpack"
					continue
				}
				delete(buf)
				piece = bytes.buffer_to_bytes(&out)
			} else {
				piece = buf[:]
			}
			if t.md5 != "" && !batch_md5_is(piece, t.md5) {
				delete(piece)
				piece = nil
				err = "a piece failed its checksum"
				continue
			}
			err = ""
			break
		}
		if (err != "" || piece == nil) && t.optional {
			sync.atomic_add(&b.skipped, 1)
			sync.atomic_add(&b.got, t.size)
			free_all(context.temp_allocator)
			continue
		}
		if err != "" || piece == nil {
			batch_fail(b, err != "" ? err : "download failed", urls[len(urls) - 1])
			return
		}
		if open_path != t.path {
			if fh != nil do os.close(fh)
			fh = nil
			f, oerr := os.open(t.path, {.Write, .Create})
			if oerr != nil {
				delete(piece)
				batch_fail(b, fmt.tprintf("Couldn't write %s", t.path))
				return
			}
			fh, open_path = f, t.path
		}
		_, werr := os.write_at(fh, piece, t.offset)
		delete(piece)
		if werr != nil {
			batch_fail(b, "Couldn't write to disk (full?)")
			return
		}
		sync.mutex_lock(&b.lock)
		if b.journal_f != nil do fmt.fprintln(b.journal_f, i)
		sync.mutex_unlock(&b.lock)
		sync.atomic_add(&b.got, t.size)
		free_all(context.temp_allocator)
	}
}

// ---------------------------------------------------------------------------
// Card (stacked above the download card)

batch_card_visible :: proc() -> bool {
	return batch_card.t >= 0.02 || batch_running() != nil
}

draw_batch_card :: proc(w, h: f32) {
	now := rl.GetTime()
	b := batch_running()
	queued := 0
	for x in batches do if batch_state(x) == .Queued do queued += 1
	last: ^Batch_Job
	if b == nil {
		for x in batches {
			s := batch_state(x)
			if (s == .Done || s == .Failed) && x.controller == nil && now - x.ended_at < DOWNLOAD_CARD_SEC && !sync.atomic_load(&x.cancel) do last = x
		}
	}
	if !modal_fade(&batch_card.t, b != nil || last != nil, 14) do return
	t := batch_card.t
	r := toast_card(w, h, 460, 104, t, last != nil && batch_state(last) == .Failed)
	if t < 0.5 do return
	tx := r.x + 24
	tw := r.width - 48
	if b == nil {
		if last == nil do return // fading out: the job is gone
		ok := batch_state(last) == .Done
		draw_t_fit(last.title, tx, r.y + 22, tw, 20, COL_TEXT, false)
		draw_t_fit(ok ? "Download complete" : last.err, tx, r.y + 54, tw, 15, COL_MUTED, false)
		return
	}
	draw_transfer_progress(r, tx, tw, queued, b.title, sync.atomic_load(&b.got), sync.atomic_load(&b.total), &batch_card.meter, true)
}

// ---------------------------------------------------------------------------
// Lua

// Batch_Download(id, tasks, opts) -> true | nil, err
lua_batch_download :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	id := strings.clone(lua_string(L, 1), context.temp_allocator)
	if id == "" || lua_type(L, 2) != LUA_TTABLE do return lua_fail(L, "Batch_Download(id, tasks, opts)")
	if !online_enabled() do return lua_fail(L, "Online Mode is off (Settings)")
	if old := batch_find(id); old != nil {
		s := batch_state(old)
		if s == .Queued || s == .Running do return lua_fail(L, "That batch is already running")
		batch_free(old)
	}
	b := new(Batch_Job)
	b.id = strings.clone(id)
	b.workers = 6
	_ = virtual.arena_init_growing(&b.arena)
	{
		context.allocator = virtual.arena_allocator(&b.arena)
		n := int(lua_rawlen(L, 2))
		tasks := make([]Batch_Task, n)
		for i in 0 ..< n {
			if lua_rawgeti(L, 2, i64(i + 1)) != LUA_TTABLE {
				lua_pop(L, 1)
				continue
			}
			t := &tasks[i]
			t.url = strings.clone(lua_field_string(L, -1, "url"))
			t.path = strings.clone(lua_plugin_path(L, lua_field_string(L, -1, "path")))
			t.md5 = strings.clone(lua_field_string(L, -1, "md5"))
			t.offset = i64(lua_field_num(L, -1, "offset", f64(t.offset)))
			t.size = i64(lua_field_num(L, -1, "size", f64(t.size)))
			t.zlib = lua_field_bool(L, -1, "zlib")
			lua_getfield(L, -1, "optional")
			t.optional = lua_toboolean(L, -1) != 0
			lua_pop(L, 2)
		}
		b.tasks = tasks
	}
	if lua_type(L, 3) == LUA_TTABLE {
		b.title = strings.clone(lua_field_string(L, 3, "title"))
		if j := lua_field_string(L, 3, "journal"); j != "" do b.journal = strings.clone(lua_plugin_path(L, j))
		b.resume_key = strings.clone(lua_field_string(L, 3, "resume_key"))
		b.workers = int(lua_field_num(L, 3, "workers", f64(b.workers)))
		if lua_getfield(L, 3, "headers") == LUA_TTABLE do b.headers = strings.clone(lua_headers_arg(L, lua_gettop(L)))
		lua_pop(L, 1)
		if lua_getfield(L, 3, "mirrors") == LUA_TTABLE {
			context.allocator = virtual.arena_allocator(&b.arena)
			mt := lua_gettop(L)
			for i in 1 ..= int(lua_rawlen(L, mt)) {
				if lua_rawgeti(L, mt, i64(i)) == LUA_TTABLE {
					m: [4]string
					for key, k in ([4]cstring{"from_prefix", "from_suffix", "to_prefix", "to_suffix"}) do m[k] = strings.clone(lua_field_string(L, -1, key))
					if m[0] != "" && m[2] != "" do append(&b.mirrors, m)
				}
				lua_pop(L, 1)
			}
		}
		lua_pop(L, 1)
	}
	if b.title == "" do b.title = strings.clone(id)
	append(&batches, b)
	lua_pushboolean(L, 1)
	return 1
}

lua_batch_status :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	b := batch_find(lua_string(L, 1))
	if b == nil || sync.atomic_load(&b.cancel) {
		lua_pushnil(L)
		return 1
	}
	s := batch_state(b)
	if s != .Queued && s != .Running && b.controller != nil do s = .Running // finishing up
	lua_createtable(L, 0, 4)
	push_field(L, "state", BATCH_STATE_NAMES[s])
	lua_pushnumber(L, f64(sync.atomic_load(&b.got)))
	lua_setfield(L, -2, "got")
	lua_pushnumber(L, f64(sync.atomic_load(&b.total)))
	lua_setfield(L, -2, "total")
	lua_pushinteger(L, i64(sync.atomic_load(&b.skipped)))
	lua_setfield(L, -2, "skipped")
	if s == .Failed && b.err != "" do push_field(L, "error", b.err)
	if s == .Failed && b.err_url != "" do push_field(L, "url", b.err_url)
	return 1
}

lua_batch_cancel :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	if b := batch_find(lua_string(L, 1)); b != nil do sync.atomic_store(&b.cancel, true)
	return 0
}

// ======== url images ========

// Pictures by URL (Draw_Image / UI_Image / UI_Grid / Gui images given an http(s) address): fetched
// and decoded on worker threads, kept as textures in memory only (nothing is saved), dropped
// again when not drawn for a while. A JPG / WebP passes through a temp file for the Windows
// decoder (this raylib build has none), deleted right after.

URL_IMG_WORKERS :: 4
URL_IMG_MAX_PX :: 512
URL_IMG_KEEP :: 160      // textures kept before unused ones are dropped
URL_IMG_IDLE :: 20.0     // seconds unused before a texture may be dropped
URL_IMG_UPLOADS :: 3     // texture uploads per frame

Url_Img_State :: enum {
	Pending,
	Decoded, // worker done, texture not uploaded yet
	Ready,
	Failed,
}

Url_Img :: struct {
	state: Url_Img_State, // written by the worker under url_imgs_lock
	img:   rl.Image,
	tex:   rl.Texture2D,
	used:  f64,
	url:   string, // heap, owned by the map key
	gen:   u64,
}

url_imgs: map[string]^Url_Img
url_imgs_lock: sync.Mutex
url_img_jobs: [dynamic]^Url_Img
url_img_sema: sync.Sema
url_img_workers: [URL_IMG_WORKERS]^thread.Thread
url_img_uploads: int
url_img_seq: u64 // unique temp file names

is_url :: proc(p: string) -> bool {
	return strings.has_prefix(p, "https://") || strings.has_prefix(p, "http://")
}

// The texture for an image URL; ok = false while it loads (or failed / Online Mode is off).
url_image :: proc(url: string) -> (rl.Texture2D, bool) {
	now := rl.GetTime()
	sync.mutex_lock(&url_imgs_lock)
	e, found := url_imgs[url]
	sync.mutex_unlock(&url_imgs_lock)
	if found {
		e.used = now
		sync.mutex_lock(&url_imgs_lock)
		state := e.state
		sync.mutex_unlock(&url_imgs_lock)
		switch state {
		case .Ready: return e.tex, true
		case .Decoded:
			if url_img_uploads >= URL_IMG_UPLOADS do return {}, false
			url_img_uploads += 1
			tex, ok := texture_from_image(e.img)
			rl.UnloadImage(e.img)
			e.img = {}
			sync.mutex_lock(&url_imgs_lock)
			e.state = ok ? .Ready : .Failed
			sync.mutex_unlock(&url_imgs_lock)
			e.tex = tex
			return tex, ok
		case .Pending, .Failed: return {}, false
		}
	}
	if !online_enabled() do return {}, false
	e = new(Url_Img)
	e.url = strings.clone(url)
	e.used = now
	e.gen = sync.atomic_load(&online_gen)
	sync.mutex_lock(&url_imgs_lock)
	url_imgs[e.url] = e
	append(&url_img_jobs, e)
	sync.mutex_unlock(&url_imgs_lock)
	if url_img_workers[0] == nil {
		for &w in url_img_workers do w = thread.create_and_start(url_img_worker)
	}
	sync.sema_post(&url_img_sema)
	return {}, false
}

// Where url_image is with a picture, without asking for it: "ready", "loading", "failed", or "" = never
// asked for (or dropped again).
url_image_state :: proc(url: string) -> string {
	sync.guard(&url_imgs_lock)
	e, found := url_imgs[url]
	if !found do return ""
	switch e.state {
	case .Ready:             return "ready"
	case .Pending, .Decoded: return "loading"
	case .Failed:            return "failed"
	}
	return ""
}

url_img_worker :: proc() {
	context = runtime.default_context()
	platforms.thumbs_com_init()
	for {
		sync.sema_wait(&url_img_sema)
		sync.mutex_lock(&url_imgs_lock)
		if len(url_img_jobs) == 0 {
			sync.mutex_unlock(&url_imgs_lock)
			continue
		}
		e := pop_front(&url_img_jobs)
		url := strings.clone(e.url)
		gen := e.gen
		url_img_seq += 1
		seq := url_img_seq
		sync.mutex_unlock(&url_imgs_lock)

		img, ok := url_img_fetch(url, gen, seq)
		delete(url)
		free_all(context.temp_allocator)
		sync.mutex_lock(&url_imgs_lock)
		e.img = img
		e.state = ok ? .Decoded : .Failed
		sync.mutex_unlock(&url_imgs_lock)
	}
}

// What kind of picture the bytes are, as a file extension; "" = none (an error page, say).
picture_ext :: proc(b: []u8) -> string {
	switch {
	case len(b) < 8:
	case b[0] == 0x89 && b[1] == 'P' && b[2] == 'N' && b[3] == 'G': return ".png"
	case b[0] == 0xFF && b[1] == 0xD8:                              return ".jpg"
	case b[0] == 'G' && b[1] == 'I' && b[2] == 'F':                 return ".gif"
	case b[0] == 'B' && b[1] == 'M':                                return ".bmp"
	case len(b) > 12 && string(b[0:4]) == "RIFF" && string(b[8:12]) == "WEBP": return ".webp"
	}
	return ""
}

// GitHub's raw files give a symbolic link as text, the name of the file it stands for: many of libretro's
// covers are one to another release's. The address of that file (temp), "" = it isn't one.
picture_link :: proc(url: string, b: []u8) -> string {
	name := string(b)
	if !strings.has_prefix(url, "https://raw.githubusercontent.com/") || len(name) > 300 || strings.contains_any(name, "/\\\n") do return ""
	if !strings.has_suffix(name, ".png") && !strings.has_suffix(name, ".jpg") do return ""
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, url[:strings.last_index_byte(url, '/') + 1])
	for c in b {
		switch c {
		case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '-', '_', '.', '~': strings.write_byte(&sb, c)
		case: fmt.sbprintf(&sb, "%%%02X", c)
		}
	}
	return strings.to_string(sb)
}

// A picture's bytes and their picture_ext, on a worker thread. The caller deletes body; ok = false: none.
picture_fetch :: proc(url: string, gen: u64) -> (body: [dynamic]u8, ext: string, ok: bool) {
	at := url
	for _ in 0 ..< 3 {
		clear(&body)
		r := Http_Request{url = at, gen = gen}
		fetched := http_fetch(&r, &body)
		delete(r.err)
		if !fetched || r.status != 200 do break
		// the link first: a name can start like a picture ("BMX...")
		if link := picture_link(at, body[:]); link != "" {
			at = link
			continue
		}
		if ext = picture_ext(body[:]); ext != "" do return body, ext, true
		break
	}
	delete(body)
	return nil, "", false
}

url_img_fetch :: proc(url: string, gen: u64, seq: u64) -> (rl.Image, bool) {
	body, ext, ok := picture_fetch(url, gen)
	if !ok do return {}, false
	defer delete(body)
	b := body[:]
	if ext == ".png" {
		img := rl.LoadImageFromMemory(".png", raw_data(b), i32(len(b)))
		if img.data == nil do return {}, false
		if img.width > URL_IMG_MAX_PX || img.height > URL_IMG_MAX_PX {
			s := f32(URL_IMG_MAX_PX) / f32(max(img.width, img.height))
			rl.ImageResize(&img, max(1, i32(f32(img.width) * s)), max(1, i32(f32(img.height) * s)))
		}
		return img, true
	}
	// the Windows decoder reads files: a temp file, gone right after
	tmp := fmt.tprintf("%s/saber-img-%d%s", os.get_env("TEMP", context.temp_allocator), seq, ext)
	if os.write_entire_file(tmp, b) != nil do return {}, false
	defer os.remove(tmp)
	return load_image_smooth(tmp, URL_IMG_MAX_PX)
}

// Once per frame: upload budget, and drop textures nobody drew for a while once there are many.
url_images_update :: proc() {
	url_img_uploads = 0
	if len(url_imgs) <= URL_IMG_KEEP do return
	now := rl.GetTime()
	old := make([dynamic]string, context.temp_allocator)
	sync.mutex_lock(&url_imgs_lock)
	for k, e in url_imgs {
		if (e.state == .Ready || e.state == .Failed) && now - e.used > URL_IMG_IDLE do append(&old, k)
	}
	for k in old {
		e := url_imgs[k]
		delete_key(&url_imgs, k)
		if e.state == .Ready do rl.UnloadTexture(e.tex)
		delete(e.url)
		free(e)
	}
	sync.mutex_unlock(&url_imgs_lock)
}
