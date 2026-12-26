package burner

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import rl "vendor:raylib"

// Data model:
//   Game         a game a source script lists: installed on this PC (Installed tab) and / or
//                available from a store or folder (Browse tab).
//   My_Game      a game with a saved setup: APP\burner\configs\<slug>\game.ini + its art. Made the
//                first time an installed game is burned or customized, or by hand.
//   Burn_Config  one way to burn a My_Game (several per game): files, patches, art, sticker, case.

app_dir: string // folder of SaberBurner.exe
data_dir: string // <app>\burner

data_path :: proc(parts: ..string) -> string {
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, data_dir)
	for p in parts {
		strings.write_byte(&sb, '\\')
		strings.write_string(&sb, p)
	}
	return strings.to_string(sb)
}

// ======== platforms ========

// ids match Saber's RETRO_PLATFORM_DIR (saber.ini platform=); "pc" = a PC game folder, "steam" = a
// game Steam has to start (never shown as PC). The consoles start at FIRST_CONSOLE.
FIRST_CONSOLE :: 2
PLATFORM_IDS := [?]string {
	"pc", "steam", "nes", "snes", "n64", "gb", "gbc", "gba", "nds", "3ds", "gc", "wii", "switch",
	"md", "sms", "gg", "pce", "a2600", "ps1", "ps2", "psp", "ps3", "psvita", "dc", "xbox",
}
PLATFORM_NAMES := [?]string {
	"PC", "Steam", "NES", "SNES", "Nintendo 64", "Game Boy", "Game Boy Color", "Game Boy Advance", "Nintendo DS",
	"Nintendo 3DS", "GameCube", "Wii", "Switch", "Mega Drive / Genesis", "Master System", "Game Gear",
	"PC Engine", "Atari 2600", "PlayStation", "PlayStation 2", "PSP", "PlayStation 3", "PS Vita",
	"Dreamcast", "Xbox",
}

// The banner across a cover: short tag + colour (Saber's own, games_rail.odin / BIOS_STYLE).
PLATFORM_TAGS := [?]string {
	"PC", "STEAM", "NES", "SNES", "N64", "GB", "GBC", "GBA", "NDS", "3DS", "GC", "Wii", "Switch",
	"MD", "SMS", "GG", "PCE", "2600", "PS1", "PS2", "PSP", "PS3", "Vita", "DC", "Xbox",
}
PLATFORM_COLORS := [?]rl.Color {
	{72, 204, 110, 255}, {24, 44, 92, 255}, {216, 68, 62, 255}, {152, 132, 216, 255}, {52, 170, 102, 255},
	{150, 178, 72, 255}, {170, 96, 216, 255}, {104, 96, 216, 255}, {178, 188, 206, 255}, {222, 70, 70, 255},
	{122, 100, 202, 255}, {188, 208, 228, 255}, {230, 64, 64, 255}, {228, 82, 72, 255}, {72, 132, 228, 255},
	{82, 178, 228, 255}, {238, 152, 62, 255}, {208, 148, 78, 255}, {156, 168, 194, 255}, {72, 112, 224, 255},
	{136, 146, 170, 255}, {150, 150, 160, 255}, {70, 120, 230, 255}, {242, 136, 52, 255}, {110, 190, 70, 255},
}
#assert(len(PLATFORM_IDS) == len(PLATFORM_NAMES))
#assert(len(PLATFORM_IDS) == len(PLATFORM_TAGS))
#assert(len(PLATFORM_IDS) == len(PLATFORM_COLORS))

platform_index :: proc(id: string) -> int {
	for p, i in PLATFORM_IDS do if strings.equal_fold(p, id) do return i
	return 0
}

platform_name :: proc(id: string) -> string {
	if id == "" do return ""
	for p, i in PLATFORM_IDS do if strings.equal_fold(p, id) do return PLATFORM_NAMES[i]
	return strings.to_upper(id, context.temp_allocator)
}

// ======== catalog games ========

