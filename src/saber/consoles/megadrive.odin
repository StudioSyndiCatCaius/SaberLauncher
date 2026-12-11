package consoles

import "core:os"
import "core:strings"

// Sega Mega Drive / Genesis ROMs.

// Mega Drive ROMs carry "SEGA" at 0x100 (some pad it with a space); Markdown files never do.
md_has_sega_header :: proc(path: string) -> bool {
	f, err := os.open(path)
	if err != nil do return false
	defer os.close(f)
	buf: [16]byte
	n, _ := os.read_at(f, buf[:], 0x100)
	return n == len(buf) && strings.contains(string(buf[:]), "SEGA")
}
