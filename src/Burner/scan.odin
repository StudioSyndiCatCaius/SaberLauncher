package burner

import "core:encoding/endian"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"

// Looks at an installed game's folder: does it need Steam (or other DRM) to run, which exe starts
// it, how big is it. Decides whether a Steam game burns like any PC game or as a STEAM game.
//
// steam_api.dll alone says little: engines bundle it (Liberty Belle ships one and runs without
// Steam). What the executables do with it is what counts:
//   Protected  SteamStub (a ".bind" section) or a protection packer around the exe
//   Steam      an exe imports steam_api directly, or steam_api is there and nothing shows the game
//              copes without it (Unity...), or the game wants another store's launcher
//   Optional   only delay-loaded (Unreal): the exe starts without it, Steam features just stay off
//   Free       no trace of Steam or other DRM
// It's evidence, not proof: a game can still ask for Steam at runtime, so the editor can override
// everything but Protected.

Drm :: enum {
	Unknown,
	Free,
	Optional,
	Steam,
	Protected,
}

DRM_KEYS := [Drm]string{.Unknown = "", .Free = "free", .Optional = "optional", .Steam = "steam", .Protected = "protected"}

drm_from_key :: proc(s: string) -> Drm {
	for k, d in DRM_KEYS do if k == s do return d
	return .Unknown
}

// Burns like a physical PC game?
drm_is_pc :: proc(d: Drm) -> bool {
	return d == .Free || d == .Optional
}

Scan_Exe :: struct {
	rel:  string,
	size: i64,
}

Game_Scan :: struct {
	drm:    Drm,
	reason: string, // shown to the user
	exe:    string, // best guess at the program to start, relative
	bytes:  i64,
	files:  int,
	exes:   [dynamic]Scan_Exe,
	// while scanning
	root:      string,
	steam_dll: string,
	launcher:  string,
}

// Files that mean the game goes through another store's launcher.
LAUNCHER_DLLS := [?][2]string {
	{"uplay_r1_loader.dll", "Ubisoft Connect"}, {"uplay_r1_loader64.dll", "Ubisoft Connect"},
	{"uplay_r2_loader.dll", "Ubisoft Connect"}, {"uplay_r2_loader64.dll", "Ubisoft Connect"},
	{"upc_r1_loader64.dll", "Ubisoft Connect"}, {"upc_r2_loader64.dll", "Ubisoft Connect"},
	{"activation.dll", "EA activation"}, {"activation64.dll", "EA activation"},
	{"xlive.dll", "Games for Windows Live"},
}

// Folders with installers and helpers, never the game.
SKIP_DIRS := [?]string {
	"_commonredist", "commonredist", "redist", "redistributables", "directx", "vcredist", "dotnet", "__installer",
	"easyanticheat", "battleye", "__support", "_saber",
}

SKIP_EXES := [?]string {
	"unins", "setup", "install", "redist", "crash", "report", "helper", "dxwebsetup", "dotnet", "vc_", "oalinst",
	"config", "settings", "benchmark", "server", "editor", "toolset", "updater", "prereq", "cefprocess", "subprocess",
}

// Temp allocator. title helps to pick the exe.
scan_game :: proc(dir, title: string) -> Game_Scan {
	s := Game_Scan {
		root = strings.trim_right(dir, "\\/"),
	}
	s.exes.allocator = context.temp_allocator
	walk_dir(s.root, proc(path: string, is_dir: bool, user: rawptr) -> bool {
		s := (^Game_Scan)(user)
		name := strings.to_lower(filepath.base(path), context.temp_allocator)
		if is_dir do return true
		size := max(file_size(path), 0)
		s.bytes += size
		s.files += 1
		rel := path[len(s.root) + 1:]
		if strings.has_prefix(name, "steam_api") && strings.has_suffix(name, ".dll") {
			if s.steam_dll == "" do s.steam_dll = strings.clone(rel, context.temp_allocator)
		}
		for l in LAUNCHER_DLLS do if name == l[0] do s.launcher = l[1]
		if strings.has_suffix(name, ".exe") && !in_skip_dir(rel) {
			append(&s.exes, Scan_Exe{strings.clone(rel, context.temp_allocator), size})
		}
		return false
	}, &s)
	judge(&s)
	s.exe = guess_exe(s.exes[:], title, filepath.base(s.root))
	return s
}

