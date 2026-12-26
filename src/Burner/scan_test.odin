package burner

import "core:os"
import "core:testing"

@(test)
test_judge_sections :: proc(t: ^testing.T) {
	// section tables of real games
	stub, packer := judge_sections({".text", ".rdata", ".data", ".pdata", ".rodata", ".msvcjmc", "_RDATA", ".rsrc", ".reloc"})
	testing.expect(t, !stub && packer == "", "a plain Unreal exe is clean")
	stub, packer = judge_sections({".text", ".rdata", ".data", ".rsrc", ".reloc", ".bind"})
	testing.expect(t, stub, "SteamStub")
	_, packer = judge_sections({".tls$", ".rdata", ".xcode", ".sbss", ".arch", ".tls", ".idata", ".xtext", ".srdata", ".text"})
	testing.expect(t, packer != "", "shuffled sections = packed")
	_, packer = judge_sections({".text", ".uedbg", ".rdata", ".lpp_pre", ".lpp_pos", ".rsrc"})
	testing.expect(t, packer == "", "Live++ leftovers aren't a packer")
	_, packer = judge_sections({".text", ".vmp0"})
	testing.expect_value(t, packer, "VMProtect")
}

@(test)
test_guess_exe :: proc(t: ^testing.T) {
	MB :: 1 << 20
	belle := []Scan_Exe{{`Launcher.exe`, 9 * MB}, {`LibertyBelle.exe`, MB / 4}, {`LibertyBelle\Binaries\Win64\LibertyBelle-Win64-Shipping.exe`, 101 * MB}}
	testing.expect_value(t, guess_exe(belle, "Liberty Belle", "LibertyBelle"), `LibertyBelle.exe`)
	unity := []Scan_Exe{{`UnityCrashHandler64.exe`, MB}, {`Toree_Saturn.exe`, MB / 2}}
	testing.expect_value(t, guess_exe(unity, "Toree Saturn", "Toree Saturn"), `Toree_Saturn.exe`)
	nw := []Scan_Exe{{`notification_helper.exe`, MB}, {`Game.exe`, 2 * MB}}
	testing.expect_value(t, guess_exe(nw, "Something Else", "Folder"), `Game.exe`)
	testing.expect_value(t, guess_exe({}, "x", "y"), "")
}

@(test)
test_skip_dirs :: proc(t: ^testing.T) {
	testing.expect(t, in_skip_dir(`redist\DirectX\DXSETUP.exe`))
	testing.expect(t, !in_skip_dir(`Redist.exe`))
	testing.expect(t, !in_skip_dir(`Game\Binaries\Game.exe`))
}

// A tiny hand-made exe: headers + one section holding both import tables.
make_pe :: proc(import_name, delay_name: string) -> []u8 {
	b := make([]u8, 1024, context.temp_allocator)
	p32 :: proc(b: []u8, o: int, v: u32) {b[o], b[o + 1], b[o + 2], b[o + 3] = u8(v), u8(v >> 8), u8(v >> 16), u8(v >> 24)}
	b[0], b[1] = 'M', 'Z'
	p32(b, 0x3C, 64)
	copy(b[64:], "PE\x00\x00")
	b[64 + 6] = 1 // sections
	b[64 + 20] = 240 // optional header size
	b[64 + 24], b[64 + 25] = 0x0B, 0x02 // PE32+
	dirs := 64 + 24 + 112
	RVA, RAW :: 0x1000, 512
	if import_name != "" {
		p32(b, dirs + 8, RVA)
		p32(b, RAW + 12, RVA + 200)
		copy(b[RAW + 200:], import_name)
	}
	if delay_name != "" {
		p32(b, dirs + 8 * 13, RVA + 64)
		p32(b, RAW + 64 + 4, RVA + 240)
		copy(b[RAW + 240:], delay_name)
	}
	sec := 64 + 24 + 240
	copy(b[sec:], ".rdata")
	p32(b, sec + 8, 512)
	p32(b, sec + 12, RVA)
	p32(b, sec + 16, 512)
	p32(b, sec + 20, RAW)
	return b
}

@(test)
test_scan_game :: proc(t: ^testing.T) {
	root :: `burner_scan_test`
	defer delete_tree(root)
	Case :: struct {
		imp, delay: string,
		dll:        bool,
		want:       Drm,
	}
	for c in ([]Case {
		{"KERNEL32.dll", "", false, .Free},
		{"steam_api64.dll", "", true, .Steam},
		{"STEAM_API.dll", "", false, .Steam}, // the DLL is missing, the exe still wants it
		{"KERNEL32.dll", "steam_api64.dll", true, .Optional},
		{"KERNEL32.dll", "", true, .Steam}, // shipped, no sign the game copes without it
	}) {
		delete_tree(root)
		make_dirs(root + `\bin`)
		testing.expect(t, os.write_entire_file(root + `\Game.exe`, make_pe(c.imp, c.delay)) == nil)
		if c.dll do testing.expect(t, os.write_entire_file(root + `\bin\steam_api64.dll`, []u8{1, 2, 3}) == nil)
		s := scan_game(root, "Game")
		testing.expectf(t, s.drm == c.want, "%v: got %v (%s)", c, s.drm, s.reason)
		testing.expect_value(t, s.exe, "Game.exe")
		testing.expect_value(t, s.bytes, i64(c.dll ? 1027 : 1024))
	}
}
