package burner

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"

// Which disc of a game a ROM is, read from its file name: "(Disc 2)", "(Disk 2 of 3)", "(CD2)",
// "_Disc1_". Several discs of one game are either one entry (a folder, an .m3u, loose files a source
// grouped) or an entry each (RetroArch playlists).

// 0 = the name doesn't say.
name_disc :: proc(name: string) -> int {
	low := strings.to_lower(name, context.temp_allocator)
	letter :: proc(b: u8) -> bool {return b >= 'a' && b <= 'z' || b >= '0' && b <= '9'}
	for word in ([]string{"disc", "disk", "cd"}) {
		for from := 0; from < len(low); {
			at := strings.index(low[from:], word)
			if at < 0 do break
			at += from
			from = at + len(word)
			if at > 0 && letter(low[at - 1]) do continue
			// "cd" is only sure in brackets: "(CD2)"
			if word == "cd" && (at == 0 || low[at - 1] != '(' && low[at - 1] != '[') do continue
			i := from
			if i < len(low) && (low[i] == ' ' || low[i] == '_' || low[i] == '-') do i += 1
			n, digits := 0, 0
			for i < len(low) && low[i] >= '0' && low[i] <= '9' {
				n = n * 10 + int(low[i] - '0')
				i += 1
				digits += 1
			}
			if digits == 0 || digits > 2 || i < len(low) && letter(low[i]) do continue
			return n
		}
	}
	return 0
}

// One disc of several (disc), or a game with all its discs (count > 1).
Discs :: struct {
	disc, count: int,
}

roms_discs :: proc(roms: []string) -> (d: Discs) {
	seen: u128
	for r in roms {
		if ext_lower(r) == ".m3u" {
			data, err := os.read_entire_file(r, context.temp_allocator)
			if err != nil do continue
			n := 0
			for line in strings.split_lines(string(data), context.temp_allocator) {
				l := strings.trim_space(line)
				if l != "" && l[0] != '#' do n += 1
			}
			if n > 1 do return {0, n}
			continue
		}
		if n := name_disc(filepath.base(r)); n > 0 && seen & (1 << u32(n)) == 0 {
			seen |= 1 << u32(n)
			d.count += 1
			d.disc = n
		}
	}
	if d.count > 1 do d.disc = 0
	else do d.count = 0
	return
}

game_discs :: proc(g: ^Game) -> Discs {
	if len(g.roms) > 0 do return roms_discs(g.roms[:])
	return g.platform != "" && platform_index(g.platform) >= FIRST_CONSOLE && g.path != "" ? roms_discs({g.path}) : {}
}

// "Baten Kaitos (Disc 2)" for a disc on its own, else just the title.
game_title :: proc(g: ^Game) -> string {
	d := game_discs(g)
	if d.disc == 0 || name_disc(g.title) != 0 do return g.title
	return fmt.tprintf("%s (Disc %d)", g.title, d.disc)
}

// The title without the "(Disc 2)" game_title adds: where a label already says it.
without_disc :: proc(title: string) -> string {
	if name_disc(title) == 0 || !strings.has_suffix(title, ")") do return title
	i := strings.last_index(title, " (Disc ")
	return i > 0 ? title[:i] : title
}

entry_discs :: proc(e: Entry) -> Discs {
	if e.disc != nil do return {name_disc(e.disc.title), 0}
	if e.game != nil do return game_discs(e.game)
	c := my_config(e.my)
	if c.kind != .Roms do return {}
	paths := make([dynamic]string, context.temp_allocator)
	for r in c.roms do append(&paths, abs_path(r, e.my.dir))
	return roms_discs(paths[:])
}

// "" = not a game on discs
discs_label :: proc(d: Discs) -> string {
	if d.count > 1 do return fmt.tprintf("%d discs", d.count)
	if d.disc > 0 do return fmt.tprintf("Disc %d", d.disc)
	return ""
}
