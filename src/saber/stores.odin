package saber

import "base:runtime"
import "core:c"
import "core:encoding/json"
import "core:fmt"
import "core:math"
import "core:mem/virtual"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:thread"
import mz "../minizip"
import rl "vendor:raylib"
import "platforms"

// Plugin / app / channel store (PLUGINS > GET PLUGINS, APPS > GET APPS, CHANNELS > GET CHANNELS):
// installs single plugins, apps and channels from GitHub repos.
//
// Repos come from `public/pluginrepos.lua` (`public_string_list`), a Lua list of
// `https://github.com/<owner>/<repo>`, optionally `/tree/<branch>`, or just `<owner>/<repo>`. In a repo, `Plugins/<name>/plugin.lua` (or a top-level `<name>/plugin.lua`)
// is one plugin and `Apps/<name>/app.lua` is one app (installed by app_store.odin) and
// `Channels/<name>/channel.lua` one channel (channel_store.odin).
//
// Refresh = one GitHub API call per repo (git/trees, recursive), plus plugin.lua (name, version,
// author, description) and icon.png of each plugin from raw.githubusercontent.com.
// Install downloads only that plugin's files into APP/plugins/.store/stage/<folder>/, then moves
// them into APP/plugins/<folder>/ (files the repo doesn't have, like settings.ini, are kept).
// New plugins load right away; updates of a loaded plugin apply after a restart.
// Installs write a `.saber_store` marker (the repo); only marked plugins can be deleted
// (PLUGINS page > Delete Plugin), so the built-in ones are safe.
// Everything needs Online Mode.

Store_Repo :: struct {
	owner, name, branch: string, // branch "HEAD" = the default branch
	err:                 string,
}

Store_State :: enum {
	Available,
	Installing,
	Installed, // this session
	Failed,
}

Store_Kind :: enum {
	Plugin,
	App,
	Channel,
}

Store_Plugin :: struct {
	kind:        Store_Kind,
	repo:        int,
	folder:      string,          // install folder name (last part of prefix)
	prefix:      string,          // repo folder: "Plugins/GameWiki", "GameWiki", "Apps/QuiverLauncher"
	files:       [dynamic]string, // repo paths, "<prefix>/..."
	name:        string,
	version:     string,
	author:      string,
	description: string,
	icon:        rl.Texture2D,
	has_icon:    bool,
	thumb:       rl.Texture2D, // apps: screenshot (thumb.png/.jpg or `thumb` URL); channels: thumbnail / logo picture
	has_thumb:   bool,
	packed_art:  [2]bool,      // icon / thumb ship in the repo folder (wins over URLs in app.lua)
	listed:      bool,         // shown in the store (channels: once their info.toml was read and isn't private)
	state:       Store_State,
	err:         string,
	// channels (channel_store.odin)
	art:         string,       // repo path of the tile art, "" = none
	shader:      Thumb_Shader, // art that is a live .glsl thumbnail
	staged:      bool,         // every file is here, waiting to be moved into APP/channels
	// install progress
	queue:       [dynamic]string,
	done:        int,
	// app installs (app_store.odin)
	link:        bool,          // app.lua only locates an existing install (no download)
	step:        string,        // what an app install is doing ("" = fetching its files)
	req:         ^Http_Request, // running payload download
	spec:        App_Spec,
	job:         ^App_Job,
	toml:        [App_Toml_Key]string, // cached keys of its APP/apps toml (app_store_toml_get)
	toml_gen:    int,                  // apps_gen + 1 when they were read
}

store: struct {
	loaded:  bool, // refreshed at least once
	gen:     int,  // bumped on refresh; stale callbacks are ignored
	pending: int,  // tree requests still running
	repos:   [dynamic]Store_Repo,
	plugins: [dynamic]Store_Plugin,
	sel:     [Store_Kind]int, // per page: 0 = Refresh row, 1.. = entries of that kind
	infos:   int,              // channel info.toml requests still running
	want:    string,           // channel folder to update once the lists are in (a channel's Update button)
	armed:   int,              // app / channel removal: store index waiting for the second X, -1 = none
	message: string,
}

store_dir :: proc() -> string {
	return tjoin({app.exe_dir, "plugins", ".store"})
}

store_raw_url :: proc(repo: ^Store_Repo, path: string) -> string {
	enc, _ := strings.replace_all(path, " ", "%20", context.temp_allocator)
	return fmt.tprintf("https://raw.githubusercontent.com/%s/%s/%s/%s", repo.owner, repo.name, repo.branch, enc)
}

// "https://github.com/o/r/tree/b", "github.com/o/r.git", "o/r" -> owner, repo, branch
store_parse_repo :: proc(line: string) -> (r: Store_Repo, ok: bool) {
	s := strings.trim_space(line)
	if i := strings.index_byte(s, '#'); i >= 0 do s = strings.trim_space(s[:i])
	if s == "" do return
	for prefix in ([]string{"https://", "http://", "www.", "github.com/"}) {
		s = strings.trim_prefix(s, prefix)
	}
	parts := strings.split(strings.trim(s, "/"), "/", context.temp_allocator)
	if len(parts) < 2 || parts[0] == "" || parts[1] == "" do return
	r.owner = strings.clone(parts[0])
	r.name = strings.clone(strings.trim_suffix(parts[1], ".git"))
	r.branch = strings.clone(len(parts) >= 4 && parts[2] == "tree" ? parts[3] : "HEAD")
	return r, true
}

store_clear :: proc() {
	for &p in store.plugins {
		for f in p.files do delete(f)
		delete(p.files)
		delete(p.queue)
		delete(p.folder)
		delete(p.prefix)
		delete(p.step)
		app_spec_free(&p.spec)
		for v in p.toml do delete(v)
		delete(p.name)
		delete(p.version)
		delete(p.author)
		delete(p.description)
		delete(p.err)
		if p.has_icon do rl.UnloadTexture(p.icon)
		if p.has_thumb do rl.UnloadTexture(p.thumb)
		delete(p.art)
		thumb_shader_unload(&p.shader)
	}
	clear(&store.plugins)
	for r in store.repos {
		delete(r.owner)
		delete(r.name)
		delete(r.branch)
		delete(r.err)
	}
	clear(&store.repos)
}

store_set_message :: proc(format: string, args: ..any) {
	delete(store.message)
	store.message = fmt.aprintf(format, ..args)
}

// "3 plugin(s), 6 app(s), 5 channel(s) in 1 repo(s)", once every repo has answered.
store_count_message :: proc() {
	if store.pending > 0 do return
	store_set_message("%d plugin(s), %d app(s), %d channel(s) in %d repo(s)", store_count(.Plugin), store_count(.App), store_count(.Channel), len(store.repos))
}

// False when it can't reload now (an install is running).
store_refresh :: proc() -> bool {
	for &p in store.plugins {
		if p.state == .Installing {
			set_status("Wait for %s to finish installing", p.name)
			return false
		}
	}
	store_clear()
	store.gen += 1
	store.loaded = true
	store.sel = {}
	store.armed = -1
	store.infos = 0
	delete(store.want)
	store.want = ""
	seen := make(map[string]bool, allocator = context.temp_allocator)
	{
		for line in public_string_list("pluginrepos.lua", "") {
			r, ok := store_parse_repo(line)
			if !ok do continue
			key := ascii_lower(fmt.tprintf("%s/%s", r.owner, r.name), context.temp_allocator)
			if seen[key] do continue
			seen[key] = true
			append(&store.repos, r)
		}
	}
	if len(store.repos) == 0 {
		store_set_message("No repos: add GitHub links to public/pluginrepos.lua")
		return true
	}
	if !online_enabled() {
		store_set_message("Turn on Online Mode (Settings) to browse the store")
		return true
	}
	store.pending = len(store.repos)
	store_set_message("Loading %d repo(s)...", len(store.repos))
	for &r, i in store.repos {
		url := fmt.tprintf("https://api.github.com/repos/%s/%s/git/trees/%s?recursive=1", r.owner, r.name, r.branch)
		http_start_native(url, "", store_on_tree, {store.gen, i})
	}
	return true
}

