package consoles

import "core:encoding/endian"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"

// Nintendo Switch dumps (.nsp / .nsz / .xci / .xcz / .nro), played by Eden (its libretro core, else the app).
// A dump is the game itself, an update or a DLC; only games get a card (switch_file_info), updates
// and DLC beside a game are listed in its Mods menu (library.odin switch_addons) and handed to the
// emulator.

Switch_Kind :: enum u8 {
	Game,
	Update,
	DLC,
}

SWITCH_KIND_NAME := [Switch_Kind]string {
	.Game   = "Game",
	.Update = "Update",
	.DLC    = "DLC",
}

Switch_Info :: struct {
	kind:     Switch_Kind,
	title_id: string, // 16 upper-case hex digits (temp), "" = not known
	version:  int,    // the dump's version (65536 per release: v196608 = the 3rd update), -1 = not known
}

// "[0100ABCD12340000]" in a Switch dump's file name (the usual scene naming): its title ID, the
// game's serial for plugins (temp; "" when absent).
switch_title_id :: proc(name: string) -> string {
	for i := 0; i + 18 <= len(name); i += 1 {
		if name[i] != '[' || name[i + 17] != ']' do continue
		id := name[i + 1:i + 17]
		hex := true
		for c in transmute([]u8)id do if !is_hex(c) do hex = false
		if hex do return ascii_upper(id, context.temp_allocator)
	}
	return ""
}

