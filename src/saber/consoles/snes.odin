package consoles

// Super Nintendo ROMs (.sfc / .smc).

// The ROM without a copier header (512 bytes some dumps carry in front): No-Intro hashes it
// without one, so a ROM's CRC32 matches the databases either way.
snes_rom_body :: proc(data: []byte) -> []byte {
	return len(data) % 1024 == 512 ? data[512:] : data
}