store_on_tree :: proc(req: ^Http_Request) {
	if req.user[0] != store.gen do return
	store.pending -= 1
	defer store_count_message()
	repo := &store.repos[req.user[1]]
	if !req.ok {
		repo.err = strings.clone(req.status == 403 ? "GitHub rate limit reached, try again later" : req.err)
		plugin_logf("store: %s/%s: %s", repo.owner, repo.name, repo.err)
		return
	}
	// {"tree": [{"path": ..., "type": "blob" | "tree", ...}]}; json.parse, not unmarshal (no reflection code in the exe)
	Entry :: struct {
		path, kind: string,
		empty:      bool,
	}
	root, perr := json.parse(req.body, allocator = context.temp_allocator)
	nodes, _ := root.(json.Object)["tree"].(json.Array)
	if perr != nil || nodes == nil {
		repo.err = strings.clone("Unexpected reply from GitHub")
		return
	}
	gamedata_from_tree(repo, nodes) // the repo's Games/ folder (gamedata.odin)
	t: struct {
		tree: [dynamic]Entry,
	}
	t.tree = make([dynamic]Entry, 0, len(nodes), context.temp_allocator)
	for n in nodes {
		o, _ := n.(json.Object)
		path, _ := o["path"].(json.String)
		kind, _ := o["type"].(json.String)
		empty := false
		#partial switch v in o["size"] {
		case json.Float:   empty = v == 0
		case json.Integer: empty = v == 0
		}
		append(&t.tree, Entry{path, kind, empty})
	}
	// Plugins/<name>/plugin.lua, <name>/plugin.lua (older repos), Apps/<name>/app.lua, Channels/<name>/channel.lua
	for e in t.tree {
		if e.kind != "blob" do continue
		parts := strings.split(e.path, "/", context.temp_allocator)
		kind: Store_Kind
		switch {
		case len(parts) == 2 && parts[1] == "plugin.lua" && !eq_fold(parts[0], "plugins") && !eq_fold(parts[0], "apps"): kind = .Plugin
		case len(parts) == 3 && eq_fold(parts[0], "plugins") && parts[2] == "plugin.lua": kind = .Plugin
		case len(parts) == 3 && eq_fold(parts[0], "apps") && parts[2] == "app.lua": kind = .App
		case len(parts) == 3 && eq_fold(parts[0], "channels") && parts[2] == "channel.lua" && !e.empty: kind = .Channel // an empty one is a placeholder
		case:
			continue
		}
		p := Store_Plugin{kind = kind, repo = req.user[1], folder = strings.clone(parts[len(parts) - 2]), listed = kind != .Channel}
		p.prefix = strings.clone(e.path[:len(e.path) - len(parts[len(parts) - 1]) - 1])
		p.name = strings.clone(p.folder)
		has_icon := false
		thumb := ""
		for f in t.tree {
			if f.kind != "blob" || !strings.has_prefix(f.path, fmt.tprintf("%s/", p.prefix)) do continue
			rel := f.path[len(p.prefix) + 1:]
			if kind == .App && (rel == "thumb.png" || rel == "thumb.jpg") do thumb = rel // store preview only
			// apps: only the recipe, its icon and the files/ seed folder (no stray copies)
			if kind == .App && rel != "app.lua" && rel != "icon.png" && !strings.has_prefix(rel, "files/") do continue
			append(&p.files, strings.clone(f.path))
			if rel == "icon.png" do has_icon = true
		}
		p.packed_art = {has_icon, thumb != ""}
		append(&store.plugins, p)
		idx := len(store.plugins) - 1
		if kind == .Channel {
			channel_store_found(idx)
			continue
		}
		http_start_native(store_raw_url(repo, e.path), "", store_on_meta, {store.gen, idx})
		if has_icon {
			http_start_native(store_raw_url(repo, fmt.tprintf("%s/icon.png", p.prefix)), store_art_cache(idx, "icon", ".png"), store_on_icon, {store.gen, idx})
		}
		if thumb != "" {
			http_start_native(store_raw_url(repo, fmt.tprintf("%s/%s", p.prefix, thumb)), store_art_cache(idx, "thumb", filepath.ext(thumb)), store_on_thumb, {store.gen, idx})
		}
	}
}

store_on_meta :: proc(req: ^Http_Request) {
	if req.user[0] != store.gen || !req.ok do return
	p := &store.plugins[req.user[1]]
	src := string(req.body)
	if v := lua_string_field(src, "name"); v != "" {
		delete(p.name)
		p.name = v
	}
	delete(p.version)
	delete(p.author)
	delete(p.description)
	p.version = lua_string_field(src, "version")
	p.author = lua_string_field(src, "author")
	p.description = lua_string_field(src, "description")
	if p.kind == .App && p.state != .Installing {
		delete(p.spec.download)
		p.spec.download = lua_string_field(src, "download")
		p.link = p.spec.download == "" && strings.contains(src, "locate")
		// art from URLs in app.lua, unless the repo folder ships its own
		is_url :: proc(s: string) -> bool {return strings.has_prefix(s, "https://") || strings.has_prefix(s, "http://")}
		idx := req.user[1]
		if icon := lua_string_field(src, "icon"); !p.packed_art[0] && is_url(icon) {
			http_start_native(icon, store_art_cache(idx, "icon", url_ext(icon)), store_on_icon, {store.gen, idx})
		}
		if thumb := lua_string_field(src, "thumb"); !p.packed_art[1] && is_url(thumb) {
			http_start_native(thumb, store_art_cache(idx, "thumb", url_ext(thumb)), store_on_thumb, {store.gen, idx})
		}
	}
}

// .store/icons/<owner>_<repo>_<kind>_<folder>[_thumb].<ext>
store_art_cache :: proc(idx: int, what, ext: string) -> string {
	p := &store.plugins[idx]
	repo := &store.repos[p.repo]
	suffix := what == "icon" ? "" : fmt.tprintf("_%s", what)
	return tjoin({store_dir(), "icons", fmt.tprintf("%s_%s_%v_%s%s%s", repo.owner, repo.name, p.kind, p.folder, suffix, ext)})
}

// ".png" / ".jpg" from a URL (query stripped), ".png" when unsure
url_ext :: proc(url: string) -> string {
	u := url
	if i := strings.index_any(u, "?#"); i >= 0 do u = u[:i]
	ext := ascii_lower(filepath.ext(u), context.temp_allocator)
	switch ext {
	case ".png", ".jpg", ".jpeg", ".webp", ".bmp": return ext
	}
	return ".png"
}

store_on_icon :: proc(req: ^Http_Request) {
	if req.user[0] != store.gen || !req.ok do return
	p := &store.plugins[req.user[1]]
	if p.has_icon do rl.UnloadTexture(p.icon)
	p.icon, p.has_icon = load_texture_smooth(req.path, 256)
}

store_on_thumb :: proc(req: ^Http_Request) {
	if req.user[0] != store.gen || !req.ok do return
	p := &store.plugins[req.user[1]]
	if p.has_thumb do rl.UnloadTexture(p.thumb)
	p.thumb, p.has_thumb = load_texture_smooth(req.path, 1024)
}

// First `key = "text" [.. "more"]` in a Lua source (the plugin's returned table, by convention).
lua_string_field :: proc(src, key: string) -> string {
	it := src
	for line in strings.split_lines_iterator(&it) {
		s := strings.trim_left_space(line)
		if !strings.has_prefix(s, key) do continue
		s = strings.trim_left_space(s[len(key):])
		if !strings.has_prefix(s, "=") do continue
		s = strings.trim_left_space(s[1:])
		if !strings.has_prefix(s, `"`) do continue
		// rest of the source from here, so `..` continuations on the next lines work
		rest := src[int(uintptr(raw_data(s)) - uintptr(raw_data(src))):]
		out := strings.builder_make()
		for strings.has_prefix(rest, `"`) {
			i := 1
			for i < len(rest) && rest[i] != '"' {
				if rest[i] == '\\' && i + 1 < len(rest) {
					i += 1
					switch rest[i] {
					case 'n': strings.write_byte(&out, '\n')
					case 't': strings.write_byte(&out, ' ')
					case: strings.write_byte(&out, rest[i])
					}
				} else {
					strings.write_byte(&out, rest[i])
				}
				i += 1
			}
			rest = strings.trim_left_space(rest[min(i + 1, len(rest)):])
			if !strings.has_prefix(rest, "..") do break
			rest = strings.trim_left_space(rest[2:])
		}
		return strings.to_string(out)
	}
	return ""
}

// The loaded (or turned off) plugin with this folder name, if any.
store_installed :: proc(p: ^Store_Plugin) -> ^Plugin {
	if p.kind != .Plugin do return nil
	for &q in plugins do if eq_fold(q.file, p.folder) do return &q
	return nil
}

store_is_installed :: proc(p: ^Store_Plugin) -> bool {
	switch p.kind {
	case .App:     return app_store_installed(p)
	case .Channel: return channel_by_folder(p.folder) != nil
	case .Plugin:
	}
	return store_installed(p) != nil
}

store_count :: proc(kind: Store_Kind) -> int {
	n := 0
	for &p in store.plugins do if p.kind == kind && p.listed do n += 1
	return n
}

// Store indices of one kind, in list order.
store_list :: proc(kind: Store_Kind) -> []int {
	out := make([dynamic]int, context.temp_allocator)
	for &p, i in store.plugins do if p.kind == kind && p.listed do append(&out, i)
	return out[:]
}

STORE_STAGE := [Store_Kind]string {
	.Plugin  = "plugins",
	.App     = "apps",
	.Channel = "channels",
}

// Where p's repo files are staged: .store/stage/<plugins|apps|channels>/<folder>/<path inside the folder>.
store_stage_dir :: proc(p: ^Store_Plugin) -> string {
	return tjoin({store_dir(), "stage", STORE_STAGE[p.kind], p.folder})
}

store_rel :: proc(p: ^Store_Plugin, repo_path: string) -> string {
	return repo_path[len(p.prefix) + 1:]
}

store_install :: proc(idx: int) {
	p := &store.plugins[idx]
	if p.state == .Installing do return
	if !online_enabled() {
		set_status("Turn on Online Mode (Settings) to download %s", STORE_STAGE[p.kind])
		sfx_back()
		return
	}
	clear(&p.queue)
	for f in p.files do append(&p.queue, f)
	p.done = 0
	p.staged = false
	p.state = .Installing
	delete(p.step)
	p.step = ""
	os.remove_all(store_stage_dir(p))
	store_next_file(idx)
	sfx_click()
}

