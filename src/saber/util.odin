package saber

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:thread"
import "platforms"

// Shared helpers: strings, paths, ini text, file copies.

// ---------------------------------------------------------------------------
// File-name / path helpers: defined in platforms (every package shares them).

lower_byte :: platforms.lower_byte
upper_byte :: platforms.upper_byte
eq_fold :: platforms.eq_fold
ascii_lower :: platforms.ascii_lower
ascii_upper :: platforms.ascii_upper
ext_lower :: platforms.ext_lower
has_ext :: platforms.has_ext
path_join :: platforms.path_join
tjoin :: platforms.tjoin
list_dir :: platforms.list_dir

// Steps v through n values with wrap-around.
cycle :: proc(v, delta, n: int) -> int {
	return n <= 0 ? 0 : ((v + delta) % n + n) % n
}

// "650 MB", "4.3 GB"
fmt_bytes :: proc(n: i64) -> string {
	switch {
	case n >= 1024 * 1024 * 1024: return fmt.tprintf("%.1f GB", f64(n) / (1024 * 1024 * 1024))
	case n >= 1024 * 1024:        return fmt.tprintf("%d MB", n / (1024 * 1024))
	case n >= 1024:               return fmt.tprintf("%d KB", n / 1024)
	}
	return fmt.tprintf("%d B", max(n, 0))
}

// ---------------------------------------------------------------------------
// ini text: `key=value` lines; blank lines, `;` / `#` comments and [sections] are skipped,
// "quoted" values lose their quotes.

ini_next :: proc(it: ^string) -> (key, value: string, ok: bool) {
	for line in strings.split_lines_iterator(it) {
		l := strings.trim_space(line)
		if l == "" || l[0] == ';' || l[0] == '#' || l[0] == '[' do continue
		eq := strings.index_byte(l, '=')
		if eq < 0 do continue
		key, value = strings.trim_space(l[:eq]), strings.trim_space(l[eq + 1:])
		if len(value) >= 2 && value[0] == '"' && value[len(value) - 1] == '"' do value = value[1:len(value) - 1]
		return key, value, true
	}
	return
}

ini_get :: proc(text, key: string) -> (string, bool) {
	it := text
	for k, v in ini_next(&it) do if eq_fold(k, key) do return v, true
	return "", false
}

// `text` with key=value replacing its first key= line (others dropped), else appended; value ""
// removes the key (temp).
ini_set :: proc(text, key, value: string) -> string {
	sb := strings.builder_make(context.temp_allocator)
	done := false
	it := text
	for line in strings.split_lines_iterator(&it) {
		l := strings.trim_space(line)
		if eq := strings.index_byte(l, '='); eq > 0 && l[0] != ';' && l[0] != '#' && eq_fold(strings.trim_space(l[:eq]), key) {
			if !done && value != "" do fmt.sbprintf(&sb, "%s=%s\n", key, value)
			done = true
			continue
		}
		strings.write_string(&sb, line)
		strings.write_byte(&sb, '\n')
	}
	if !done && value != "" do fmt.sbprintf(&sb, "%s=%s\n", key, value)
	return strings.to_string(sb)
}

// Sectioned ini files (other programs' configs, e.g. Qt's qt-config.ini): `[section]` headers, keys
// compared ASCII-case-insensitively, values raw (trimmed, quotes kept). Section "" = the lines before
// the first header.

ini_header :: proc(l: string) -> (name: string, ok: bool) {
	if len(l) >= 2 && l[0] == '[' && l[len(l) - 1] == ']' do return l[1:len(l) - 1], true
	return "", false
}

ini_section_get :: proc(text, section, key: string) -> (string, bool) {
	cur := ""
	it := text
	for line in strings.split_lines_iterator(&it) {
		l := strings.trim_space(line)
		if name, ok := ini_header(l); ok {
			cur = name
			continue
		}
		if !eq_fold(cur, section) || l == "" || l[0] == ';' || l[0] == '#' do continue
		if eq := strings.index_byte(l, '='); eq > 0 && eq_fold(strings.trim_space(l[:eq]), key) do return strings.trim_space(l[eq + 1:]), true
	}
	return "", false
}

// `text` with key=value in [section]: replaces the first such line (later duplicates dropped), else
// adds it at the end of the section, else adds the section at the end. `remove` deletes the key.
// Keeps the file's line endings (CRLF / LF). Temp.
ini_section_set :: proc(text, section, key, value: string, remove := false) -> string {
	nl := strings.contains(text, "\r\n") ? "\r\n" : "\n"
	sb := strings.builder_make(context.temp_allocator)
	line_out :: proc(sb: ^strings.Builder, s, nl: string) {
		strings.write_string(sb, s)
		strings.write_string(sb, nl)
	}
	done := remove
	in_sec := section == ""
	seen := in_sec
	it := text
	for line in strings.split_lines_iterator(&it) {
		l := strings.trim_space(line)
		if name, ok := ini_header(l); ok {
			if in_sec && !done {
				line_out(&sb, fmt.tprintf("%s=%s", key, value), nl)
				done = true
			}
			in_sec = eq_fold(name, section)
			seen ||= in_sec
			line_out(&sb, line, nl)
			continue
		}
		if in_sec && l != "" && l[0] != ';' && l[0] != '#' {
			if eq := strings.index_byte(l, '='); eq > 0 && eq_fold(strings.trim_space(l[:eq]), key) {
				if !done do line_out(&sb, fmt.tprintf("%s=%s", key, value), nl)
				done = true
				continue
			}
		}
		line_out(&sb, line, nl)
	}
	if !done {
		if !seen do line_out(&sb, fmt.tprintf("[%s]", section), nl)
		line_out(&sb, fmt.tprintf("%s=%s", key, value), nl)
	}
	return strings.to_string(sb)
}