Game :: struct {
	source:      string, // source id (script file name)
	id:          string, // unique within the source
	label:       string, // the full name it goes by in ROM databases ("Title (USA) (Disc 1)")
	title:       string,
	platform:    string, // PLATFORM_IDS, "" = unknown
	cover:       string, // url or path
	logo:        string,
	icon:        string,
	path:        string, // local game folder or ROM file, when available
	exe, args:   string,
	tags:        string,
	year:        string,
	description: string,
	roms:        [dynamic]string, // several ROM/disc files
	patches:     [dynamic]string,
	drm:         Drm,    // what scan_game found in the installed folder
	note:        string, // why (drm), or what's in the way of installing / burning it
	manifest:    string, // Steam: the installed game's appmanifest_<id>.acf
	bytes:       i64,    // size on disk when installed, 0 = unknown
	pad:         Pad,    // controller support, as the store says
	kind:        string, // Ports & Mods: "port", "hack" or "mod"
	author:      string,
	version:     string,
	homepage:    string,
	needs:       string, // "+Name;-Name;?Name": games it takes: on this PC, missing, can't tell
	update:      bool,   // a newer version than the installed one
	download:    i64,    // bytes to download, 0 = unknown
	search_hit:  bool, // came from a search, not the library list
	detailed:    bool, // details() already merged in (saved in the games cache)
}

// Its text fields, under the names scripts and the games cache know them by (source is set by who
// reads them). Freeing, copying, saving and the Lua API all go through this list.
Game_String :: struct {
	key: cstring,
	at:  uintptr,
}
GAME_STRINGS := [?]Game_String {
	{"id", offset_of(Game, id)}, {"title", offset_of(Game, title)}, {"label", offset_of(Game, label)},
	{"platform", offset_of(Game, platform)}, {"cover", offset_of(Game, cover)}, {"logo", offset_of(Game, logo)},
	{"icon", offset_of(Game, icon)}, {"path", offset_of(Game, path)}, {"exe", offset_of(Game, exe)},
	{"args", offset_of(Game, args)}, {"tags", offset_of(Game, tags)}, {"year", offset_of(Game, year)},
	{"description", offset_of(Game, description)}, {"note", offset_of(Game, note)}, {"manifest", offset_of(Game, manifest)},
	{"kind", offset_of(Game, kind)}, {"author", offset_of(Game, author)}, {"version", offset_of(Game, version)},
	{"homepage", offset_of(Game, homepage)}, {"needs", offset_of(Game, needs)},
}

game_str :: proc(g: ^Game, f: Game_String) -> ^string {
	return (^string)(uintptr(g) + f.at)
}

game_free :: proc(g: ^Game) {
	delete(g.source)
	for f in GAME_STRINGS do delete(game_str(g, f)^)
	for r in g.roms do delete(r)
	delete(g.roms)
	for p in g.patches do delete(p)
	delete(g.patches)
	free(g)
}

game_clone :: proc(g: ^Game) -> ^Game {
	n := new(Game)
	n^ = g^
	n.source = strings.clone(g.source)
	for f in GAME_STRINGS do game_str(n, f)^ = strings.clone(game_str(g, f)^)
	n.roms = make([dynamic]string)
	for r in g.roms do append(&n.roms, strings.clone(r))
	n.patches = make([dynamic]string)
	for p in g.patches do append(&n.patches, strings.clone(p))
	return n
}

// On this PC, ready to be burned?
game_installed :: proc(g: ^Game) -> bool {
	return g.path != "" || len(g.roms) > 0
}

// The saved setup of this game, if it has one.
game_is_mine :: proc(g: ^Game) -> ^My_Game {
	for m in my_games {
		if m.source == g.source && m.source_id == g.id && g.id != "" do return m
	}
	return nil
}

// ======== burn configs ========

Sticker_Kind :: enum {
	SSD,   // 2.5" SSD: box / cover art
	Flash, // flash drive: game logo
}

Case_Kind :: enum {
	SSD,
	Flash,
}

Source_Kind :: enum {
	Folder, // a PC game folder (or any folder copied as-is)
	Roms,   // ROM / disc image files for an emulator
	Steam,  // a game Steam starts: a Saber card, plus (on a drive) the game in a Steam library folder
}

Burn_Config :: struct {
	name:          Field,
	install_name:  Field, // folder / title on the drive ("" = game title)
	tags:          Field,
	kind:          Source_Kind,
	folder:        Field,
	exe:           Field,
	args:          Field,
	platform:      int, // PLATFORM_IDS index (ROMs)
	roms:          [dynamic]string,
	patches:       [dynamic]string,
	cover:         Field,
	logo:          Field,
	icon:          Field,
	sticker:       Sticker_Kind,
	sticker_fill:  bool, // crop the art to fill the label (else fit inside)
	sticker_dark:  bool, // black background (else white)
	sticker_title: bool, // print the title when there's no logo
	case_kind:     Case_Kind,
}

