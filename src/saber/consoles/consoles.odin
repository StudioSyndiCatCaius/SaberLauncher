package consoles

import "core:os"
import "core:slice"
import "core:strings"
import "../platforms"

// Console-specific formats: telling one console's games apart, reading their IDs / titles out of
// disc images, ROM headers and file names, and the files emulators want for them. One file per
// console (ps1.odin, ps3.odin, xbox.odin...); this file holds the platform list and the disc-image
// formats several consoles share (ISO9660, PARAM.SFO, .cue / .gdi).
//
// Like platforms, this package never imports Saber's own package: it works on paths, bytes and
// plain values, and Saber turns its results into games.

Platform :: enum {
	None,
	PS1,
	PS2,
	PSP,
	DC, // burned self-boot CD-Rs (disc.odin), .cue / .gdi images (dreamcast.odin)
	// cartridge systems: one ROM file on a drive (library.odin roms)
	GB,
	GBC,
	GBA,
	NES,
	SNES,
	N64,
	MD,
	SMS,
	GG,
	NDS,
	PCE,
	A2600,
	GC,  // GameCube / Wii: image files only (.iso/.gcm/.ciso/.rvz/.wbfs...), no drive reading
	WII,
	PS3, // decrypted disc images (.iso), played by RPCS3
	N3DS, // decrypted ROMs (.3ds/.cci/.cxi/.cia), n3ds.odin
	SWITCH, // .nsp/.nsz/.xci/.xcz/.nro (switch.odin): the Eden core, else the Eden app
	XBOX,   // original Xbox images (.iso/.xiso, xbox_image): the xemu core, else the xemu app
	X360,   // Xbox 360 disc images, packages and extracted folders (xbox360.odin): the Xenia core, else the Xenia app
	VITA,   // PS Vita dumps (.vpk/.zip or a folder, vita.odin): the Vita3K core, else the Vita3K app
	PS4,    // PS4 games (a folder or a fake-signed .pkg, ps4.odin): the shadPS4 core
}

// Shared helpers (platforms.odin), under the names Saber uses for them.
ISO_SECTOR :: platforms.ISO_SECTOR
eq_fold :: platforms.eq_fold
ascii_lower :: platforms.ascii_lower
ascii_upper :: platforms.ascii_upper
has_ext :: platforms.has_ext
tjoin :: platforms.tjoin
list_dir :: platforms.list_dir

// Reads whole 2048-byte user sectors starting at lba (an image file, a .bin's data track, a drive).
Iso_Read :: #type proc(ctx: rawptr, lba: u32, buf: []byte) -> bool

// Iso_Read for a plain 2048-byte-sector image: ctx = ^os.File.
iso_read_file :: proc(ctx: rawptr, lba: u32, buf: []byte) -> bool {
	n, e := os.read_at((^os.File)(ctx), buf, i64(lba) * ISO_SECTOR)
	return e == nil && n == len(buf)
}

// Reads `path` out of the ISO9660 file system of a 2048-byte-sector image file.
iso_file_find :: proc(image: ^os.File, path: string, max_size: int, allocator := context.allocator) -> (data: []byte, ok: bool) {
	return iso_find_file(iso_read_file, image, path, max_size, allocator)
}

// A file of an ISO9660 filesystem by its path ("SYSTEM.CNF", "PS3_GAME/PARAM.SFO");
// `read` fetches whole 2048-byte user sectors starting at lba.
iso_find_file :: proc(read: proc(ctx: rawptr, lba: u32, buf: []byte) -> bool, h: rawptr, path: string, max_size: int, allocator := context.allocator) -> (data: []byte, ok: bool) {
	le32 :: proc(b: []byte) -> u32 {return u32(b[0]) | u32(b[1]) << 8 | u32(b[2]) << 16 | u32(b[3]) << 24}

	pvd: [ISO_SECTOR]byte
	if !read(h, 16, pvd[:]) || string(pvd[1:6]) != "CD001" do return
	root := pvd[156:]
	dir_lba, dir_len := le32(root[2:]), le32(root[10:])
	rest := path
	for part in strings.split_iterator(&rest, "/") {
		last := len(rest) == 0
		if dir_len == 0 || dir_len > 1024 * 1024 do return
		dir := make([]byte, (int(dir_len) + ISO_SECTOR - 1) / ISO_SECTOR * ISO_SECTOR, context.temp_allocator)
		if !read(h, dir_lba, dir) do return
		found := false
		for i := 0; i < int(dir_len); {
			n := int(dir[i])
			if n == 0 { // records never cross a sector boundary
				i = (i / ISO_SECTOR + 1) * ISO_SECTOR
				continue
			}
			if i + 33 > len(dir) do break
			id := string(dir[i + 33:][:min(int(dir[i + 32]), len(dir) - i - 33)])
			if semi := strings.index_byte(id, ';'); semi >= 0 do id = id[:semi]
			is_dir := dir[i + 25] & 2 != 0
			if eq_fold(id, part) && is_dir != last {
				dir_lba, dir_len = le32(dir[i + 2:]), le32(dir[i + 10:])
				found = true
				break
			}
			i += n
		}
		if !found do return
	}
	size := int(dir_len)
	if size > max_size do return
	buf := make([]byte, (size + ISO_SECTOR - 1) / ISO_SECTOR * ISO_SECTOR, context.temp_allocator)
	if size > 0 && !read(h, dir_lba, buf) do return
	return slice.clone(buf[:size], allocator), true
}