// Clones the value of `key` into dst (only a non-empty one with `nonempty`); true when found.
ini_str :: proc(text, key: string, dst: ^string, nonempty := false) -> bool {
	v, found := ini_get(text, key)
	if !found || (nonempty && v == "") do return false
	dst^ = strings.clone(v)
	return true
}

ini_bool :: proc(text, key: string, fallback: bool) -> bool {
	v, found := ini_get(text, key)
	return found ? v == "1" || eq_fold(v, "true") : fallback
}

// Waits for a worker thread and frees it (nil is fine).
thread_end :: proc(t: ^^thread.Thread) {
	if t^ == nil do return
	thread.join(t^)
	thread.destroy(t^)
	t^ = nil
}

// ---------------------------------------------------------------------------
// File copies on worker threads

COPY_CANCELLED :: "Cancelled"

// Copies src to dst through <dst>.part, renamed once complete (and, with `verify`, compared
// byte for byte). `cancel` / `copied` are atomics shared with the main thread. "" = done.
copy_file_part :: proc(src, dst: string, buf: []u8, cancel: ^bool, copied: ^i64, verify := false) -> string {
	in_f, oerr := os.open(src)
	if oerr != nil do return fmt.tprintf("Couldn't read %s", filepath.base(src))
	defer os.close(in_f)
	part := strings.concatenate({dst, ".part"}, context.temp_allocator)
	out_f, cerr := os.open(part, {.Write, .Create, .Trunc})
	if cerr != nil do return fmt.tprintf("Couldn't write %s", filepath.base(dst))
	err := ""
	size, _ := os.file_size(in_f)
	for done: i64 = 0; done < size; {
		if sync.atomic_load(cancel) {
			err = COPY_CANCELLED
			break
		}
		n, _ := os.read(in_f, buf[:min(i64(len(buf)), size - done)])
		if n <= 0 {
			err = fmt.tprintf("Couldn't read %s", filepath.base(src))
			break
		}
		done += i64(n)
		if _, werr := os.write(out_f, buf[:n]); werr != nil {
			err = "Couldn't write the copy (disk full?)"
			break
		}
		sync.atomic_add(copied, i64(n))
	}
	os.close(out_f)
	if err == "" && verify && !files_same(src, part) do err = fmt.tprintf("The copy of %s doesn't match", filepath.base(src))
	if err == "" && os.rename(part, dst) != nil do err = fmt.tprintf("Couldn't replace %s (is it in use?)", filepath.base(dst))
	if err != "" do os.remove(part)
	return err
}

// Copies src's tree into dst (folders made as needed); with `missing_only`, files dst already has
// are kept and unreadable ones skipped, else the first failure stops it (false).
copy_tree :: proc(src, dst: string, missing_only := false) -> bool {
	if os.make_directory_all(dst) != nil && !os.is_dir(dst) do return false
	fis, ok := list_dir(src)
	if !ok do return missing_only
	for fi in fis {
		out := tjoin({dst, fi.name})
		if fi.type == .Directory {
			if !copy_tree(fi.fullpath, out, missing_only) do return false
		} else if fi.type == .Regular {
			if missing_only && os.exists(out) do continue
			if os.copy_file(out, fi.fullpath) != nil && !missing_only do return false
		}
	}
	return true
}

// Byte-for-byte compare; with `quick`, files over QUICK_COMPARE_LIMIT only compare sizes.
QUICK_COMPARE_LIMIT :: 16 * 1024 * 1024

files_same :: proc(a, b: string, quick := false) -> bool {
	fa, ea := os.open(a)
	if ea != nil do return false
	defer os.close(fa)
	fb, eb := os.open(b)
	if eb != nil do return false
	defer os.close(fb)
	sa, _ := os.file_size(fa)
	sb, _ := os.file_size(fb)
	if sa != sb do return false
	if quick && sa > QUICK_COMPARE_LIMIT do return true
	// streamed: the PS3 firmware (PS3UPDAT.PUP) is ~200 MB
	CHUNK :: 1024 * 1024
	ba := make([]byte, CHUNK, context.temp_allocator)
	bb := make([]byte, CHUNK, context.temp_allocator)
	for off: i64 = 0; off < sa; off += CHUNK {
		na, _ := os.read_at(fa, ba, off)
		nb, _ := os.read_at(fb, bb, off)
		if na <= 0 || na != nb || string(ba[:na]) != string(bb[:nb]) do return false
	}
	return true
}