My_Game :: struct {
	slug:        string, // folder name under configs\
	dir:         string,
	title:       Field,
	platform:    string,
	source:      string,
	source_id:   string,
	year:        string,
	description: string,
	drm:         Drm,    // from the source game (scan_game)
	note:        string,
	manifest:    string, // Steam: appmanifest_<id>.acf
	pad:         Pad,
	configs:     [dynamic]^Burn_Config,
	sel:         int,
	dirty:       bool,
	adding:      bool, // the source is still fetching its details / art
	art_asked:   bool, // this session: the game has a cover now, the setup was asked to take it
}

my_games: [dynamic]^My_Game
configs_gen: int // bumped when a setup is saved, added or deleted

my_title :: proc(m: ^My_Game) -> string {
	t := field_str(&m.title)
	return t == "" ? "Untitled game" : t
}

// Paths in a config are stored relative to the game folder when they're inside it.
cfg_path :: proc(m: ^My_Game, f: ^Field) -> string {
	return abs_path(field_str(f), m.dir)
}

cfg_rel :: proc(m: ^My_Game, p: string) -> string {
	if len(p) > len(m.dir) + 1 && strings.equal_fold(p[:len(m.dir)], m.dir) && (p[len(m.dir)] == '\\' || p[len(m.dir)] == '/') {
		return p[len(m.dir) + 1:]
	}
	return p
}

config_new :: proc(name: string) -> ^Burn_Config {
	c := new(Burn_Config)
	field_set(&c.name, name)
	c.sticker_fill = true
	c.sticker_title = true
	c.roms = make([dynamic]string)
	c.patches = make([dynamic]string)
	return c
}

config_free :: proc(c: ^Burn_Config) {
	for r in c.roms do delete(r)
	delete(c.roms)
	for p in c.patches do delete(p)
	delete(c.patches)
	free(c)
}

config_clone :: proc(c: ^Burn_Config) -> ^Burn_Config {
	n := new(Burn_Config)
	n^ = c^
	n.roms = make([dynamic]string)
	for r in c.roms do append(&n.roms, strings.clone(r))
	n.patches = make([dynamic]string)
	for p in c.patches do append(&n.patches, strings.clone(p))
	return n
}

my_game_free :: proc(m: ^My_Game) {
	delete(m.slug); delete(m.dir); delete(m.platform); delete(m.source); delete(m.source_id)
	delete(m.year); delete(m.description); delete(m.note); delete(m.manifest)
	for c in m.configs do config_free(c)
	delete(m.configs)
	free(m)
}

my_config :: proc(m: ^My_Game) -> ^Burn_Config {
	if len(m.configs) == 0 do append(&m.configs, config_new("Default"))
	m.sel = clamp(m.sel, 0, len(m.configs) - 1)
	return m.configs[m.sel]
}

// A folder name under configs\ that isn't taken.
unique_slug :: proc(title: string) -> string {
	base := sanitize_name(title)
	if base == "" do base = "Game"
	s := base
	for i := 2; os.exists(data_path("configs", s)); i += 1 do s = fmt.tprintf("%s (%d)", base, i)
	return s
}

my_game_new :: proc(title: string) -> ^My_Game {
	m := new(My_Game)
	m.slug = strings.clone(unique_slug(title))
	m.dir = strings.clone(data_path("configs", m.slug))
	make_dirs(m.dir)
	field_set(&m.title, title)
	append(&m.configs, config_new("Default"))
	append(&my_games, m)
	return m
}

load_my_games :: proc() {
	for m in my_games do my_game_free(m)
	clear(&my_games)
	for e in list_dir(data_path("configs")) {
		if !e.is_dir do continue
		dir := data_path("configs", e.name)
		secs, ok := ini_load(fmt.tprintf("%s\\game.ini", dir))
		if !ok do continue
		m := new(My_Game)
		m.slug = strings.clone(e.name)
		m.dir = strings.clone(dir)
		for &s in secs {
			switch s.name {
			case "game":
				field_set(&m.title, ini_get(&s, "title", e.name))
				m.platform = strings.clone(ini_get(&s, "platform"))
				m.source = strings.clone(ini_get(&s, "source"))
				m.source_id = strings.clone(ini_get(&s, "source_id"))
				m.year = strings.clone(ini_get(&s, "year"))
				m.description = strings.clone(ini_get(&s, "description"))
				m.drm = drm_from_key(ini_get(&s, "drm"))
				m.note = strings.clone(ini_get(&s, "note"))
				m.manifest = strings.clone(ini_get(&s, "manifest"))
				m.pad = pad_from_key(ini_get(&s, "controller"))
			case "config":
				append(&m.configs, config_from_ini(&s))
			}
		}
		if len(m.configs) == 0 do append(&m.configs, config_new("Default"))
		append(&my_games, m)
	}
	sort_my_games()
}

