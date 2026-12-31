package consoles

import "core:bytes"
import "core:compress/zlib"
import "core:os"
import "core:strings"

// PS Vita dumps, played by the Vita3K core (in place), else by the Vita3K app (which installs them into
// its own ux0 first):
//   .vpk / .zip  a dump zipped as is ("app/PCSE00491/..." or the game folder's contents at the top)
//   a folder     the same files unzipped: <dir>/sce_sys/param.sfo, or <dir>/app/<TITLE_ID>/sce_sys/...
// NoNpDrm dumps carry their license as sce_sys/package/work.bin (Vita3K decrypts with it).
// Only games (param.sfo CATEGORY "gd") count: updates ("gp") and DLC ("ac") are left to the emulator.
// Vitamin dumps (sce_module/steroid.suprx) are recognised so playing one can say Vita3K refuses them.

VITA_SFO :: "sce_sys/param.sfo"
VITA_ICON :: "sce_sys/icon0.png"
VITA_VITAMIN :: "sce_module/steroid.suprx"

Vita_Info :: struct {
	title:    string, // param.sfo TITLE, one line (temp)
	title_id: string, // "PCSE00491" (temp)
	icon:     []byte, // sce_sys/icon0.png (temp; nil when missing)
	vitamin:  bool,   // a Vitamin dump: Vita3K won't install it
}

// A game's param.sfo: title on one line, title ID (temp). ok = false: not a game, or no title ID.
@(private = "file")
vita_info_from_sfo :: proc(sfo: []byte) -> (info: Vita_Info, ok: bool) {
	if sfo_string(sfo, "CATEGORY") != "gd" do return
	info.title_id = strings.clone(sfo_string(sfo, "TITLE_ID"), context.temp_allocator)
	if info.title_id == "" do return
	title, _ := strings.replace_all(sfo_string(sfo, "TITLE"), "\n", " ", context.temp_allocator)
	info.title = strings.trim_space(title)
	return info, true
}

// A folder dump: `dir` itself or dir/app/<TITLE_ID> holding sce_sys/param.sfo. content = that folder.
vita_dir_info :: proc(dir: string) -> (info: Vita_Info, content: string, ok: bool) {
	try :: proc(d: string) -> (info: Vita_Info, ok: bool) {
		sfo, err := os.read_entire_file(tjoin({d, VITA_SFO}), context.temp_allocator)
		if err != nil || len(sfo) > 256 * 1024 do return
		info = vita_info_from_sfo(sfo) or_return
		if ps4_is_program(tjoin({d, PS4_EXE})) do return {}, false // the same files, another console: an update kept beside its game
		if icon, ierr := os.read_entire_file(tjoin({d, VITA_ICON}), context.temp_allocator); ierr == nil do info.icon = icon
		info.vitamin = os.exists(tjoin({d, VITA_VITAMIN}))
		return info, true
	}
	if info, ok = try(dir); ok do return info, dir, true
	apps := tjoin({dir, "app"})
	if !os.is_dir(apps) do return
	subs, _ := list_dir(apps)
	for s in subs {
		if s.type != .Directory do continue
		if info, ok = try(s.fullpath); ok do return info, s.fullpath, true
	}
	return
}

@(private = "file")
Zip_Entry :: struct {
	name:   string,
	method: int,
	comp:   i64,
	size:   i64,
	local:  i64,
}

@(private = "file") le16 :: proc(b: []byte) -> i64 {return i64(b[0]) | i64(b[1]) << 8}
@(private = "file") le32 :: proc(b: []byte) -> i64 {return le16(b) | le16(b[2:]) << 16}
@(private = "file") le64 :: proc(b: []byte) -> i64 {return le32(b) | le32(b[4:]) << 32}

