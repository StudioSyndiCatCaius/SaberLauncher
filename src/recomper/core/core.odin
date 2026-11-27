// Shared types for Saber Recomper game modules.
// A module turns a ROM into an Odin source tree; the app (src/) builds it into a native exe and
// lays out a Saber library entry around it.
package core

Gen_File :: struct {
	name: string, // relative to the generated source folder
	data: string,
}

Gen_Result :: struct {
	files:   [dynamic]Gen_File,
	extra:   [dynamic]Gen_File, // copied next to the exe (configs, readme)
	summary: string,            // one line for the log ("312 instructions in 41 blocks")
}

Module :: struct {
	id:       string, // "chip8"
	name:     string, // "CHIP-8"
	platform: string, // Saber platform tag
	exts:     []string,
	selftest: bool, // the built exe supports --selftest <frames> <result file>
	// ROM sanity check; returns "" when the ROM looks fine, else why it doesn't
	check:    proc(rom: []u8) -> string,
	generate: proc(rom: []u8, title: string) -> (Gen_Result, string),
}