sort_my_games :: proc() {
	slice.sort_by(my_games[:], proc(a, b: ^My_Game) -> bool {
		return strings.to_lower(my_title(a), context.temp_allocator) < strings.to_lower(my_title(b), context.temp_allocator)
	})
}

config_from_ini :: proc(s: ^Ini_Section) -> ^Burn_Config {
	c := config_new(ini_get(s, "name", "Default"))
	field_set(&c.install_name, ini_get(s, "install_name"))
	field_set(&c.tags, ini_get(s, "tags"))
	c.kind = kind_from_key(ini_get(s, "kind"))
	field_set(&c.folder, ini_get(s, "folder"))
	field_set(&c.exe, ini_get(s, "exe"))
	field_set(&c.args, ini_get(s, "args"))
	c.platform = platform_index(ini_get(s, "platform"))
	field_set(&c.cover, ini_get(s, "cover"))
	field_set(&c.logo, ini_get(s, "logo"))
	field_set(&c.icon, ini_get(s, "icon"))
	c.sticker = ini_get(s, "sticker") == "flash" ? .Flash : .SSD
	c.sticker_fill = ini_get(s, "sticker_fit", "fill") == "fill"
	c.sticker_dark = ini_get(s, "sticker_bg") == "black"
	c.sticker_title = ini_get(s, "sticker_title", "1") == "1"
	c.case_kind = ini_get(s, "case") == "flash" ? .Flash : .SSD
	for p in s.pairs {
		if p.key == "rom" && p.value != "" do append(&c.roms, strings.clone(p.value))
		if p.key == "patch" && p.value != "" do append(&c.patches, strings.clone(p.value))
	}
	return c
}

KIND_KEYS := [Source_Kind]string{.Folder = "folder", .Roms = "roms", .Steam = "steam"}

kind_from_key :: proc(s: string) -> Source_Kind {
	for k, v in KIND_KEYS do if k == s do return v
	return .Folder
}

save_my_game :: proc(m: ^My_Game) {
	make_dirs(m.dir)
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, "[game]\n")
	ini_kv(&sb, "title", field_str(&m.title))
	ini_kv(&sb, "platform", m.platform)
	ini_kv(&sb, "source", m.source)
	ini_kv(&sb, "source_id", m.source_id)
	ini_kv(&sb, "year", m.year)
	ini_kv(&sb, "description", m.description)
	ini_kv(&sb, "drm", DRM_KEYS[m.drm])
	ini_kv(&sb, "note", m.note)
	ini_kv(&sb, "manifest", m.manifest)
	if m.pad != .Unknown do ini_kv(&sb, "controller", PAD_KEYS[m.pad])
	for c in m.configs {
		strings.write_string(&sb, "\n[config]\n")
		ini_kv(&sb, "name", field_str(&c.name))
		ini_kv(&sb, "install_name", field_str(&c.install_name))
		ini_kv(&sb, "tags", field_str(&c.tags))
		ini_kv(&sb, "kind", KIND_KEYS[c.kind])
		ini_kv(&sb, "folder", field_str(&c.folder))
		ini_kv(&sb, "exe", field_str(&c.exe))
		ini_kv(&sb, "args", field_str(&c.args))
		ini_kv(&sb, "platform", PLATFORM_IDS[c.platform])
		for r in c.roms do ini_kv(&sb, "rom", r)
		for p in c.patches do ini_kv(&sb, "patch", p)
		ini_kv(&sb, "cover", field_str(&c.cover))
		ini_kv(&sb, "logo", field_str(&c.logo))
		ini_kv(&sb, "icon", field_str(&c.icon))
		ini_kv(&sb, "sticker", c.sticker == .Flash ? "flash" : "ssd")
		ini_kv(&sb, "sticker_fit", c.sticker_fill ? "fill" : "fit")
		ini_kv(&sb, "sticker_bg", c.sticker_dark ? "black" : "white")
		ini_kv(&sb, "sticker_title", c.sticker_title ? "1" : "0")
		ini_kv(&sb, "case", c.case_kind == .Flash ? "flash" : "ssd")
	}
	write_file(fmt.tprintf("%s\\game.ini", m.dir), transmute([]u8)strings.to_string(sb))
	m.dirty = false
	configs_gen += 1
}

delete_my_game :: proc(m: ^My_Game) {
	delete_tree(m.dir)
	configs_gen += 1
	for g, i in my_games {
		if g == m {
			ordered_remove(&my_games, i)
			break
		}
	}
	my_game_free(m)
}

