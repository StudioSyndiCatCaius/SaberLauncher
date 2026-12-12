package flasher

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"

// Data model:
//   Game         a catalog entry from a source script (Games tab).
//   My_Game      a game marked as mine (My Configs tab): APP\flasher\my\<slug>\game.ini + its art.
//   Flash_Config one way to flash a My_Game (several per game): source files, patches, art, sticker, case.

app_dir: string // folder of SaberFlasher.exe
data_dir: string // <app>\flasher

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

// ids match Saber's RETRO_PLATFORM_DIR (saber.ini platform=); "pc" = a PC game folder.
PLATFORM_IDS := [?]string {
	"pc", "nes", "snes", "n64", "gb", "gbc", "gba", "nds", "3ds", "gc", "wii", "switch",
	"md", "sms", "gg", "pce", "a2600", "ps1", "ps2", "psp", "ps3", "psvita", "dc", "xbox",
}
PLATFORM_NAMES := [?]string {
	"PC", "NES", "SNES", "Nintendo 64", "Game Boy", "Game Boy Color", "Game Boy Advance", "Nintendo DS",
	"Nintendo 3DS", "GameCube", "Wii", "Switch", "Mega Drive / Genesis", "Master System", "Game Gear",
	"PC Engine", "Atari 2600", "PlayStation", "PlayStation 2", "PSP", "PlayStation 3", "PS Vita",
	"Dreamcast", "Xbox",
}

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
	search_hit:  bool, // came from a search, not the library list
	detailed:    bool, // details() already merged in (saved in the games cache)
}

game_free :: proc(g: ^Game) {
	delete(g.source); delete(g.id); delete(g.title); delete(g.platform); delete(g.cover)
	delete(g.logo); delete(g.icon); delete(g.path); delete(g.exe); delete(g.args)
	delete(g.tags); delete(g.year); delete(g.description)
	for r in g.roms do delete(r)
	delete(g.roms)
	for p in g.patches do delete(p)
	delete(g.patches)
	free(g)
}

game_clone :: proc(g: ^Game) -> ^Game {
	n := new(Game)
	n^ = g^
	n.source, n.id, n.title, n.platform = strings.clone(g.source), strings.clone(g.id), strings.clone(g.title), strings.clone(g.platform)
	n.cover, n.logo, n.icon, n.path = strings.clone(g.cover), strings.clone(g.logo), strings.clone(g.icon), strings.clone(g.path)
	n.exe, n.args, n.tags, n.year = strings.clone(g.exe), strings.clone(g.args), strings.clone(g.tags), strings.clone(g.year)
	n.description = strings.clone(g.description)
	n.roms = make([dynamic]string)
	for r in g.roms do append(&n.roms, strings.clone(r))
	n.patches = make([dynamic]string)
	for p in g.patches do append(&n.patches, strings.clone(p))
	return n
}

// Is this game already in My Configs?
game_is_mine :: proc(g: ^Game) -> ^My_Game {
	for m in my_games {
		if m.source == g.source && m.source_id == g.id && g.id != "" do return m
	}
	return nil
}

// ======== my configs ========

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
}

Flash_Config :: struct {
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
	slug:        string, // folder name under my\
	dir:         string,
	title:       Field,
	platform:    string,
	source:      string,
	source_id:   string,
	year:        string,
	description: string,
	configs:     [dynamic]^Flash_Config,
	sel:         int,
	dirty:       bool,
	adding:      bool, // the source is still fetching its details / art
}

my_games: [dynamic]^My_Game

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

config_new :: proc(name: string) -> ^Flash_Config {
	c := new(Flash_Config)
	field_set(&c.name, name)
	c.sticker_fill = true
	c.sticker_title = true
	c.roms = make([dynamic]string)
	c.patches = make([dynamic]string)
	return c
}

config_free :: proc(c: ^Flash_Config) {
	for r in c.roms do delete(r)
	delete(c.roms)
	for p in c.patches do delete(p)
	delete(c.patches)
	free(c)
}

config_clone :: proc(c: ^Flash_Config) -> ^Flash_Config {
	n := new(Flash_Config)
	n^ = c^
	n.roms = make([dynamic]string)
	for r in c.roms do append(&n.roms, strings.clone(r))
	n.patches = make([dynamic]string)
	for p in c.patches do append(&n.patches, strings.clone(p))
	return n
}

my_game_free :: proc(m: ^My_Game) {
	delete(m.slug); delete(m.dir); delete(m.platform); delete(m.source); delete(m.source_id)
	delete(m.year); delete(m.description)
	for c in m.configs do config_free(c)
	delete(m.configs)
	free(m)
}

my_config :: proc(m: ^My_Game) -> ^Flash_Config {
	if len(m.configs) == 0 do append(&m.configs, config_new("Default"))
	m.sel = clamp(m.sel, 0, len(m.configs) - 1)
	return m.configs[m.sel]
}

// A folder name under my\ that isn't taken.
unique_slug :: proc(title: string) -> string {
	base := sanitize_name(title)
	if base == "" do base = "Game"
	s := base
	for i := 2; os.exists(data_path("my", s)); i += 1 do s = fmt.tprintf("%s (%d)", base, i)
	return s
}

my_game_new :: proc(title: string) -> ^My_Game {
	m := new(My_Game)
	m.slug = strings.clone(unique_slug(title))
	m.dir = strings.clone(data_path("my", m.slug))
	make_dirs(m.dir)
	field_set(&m.title, title)
	append(&m.configs, config_new("Default"))
	append(&my_games, m)
	return m
}

load_my_games :: proc() {
	for m in my_games do my_game_free(m)
	clear(&my_games)
	for e in list_dir(data_path("my")) {
		if !e.is_dir do continue
		dir := data_path("my", e.name)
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

config_from_ini :: proc(s: ^Ini_Section) -> ^Flash_Config {
	c := config_new(ini_get(s, "name", "Default"))
	field_set(&c.install_name, ini_get(s, "install_name"))
	field_set(&c.tags, ini_get(s, "tags"))
	c.kind = ini_get(s, "kind") == "roms" ? .Roms : .Folder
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
	for c in m.configs {
		strings.write_string(&sb, "\n[config]\n")
		ini_kv(&sb, "name", field_str(&c.name))
		ini_kv(&sb, "install_name", field_str(&c.install_name))
		ini_kv(&sb, "tags", field_str(&c.tags))
		ini_kv(&sb, "kind", c.kind == .Roms ? "roms" : "folder")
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
}

delete_my_game :: proc(m: ^My_Game) {
	delete_tree(m.dir)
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

// ROM-looking files go to Roms, else the folder of the file.
guess_kind :: proc(path: string) -> Source_Kind {
	if os.is_dir(path) do return .Folder
	switch ext_lower(path) {
	case ".exe", ".bat", ".lnk":
		return .Folder
	}
	return .Roms
}

// Fills a new My_Game from a catalog game; art files were downloaded into dir by the add task.
my_game_from_game :: proc(g: ^Game, cover, logo, icon: string) -> ^My_Game {
	m := my_game_new(g.title)
	m.platform = strings.clone(g.platform)
	m.source = strings.clone(g.source)
	m.source_id = strings.clone(g.id)
	m.year = strings.clone(g.year)
	m.description = strings.clone(g.description)
	c := m.configs[0]
	field_set(&c.tags, g.tags)
	c.platform = platform_index(g.platform)
	if len(g.roms) > 0 {
		c.kind = .Roms
		for r in g.roms do append(&c.roms, strings.clone(r))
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
