package consoles

import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"

// GameCube / Wii (Dolphin): telling their images apart, and Wii mods: Riivolution patches, applied by
// Dolphin's libretro core when the game boots (Saber's side, mod folders and the descriptor file it
// writes, is in mods.odin mods_wii).

// GameCube / Wii images, played by Dolphin. .iso is shared with PS2 / PSP and .ciso with
// PSP's CSO, so every one is only taken when the disc header's magic says GameCube or Wii.
is_dolphin_ext :: proc(ext: string) -> bool {
	switch ext {
	case ".iso", ".gcm", ".ciso", ".rvz", ".wia", ".wbfs", ".gcz": return true
	}
	return false
}

GC_MAGIC  :: 0xC2339F3D // big-endian u32 at 0x1C of the disc header

WII_MAGIC :: 0x5D1C9EA3 // big-endian u32 at 0x18

// Platform and 6-character game ID (e.g. "GALE01", "" when unknown) of a GameCube / Wii image.
dolphin_image_id :: proc(path, ext: string) -> (platform: Platform, id: string, ok: bool) {
	f, err := os.open(path)
	if err != nil do return
	defer os.close(f)
	be32 :: proc(b: []byte) -> u32 { return u32(b[0]) << 24 | u32(b[1]) << 16 | u32(b[2]) << 8 | u32(b[3]) }

	head: [0x60]byte
	if n, _ := os.read_at(f, head[:], 0); n < 0x20 do return
	hdr_off: i64 // where the plain disc header lives in the file
	switch ext {
	case ".iso", ".gcm": hdr_off = 0
	case ".ciso": // "CISO" + block size + block map, data from 0x8000
		if string(head[:4]) != "CISO" do return
		hdr_off = 0x8000
	case ".rvz", ".wia": // header 1 (0x48) + header 2, whose disc header copy starts 0x10 in
		if string(head[:3]) != "RVZ" && string(head[:3]) != "WIA" do return
		hdr_off = 0x58
	case ".wbfs": // "WBFS"; the first disc's header copy sits one HD sector in
		if string(head[:4]) != "WBFS" do return
		hdr_off = i64(1) << head[8]
	case ".gcz": // compressed: only the magic word, no readable header -> name it by file name
		if be32(head[:4]) != 0x01C00BB1 do return // 0xB10BC001, little-endian
		// GCZ is GameCube or Wii; Wii games are usually far bigger than a GC disc (1.4 GB)
		fi, _ := os.stat(path, context.temp_allocator)
		return fi.size > 1_500_000_000 ? .WII : .GC, "", true
	}
	disc: [0x20]byte
	if n, _ := os.read_at(f, disc[:], hdr_off); n != len(disc) do return
	switch {
	case be32(disc[0x1C:]) == GC_MAGIC:  platform = .GC
	case be32(disc[0x18:]) == WII_MAGIC: platform = .WII
	case: return
	}
	for c in disc[:6] do if !(c >= 'A' && c <= 'Z' || c >= '0' && c <= '9') do return platform, "", true
	return platform, strings.clone(string(disc[:6]), context.temp_allocator), true
}

Riiv_Option :: struct {
	section, name, id: string,
	choices:           int,
	default_choice:    int,
}

// One "name=value" attribute after another from a tag's attribute text.
xml_next_attr :: proc(s: ^string) -> (key, value: string, ok: bool) {
	t := strings.trim_left_space(s^)
	eq := strings.index_byte(t, '=')
	if eq < 0 do return
	key = strings.trim_space(t[:eq])
	t = strings.trim_left_space(t[eq + 1:])
	if len(t) == 0 do return
	q := t[0]
	if q == '"' || q == '\'' {
		end := strings.index_byte(t[1:], q)
		if end < 0 do return
		value, s^ = t[1:end + 1], t[end + 2:]
	} else {
		end := strings.index_any(t, " \t\r\n/")
		if end < 0 do end = len(t)
		value, s^ = t[:end], t[end:]
	}
	// a key with spaces in it means a stray word before it: keep the last word
	if sp := strings.last_index_any(key, " \t\r\n"); sp >= 0 do key = key[sp + 1:]
	return key, value, true
}

// &amp; &lt; &gt; &quot; &apos; decoded (temp), so names match what Dolphin's XML parser reads.
xml_unescape :: proc(s: string) -> string {
	if strings.index_byte(s, '&') < 0 do return s
	out, _ := strings.replace_all(s, "&lt;", "<", context.temp_allocator)
	out, _ = strings.replace_all(out, "&gt;", ">", context.temp_allocator)
	out, _ = strings.replace_all(out, "&quot;", "\"", context.temp_allocator)
	out, _ = strings.replace_all(out, "&apos;", "'", context.temp_allocator)
	out, _ = strings.replace_all(out, "&amp;", "&", context.temp_allocator)
	return out
}