in_skip_dir :: proc(rel: string) -> bool {
	low := strings.to_lower(rel, context.temp_allocator)
	parts := strings.split_multi(low, {"\\", "/"}, context.temp_allocator)
	for p in parts[:max(len(parts) - 1, 0)] {
		for d in SKIP_DIRS do if p == d do return true
	}
	return false
}

judge :: proc(s: ^Game_Scan) {
	imported, delayed := "", ""
	for e in s.exes {
		pe, ok := pe_read(fmt.tprintf("%s\\%s", s.root, e.rel))
		if !ok do continue
		name := filepath.base(e.rel)
		if pe.steam_stub {
			s.drm, s.reason = .Protected, fmt.tprintf("%s is wrapped in Steam's own DRM (SteamStub).", name)
			return
		}
		if pe.packer != "" {
			s.drm, s.reason = .Protected, fmt.tprintf("%s is copy-protected (%s).", name, pe.packer)
			return
		}
		if pe.steam_import do imported = name
		if pe.steam_delay do delayed = name
	}
	switch {
	case s.launcher != "":
		s.drm, s.reason = .Steam, fmt.tprintf("The game also needs %s.", s.launcher)
	case imported != "":
		s.drm, s.reason = .Steam, fmt.tprintf("%s needs steam_api to start.", imported)
	case s.steam_dll != "" && delayed == "":
		s.drm, s.reason = .Steam, "The game ships steam_api, and nothing shows it runs without Steam."
	case delayed != "":
		s.drm, s.reason = .Optional, fmt.tprintf("%s only loads Steam when it's there: no Steam DRM found.", delayed)
	case len(s.exes) == 0:
		s.drm, s.reason = .Unknown, "No program found in the game folder."
	case:
		s.drm, s.reason = .Free, "No Steam or other DRM found."
	}
}

// ======== exe guess ========

// Letters and digits only, lower case: "Liberty Belle" == "LibertyBelle".
squash :: proc(s: string) -> string {
	sb := strings.builder_make(context.temp_allocator)
	for r in strings.to_lower(s, context.temp_allocator) {
		switch r {
		case 'a' ..= 'z', '0' ..= '9': strings.write_rune(&sb, r)
		case: if r > 127 do strings.write_rune(&sb, r)
		}
	}
	return strings.to_string(sb)
}

// The program that most likely starts the game: named like it, near the top, not a helper.
guess_exe :: proc(exes: []Scan_Exe, title, folder: string) -> string {
	best, best_score := "", min(int)
	biggest: i64 = 1
	for e in exes do biggest = max(biggest, e.size)
	t, d := squash(title), squash(folder)
	for e in exes {
		stem := squash(filepath.stem(filepath.base(e.rel)))
		low := strings.to_lower(filepath.base(e.rel), context.temp_allocator)
		score := int(40 * e.size / biggest)
		for name in ([2]string{t, d}) {
			if name == "" || stem == "" do continue
			if stem == name {
				score += 100
				break
			} else if strings.contains(stem, name) || (len(stem) >= 3 && strings.contains(name, stem)) {
				score += 50
				break
			}
		}
		score -= 15 * (strings.count(e.rel, "\\") + strings.count(e.rel, "/"))
		if strings.contains(low, "launcher") do score -= 25
		for bad in SKIP_EXES do if strings.contains(low, bad) {
			score -= 120
			break
		}
		if score > best_score do best, best_score = e.rel, score
	}
	return best
}

// ======== PE headers ========

Pe_Info :: struct {
	steam_stub:   bool,
	packer:       string,
	steam_import: bool,
	steam_delay:  bool,
}

Pe_Section :: struct {
	name:            string,
	va, vsize:       u32,
	raw, raw_size:   u32,
}