store_next_file :: proc(idx: int) {
	p := &store.plugins[idx]
	if len(p.queue) == 0 {
		switch p.kind {
		case .App:     app_store_staged(idx)
		case .Channel: p.staged = true // channel_store_update moves them in
		case .Plugin:  store_finish_install(p)
		}
		return
	}
	f := pop(&p.queue)
	repo := &store.repos[p.repo]
	http_start_native(store_raw_url(repo, f), tjoin({store_stage_dir(p), store_rel(p, f)}), store_on_file, {store.gen, idx})
}

store_on_file :: proc(req: ^Http_Request) {
	if req.user[0] != store.gen do return
	p := &store.plugins[req.user[1]]
	if !req.ok {
		p.state = .Failed
		delete(p.err)
		p.err = strings.clone(req.err)
		set_status("%s: download failed (%s)", p.name, req.err)
		os.remove_all(store_stage_dir(p))
		return
	}
	p.done += 1
	store_next_file(req.user[1])
}

// Moves the staged files into dest (files the repo doesn't have are kept); false = failed, p says why.
store_move_staged :: proc(p: ^Store_Plugin, dest: string) -> bool {
	stage := store_stage_dir(p)
	for f in p.files {
		rel := store_rel(p, f)
		dst := path_join({dest, rel})
		os.make_directory_all(filepath.dir(dst))
		os.remove(dst)
		if os.rename(path_join({stage, rel}), dst) != nil {
			p.state = .Failed
			delete(p.err)
			p.err = fmt.aprintf("Couldn't write %s", dst)
			set_status("%s: %s", p.name, p.err)
			return false
		}
	}
	os.remove_all(stage)
	return true
}

store_finish_install :: proc(p: ^Store_Plugin) {
	dest_root := path_join({app.exe_dir, "plugins"})
	if !store_move_staged(p, path_join({dest_root, p.folder})) do return
	repo := &store.repos[p.repo]
	store_write_marker(tjoin({dest_root, p.folder}), repo)
	p.state = .Installed
	if q := store_installed(p); q != nil {
		plugin_check_downloaded(q)
		set_status("%s updated: restart Saber to apply (Settings > Restart Saber)", p.name)
	} else {
		dir := path_join({dest_root, p.folder})
		plugin_load(path_join({dir, "plugin.lua"}), p.folder, dir)
		set_status("%s installed", p.name)
	}
	plugin_logf("store: installed %s from %s/%s", p.folder, store.repos[p.repo].owner, store.repos[p.repo].name)
}

STORE_MARKER :: ".saber_store"

// <dir>/.saber_store = "owner/repo": the folder came from that store repo.
store_write_marker :: proc(dir: string, repo: ^Store_Repo) {
	_ = os.write_entire_file(tjoin({dir, STORE_MARKER}), transmute([]u8)fmt.tprintf("%s/%s\n", repo.owner, repo.name))
}
COL_STORE_OK :: rl.Color{64, 196, 104, 255}

// Installed from the store into APP/plugins (built-in plugins have no marker). Checked when the
// plugin loads and after a store update (plugin_check_downloaded), not every frame.
plugin_is_downloaded :: proc(p: ^Plugin) -> bool {
	return p.downloaded
}

plugin_check_downloaded :: proc(p: ^Plugin) {
	p.downloaded = eq_fold(filepath.dir(p.dir), tjoin({app.exe_dir, "plugins"})) && os.exists(tjoin({p.dir, STORE_MARKER}))
}

// Unloads a store-installed plugin and deletes its folder.
plugin_delete :: proc(idx: int) {
	p := &plugins[idx]
	if !plugin_is_downloaded(p) do return
	if p.L != nil {
		lua_state_forget(p.L) // drop everything still pointing into its Lua state
		lua_close(p.L)
	}
	if p.has_icon do rl.UnloadTexture(p.icon)
	name := strings.clone(p.name, context.temp_allocator)
	err := os.remove_all(p.dir)
	for &sp in store.plugins do if sp.kind == .Plugin && eq_fold(sp.folder, p.file) do sp.state = .Available
	plugin_logf("store: deleted %s (%s)", p.file, p.dir)
	ordered_remove(&plugins, idx)
	app.plugin_sel = clamp(app.plugin_sel, 0, max(0, len(plugins) - 1))
	app.plugin_focus = 0
	app.plugin_action = 0
	if err != nil {
		set_status("%s removed, but some files couldn't be deleted", name)
	} else {
		set_status("%s deleted", name)
	}
	sfx_back()
}

// Green ring that fills while downloading, and a green tick circle once installed.
draw_store_badge :: proc(cx, cy: f32, p: ^Store_Plugin) {
	R :: 11
	switch {
	case p.state == .Installing:
		t := store_progress(p)
		spin := f32(rl.GetTime()) * 360
		rl.DrawRing({cx, cy}, R - 3, R, 0, 360, 32, with_alpha(COL_STORE_OK, 60))
		rl.DrawRing({cx, cy}, R - 3, R, spin, spin + max(30, 360 * t), 32, COL_STORE_OK)
	case store_is_installed(p) || p.state == .Installed:
		rl.DrawCircleV({cx, cy}, R, COL_STORE_OK)
		a := rl.Vector2{cx - 5, cy}
		b := rl.Vector2{cx - 1.5, cy + 4}
		c := rl.Vector2{cx + 5.5, cy - 4}
		rl.DrawLineEx(a, b, 2.5, rl.WHITE)
		rl.DrawLineEx(b, c, 2.5, rl.WHITE)
	}
}

// 0..1 for the badge: the repo files, then (apps) the download and the unpacking.
store_progress :: proc(p: ^Store_Plugin) -> f32 {
	files := len(p.files) > 0 ? f32(p.done) / f32(len(p.files)) : 0
	if p.kind != .App do return files
	return files * 0.05 + app_store_progress(p) * 0.95
}

store_on_open :: proc() {
	if !store.loaded || (len(store.plugins) == 0 && store.pending == 0 && online_enabled()) do store_refresh()
}

// ---------------------------------------------------------------------------
// UI of GET PLUGINS (GET APPS is a card grid: app_store_ui.odin)

handle_store_input :: proc() {
	sel := &store.sel[.Plugin]
	n := 1 + store_count(.Plugin)
	sel^ = clamp(sel^, 0, n - 1)
	if (input.up && sel^ > 0) || (input.down && sel^ < n - 1) {
		sel^ += input.up ? -1 : 1
		sfx_click()
	}
	if input.confirm do handle_store_click(sel^)
}

// Row 0 is Refresh, then the plugins.
handle_store_click :: proc(i: int) {
	if i == 0 {
		store_refresh()
		sfx_click()
	} else {
		store_install(store_list(.Plugin)[i - 1])
	}
}

store_plugin_status :: proc(p: ^Store_Plugin) -> string {
	if p.kind == .Channel do return channel_store_status(p)
	if p.kind == .App {
		switch p.state {
		case .Installing: return app_store_step_label(p)
		case .Failed:     return "Failed"
		case .Installed:  return "Installed"
		case .Available:
		}
		if !app_store_installed(p) do return ""
		iv := app_store_installed_version(p)
		if p.version != "" && iv != "" && p.version != iv do return fmt.tprintf("Update (v%s)", iv)
		return "Installed"
	}
	q := store_installed(p)
	switch p.state {
	case .Installing: return fmt.tprintf("Downloading %d/%d", p.done + 1, len(p.files))
	case .Failed:     return "Failed"
	case .Installed:  return q != nil && q.L != nil && q.version != p.version ? "Restart to apply" : "Installed"
	case .Available:
	}
	if q == nil do return ""
	if p.version != "" && q.version != "" && p.version != q.version do return fmt.tprintf("Update (v%s)", q.version)
	return "Installed"
}

// "v1.2  ·  by someone  ·  extra" (empty parts left out)
byline :: proc(version, author: string, extra := "") -> string {
	parts := make([dynamic]string, context.temp_allocator)
	if version != "" do append(&parts, fmt.tprintf("v%s", version))
	if author != "" do append(&parts, fmt.tprintf("by %s", author))
	if extra != "" do append(&parts, extra)
	return strings.join(parts[:], "  ·  ", context.temp_allocator)
}

store_repo_name :: proc(i: int) -> string {
	return fmt.tprintf("%s/%s", store.repos[i].owner, store.repos[i].name)
}

STORE_NOUN := [Store_Kind]string {
	.Plugin  = "plugin",
	.App     = "app",
	.Channel = "channel",
}

// Each repo with how many plugins / apps / channels it has (or its error), from y down to `bottom`.
draw_store_repos :: proc(kind: Store_Kind, x, y, iw, bottom: f32) {
	y := y
	for &repo, ri in store.repos {
		if y > bottom - 40 do break
		draw_t_fit(store_repo_name(ri), x, y, iw * 0.55, 16, COL_TEXT, false)
		count := 0
		for &p in store.plugins do if p.repo == ri && p.kind == kind && p.listed do count += 1
		note := repo.err != "" ? repo.err : store.pending > 0 ? "..." : fmt.tprintf("%d %s(s)", count, STORE_NOUN[kind])
		draw_t_fit(note, x + iw * 0.55, y, iw * 0.45, 16, repo.err != "" ? COL_ACCENT : COL_MUTED, false)
		y += 26
	}
}