// A string entry of a PSP PARAM.SFO.
sfo_string :: proc(d: []byte, key: string) -> string {
	le :: proc(b: []byte, n: int) -> int {
		v := 0
		for i in 0 ..< n do v |= int(b[i]) << uint(8 * i)
		return v
	}
	if len(d) < 20 || string(d[:4]) != "\x00PSF" do return ""
	keys, data, n := le(d[8:], 4), le(d[12:], 4), le(d[16:], 4)
	for i in 0 ..< n {
		e := 20 + i * 16
		if e + 16 > len(d) do break
		ko, ln, off := keys + le(d[e:], 2), le(d[e + 4:], 4), data + le(d[e + 12:], 4)
		if ko >= len(d) || off + ln > len(d) do break
		end := strings.index_byte(string(d[ko:]), 0)
		if end < 0 || string(d[ko:][:end]) != key do continue
		return strings.trim_right(string(d[off:][:ln]), "\x00")
	}
	return ""
}

// "cdrom:\SLUS_008.92;1" -> "SLUS-00892"
serial_from_boot :: proc(v: string) -> string {
	s := v
	if i := strings.last_index_any(s, "\\:"); i >= 0 do s = s[i + 1:]
	if i := strings.index_byte(s, ';'); i >= 0 do s = s[:i]
	s, _ = strings.replace_all(strings.trim_space(s), "_", "-", context.temp_allocator)
	s, _ = strings.replace_all(s, ".", "", context.temp_allocator)
	return ascii_upper(s, context.temp_allocator)
}

// Every file a .cue / .gdi image lists, relative to its folder (temp).
disc_image_files :: proc(path: string) -> []string {
	text, e := os.read_entire_file(path, context.temp_allocator)
	if e != nil do return nil
	if has_ext(path, ".cue") do return cue_file_names(string(text))
	if !has_ext(path, ".gdi") do return nil
	out := make([dynamic]string, context.temp_allocator)
	it := string(text)
	for line in strings.split_lines_iterator(&it) do if t, ok := gdi_parse_line(line); ok do append(&out, t.file)
	return out[:]
}

// The FILE entries of a .cue, in order (temp): `FILE "Game (Track 1).bin" BINARY`.
cue_file_names :: proc(cue_text: string) -> []string {
	names := make([dynamic]string, context.temp_allocator)
	it := cue_text
	for line in strings.split_lines_iterator(&it) {
		l := strings.trim_space(line)
		if !strings.has_prefix(ascii_upper(l, context.temp_allocator), "FILE ") do continue
		if a := strings.index_byte(l, '"'); a >= 0 {
			if b := strings.last_index_byte(l, '"'); b > a do append(&names, l[a + 1:b])
		} else {
			fields := strings.fields(l, context.temp_allocator)
			if len(fields) >= 2 do append(&names, fields[1])
		}
	}
	return names[:]
}

// The console a ROM file extension belongs to (cartridges, Switch dumps); ext is lowercase, with the dot.
rom_platform :: proc(ext: string) -> (Platform, bool) {
	switch ext {
	case ".gb":                  return .GB, true
	case ".gbc":                 return .GBC, true
	case ".gba":                 return .GBA, true
	case ".nes":                 return .NES, true
	case ".sfc", ".smc":         return .SNES, true
	case ".n64", ".z64", ".v64": return .N64, true
	case ".md", ".gen", ".smd":  return .MD, true
	case ".sms":                 return .SMS, true
	case ".gg":                  return .GG, true
	case ".nds":                 return .NDS, true
	case ".pce":                 return .PCE, true
	case ".a26":                 return .A2600, true
	case ".nsp", ".nsz", ".xci", ".xcz", ".nro": return .SWITCH, true
	case ".zar":                 return .X360, true
	}
	return .None, false
}