@(private = "file")
is_hex :: proc(c: u8) -> bool {
	return (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F')
}

@(private = "file")
is_alnum :: proc(c: u8) -> bool {
	return (c >= '0' && c <= '9') || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')
}

// What a title ID is: updates are the game's ID + 0x800, DLC the game's ID + 0x1000 + n, so a game's
// ID has its low 13 bits clear. ok = false: not a title ID.
switch_id_kind :: proc(id: string) -> (kind: Switch_Kind, ok: bool) {
	if len(id) != 16 do return
	v := strconv.parse_u64_of_base(id, 16) or_return
	switch v & 0x1FFF {
	case 0:     return .Game, true
	case 0x800: return .Update, true
	}
	return .DLC, true
}

// A Switch title ID that is not a game (an update or DLC).
switch_addon_id :: proc(id: string) -> bool {
	kind, ok := switch_id_kind(id)
	return ok && kind != .Game
}

// The game's title ID of any of its title IDs (temp; "" = not a title ID).
switch_base_id :: proc(id: string) -> string {
	if len(id) != 16 do return ""
	v, ok := strconv.parse_u64_of_base(id, 16)
	if !ok do return ""
	return fmt.tprintf("%016X", v & ~u64(0x1FFF))
}

// "[v196608]" in a dump's file name: its version, -1 when absent.
switch_version :: proc(name: string) -> int {
	for i := 0; i + 3 < len(name); i += 1 {
		if name[i] != '[' || (name[i + 1] != 'v' && name[i + 1] != 'V') do continue
		j := i + 2
		for j < len(name) && name[j] >= '0' && name[j] <= '9' do j += 1
		if j > i + 2 && j < len(name) && name[j] == ']' {
			if v, ok := strconv.parse_int(name[i + 2:j], 10); ok do return v
		}
	}
	return -1
}

// An update / DLC told by its file name alone ("Game [UPD].nsp", "Game (Update v1.3).nsp", "Game DLC
// Pack.nsp"). The first word never counts, so games like "DLC Quest" or "Patch Quest" stay games.
switch_name_kind :: proc(name: string) -> (kind: Switch_Kind, ok: bool) {
	stem := strings.trim_suffix(name, filepath.ext(name))
	words := 0
	for i := 0; i < len(stem); {
		if !is_alnum(stem[i]) {
			i += 1
			continue
		}
		j := i
		for j < len(stem) && is_alnum(stem[j]) do j += 1
		w := stem[i:j]
		if words > 0 {
			if eq_fold(w, "update") || eq_fold(w, "upd") || eq_fold(w, "patch") do return .Update, true
			if eq_fold(w, "dlc") || eq_fold(w, "addon") || eq_fold(w, "aoc") do return .DLC, true
			if eq_fold(w, "add") && j + 3 <= len(stem) && stem[j] == '-' && eq_fold(stem[j + 1:j + 3], "on") do return .DLC, true
		}
		words += 1
		i = j
	}
	return
}

// What a PFS0 container (.nsp / .nsz) holds, from its file table, with no keys: a "<x>.cnmt.xml"
// (its <Type> / <Id> / <Version>, written by most dump tools), else its tickets ("<rights id>.tik",
// the rights ID starts with the title ID). A dump holding the game with its update / DLC merged in is
// the game. ok = false: not a PFS0, or nothing that tells.
switch_nsp_info :: proc(path: string) -> (info: Switch_Info, ok: bool) {
	f, err := os.open(path)
	if err != nil do return
	defer os.close(f)
	head: [16]u8
	if n, _ := os.read_at(f, head[:], 0); n != len(head) || string(head[:4]) != "PFS0" do return
	count := int(endian.unchecked_get_u32le(head[4:8]))
	strtab := int(endian.unchecked_get_u32le(head[8:12]))
	if count <= 0 || count > 4096 || strtab <= 0 || strtab > 1 << 20 do return
	table := make([]u8, count * 24 + strtab, context.temp_allocator)
	if n, _ := os.read_at(f, table, 16); n != len(table) do return
	names := table[count * 24:]
	data := i64(16 + len(table))
	info.version = -1
	found := false
	for k in 0 ..< count {
		e := table[k * 24:]
		off := i64(endian.unchecked_get_u64le(e[0:8]))
		size := i64(endian.unchecked_get_u64le(e[8:16]))
		at := int(endian.unchecked_get_u32le(e[16:20]))
		if at >= len(names) do continue
		end := at
		for end < len(names) && names[end] != 0 do end += 1
		name := string(names[at:end])
		if strings.has_suffix(ascii_lower(name, context.temp_allocator), ".cnmt.xml") && size > 0 && size < 64 * 1024 {
			xml := make([]u8, size, context.temp_allocator)
			if n, _ := os.read_at(f, xml, data + off); n == len(xml) {
				if x, x_ok := cnmt_xml_info(string(xml)); x_ok do return x, true
			}
		}
		if len(name) == 36 && strings.has_suffix(ascii_lower(name, context.temp_allocator), ".tik") {
			id := name[:16]
			kind, id_ok := switch_id_kind(id)
			if !id_ok do continue
			if !found || kind < info.kind {
				info.kind, info.title_id = kind, ascii_upper(id, context.temp_allocator)
				found = true
			}
		}
	}
	return info, found
}

// <ContentMeta><Type>Application|Patch|AddOnContent</Type><Id>0x0100...</Id><Version>n</Version>
@(private = "file")
cnmt_xml_info :: proc(xml: string) -> (info: Switch_Info, ok: bool) {
	tag :: proc(xml, name: string) -> string {
		open := fmt.tprintf("<%s>", name)
		i := strings.index(xml, open)
		if i < 0 do return ""
		rest := xml[i + len(open):]
		j := strings.index_byte(rest, '<')
		return j < 0 ? "" : strings.trim_space(rest[:j])
	}
	type := tag(xml, "Type")
	switch type {
	case "Application": info.kind = .Game
	case "Patch":       info.kind = .Update
	case "AddOnContent": info.kind = .DLC
	case:               return
	}
	id := tag(xml, "Id")
	if strings.has_prefix(id, "0x") || strings.has_prefix(id, "0X") do id = id[2:]
	if len(id) == 16 do info.title_id = ascii_upper(id, context.temp_allocator)
	info.version = -1
	if v, v_ok := strconv.parse_int(tag(xml, "Version"), 10); v_ok do info.version = v
	return info, true
}

// What a Switch dump is (temp strings): the title ID in its name decides; else the container's own
// metadata (.nsp / .nsz); else words in its name. Cartridge images (.xci / .xcz) and homebrew (.nro)
// are games unless their name says otherwise. Reads at most a few KB of the file.
switch_file_info :: proc(path, name: string) -> Switch_Info {
	info := Switch_Info{version = switch_version(name)}
	ext := ascii_lower(filepath.ext(name), context.temp_allocator)
	if ext == ".nro" do return info
	if id := switch_title_id(name); id != "" {
		info.title_id = id
		info.kind, _ = switch_id_kind(id)
		return info
	}
	if ext == ".nsp" || ext == ".nsz" {
		if r, ok := switch_nsp_info(path); ok {
			if r.version < 0 do r.version = info.version
			return r
		}
	}
	if kind, ok := switch_name_kind(name); ok do info.kind = kind
	return info
}

// The title part of a dump's file name: up to the first "[" / "(", lower case, words joined by one
// space (temp). "Super Mario Odyssey [0100...][v0].nsp" -> "super mario odyssey".
switch_name_stem :: proc(name: string) -> string {
	stem := strings.trim_suffix(name, filepath.ext(name))
	if i := strings.index_any(stem, "[("); i >= 0 do stem = stem[:i]
	b := strings.builder_make(context.temp_allocator)
	for i := 0; i < len(stem); {
		if !is_alnum(stem[i]) {
			i += 1
			continue
		}
		j := i
		for j < len(stem) && is_alnum(stem[j]) do j += 1
		if strings.builder_len(b) > 0 do strings.write_byte(&b, ' ')
		strings.write_string(&b, ascii_lower(stem[i:j], context.temp_allocator))
		i = j
	}
	return strings.to_string(b)
}