draw_store :: proc(w, h, y0, bottom: f32) {
	list := store_list(.Plugin)
	sel := &store.sel[.Plugin]
	n := 1 + len(list)
	sel^ = clamp(sel^, 0, n - 1)
	// keep the selection in view
	visible := max(1, int((bottom - y0) / (PLUGIN_ROW_H + ROW_GAP)))
	first := clamp(sel^ - visible + 1, 0, max(0, n - visible))

	for i in first ..< n {
		r := rl.Rectangle{PAD, y0 + f32(i - first) * (PLUGIN_ROW_H + ROW_GAP), PLUGIN_LIST_W, PLUGIN_ROW_H}
		if r.y + r.height > bottom do break
		is_sel := i == sel^
		if mouse_over(r) && rl.IsMouseButtonPressed(.LEFT) {
			if is_sel {
				handle_store_click(i)
				if i == 0 do break // Refresh emptied store.plugins: `list` is stale
			} else {
				sel^ = i
				sfx_click()
			}
		}
		if i == 0 {
			draw_list_row(r, is_sel, "Refresh", store.message)
			continue
		}
		p := &store.plugins[list[i - 1]]
		sub := store_repo_name(p.repo)
		if st := store_plugin_status(p); st != "" do sub = fmt.tprintf("%s  ·  %s", st, sub)
		draw_list_row(r, is_sel, p.name, sub, p.icon, p.has_icon, 52)
		draw_store_badge(r.x + r.width - 26, r.y + r.height * 0.5, p)
	}

	// detail
	r := rl.Rectangle{PAD + PLUGIN_LIST_W + 24, y0, w - PAD * 2 - PLUGIN_LIST_W - 24, bottom - y0}
	draw_panel(r, false, with_alpha(COL_PANEL_SOLID, 214))
	x := r.x + 28
	iw := r.width - 56
	y := r.y + 24
	if sel^ == 0 {
		draw_t("GET PLUGINS", x, y, 28, COL_TEXT)
		draw_t_fit("Plugins from the GitHub repos listed in public/pluginrepos.lua.", x, y + 44, iw, 16, COL_TEXT, false)
		draw_t_fit("Pick one to download just that plugin. Press A here to reload the lists.", x, y + 72, iw, 16, COL_MUTED, false)
		draw_store_repos(.Plugin, x, y + 112, iw, r.y + r.height)
		return
	}
	idx := list[sel^ - 1]
	p := &store.plugins[idx]
	y = draw_detail_head(x, y, iw, p.name, byline(p.version, p.author, store_repo_name(p.repo)), p.icon, p.has_icon)
	if p.description != "" {
		draw_t_fit(p.description, x, y, iw, 16, COL_TEXT, true)
		y += 30
	}
	draw_t(fmt.tprintf("%d file(s), installs to APP/plugins/%s", len(p.files), p.folder), x, y, 15, COL_MUTED)
	y += 26
	if q := store_installed(p); q != nil && q.version != "" {
		draw_t(fmt.tprintf("Installed: v%s", q.version), x, y, 15, COL_MUTED)
		y += 26
	}
	if p.state == .Failed && p.err != "" {
		draw_t_fit(p.err, x, y, iw, 15, COL_ACCENT, false)
		y += 26
	}

	st := store_plugin_status(p)
	label := "Download"
	switch {
	case p.state == .Installing:           label = st
	case strings.has_prefix(st, "Update"): label = "Update"
	case st == "Installed" || st == "Restart to apply": label = "Reinstall"
	}
	desc := online_enabled() ? "Downloads only this plugin's files" : "Needs Online Mode (Settings)"
	if draw_action_row({x, y + 14, iw, ACTION_ROW_H}, label, desc, true, p.state == .Installing ? "" : label) do store_install(idx)
}

// A list row: optional icon, title and a muted second line; `right` keeps room for a badge.
draw_list_row :: proc(r: rl.Rectangle, sel: bool, title, sub: string, icon := rl.Texture2D{}, has_icon := false, right: f32 = 16, hi := true) {
	draw_panel(r, sel && hi)
	if sel do rl.DrawRectangleRounded({r.x + 8, r.y + 16, 3, r.height - 32}, 1, 4, COL_ACCENT)
	tx := r.x + 24
	if has_icon {
		draw_texture_fit(icon, r.x + 14, r.y + 10, 44, 44)
		tx = r.x + 72
	}
	draw_t_fit(title, tx, r.y + 11, r.width - tx + r.x - right, 19, sel ? COL_TEXT : COL_MUTED, sel)
	draw_t_fit(sub, tx, r.y + 37, r.width - tx + r.x - right, 14, COL_MUTED, false)
}

// Icon, name and byline at the top of a detail panel; returns the y under them.
draw_detail_head :: proc(x, y, iw: f32, name, by: string, icon: rl.Texture2D, has_icon: bool) -> f32 {
	tx := x
	if has_icon {
		draw_texture_fit(icon, x, y - 4, 64, 64)
		tx = x + 80
	}
	draw_t_fit(name, tx, y, iw - (tx - x), 28, COL_TEXT, true)
	draw_t_fit(by, tx, y + 40, iw - (tx - x), 15, COL_ACCENT, false)
	return y + 40 + (has_icon ? 40 : 28)
}

// A wide button: title and description on the left; with a `hint`, its glyph and label on the
// right. True when clicked.
draw_action_row :: proc(r: rl.Rectangle, title, desc: string, focused: bool, hint := "", key := "A", title_col := rl.Color{}) -> bool {
	draw_panel(r, focused)
	draw_t_fit(title, r.x + 18, r.y + 9, r.width - 140, 18, title_col.a != 0 ? title_col : focused ? COL_TEXT : COL_MUTED, focused)
	draw_t_fit(desc, r.x + 18, r.y + 33, r.width - 140, 14, COL_MUTED, false)
	if hint != "" {
		draw_t_right(hint, r.x + r.width - 44, r.y + 19, 17, COL_TEXT)
		draw_glyph(key, r.x + r.width - 26, r.y + r.height * 0.5)
	}
	return mouse_over(r) && rl.IsMouseButtonPressed(.LEFT)
}

// "https://github.com/a/b/..." -> "github.com"
url_host :: proc(url: string) -> string {
	s := url
	if i := strings.index(s, "://"); i >= 0 do s = s[i + 3:]
	if i := strings.index_byte(s, '/'); i >= 0 do s = s[:i]
	return s
}

// ======== app_store ========

// App store (APPS > Y "GET APPS"), on top of the plugin store (plugin_store.odin).
//
// A repo's `Apps/<Folder>/` holds:
//   app.lua    returns { name, version, author, description, locate, download, exe, args, icon }
//              locate   = list of places an existing install may be (platforms app_locate:
//                         "reg:HKCU\\...\\Value" or paths with %ENV% vars). Found -> the app is only
//                         *linked*: the .toml points at that exe, nothing is downloaded, and Remove
//                         only drops the card (Steam & co. are never touched). Checked before download.
//              download = URL of a .zip (unpacked; a single top-level folder is stripped) or of any
//                         other file (saved as-is); optional, apps can also ship only files/.
//                         No download and nothing located = "isn't installed on this PC".
//              installer = the download is an installer: run it with these arguments (`{dir}` = the
//                         install folder, e.g. "/S /D={dir}" for NSIS) and wait, instead of unpacking.
//              uninstall = command run (and waited for) before Remove deletes the folder, relative to the
//                         install folder, `{dir}` allowed (e.g. "uninstall.exe /S _?={dir}").
//              exe      = program to start, relative to the install folder (required).
//              args     = command line, optional.
//              icon     = URL of a picture, or a path inside the install folder (optional).
//   icon.png   card art (copied to APP/apps/<Folder>/<Folder>.png); wins over `icon`.
//   files/...  copied into the install folder, but only where no such file exists yet
//              (default settings / configs; the user's own changes survive updates).
// Install: the repo files are staged in .store/stage/apps/<Folder>/, the download goes next to
// them, a worker thread unpacks into APP/apps/<Folder>/app/ (over an older install, so data the app
// keeps there survives) and then APP/apps/<Folder>/<Folder>.toml is written (name, exe, exe_args,
// version, store) and the APPS grid is rescanned right away. A .toml with `store=` is a store app
// (X twice removes it); its folder is only deleted when `<Folder>/.saber_store` marks it as ours,
// its art only when the toml says `store_art`.
//
// Plugins can register apps too: Register_App(id, {name, exe, args, img}) / Unregister_App(id).

App_Spec :: struct {
	name, version, exe, args, download, icon, installer, uninstall: string,
	locate: [dynamic]string,
}

App_Job :: struct {
	payload: string, // downloaded file, "" = none
	dest:    string, // APP/apps/<Folder>/app
	seed:    string, // staged files/ folder
	installer: string, // run payload with these args (`{dir}` filled in) instead of unpacking
	err:     string,
	done:    bool, // atomic
	written: i64,  // atomic, files unpacked
	total:   i64,  // atomic
	worker:  ^thread.Thread,
}

app_spec_free :: proc(s: ^App_Spec) {
	delete(s.name)
	delete(s.version)
	delete(s.exe)
	delete(s.args)
	delete(s.download)
	delete(s.icon)
	delete(s.installer)
	delete(s.uninstall)
	for l in s.locate do delete(l)
	delete(s.locate)
	s^ = {}
}

