package consoles

import "core:os"
import "core:strings"

// PlayStation 4 dumps, played by the shadPS4 core:
//   a folder  a decrypted game: <dir>/eboot.bin with <dir>/sce_sys/param.sfo. Its update and mods lie
//             beside it, in <dir>-UPDATE (or -patch) and <dir>-mods (PS4_OVERLAYS)
//   .pkg      a fake-signed package. An update and DLC are packages of the same title ID beside it
// Only games (param.sfo CATEGORY "gd...") get a card; updates ("gp") and DLC ("ac") go with their game.

PS4_EXE :: "eboot.bin"
PS4_OVERLAYS := [?]string{"-UPDATE", "-patch", "-mods"}

Ps4_Info :: struct {
	title:    string, // param.sfo TITLE, one line (temp)
	title_id: string, // "CUSA07023" (temp)
	category: string, // "gd" a game, "gp" an update, "ac" DLC (temp)
	icon:     []byte, // icon0.png (temp; nil when missing)
}

ps4_is_game :: proc(info: Ps4_Info) -> bool {
	return strings.has_prefix(info.category, "gd")
}

@(private = "file")
ps4_info_from_sfo :: proc(sfo: []byte) -> (info: Ps4_Info, ok: bool) {
	info.title_id = strings.clone(sfo_string(sfo, "TITLE_ID"), context.temp_allocator)
	info.category = strings.clone(sfo_string(sfo, "CATEGORY"), context.temp_allocator)
	if info.title_id == "" || info.category == "" do return
	title, _ := strings.replace_all(sfo_string(sfo, "TITLE"), "\n", " ", context.temp_allocator)
	info.title = strings.trim_space(title)
	return info, true
}

// A decrypted PS4 program or module: fake-signed, or a plain ELF for x86-64. (PS3 and Vita ones start "SCE\0".)
ps4_is_program :: proc(path: string) -> bool {
	f, err := os.open(path)
	if err != nil do return false
	defer os.close(f)
	head: [20]byte
	if n, _ := os.read_at(f, head[:], 0); n != len(head) do return false
	return string(head[:4]) == "\x4f\x15\x3d\x1d" || (string(head[:4]) == "\x7fELF" && head[4] == 2 && head[18] == 0x3E)
}

// A game kept as a folder. ok = false: not a PS4 game (a Vita folder has a param.sfo too, but another
// kind of program), or only an update or mods.
ps4_dir_info :: proc(dir: string) -> (info: Ps4_Info, ok: bool) {
	name := strings.trim_right(dir, "\\/")
	for s in PS4_OVERLAYS do if len(name) > len(s) && eq_fold(name[len(name) - len(s):], s) do return
	if !ps4_is_program(tjoin({dir, PS4_EXE})) do return
	sfo, serr := os.read_entire_file(tjoin({dir, "sce_sys", "param.sfo"}), context.temp_allocator)
	if serr != nil do return
	info = ps4_info_from_sfo(sfo) or_return
	if !ps4_is_game(info) do return
	if icon, ierr := os.read_entire_file(tjoin({dir, "sce_sys", "icon0.png"}), context.temp_allocator); ierr == nil do info.icon = icon
	return info, true
}

// What a .pkg says about itself: its param.sfo and icon0.png lie unencrypted in it, in any package.
// ok = false: not a PS4 package (PS3 and Vita ones start otherwise).
ps4_pkg_info :: proc(path: string) -> (info: Ps4_Info, ok: bool) {
	be32 :: proc(b: []byte) -> i64 {return i64(b[0]) << 24 | i64(b[1]) << 16 | i64(b[2]) << 8 | i64(b[3])}
	ENTRY :: 32
	SFO, ICON :: 0x1000, 0x1200
	f, err := os.open(path)
	if err != nil do return
	defer os.close(f)
	head: [0x20]byte
	if n, _ := os.read_at(f, head[:], 0); n != len(head) || string(head[:4]) != "\x7fCNT" do return
	count, table := be32(head[0x10:]), be32(head[0x18:])
	if count <= 0 || count > 4096 do return
	entries := make([]byte, count * ENTRY, context.temp_allocator)
	if n, _ := os.read_at(f, entries, table); n != len(entries) do return
	read :: proc(f: ^os.File, entries: []byte, id, max_size: i64) -> []byte {
		for at := 0; at < len(entries); at += ENTRY {
			e := entries[at:][:ENTRY]
			if be32(e) != id do continue
			size := be32(e[20:])
			if size <= 0 || size > max_size do return nil
			data := make([]byte, size, context.temp_allocator)
			if n, _ := os.read_at(f, data, be32(e[16:])); n != len(data) do return nil
			return data
		}
		return nil
	}
	info = ps4_info_from_sfo(read(f, entries, SFO, 256 * 1024)) or_return
	info.icon = read(f, entries, ICON, 8 * 1024 * 1024)
	return info, true
}
