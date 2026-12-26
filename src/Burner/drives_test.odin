package burner

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

@(private = "file")
put :: proc(path, text: string) {
	write_file(path, transmute([]u8)text)
}

@(test)
test_read_drive_games :: proc(t: ^testing.T) {
	tmp, _ := os.temp_directory(context.temp_allocator)
	root := fmt.tprintf("%s\\saberburner_test_drive", strings.trim_right(tmp, "\\/"))
	defer delete_tree(root)
	for d in ([]string{`Portal 2\_Saber`, `Toree\_Saber`, `Broken\_Saber`, `Old\_Saber`, `Photos`, `Roms`, `SteamLibrary\steamapps\common\Portal 2`}) do make_dirs(fmt.tprintf("%s\\%s", root, d))
	at :: proc(root, rel: string) -> string {return fmt.tprintf("%s\\%s", root, rel)}
	put(at(root, `Portal 2\_Saber\saber.ini`), "title=\"Portal 2\"\nplatform=steam\nsteam_appid=620\ncontroller=partial\nsource=steam\nsource_id=620\n")
	put(at(root, `SteamLibrary\steamapps\appmanifest_620.acf`), "\"AppState\"\n{\n\t\"appid\"\t\t\"620\"\n\t\"installdir\"\t\t\"Portal 2\"\n}\n")
	put(at(root, `Toree\_Saber\saber.ini`), "title=\"Toree\"\nexe=\"Toree.exe\"\n")
	put(at(root, `Toree\Toree.exe`), "x")
	put(at(root, `Broken\_Saber\saber.ini`), "exe=\"gone.exe\"\n")
	put(at(root, `Old\_Saber\saber.ini`), "title=\"Old\"\nplatform=snes\nrom=\"old.sfc\"\n")
	put(at(root, `Old\old.sfc`), "x")
	put(at(root, `Photos\cat.jpg`), "x")
	put(at(root, `Roms\Mario.gba`), "x")

	find :: proc(d: Drive, title: string) -> ^Drive_Game {
		for g in d.list do if g.title == title do return g
		return nil
	}
	ds: [dynamic]Drive
	defer drive_free_mem(&ds)
	append(&ds, Drive{letter = 'T', external = true})
	d := &ds[0]
	read_drive_games(d, root)
	testing.expect_value(t, d.games, 4)
	testing.expect_value(t, len(d.list), 5)
	testing.expect(t, d.other, "Photos isn't a game")

	p := find(d^, "Portal 2")
	testing.expect(t, p != nil && p.platform == "steam" && p.pad == .Partial && p.steam && p.problem == "" && p.source_id == "620")
	g := find(d^, "Toree")
	testing.expect(t, g != nil && g.platform == "pc" && g.pad == .Unknown && g.problem == "")
	g = find(d^, "Broken") // no title: the folder's name
	testing.expect(t, g != nil && g.problem != "", "its exe is gone")
	g = find(d^, "Old")
	testing.expect(t, g != nil && g.pad == .Full && g.problem == "", "a console game without controller=")
	g = find(d^, "Mario")
	testing.expect(t, g != nil && g.loose && g.platform == "gba")

	// loose ROMs only count on drives that can be unplugged
	append(&ds, Drive{letter = 'U'})
	read_drive_games(&ds[1], root)
	testing.expect_value(t, len(ds[1].list), 4)

	// only a folder right at a drive's root is ever removed
	dir := at(root, "Toree")
	testing.expect(t, !removable_game(dir))
	testing.expect(t, remove_burned(dir, "") != "")
	testing.expect(t, os.exists(at(root, `Toree\Toree.exe`)))
}