// Layout: APP/apps/<Folder>/<Folder>.toml + <Folder>.png, the program in APP/apps/<Folder>/app/.
// (all temp)
app_dir_of :: proc(id: string) -> string {
	return tjoin({app.apps_dir, id})
}

app_store_dest :: proc(p: ^Store_Plugin) -> string {
	return tjoin({app_dir_of(p.folder), APP_PROGRAM_DIR})
}

app_store_toml :: proc(p: ^Store_Plugin) -> string {
	return tjoin({app_dir_of(p.folder), fmt.tprintf("%s.toml", p.folder)})
}

APP_PROGRAM_DIR :: "app"

App_Toml_Key :: enum {
	Store,
	Version,
	Linked,
}

// A key of APP/apps/<Folder>/<Folder>.toml ("" when there's no such file / key). The store page
// asks every frame, so the file is only read again after APP/apps changed (scan_apps bumps apps_gen).
app_store_toml_get :: proc(p: ^Store_Plugin, key: App_Toml_Key) -> string {
	if p.toml_gen != apps_gen + 1 {
		p.toml_gen = apps_gen + 1
		for &v in p.toml {
			delete(v)
			v = ""
		}
		if data, err := os.read_entire_file(app_store_toml(p), context.temp_allocator); err == nil {
			for &v, k in p.toml do ini_str(string(data), ascii_lower(fmt.tprint(k), context.temp_allocator), &v)
		}
	}
	return p.toml[key]
}

// Installed or linked by the store (a hand-made .toml of the same name doesn't count).
app_store_installed :: proc(p: ^Store_Plugin) -> bool {
	return app_store_toml_get(p, .Store) != ""
}

app_store_linked :: proc(p: ^Store_Plugin) -> bool {
	return app_store_toml_get(p, .Linked) != ""
}

app_store_installed_version :: proc(p: ^Store_Plugin) -> string {
	return app_store_toml_get(p, .Version)
}

// public/ = Saber's editable source lists (pluginrepos.lua, ...): next to Saber.exe (APP/public), else the
// repo's public/ one folder up (dev). Each file is Lua returning a table.
public_file :: proc(name: string) -> string {
	for d in ([]string{tjoin({app.exe_dir, "public"}), tjoin({app.exe_dir, "..", "public"})}) {
		p := tjoin({d, name})
		if os.exists(p) do return p
	}
	return ""
}

// Runs public/<name> in a throwaway Lua state and returns the strings of its table (key = "" = the
// returned table itself, else that field of it). Temp-allocated.
public_string_list :: proc(name, key: string) -> []string {
	out := make([dynamic]string, context.temp_allocator)
	path := public_file(name)
	if path == "" do return out[:]
	L := lua_new_state()
	defer lua_close(L)
	if luaL_loadfilex(L, text_cs(path), nil) != LUA_OK || lua_pcall(L, 0, 1, 0) != LUA_OK {
		set_status("%s: %s", name, lua_string(L, -1))
		return out[:]
	}
	if lua_type(L, -1) != LUA_TTABLE do return out[:]
	if key != "" && lua_getfield(L, -1, text_cs(key)) != LUA_TTABLE do return out[:]
	for i in 1 ..= int(lua_rawlen(L, -1)) {
		if lua_rawgeti(L, -1, i64(i)) == LUA_TSTRING do append(&out, strings.clone(lua_string(L, -1), context.temp_allocator))
		lua_pop(L, 1)
	}
	return out[:]
}

// Runs app.lua in a throwaway Lua state and reads its table. The state is the one the app script
// gets when it runs (app_script_load: SAVE_DIR, PLUGIN_DIR, the plugin API), so a script that works in
// Saber also installs (top-level `local MINE = SAVE_DIR .. ...` once failed here with only SABER_DIR).
app_spec_read :: proc(path: string) -> (spec: App_Spec, err: string) {
	L, lerr := lua_saber_state(path, filepath.dir(path), save_kind = "apps")
	if L == nil do return {}, fmt.tprintf("app.lua: %s", lerr)
	defer {
		lua_state_forget(L)
		lua_close(L)
	}
	field :: proc(L: ^lua_State, key: cstring) -> string {
		defer lua_pop(L, 1)
		if lua_getfield(L, -1, key) != LUA_TSTRING do return ""
		return strings.clone(strings.trim_space(lua_string(L, -1)))
	}
	spec.name = field(L, "name")
	spec.version = field(L, "version")
	spec.exe = field(L, "exe")
	spec.args = field(L, "args")
	spec.download = field(L, "download")
	spec.icon = field(L, "icon")
	spec.installer = field(L, "installer")
	spec.uninstall = field(L, "uninstall")
	if lua_getfield(L, -1, "locate") == LUA_TTABLE {
		for i: i64 = 1; ; i += 1 {
			if lua_rawgeti(L, -1, i) != LUA_TSTRING {
				lua_pop(L, 1)
				break
			}
			append(&spec.locate, strings.clone(lua_string(L, -1)))
			lua_pop(L, 1)
		}
	} else if lua_type(L, -1) == LUA_TSTRING {
		append(&spec.locate, strings.clone(lua_string(L, -1)))
	}
	lua_pop(L, 1)
	if spec.exe == "" {
		app_spec_free(&spec)
		return {}, "app.lua has no exe"
	}
	return spec, ""
}

app_store_fail :: proc(p: ^Store_Plugin, msg: string) {
	p.state = .Failed
	delete(p.err)
	p.err = strings.clone(msg)
	delete(p.step)
	p.step = ""
	set_status("%s: %s", p.name, msg)
	plugin_logf("store: app %s failed: %s", p.folder, msg)
	os.remove_all(store_stage_dir(p))
}

// The repo files are staged: read the recipe, then fetch the download (if any).
app_store_staged :: proc(idx: int) {
	p := &store.plugins[idx]
	spec, err := app_spec_read(tjoin({store_stage_dir(p), "app.lua"}))
	if err != "" {
		app_store_fail(p, err)
		return
	}
	app_spec_free(&p.spec)
	p.spec = spec
	if spec.name != "" {
		delete(p.name)
		p.name = strings.clone(spec.name)
	}
	if len(spec.locate) > 0 {
		if found := platforms.app_locate(spec.locate[:], spec.exe); found != "" {
			app_store_link(idx, found)
			return
		}
		if spec.download == "" {
			app_store_fail(p, fmt.tprintf("%s isn't installed on this PC", p.name))
			return
		}
	}
	if spec.download == "" {
		app_store_unpack(idx, "")
		return
	}
	url := spec.download
	if i := strings.index_any(url, "?#"); i >= 0 do url = url[:i]
	name := filepath.base(url)
	if name == "" || name == "." || name == "/" do name = "download"
	p.req = http_start_native(spec.download, tjoin({store_stage_dir(p), "payload", name}), app_store_on_payload, {store.gen, idx})
}

app_store_on_payload :: proc(req: ^Http_Request) {
	if req.user[0] != store.gen do return
	p := &store.plugins[req.user[1]]
	p.req = nil
	if !req.ok {
		app_store_fail(p, fmt.tprintf("download failed (%s)", req.err))
		return
	}
	app_store_unpack(req.user[1], req.path)
}

app_store_unpack :: proc(idx: int, payload: string) {
	p := &store.plugins[idx]
	j := new(App_Job)
	j.payload = strings.clone(payload)
	j.dest = strings.clone(app_store_dest(p))
	j.seed = strings.clone(tjoin({store_stage_dir(p), "files"}))
	j.installer = strings.clone(p.spec.installer)
	p.job = j
	j.worker = thread.create_and_start_with_data(j, app_job_worker)
}

// Worker: unpack / copy the download into the install folder, then seed files/.
app_job_worker :: proc(data: rawptr) {
	j := (^App_Job)(data)
	context = runtime.default_context()
	defer sync.atomic_store(&j.done, true)
	arena: virtual.Arena
	if virtual.arena_init_growing(&arena) != nil {
		j.err = strings.clone("out of memory")
		return
	}
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	defer free_all(context.temp_allocator)
	fail :: proc(j: ^App_Job, format: string, args: ..any) {
		j.err = fmt.aprintf(format, ..args, allocator = runtime.heap_allocator())
	}

	if os.make_directory_all(j.dest) != nil && !os.exists(j.dest) {
		fail(j, "Couldn't create %s", j.dest)
		return
	}
	if j.payload != "" && j.installer != "" {
		args, _ := strings.replace_all(j.installer, "{dir}", win_path(j.dest))
		code, ran := platforms.run_and_wait(j.payload, args, filepath.dir(j.payload), 10 * 60 * 1000)
		if !ran {
			fail(j, "Couldn't run the installer")
			return
		}
		if code != 0 {
			fail(j, "The installer failed (exit code %d)", code)
			return
		}
	} else if j.payload != "" {
		if has_ext(j.payload, ".zip") {
			data, err := os.read_entire_file(j.payload, context.allocator)
			if err != nil {
				fail(j, "Couldn't read the download")
				return
			}
			files, zerr := mz.extract(data, nil)
			if zerr != "" {
				fail(j, "Bad zip: %s", zerr)
				return
			}
			sync.atomic_store(&j.total, i64(len(files)))
			// one top-level folder for everything ("App-1.0/...") is stripped
			if bad := mz.write_files(files, j.dest, mz.common_top(files), &j.written); bad != "" {
				fail(j, "Couldn't write %s (is the app running?)", bad)
				return
			}
		} else {
			out := path_join({j.dest, filepath.base(j.payload)})
			os.remove(out)
			if os.rename(j.payload, out) != nil {
				fail(j, "Couldn't write %s (is the app running?)", filepath.base(out))
				return
			}
		}
	}
	copy_tree(j.seed, j.dest, missing_only = true)
}