// Fields edited this frame mark their game dirty; saved once nothing is focused.
config_fields_changed :: proc(m: ^My_Game) -> bool {
	changed := m.title.changed
	m.title.changed = false
	for c in m.configs {
		for f in ([]^Field{&c.name, &c.install_name, &c.tags, &c.folder, &c.exe, &c.args, &c.cover, &c.logo, &c.icon}) {
			if f.changed do changed = true
			f.changed = false
		}
	}
	return changed
}

// The game may have moved, updated or been reinstalled since its setup was saved: take over where
// it is now. The user's own edits (another folder that still exists, art, tags) stay.
refresh_from_game :: proc(m: ^My_Game, g: ^Game) {
	set :: proc(m: ^My_Game, dst: ^string, v: string) {
		if v == "" || dst^ == v do return
		delete(dst^)
		dst^ = strings.clone(v)
		m.dirty = true
	}
	// saved before discs had their number in the title: two of them would burn over each other
	if t := game_title(g); t != g.title && my_title(m) == g.title {
		field_set(&m.title, t)
		m.dirty = true
	}
	set(m, &m.manifest, g.manifest)
	set(m, &m.note, g.note)
	if g.pad != .Unknown && g.pad != m.pad do m.pad, m.dirty = g.pad, true
	if g.drm != .Unknown && g.drm != m.drm {
		// the verdict changed with an update: follow it, unless the user had chosen otherwise
		if drm_is_pc(g.drm) != drm_is_pc(m.drm) {
			was: Source_Kind = drm_is_pc(m.drm) ? .Folder : .Steam
			for c in m.configs do if c.kind == was do c.kind = drm_is_pc(g.drm) ? .Folder : .Steam
			set(m, &m.platform, g.platform)
		}
		m.drm = g.drm
		m.dirty = true
	}
	if g.path == "" do return
	for c in m.configs {
		if c.kind == .Roms || field_str(&c.folder) == g.path || os.is_dir(cfg_path(m, &c.folder)) do continue
		field_set(&c.folder, g.path)
		field_set(&c.exe, g.exe)
		m.dirty = true
	}
}

// Fills a new My_Game from a catalog game; art files were downloaded into dir by the add task.
my_game_from_game :: proc(g: ^Game, cover, logo, icon: string) -> ^My_Game {
	m := my_game_new(game_title(g))
	m.platform = strings.clone(g.platform)
	m.source = strings.clone(g.source)
	m.source_id = strings.clone(g.id)
	m.year = strings.clone(g.year)
	m.description = strings.clone(g.description)
	m.drm, m.note, m.manifest, m.pad = g.drm, strings.clone(g.note), strings.clone(g.manifest), g.pad
	c := m.configs[0]
	field_set(&c.tags, g.tags)
	c.platform = platform_index(g.platform)
	if len(g.roms) > 0 {
		c.kind = .Roms
		for r in g.roms do append(&c.roms, strings.clone(r))
	} else if g.platform == "steam" {
		c.kind = .Steam
		field_set(&c.folder, g.path)
	} else if g.path != "" {
		if os.is_dir(g.path) || g.platform == "pc" || g.platform == "" {
			c.kind = .Folder
			field_set(&c.folder, g.path)
		} else {
			c.kind = .Roms
			append(&c.roms, strings.clone(g.path))
		}
	} else if g.platform != "" && g.platform != "pc" {
		c.kind = .Roms
	}
	field_set(&c.exe, g.exe)
	field_set(&c.args, g.args)
	for p in g.patches do append(&c.patches, strings.clone(p))
	field_set(&c.cover, cfg_rel(m, cover))
	field_set(&c.logo, cfg_rel(m, logo))
	field_set(&c.icon, cfg_rel(m, icon))
	c.sticker = cover == "" && logo != "" ? .Flash : .SSD
	save_my_game(m)
	sort_my_games()
	return m
}

// Copies an art file picked by the user into the game folder (so configs stay self-contained).
import_art :: proc(m: ^My_Game, src, base: string) -> string {
	if src == "" do return ""
	if strings.has_prefix(strings.to_lower(src, context.temp_allocator), strings.to_lower(m.dir, context.temp_allocator)) do return cfg_rel(m, src)
	name := fmt.tprintf("%s_%s", base, sanitize_name(filepath.base(src)))
	dst := fmt.tprintf("%s\\%s", m.dir, name)
	if !copy_file(src, dst) do return src
	return name
}