// Every entry of a zip's central directory (names point into the temp buffer). Zip64 aware: Vita
// dumps are often over 4 GB.
@(private = "file")
zip_entries :: proc(f: ^os.File) -> (entries: []Zip_Entry, ok: bool) {
	size, serr := os.file_size(f)
	if serr != nil || size < 22 do return
	tail_len := min(size, 22 + 0xFFFF + 20)
	tail := make([]byte, tail_len, context.temp_allocator)
	if n, e := os.read_at(f, tail, size - tail_len); e != nil || n != len(tail) do return
	eocd := -1
	for i := len(tail) - 22; i >= 0; i -= 1 {
		if le32(tail[i:]) == 0x06054b50 {
			eocd = i
			break
		}
	}
	if eocd < 0 do return
	count, cd_size, cd_off := le16(tail[eocd + 10:]), le32(tail[eocd + 12:]), le32(tail[eocd + 16:])
	if (count == 0xFFFF || cd_size == 0xFFFFFFFF || cd_off == 0xFFFFFFFF) && eocd >= 20 && le32(tail[eocd - 20:]) == 0x07064b50 {
		rec: [56]byte
		if n, e := os.read_at(f, rec[:], le64(tail[eocd - 20 + 8:])); e != nil || n != len(rec) || le32(rec[:]) != 0x06064b50 do return
		count, cd_size, cd_off = le64(rec[32:]), le64(rec[40:]), le64(rec[48:])
	}
	if cd_size <= 0 || cd_size > 64 * 1024 * 1024 || cd_off + cd_size > size do return
	cd := make([]byte, cd_size, context.temp_allocator)
	if n, e := os.read_at(f, cd, cd_off); e != nil || i64(n) != cd_size do return
	out := make([dynamic]Zip_Entry, 0, min(count, 100_000), context.temp_allocator)
	for at := 0; at + 46 <= len(cd) && le32(cd[at:]) == 0x02014b50; {
		e := Zip_Entry{method = int(le16(cd[at + 10:])), comp = le32(cd[at + 20:]), size = le32(cd[at + 24:]), local = le32(cd[at + 42:])}
		nlen, xlen, clen := int(le16(cd[at + 28:])), int(le16(cd[at + 30:])), int(le16(cd[at + 32:]))
		if at + 46 + nlen + xlen > len(cd) do break
		e.name = string(cd[at + 46:][:nlen])
		// zip64 extra field: the 64-bit values, in this order, for the ones set to 0xFFFFFFFF
		extra := cd[at + 46 + nlen:][:xlen]
		for x := 0; x + 4 <= len(extra); {
			id, n := le16(extra[x:]), int(le16(extra[x + 2:]))
			if x + 4 + n > len(extra) do break
			if id == 1 {
				v := extra[x + 4:][:n]
				k := 0
				if e.size == 0xFFFFFFFF && k + 8 <= len(v) {e.size = le64(v[k:]); k += 8}
				if e.comp == 0xFFFFFFFF && k + 8 <= len(v) {e.comp = le64(v[k:]); k += 8}
				if e.local == 0xFFFFFFFF && k + 8 <= len(v) {e.local = le64(v[k:]); k += 8}
			}
			x += 4 + n
		}
		append(&out, e)
		at += 46 + nlen + xlen + clen
	}
	return out[:], true
}

// One (small) entry's bytes (temp). Stored or deflate.
@(private = "file")
zip_read :: proc(f: ^os.File, e: Zip_Entry, max_size: i64) -> (data: []byte, ok: bool) {
	if e.size > max_size || e.comp > max_size do return
	hdr: [30]byte
	if n, err := os.read_at(f, hdr[:], e.local); err != nil || n != len(hdr) || le32(hdr[:]) != 0x04034b50 do return
	raw := make([]byte, e.comp, context.temp_allocator)
	if n, err := os.read_at(f, raw, e.local + 30 + le16(hdr[26:]) + le16(hdr[28:])); err != nil || i64(n) != e.comp do return
	switch e.method {
	case 0:
		return raw, true
	case 8:
		buf: bytes.Buffer
		bytes.buffer_init_allocator(&buf, 0, int(e.size), context.temp_allocator)
		if zlib.inflate_from_byte_array_raw(raw, &buf, expected_output_size = int(e.size)) != nil do return
		out := bytes.buffer_to_bytes(&buf)
		return out, i64(len(out)) == e.size
	}
	return
}

// A zipped dump (.vpk / .zip): the game whose sce_sys/param.sfo sits nearest the top. ok = false:
// not a Vita game (any other zip).
vita_zip_info :: proc(path: string) -> (info: Vita_Info, ok: bool) {
	f, err := os.open(path)
	if err != nil do return
	defer os.close(f)
	entries := zip_entries(f) or_return
	// candidates: the folders holding sce_sys/param.sfo, shallowest first
	sfos := make([dynamic]Zip_Entry, context.temp_allocator)
	for e in entries {
		name := e.name
		if !strings.has_suffix(name, VITA_SFO) do continue
		prefix := name[:len(name) - len(VITA_SFO)]
		if prefix != "" && !strings.has_suffix(prefix, "/") do continue
		append(&sfos, e)
	}
	for len(sfos) > 0 {
		best := 0
		for s, i in sfos do if len(s.name) < len(sfos[best].name) do best = i
		e := sfos[best]
		unordered_remove(&sfos, best)
		prefix := e.name[:len(e.name) - len(VITA_SFO)]
		sfo := zip_read(f, e, 256 * 1024) or_continue
		info = vita_info_from_sfo(sfo) or_continue
		for x in entries {
			if !strings.has_prefix(x.name, prefix) do continue
			rest := x.name[len(prefix):]
			if rest == VITA_ICON do info.icon, _ = zip_read(f, x, 4 * 1024 * 1024)
			if rest == VITA_VITAMIN do info.vitamin = true
		}
		return info, true
	}
	return
}