// Main loop: finishes app installs whose worker is done.
app_store_update :: proc() {
	for &p, i in store.plugins {
		j := p.job
		if j == nil || !sync.atomic_load(&j.done) do continue
		thread_end(&j.worker)
		p.job = nil
		if j.err != "" {
			app_store_fail(&p, j.err)
		} else {
			app_store_finish(i)
		}
		delete(j.payload)
		delete(j.dest)
		delete(j.seed)
		delete(j.installer)
		delete(j.err)
		free(j)
	}
}

app_store_shutdown :: proc() {
	for &p in store.plugins {
		if p.job == nil do continue
		thread_end(&p.job.worker) // unpacking can't be interrupted halfway safely
		p.job = nil
	}
}

app_store_finish :: proc(idx: int) {
	p := &store.plugins[idx]
	repo := &store.repos[p.repo]
	dest := app_store_dest(p)
	store_write_marker(dest, repo)
	exe := p.spec.exe
	if !os.is_file(tjoin({dest, exe})) {
		// recipe names the wrong exe: use the only real program in the folder if there's exactly one
		found := make([dynamic]string, context.temp_allocator)
		programs := make([dynamic]string, context.temp_allocator)
		fis, _ := list_dir(dest)
		for fi in fis {
			if fi.type == .Directory || !has_ext(fi.name, ".exe") do continue
			append(&found, fi.name)
			l := ascii_lower(fi.name, context.temp_allocator)
			if !strings.contains(l, "unins") && !strings.contains(l, "update") && !strings.contains(l, "crash") && !strings.contains(l, "helper") {
				append(&programs, fi.name)
			}
		}
		if len(programs) != 1 {
			app_store_fail(p, fmt.tprintf("%s not found after install (found: %s)", exe, len(found) > 0 ? strings.join(found[:], ", ", context.temp_allocator) : "no .exe"))
			return
		}
		plugin_logf("store: app %s: recipe exe %s missing, using %s", p.folder, exe, programs[0])
		exe = programs[0]
	}
	app_store_register(idx, fmt.tprintf("%s/%s", APP_PROGRAM_DIR, exe), false)
}

// Found an existing install: only the .toml (absolute exe) and the card art.
app_store_link :: proc(idx: int, exe: string) {
	app_store_register(idx, exe, true)
}

// Writes APP/apps/<Folder>/<Folder>.toml + art, rescans APPS.
app_store_register :: proc(idx: int, exe: string, linked: bool) {
	p := &store.plugins[idx]
	spec := &p.spec
	repo := &store.repos[p.repo]
	stage := store_stage_dir(p)

	// card art: packed icon.png > icon URL > icon path inside the install
	img := ""
	store_art := false
	os.make_directory_all(app_dir_of(p.folder))
	icon_png := tjoin({app_dir_of(p.folder), fmt.tprintf("%s.png", p.folder)})
	if data, err := os.read_entire_file(tjoin({stage, "icon.png"}), context.temp_allocator); err == nil {
		store_art = os.write_entire_file(icon_png, data) == nil
	} else if strings.has_prefix(spec.icon, "http://") || strings.has_prefix(spec.icon, "https://") {
		http_start_native(spec.icon, icon_png, app_store_on_icon, {store.gen, idx})
		store_art = true
	} else if spec.icon != "" {
		img = linked ? path_join({filepath.dir(exe), spec.icon}) : fmt.tprintf("%s/%s", APP_PROGRAM_DIR, spec.icon)
	}

	slashes :: proc(s: string) -> string {
		out, _ := strings.replace_all(s, "\\", "/", context.temp_allocator)
		return out
	}
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, "name=\"%s\"\n", spec.name != "" ? spec.name : p.name)
	fmt.sbprintf(&b, "exe=\"%s\"\n", slashes(exe))
	fmt.sbprintf(&b, "exe_args=\"%s\"\n", spec.args)
	if img != "" do fmt.sbprintf(&b, "img=\"%s\"\n", slashes(img))
	version := spec.version != "" ? spec.version : p.version
	if version != "" do fmt.sbprintf(&b, "version=\"%s\"\n", version)
	fmt.sbprintf(&b, "store=\"%s/%s\"\n", repo.owner, repo.name)
	if linked do fmt.sbprintf(&b, "linked=\"1\"\n")
	if !linked && spec.uninstall != "" do fmt.sbprintf(&b, "uninstall=\"%s\"\n", spec.uninstall)
	if store_art do fmt.sbprintf(&b, "store_art=\"1\"\n")
	if os.write_entire_file(app_store_toml(p), b.buf[:]) != nil {
		app_store_fail(p, fmt.tprintf("Couldn't write %s", app_store_toml(p)))
		return
	}
	// the recipe stays as the app's script (preconfig / actions, app_script_* in library.odin)
	if data, err := os.read_entire_file(tjoin({stage, "app.lua"}), context.temp_allocator); err == nil {
		_ = os.write_entire_file(tjoin({app_dir_of(p.folder), "app.lua"}), data)
	}
	os.remove_all(stage)
	p.state = .Installed
	apps_rescan()
	if linked {
		set_status("Found %s  ·  it's on APPS now", p.name)
		plugin_logf("store: linked app %s -> %s", p.folder, exe)
	} else {
		set_status("%s installed  ·  it's on APPS now", p.name)
		plugin_logf("store: installed app %s from %s/%s", p.folder, repo.owner, repo.name)
	}
}

app_store_on_icon :: proc(req: ^Http_Request) {
	if req.ok do apps_rescan()
}

// 0..1 across the download (80%) and the unpacking (20%).
app_store_progress :: proc(p: ^Store_Plugin) -> f32 {
	if r := p.req; r != nil {
		got, total := sync.atomic_load(&r.got), sync.atomic_load(&r.total)
		return total > 0 ? 0.8 * f32(f64(got) / f64(total)) : 0.1
	}
	if j := p.job; j != nil {
		w, t := sync.atomic_load(&j.written), sync.atomic_load(&j.total)
		return 0.8 + (t > 0 ? 0.2 * f32(w) / f32(t) : 0)
	}
	return 0
}

app_store_step_label :: proc(p: ^Store_Plugin) -> string {
	MB :: 1024.0 * 1024.0
	if r := p.req; r != nil {
		got, total := sync.atomic_load(&r.got), sync.atomic_load(&r.total)
		if total > 0 do return fmt.tprintf("Downloading %d%%  (%.0f / %.0f MB)", int(100 * got / total), f64(got) / MB, f64(total) / MB)
		return fmt.tprintf("Downloading %.1f MB", f64(got) / MB)
	}
	if j := p.job; j != nil {
		w, t := sync.atomic_load(&j.written), sync.atomic_load(&j.total)
		return t > 0 ? fmt.tprintf("Unpacking %d/%d", w, t) : "Installing"
	}
	return fmt.tprintf("Fetching %d/%d", p.done + 1, len(p.files))
}

// X on an installed store app: the first press arms, the second removes.
app_store_remove_press :: proc(idx: int) {
	p := &store.plugins[idx]
	if p.state == .Installing || !app_store_installed(p) {
		sfx_back()
		return
	}
	if store.armed != idx {
		store.armed = idx
		set_status("Press X again to remove %s", p.name)
		sfx_click()
		return
	}
	store.armed = -1
	ok := app_delete_toml(app_store_toml(p), p.name)
	p.state = .Available
	set_status(ok ? "%s removed" : "%s removed, but some files couldn't be deleted (is it running?)", p.name)
	plugin_logf("store: removed app %s", p.folder)
	sfx_back()
}

// What deleting an app (by its .toml) removes. Program files only when the store installed them
// (`store=` + the `app/.saber_store` marker), never a linked / hand-registered app's own folder.
App_Delete_Plan :: struct {
	program:   string, // install folder to delete ("" = leave the program alone)
	uninstall: string, // command to run first (`uninstall=`), relative to program
	script:    string, // the store's app.lua copy beside the toml ("" = none / not ours)
}

app_delete_plan :: proc(toml_path: string) -> (plan: App_Delete_Plan) {
	data, err := os.read_entire_file(toml_path, context.temp_allocator)
	if err != nil do return
	text := string(data)
	dir := filepath.dir(toml_path)
	prog := path_join({dir, APP_PROGRAM_DIR})
	store, _ := ini_get(text, "store")
	if store != "" && !eq_fold(dir, app.apps_dir) && os.exists(tjoin({prog, STORE_MARKER})) {
		plan.program = prog
		plan.uninstall, _ = ini_get(text, "uninstall")
	}
	if store != "" && !eq_fold(dir, app.apps_dir) && os.exists(tjoin({dir, "app.lua"})) do plan.script = tjoin({dir, "app.lua"})
	return
}