// Section names a compiler doesn't write but protection packers do. One can be a coincidence, so
// the Denuvo-like ones only count in numbers.
PACKER_SECTIONS := [?][2]string {
	{".vmp0", "VMProtect"}, {".vmp1", "VMProtect"}, {".themida", "Themida"}, {".winlice", "WinLicense"},
	{".securom", "SecuROM"}, {".cms_t", "SecuROM"}, {"stxt774", "SafeDisc"}, {"stxt371", "SafeDisc"}, {".enigma1", "Enigma"},
}
SHUFFLED_SECTIONS := [?]string {
	".xcode", ".arch", ".xtext", ".srdata", ".udata", ".xpdata", ".sdata", ".data2", ".ecode", ".sxdata", ".xtls",
	".text1", ".link", ".shared", ".code", ".sbss",
}

judge_sections :: proc(names: []string) -> (stub: bool, packer: string) {
	odd := 0
	for n in names {
		if n == ".bind" do stub = true
		for p in PACKER_SECTIONS do if n == p[0] do packer = p[1]
		for p in SHUFFLED_SECTIONS do if n == p do odd += 1
	}
	if packer == "" && odd >= 4 do packer = "protection packer"
	return
}

// Reads only the headers and import tables (exes can be hundreds of MB).
pe_read :: proc(path: string) -> (info: Pe_Info, ok: bool) {
	f, err := os.open(path)
	if err != nil do return
	defer os.close(f)
	at :: proc(f: ^os.File, off: i64, buf: []u8) -> []u8 {
		n, _ := os.read_at(f, buf, off)
		return buf[:max(n, 0)]
	}
	u16_ :: proc(b: []u8, o: int) -> u16 {
		v, _ := endian.get_u16(o >= 0 && o < len(b) ? b[o:] : nil, .Little)
		return v
	}
	u32_ :: proc(b: []u8, o: int) -> u32 {
		v, _ := endian.get_u32(o >= 0 && o < len(b) ? b[o:] : nil, .Little)
		return v
	}
	dos: [64]u8
	if h := at(f, 0, dos[:]); len(h) < 64 || h[0] != 'M' || h[1] != 'Z' do return
	head: [4096]u8
	h := at(f, i64(u32_(dos[:], 0x3C)), head[:])
	if len(h) < 264 || string(h[:4]) != "PE\x00\x00" do return
	count := int(u16_(h, 6))
	opt := int(u16_(h, 20))
	is64 := u16_(h, 24) == 0x20B
	dirs := 24 + (is64 ? 112 : 96)

	secs := make([dynamic]Pe_Section, context.temp_allocator)
	names := make([dynamic]string, context.temp_allocator)
	for i in 0 ..< count {
		o := 24 + opt + 40 * i
		if o + 40 > len(h) do break
		name := strings.clone(strings.trim_right(string(h[o:o + 8]), "\x00"), context.temp_allocator)
		append(&names, name)
		append(&secs, Pe_Section{name, u32_(h, o + 12), u32_(h, o + 8), u32_(h, o + 20), u32_(h, o + 16)})
	}
	info.steam_stub, info.packer = judge_sections(names[:])

	offset :: proc(secs: []Pe_Section, rva: u32) -> i64 {
		for s in secs do if rva >= s.va && rva - s.va < max(s.vsize, s.raw_size) do return i64(rva - s.va) + i64(s.raw)
		return -1
	}
	// import directory (20-byte entries, name at 12), delay imports (32-byte, name at 4)
	Table :: struct {
		dir, entry, name: int,
	}
	for t, ti in ([2]Table{{1, 20, 12}, {13, 32, 4}}) {
		base := offset(secs[:], u32_(h, dirs + 8 * t.dir))
		if u32_(h, dirs + 8 * t.dir) == 0 || base < 0 do continue
		for i in 0 ..< 512 {
			eb: [32]u8
			e := at(f, base + i64(i * t.entry), eb[:t.entry])
			if len(e) < t.entry do break
			rva := u32_(e, t.name)
			if rva == 0 do break
			no := offset(secs[:], rva)
			if no < 0 do continue
			nb: [16]u8
			n := at(f, no, nb[:])
			if len(n) >= 9 && strings.equal_fold(string(n[:9]), "steam_api") {
				if ti == 0 do info.steam_import = true
				else do info.steam_delay = true
			}
		}
	}
	return info, true
}
