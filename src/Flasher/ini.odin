package flasher

import "core:os"
import "core:strings"

// Tiny INI reader: ordered sections of ordered key=value pairs (keys may repeat, e.g. rom=).

Ini_Pair :: struct {
	key, value: string,
}

Ini_Section :: struct {
	name:  string,
	pairs: [dynamic]Ini_Pair,
}

// Everything in the temp allocator.
ini_parse :: proc(text: string) -> []Ini_Section {
	secs: [dynamic]Ini_Section
	secs.allocator = context.temp_allocator
	append(&secs, Ini_Section{name = "", pairs = make([dynamic]Ini_Pair, context.temp_allocator)})
	for raw in strings.split_lines(strings.trim_prefix(text, "\uFEFF"), context.temp_allocator) {
		line := strings.trim_space(raw)
		if line == "" || line[0] == ';' || line[0] == '#' do continue
		if line[0] == '[' && line[len(line) - 1] == ']' {
			append(&secs, Ini_Section{name = strings.trim_space(line[1:len(line) - 1]), pairs = make([dynamic]Ini_Pair, context.temp_allocator)})
			continue
		}
		k, sep, v := strings.partition(line, "=")
		if sep == "" do continue
		append(&secs[len(secs) - 1].pairs, Ini_Pair{strings.trim_space(k), ini_unescape(strings.trim_space(v))})
	}
	return secs[:]
}

ini_load :: proc(path: string) -> ([]Ini_Section, bool) {
	data, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil do return nil, false
	return ini_parse(string(data)), true
}

ini_get :: proc(s: ^Ini_Section, key: string, def := "") -> string {
	for p in s.pairs do if p.key == key do return p.value
	return def
}

ini_find :: proc(secs: []Ini_Section, name: string) -> ^Ini_Section {
	for &s in secs do if s.name == name do return &s
	return nil
}

// Values are one line: newlines are stored as <br> (backslashes stay as-is: paths).
ini_escape :: proc(s: string) -> string {
	if strings.index_any(s, "\r\n") < 0 do return s
	r, _ := strings.replace_all(s, "\r", "", context.temp_allocator)
	r, _ = strings.replace_all(r, "\n", "<br>", context.temp_allocator)
	return r
}

ini_unescape :: proc(s: string) -> string {
	if !strings.contains(s, "<br>") do return s
	r, _ := strings.replace_all(s, "<br>", "\n", context.temp_allocator)
	return r
}

ini_kv :: proc(sb: ^strings.Builder, key, value: string) {
	strings.write_string(sb, key)
	strings.write_byte(sb, '=')
	strings.write_string(sb, ini_escape(value))
	strings.write_byte(sb, '\n')
}