// Deletes an app: optionally runs its uninstaller first (`uninstall=`, only when asked: by default the
// program folder is just deleted, leaving e.g. the Windows "Apps" entry), its program folder (store installs), the
// .toml, the card art next to it (<stem>.png/.jpg/...), then its APP/apps/<Name>/ folder if that
// is left empty. Clears autostart, rescans APPS. false = some files couldn't be deleted.
app_delete_toml :: proc(toml_path, name: string, uninstall := false) -> bool {
	// own copies: the uninstaller's splash frame frees the temp allocator the caller's may live in
	toml_path, name := strings.clone(toml_path), strings.clone(name)
	defer delete(toml_path)
	defer delete(name)
	plan := app_delete_plan(toml_path)
	dir := filepath.dir(toml_path)
	stem := filepath.stem(toml_path)
	program, script := strings.clone(plan.program), strings.clone(plan.script)
	defer delete(program)
	defer delete(script)
	plan.program, plan.script = program, script
	if uninstall && plan.uninstall != "" do app_run_uninstaller(plan.uninstall, program, name)
	if eq_fold(app.settings.autostart_app, filepath.base(toml_path)) {
		app.settings.autostart_app = ""
		save_settings()
	}
	unload_all_apps() // textures of the art we're about to delete
	ok := true
	if os.remove(toml_path) != nil && os.exists(toml_path) do ok = false
	for ext in ([]string{".png", ".jpg", ".jpeg", ".webp"}) do os.remove(tjoin({dir, fmt.tprintf("%s%s", stem, ext)}))
	if plan.program != "" && os.remove_all(plan.program) != nil do ok = false
	if plan.script != "" do os.remove(plan.script)
	if !eq_fold(dir, app.apps_dir) do os.remove(dir) // only succeeds when empty
	for &sp in store.plugins {
		if sp.kind == .App && sp.state == .Installed && eq_fold(app_store_toml(&sp), toml_path) do sp.state = .Available
	}
	apps_rescan()
	plugin_logf("apps: deleted %s (%s)", name, toml_path)
	return ok
}

// Runs an uninstall command ("uninstall.exe /S _?={dir}", exe relative to dir) and waits.
app_run_uninstaller :: proc(cmd, dir, name: string) {
	line, _ := strings.replace_all(cmd, "{dir}", win_path(dir), context.temp_allocator)
	exe, args := line, ""
	if i := strings.index(ascii_lower(line, context.temp_allocator), ".exe"); i >= 0 do exe, args = line[:i + 4], strings.trim_space(line[i + 4:])
	exe = strings.trim(exe, "\"")
	if !filepath.is_abs(exe) do exe = tjoin({dir, exe})
	if !os.exists(exe) do return
	// heap copies: the splash frame frees the temp allocator
	exe, args = strings.clone(exe), strings.clone(args)
	defer delete(exe)
	defer delete(args)
	draw_splash(fmt.tprintf("Uninstalling %s", name))
	code, ran := platforms.run_and_wait(exe, args, dir, 2 * 60 * 1000)
	plugin_logf("apps: uninstall %s: ran=%v code=%d", name, ran, code)
}

win_path :: proc(p: string) -> string {
	out, _ := strings.replace_all(p, "/", "\\", context.temp_allocator)
	return out
}

// ---------------------------------------------------------------------------
// Lua: Register_App(id, {name, exe, args, img}) -> true | nil, err
//      Unregister_App(id)
// Writes / deletes APP/apps/<id>/<id>.toml; relative exe / img paths are relative to the plugin folder.
// The APPS grid updates right away.

app_id_ok :: proc(id: string) -> bool {
	if id == "" || id == "." || id == ".." do return false
	return strings.index_any(id, "/\\:*?\"<>|") < 0
}

lua_register_app :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	id := lua_string(L, 1)
	if !app_id_ok(id) do return lua_fail(L, "Register_App: bad id")
	if lua_type(L, 2) != LUA_TTABLE do return lua_fail(L, "Register_App: second argument must be a table")
	field :: proc(L: ^lua_State, key: cstring) -> string {
		defer lua_pop(L, 1)
		if lua_getfield(L, 2, key) != LUA_TSTRING do return ""
		return strings.clone(lua_string(L, -1), context.temp_allocator)
	}
	name, exe, args, img := field(L, "name"), lua_plugin_path(L, field(L, "exe")), field(L, "args"), lua_plugin_path(L, field(L, "img"))
	if exe == "" do return lua_fail(L, "Register_App: exe is required")
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, "name=\"%s\"\n", name != "" ? name : id)
	fmt.sbprintf(&b, "exe=\"%s\"\n", exe)
	fmt.sbprintf(&b, "exe_args=\"%s\"\n", args)
	if img != "" do fmt.sbprintf(&b, "img=\"%s\"\n", img)
	if p := plugin_for_state(L); p != nil do fmt.sbprintf(&b, "plugin=\"%s\"\n", p.file)
	os.make_directory_all(app_dir_of(id))
	path := tjoin({app_dir_of(id), fmt.tprintf("%s.toml", id)})
	if os.write_entire_file(path, b.buf[:]) != nil do return lua_fail(L, fmt.tprintf("Couldn't write %s", path))
	apps_rescan()
	lua_pushboolean(L, 1)
	return 1
}

lua_unregister_app :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	id := lua_string(L, 1)
	if !app_id_ok(id) || !os.exists(tjoin({app_dir_of(id), fmt.tprintf("%s.toml", id)})) {
		lua_pushboolean(L, 0)
		return 1
	}
	app_delete_toml(tjoin({app_dir_of(id), fmt.tprintf("%s.toml", id)}), id)
	lua_pushboolean(L, 1)
	return 1
}

// ======== app_store_ui ========

// GET APPS page (APPS > Y): the store's apps as a card grid like APPS itself, with a Refresh
// tile at the end, and the focused app's details (screenshot, icon, description, actions) on the
// right. Art: the app's icon.png / `icon` URL; `thumb.png` / `thumb` URL is the screenshot.
// Apps without an icon get a coloured tile with their initials.

APP_STORE_COLS :: 4

app_store_scroll: f32

// Selection: 0 ..< apps = an app, apps = the Refresh tile.
handle_app_store_input :: proc() {
	list := store_list(.App)
	n := len(list) + 1
	sel := &store.sel[.App]
	sel^ = clamp(sel^, 0, n - 1)
	if nav_grid(sel, n, APP_STORE_COLS) do store.armed = -1
	if input.confirm {
		app_store_activate(sel^)
	} else if input.action && sel^ < len(list) {
		app_store_remove_press(list[sel^])
	}
}

app_store_activate :: proc(i: int) {
	list := store_list(.App)
	if i >= len(list) {
		store_refresh()
		sfx_click()
		return
	}
	store_install(list[i])
}

// The focused app, nil on the Refresh tile.
app_store_selected :: proc() -> ^Store_Plugin {
	list := store_list(.App)
	i := store.sel[.App]
	return i >= 0 && i < len(list) ? &store.plugins[list[i]] : nil
}

app_store_action_label :: proc(p: ^Store_Plugin) -> string {
	st := store_plugin_status(p)
	switch {
	case p.state == .Installing:           return st
	case strings.has_prefix(st, "Update"): return "Update"
	case st == "Installed":                return p.link || app_store_linked(p) ? "Find again" : "Reinstall"
	case p.link:                           return "Find on PC"
	}
	return "Download"
}

draw_app_store :: proc(w, h: f32) {
	top := f32(HEADER_H + 28)
	draw_apps_tabs(top)
	grid_top := top + 36
	bottom := h - FOOTER_H - 20
	left_w := math.round(w * 0.6)
	area := rl.Rectangle{PAD, grid_top, left_w - PAD - 16, bottom - grid_top}
	detail := rl.Rectangle{left_w + 8, grid_top, w - left_w - 8 - PAD, area.height}

	list := store_list(.App)
	n := len(list) + 1
	sel := clamp(store.sel[.App], 0, n - 1)
	store.sel[.App] = sel

	gap: f32 = 18
	cell_w := (area.width - gap * f32(APP_STORE_COLS - 1)) / f32(APP_STORE_COLS)
	cell_h := cell_w + TITLE_STRIP + 16
	row_h := cell_h + gap
	// keep the focused row in view
	row_y := f32(sel / APP_STORE_COLS) * row_h
	target := app_store_scroll
	if row_y < target do target = row_y
	if row_y + cell_h + 10 > target + area.height do target = row_y + cell_h + 10 - area.height
	app_store_scroll = smooth_to(app_store_scroll, max(target, 0), 14)

	push_clip({0, area.y - 12, left_w, area.height + 12})
	for i in 0 ..< n {
		r := rl.Rectangle{
			area.x + f32(i % APP_STORE_COLS) * (cell_w + gap),
			area.y + f32(i / APP_STORE_COLS) * row_h - app_store_scroll,
			cell_w,
			cell_h,
		}
		if r.y + r.height < area.y - 12 || r.y > area.y + area.height do continue
		if mouse_over(r) {
			hover_enter(fmt.tprintf("store-app-%d", i))
			if rl.IsMouseButtonPressed(.LEFT) {
				if i == sel {
					app_store_activate(i)
				} else {
					store.sel[.App] = i
					store.armed = -1
					sfx_click()
				}
			}
		}
		if i < len(list) {
			draw_store_app_card(&store.plugins[list[i]], r, i == sel)
		} else {
			draw_store_refresh_card(r, i == sel)
		}
	}
	pop_clip()

	draw_app_store_detail(detail, sel < len(list) ? list[sel] : -1)
}