@(test)
test_removable_game :: proc(t: ^testing.T) {
	for p in ([]string{"", "C:", `C:\`, `C:\.`, `C:\..`, `C:\Windows`, `C:\Windows\System32`, `C:\SteamLibrary`, `C:/Windows`, `\\server\share`, `C:\a\..\Windows`}) do testing.expectf(t, !removable_game(p), "%q", p)
}

@(test)
test_steam_copy_on :: proc(t: ^testing.T) {
	tmp, _ := os.temp_directory(context.temp_allocator)
	root := fmt.tprintf("%s\\saberburner_test_steam", strings.trim_right(tmp, "\\/"))
	defer delete_tree(root)
	make_dirs(fmt.tprintf("%s\\SteamLibrary\\steamapps\\common\\Game", root))
	// what the manifest says becomes a folder to delete: anything but a plain name is refused
	for name, i in ([]string{"Game", "", "..", ".", `..\..\Windows`, `C:\Windows`, "a/b"}) {
		put(fmt.tprintf("%s\\SteamLibrary\\steamapps\\appmanifest_1.acf", root), fmt.tprintf("\"AppState\"\n{{\n\t\"installdir\"\t\t\"%s\"\n}}\n", name))
		_, _, ok := steam_copy_on(root, "1")
		testing.expectf(t, ok == (i == 0), "installdir %q", name)
	}
	_, _, ok := steam_copy_on(root, `..\1`)
	testing.expect(t, !ok)
}

@(test)
test_drive_icon_is :: proc(t: ^testing.T) {
	tmp, _ := os.temp_directory(context.temp_allocator)
	root := fmt.tprintf("%s\\saberburner_test_icon", strings.trim_right(tmp, "\\/"))
	defer delete_tree(root)
	make_dirs(root)
	testing.expect(t, !drive_icon_is(root, "Portal"))
	put(fmt.tprintf("%s\\autorun.inf", root), "[autorun]\nicon=Portal 2\\_Saber\\icon.ico\nlabel=Portal 2\n")
	testing.expect(t, drive_icon_is(root, "portal 2"))
	testing.expect(t, !drive_icon_is(root, "Portal"))
}

@(test)
test_burned_from :: proc(t: ^testing.T) {
	game := Game{source = "steam", id = "620", title = "Portal 2"}
	e := Entry{game = &game, platform = "steam"}
	testing.expect(t, burned_from(&{source = "steam", source_id = "620", match = "other"}, e, "portal2"))
	testing.expect(t, !burned_from(&{source = "gog", source_id = "620", match = "portal2", platform = "steam"}, e, "portal2"))
	testing.expect(t, burned_from(&{match = "portal2", platform = "steam"}, e, "portal2"), "older burns go by title")
	testing.expect(t, !burned_from(&{match = "portal2", platform = "ps3"}, e, "portal2"), "and platform")
	testing.expect(t, !burned_from(&{platform = "steam"}, e, ""), "a title without letters matches nothing")
	testing.expect_value(t, letters_text(1 << 4 | 1 << 5), "E: F:")
}

@(test)
test_sort_entries :: proc(t: ^testing.T) {
	a, b, c := Game{title = "beta", year = "2001"}, Game{title = "Alpha", year = "1998"}, Game{title = "gamma"}
	es := []Entry{{game = &a, bytes = 5}, {game = &b, bytes = 9}, {game = &c, bytes = MEASURING}}
	order :: proc(es: []Entry) -> string {
		return fmt.tprintf("%s %s %s", entry_title(es[0]), entry_title(es[1]), entry_title(es[2]))
	}
	sort_entries(es, .Name)
	testing.expect_value(t, order(es), "Alpha beta gamma")
	sort_entries(es, .Largest)
	testing.expect_value(t, order(es), "Alpha beta gamma")
	sort_entries(es, .Smallest)
	testing.expect_value(t, order(es), "beta Alpha gamma")
	sort_entries(es, .Newest)
	testing.expect_value(t, order(es), "beta Alpha gamma")
}

@(test)
test_pads :: proc(t: ^testing.T) {
	testing.expect_value(t, pad_from_key("full"), Pad.Full)
	testing.expect_value(t, pad_from_key("partial"), Pad.Partial)
	testing.expect_value(t, pad_from_key("nonsense"), Pad.Unknown)
	testing.expect_value(t, platform_pad("steam"), Pad.Unknown)
	testing.expect_value(t, platform_pad("3ds"), Pad.Partial)
	testing.expect_value(t, platform_pad("ps2"), Pad.Full)
}

@(test)
test_first_of_collection :: proc(t: ^testing.T) {
	d: [64]u8
	copy(d[:], "ttcf")
	d[15] = 20 // the first font's directory: one table
	copy(d[20:], "\x00\x01\x00\x00\x00\x01")
	copy(d[32:], "glyf")
	first_of_collection(d[:])
	testing.expect(t, d[1] == 1 && d[5] == 1 && string(d[12:16]) == "glyf")
	d = {}
	copy(d[:], "ttcf")
	d[12] = 0x7F // outside the file: left alone
	first_of_collection(d[:])
	testing.expect(t, string(d[:4]) == "ttcf")
}
