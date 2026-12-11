package consoles

import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"

// Dreamcast disc images (.cue / .gdi): a data track starting with IP.BIN ("SEGA SEGAKATANA").
// Burned discs in a drive are read by Saber's disc.odin (retro_dreamcast).

Dc_Image_Track :: struct {
	file:   string, // relative to the image's folder, or absolute
	offset: i64,    // byte offset of the track's first sector in `file`
	sector: i64,    // bytes per sector
}

// Product ID from IP.BIN ("DREAMCAST" if blank); ok = false when it isn't a Dreamcast image.
dc_image_serial :: proc(path: string) -> (serial: string, ok: bool) {
	data, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil || len(data) > 64 * 1024 do return
	tracks := has_ext(path, ".gdi") ? dc_gdi_tracks(string(data)) : dc_cue_tracks(string(data))
	dir := path[:len(path) - len(filepath.base(path))] // no allocation
	for t in tracks {
		p := filepath.is_abs(t.file) ? t.file : tjoin({dir, t.file})
		f, ferr := os.open(p)
		if ferr != nil do continue
		buf: [0x100]u8
		// raw sectors: MODE1 user data at 16, MODE2 form 1 at 24
		users := t.sector == 2048 ? []i64{0} : []i64{16, 24}
		for u in users {
			n, _ := os.read_at(f, buf[:], t.offset + u)
			if n == len(buf) && string(buf[:15]) == "SEGA SEGAKATANA" {
				os.close(f)
				s := strings.trim_space(string(buf[0x40:0x4A]))
				if s == "" do s = "DREAMCAST"
				return ascii_upper(s, context.temp_allocator), true
			}
		}
		os.close(f)
	}
	return
}

// Data tracks of a .cue (temp). Tracks sharing one FILE get their INDEX 01 offset.
dc_cue_tracks :: proc(text: string) -> []Dc_Image_Track {
	out := make([dynamic]Dc_Image_Track, context.temp_allocator)
	file := ""
	sector: i64 = 0
	it := text
	for line in strings.split_lines_iterator(&it) {
		l := strings.trim_space(line)
		up := ascii_upper(l, context.temp_allocator)
		switch {
		case strings.has_prefix(up, "FILE "):
			if names := cue_file_names(l); len(names) > 0 do file = names[0]
		case strings.has_prefix(up, "TRACK "):
			fields := strings.fields(up, context.temp_allocator)
			sector = 0
			if len(fields) >= 3 && fields[2] != "AUDIO" do sector = strings.has_suffix(fields[2], "/2048") ? 2048 : 2352
		case strings.has_prefix(up, "INDEX 01 ") && sector != 0 && file != "":
			msf := strings.split(strings.trim_space(l[9:]), ":", context.temp_allocator)
			if len(msf) != 3 do continue
			m, _ := strconv.parse_int(msf[0]); s, _ := strconv.parse_int(msf[1]); fr, _ := strconv.parse_int(msf[2])
			append(&out, Dc_Image_Track{file, i64((m * 60 + s) * 75 + fr) * sector, sector})
			sector = 0
		}
	}
	return out[:]
}

// Data tracks of a .gdi (temp): "<n> <lba> <type 4=data> <sector size> <file> <offset>".
dc_gdi_tracks :: proc(text: string) -> []Dc_Image_Track {
	out := make([dynamic]Dc_Image_Track, context.temp_allocator)
	it := text
	for line in strings.split_lines_iterator(&it) {
		t, ok := gdi_parse_line(line)
		if ok && t.data do append(&out, Dc_Image_Track{t.file, 0, t.sector})
	}
	return out[:]
}

Gdi_Line :: struct {
	file:   string,
	sector: i64,
	data:   bool,
}

gdi_parse_line :: proc(line: string) -> (t: Gdi_Line, ok: bool) {
	l := strings.trim_space(line)
	if l == "" do return
	fields := strings.fields(l, context.temp_allocator)
	if len(fields) < 5 do return
	// the file name may be quoted and contain spaces
	if a := strings.index_byte(l, '"'); a >= 0 {
		b := strings.last_index_byte(l, '"')
		if b <= a do return
		t.file = l[a + 1:b]
	} else do t.file = fields[4]
	sz, _ := strconv.parse_int(fields[3])
	t.sector = i64(sz)
	t.data = fields[2] == "4"
	return t, t.sector > 0
}