// The options of a Riivolution XML (temp): <section name> > <option name id default> > <choice>.
// A plain tag scan, enough for these few tags (comments skipped).
riiv_options :: proc(text: string) -> []Riiv_Option {
	out := make([dynamic]Riiv_Option, context.temp_allocator)
	section := ""
	cur := -1
	s := text
	for {
		lt := strings.index_byte(s, '<')
		if lt < 0 do break
		s = s[lt:]
		if strings.has_prefix(s, "<!--") {
			end := strings.index(s, "-->")
			if end < 0 do break
			s = s[end + 3:]
			continue
		}
		gt := strings.index_byte(s, '>')
		if gt < 0 do break
		tag := strings.trim_space(s[1:gt])
		s = s[gt + 1:]
		if strings.has_prefix(tag, "/") {
			name := strings.trim_space(tag[1:])
			if eq_fold(name, "option") do cur = -1
			if eq_fold(name, "section") do section = ""
			continue
		}
		self_close := strings.has_suffix(tag, "/")
		if self_close do tag = tag[:len(tag) - 1]
		sp := strings.index_any(tag, " \t\r\n")
		name, attrs := tag, ""
		if sp >= 0 do name, attrs = tag[:sp], tag[sp:]
		switch {
		case eq_fold(name, "section"):
			section = ""
			for k, v in xml_next_attr(&attrs) do if eq_fold(k, "name") do section = xml_unescape(v)
			if self_close do section = ""
		case eq_fold(name, "option"):
			o := Riiv_Option{section = section}
			for k, v in xml_next_attr(&attrs) {
				switch {
				case eq_fold(k, "name"):    o.name = xml_unescape(v)
				case eq_fold(k, "id"):      o.id = xml_unescape(v)
				case eq_fold(k, "default"): o.default_choice, _ = strconv.parse_int(v)
				}
			}
			append(&out, o)
			cur = self_close ? -1 : len(out) - 1
		case eq_fold(name, "choice"):
			if cur >= 0 do out[cur].choices += 1
		}
	}
	return out[:]
}

// The Riivolution XMLs of a mod folder (temp): riivolution/*.xml, else *.xml in the folder itself.
wii_mod_xmls :: proc(dir: string) -> []string {
	out := make([dynamic]string, context.temp_allocator)
	for sub in ([]string{"riivolution", "Riivolution", ""}) {
		in_dir := sub == "" ? dir : tjoin({dir, sub})
		entries, ok := list_dir(in_dir)
		if !ok do continue
		for e in entries do if e.type != .Directory && has_ext(e.name, ".xml") do append(&out, e.fullpath)
		if len(out) > 0 do break
	}
	return out[:]
}

Dolphin_Mod_Option :: struct {
	section_name: string `json:"section-name"`,
	option_id:    string `json:"option-id"`,
	option_name:  string `json:"option-name"`,
	choice:       int    `json:"choice"`,
}

Dolphin_Mod_Patch :: struct {
	xml:     string `json:"xml"`,
	root:    string `json:"root"`,
	options: []Dolphin_Mod_Option `json:"options"`,
}

Dolphin_Mod_Riivolution :: struct {
	patches: []Dolphin_Mod_Patch `json:"patches"`,
}

Dolphin_Mod_Descriptor :: struct {
	type:         string `json:"type"`,
	version:      int    `json:"version"`,
	base_file:    string `json:"base-file"`,
	display_name: string `json:"display-name"`,
	riivolution:  Dolphin_Mod_Riivolution `json:"riivolution"`,
}

// Absolute path with "/" (Dolphin takes either; "/" needs no escaping in JSON and reads clearly).
wii_abs :: proc(p: string) -> string {
	full, _ := filepath.abs(p, context.temp_allocator)
	full, _ = strings.replace_all(full, "\\", "/", context.temp_allocator)
	return full
}

// "Riivolution patch: <options>" / "Texture pack" for a Dolphin mod's Mods menu text when it has
// no description.
wii_mod_summary :: proc(dir: string, b: ^strings.Builder) {
	xmls := wii_mod_xmls(dir)
	if len(xmls) == 0 {
		if os.is_dir(tjoin({dir, "textures"})) do strings.write_string(b, "Texture pack: Dolphin loads its pictures in place of the game's own.")
		return
	}
	strings.write_string(b, "Riivolution patch")
	n := 0
	for x in xmls {
		data, err := os.read_entire_file(x, context.temp_allocator)
		if err != nil do continue
		for o in riiv_options(string(data)) {
			if o.choices == 0 || o.name == "" do continue
			strings.write_string(b, n == 0 ? ": " : ", ")
			strings.write_string(b, o.name)
			n += 1
		}
	}
	strings.write_string(b, ". Dolphin applies it when the game starts; your game image isn't changed.")
}

// Absolute path with "\" (temp), the way dir_link_target reports a junction's target.
wii_abs_native :: proc(p: string) -> string {
	full, _ := filepath.abs(p, context.temp_allocator)
	full, _ = strings.replace_all(full, "/", "\\", context.temp_allocator)
	return full
}