// Art rect inside a card, as draw_card lays it out.
card_art_rect :: proc(r: rl.Rectangle, hi: bool) -> rl.Rectangle {
	box := r
	if hi do box.y -= 6
	return {box.x + 8, box.y + 8, box.width - 16, box.height - 16 - TITLE_STRIP}
}

draw_store_app_card :: proc(p: ^Store_Plugin, r: rl.Rectangle, hi: bool) {
	st := store_plugin_status(p)
	badge := ""
	switch {
	case p.state == .Failed:               badge = "Failed"
	case strings.has_prefix(st, "Update"): badge = "Update"
	case p.link && st == "":               badge = "On your PC"
	}
	draw_card({tex = p.icon, has_tex = p.has_icon, title = p.name, contain = true, badge = badge}, r, hi)
	art := card_art_rect(r, hi)
	if !p.has_icon do draw_initials_tile(p.name, art)

	if p.state == .Installing {
		t := clamp(store_progress(p), 0, 1)
		rl.DrawRectangleRounded(art, roundness(art, RADIUS - 4), 6, with_alpha(COL_SHADE, 160))
		draw_t_center(fmt.tprintf("%d%%", int(t * 100)), art.x + art.width * 0.5, art.y + art.height * 0.5 - 18, 26, COL_TEXT)
		bar := rl.Rectangle{art.x + 16, art.y + art.height - 24, art.width - 32, 6}
		rl.DrawRectangleRounded(bar, 1, 6, with_alpha(COL_TINT, 40))
		if t > 0 do rl.DrawRectangleRounded({bar.x, bar.y, max(bar.height, bar.width * t), bar.height}, 1, 6, COL_STORE_OK)
	} else if store_is_installed(p) || p.state == .Installed {
		draw_store_badge(art.x + art.width - 20, art.y + 20, p)
	}
}

// Coloured tile (hue from the name) with the name's initials.
draw_initials_tile :: proc(name: string, art: rl.Rectangle) {
	h: u32 = 2166136261
	for i in 0 ..< len(name) do h = (h ~ u32(name[i])) * 16777619
	col := rl.ColorFromHSV(f32(h % 360), 0.45, 0.62)
	rl.DrawRectangleRounded(art, roundness(art, RADIUS - 4), 6, with_alpha(col, 210))
	initials := make([dynamic]u8, context.temp_allocator)
	for word in strings.fields(name, context.temp_allocator) {
		if len(initials) >= 2 do break
		append(&initials, word[0])
	}
	text := ascii_upper(string(initials[:]), context.temp_allocator)
	size := min(art.height * 0.4, 72)
	draw_t_center(text, art.x + art.width * 0.5, art.y + (art.height - size) * 0.5, size, rl.WHITE)
}

draw_store_refresh_card :: proc(r: rl.Rectangle, hi: bool) {
	draw_card({title = "Refresh"}, r, hi)
	art := card_art_rect(r, hi)
	c := rl.Vector2{art.x + art.width * 0.5, art.y + art.height * 0.42}
	R := min(art.width, art.height) * 0.16
	spin := store.pending > 0 ? f32(rl.GetTime()) * 300 : 0
	col := hi ? COL_TEXT : COL_MUTED
	rl.DrawRing(c, R - 4, R, spin + 40, spin + 330, 32, col)
	// arrow head at the arc's end
	a := (spin + 40) * math.RAD_PER_DEG
	tip := rl.Vector2{c.x + math.cos(a) * (R - 2), c.y + math.sin(a) * (R - 2)}
	tang := rl.Vector2{-math.sin(a), math.cos(a)}
	rad := rl.Vector2{math.cos(a), math.sin(a)}
	rl.DrawTriangle(tip - tang * 9, tip + rad * 7, tip - rad * 7, col)
	rl.DrawTriangle(tip - tang * 9, tip - rad * 7, tip + rad * 7, col)
	draw_t_center(store.pending > 0 ? "Loading..." : "Reload the list", c.x, art.y + art.height * 0.72, 14, COL_MUTED)
}

// "Label      value" line of a detail panel; nothing for an empty value.
draw_kv :: proc(label, value: string, x: f32, y: ^f32, w: f32, col := COL_TEXT) {
	if value == "" do return
	draw_t(label, x, y^, 15, COL_MUTED)
	draw_t_fit(value, x + 110, y^ - 1, w - 110, 16, col, false)
	y^ += 28
}

draw_app_store_detail :: proc(r: rl.Rectangle, idx: int) {
	draw_panel(r, false, with_alpha(COL_PANEL_SOLID, 214))
	x := r.x + 28
	iw := r.width - 56
	y := r.y + 28

	if idx < 0 {
		draw_t("GET APPS", x, y, 28, COL_TEXT)
		y += 46
		for line in wrap_text("Apps from the GitHub repos in public/pluginrepos.lua. Downloaded apps go to APP/apps; apps like Steam are only looked up on this PC and linked.", 16, iw) {
			draw_t(line, x, y, 16, COL_TEXT)
			y += 24
		}
		draw_t_fit(store.message, x, y + 8, iw, 15, COL_MUTED, false)
		draw_store_repos(.App, x, y + 42, iw, r.y + r.height)
		return
	}

	p := &store.plugins[idx]
	ICON :: 76
	// hero screenshot, faded into the panel; the icon overlaps its bottom edge
	if p.has_thumb {
		hero := rl.Rectangle{r.x + 10, r.y + 10, r.width - 20, min((r.width - 20) * 0.5625, r.height * 0.36)}
		push_clip(hero)
		draw_texture_cover(p.thumb, hero)
		fade := hero.height * 0.45
		rl.DrawRectangleGradientV(i32(hero.x), i32(hero.y + hero.height - fade), i32(hero.width), i32(fade) + 1, with_alpha(COL_PANEL_SOLID, 0), with_alpha(COL_PANEL_SOLID, 235))
		pop_clip()
		y = hero.y + hero.height - ICON * 0.5
	}
	icon := rl.Rectangle{x, y, ICON, ICON}
	if p.has_icon {
		rl.DrawRectangleRounded(icon, roundness(icon, 14), 8, with_alpha(COL_SHADE, 90))
		draw_texture_contain(p.icon, {icon.x + 6, icon.y + 6, icon.width - 12, icon.height - 12})
	} else {
		draw_initials_tile(p.name, icon)
	}
	tx := x + ICON + 18
	tw := iw - ICON - 18
	draw_t_fit(p.name, tx, y + 8, tw, 28, COL_TEXT, true)
	draw_t_fit(byline(p.version, p.author), tx, y + 46, tw, 15, COL_ACCENT, false)
	y += ICON + 20

	if p.description != "" {
		for line, i in wrap_text(p.description, 16, iw) {
			if i >= 5 do break
			draw_t(line, x, y, 16, COL_TEXT)
			y += 24
		}
		y += 10
	}

	kv :: draw_kv
	linked := app_store_linked(p)
	switch {
	case p.link || linked: kv("Source", "Your installed copy (nothing is downloaded)", x, &y, iw)
	case:                  kv("Source", url_host(p.spec.download), x, &y, iw)
	}
	if !p.link && !linked do kv("Installs to", fmt.tprintf("APP/apps/%s", p.folder), x, &y, iw)
	if iv := app_store_installed_version(p); iv != "" do kv("Installed", fmt.tprintf("v%s", iv), x, &y, iw)
	else if app_store_installed(p) do kv("Installed", "Yes", x, &y, iw)
	kv("Repo", store_repo_name(p.repo), x, &y, iw, COL_MUTED)
	if p.state == .Failed && p.err != "" do kv("Error", p.err, x, &y, iw, COL_ACCENT)

	// actions, anchored to the bottom of the panel
	can_remove := p.state != .Installing && app_store_installed(p)
	rows := can_remove ? 2 : 1
	ay := max(y + 12, r.y + r.height - 24 - f32(rows) * (ACTION_ROW_H + 10) + 10)
	ar := rl.Rectangle{x, ay, iw, ACTION_ROW_H}
	label := app_store_action_label(p)
	desc := p.link ? "Looks for it on this PC and adds it to APPS" : "Downloads the app and adds it to APPS"
	if !online_enabled() do desc = "Needs Online Mode (Settings)"
	if draw_action_row(ar, label, desc, true, p.state == .Installing ? "" : label) do store_install(idx)
	if p.state == .Installing {
		t := clamp(store_progress(p), 0, 1)
		rl.DrawRectangleRounded({ar.x + 2, ar.y + ar.height - 6, (ar.width - 4) * t, 4}, 1, 6, COL_STORE_OK)
	}
	if can_remove {
		armed := store.armed == idx
		rm := linked ? fmt.tprintf("Removes the APPS card only (%s stays installed)", p.name) : fmt.tprintf("Deletes APP/apps/%s and its APPS card", p.folder)
		if draw_action_row({x, ar.y + ACTION_ROW_H + 10, iw, ACTION_ROW_H}, armed ? "Press X again to remove" : "Remove", rm, armed, "Remove", "X", armed ? COL_ACCENT : COL_TEXT) {
			app_store_remove_press(idx)
		}
	}
}
