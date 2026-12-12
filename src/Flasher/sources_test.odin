package flasher

import "core:c"
import "core:strings"
import "core:testing"

// Every built-in source loads and declares something to do.
@(test)
test_builtin_sources_load :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator // sources live for the whole app; nothing to free here
	for f in BUILTIN_SOURCES {
		if !strings.has_suffix(f.name, ".lua") || strings.has_prefix(f.name, "_") do continue
		s := new(Source)
		s.id = f.name[:len(f.name) - 4]
		s.script = string(f.data)
		read_source_meta(s)
		testing.expectf(t, s.load_error == "", "%s: %s", f.name, s.load_error)
		testing.expectf(t, s.has_list || s.has_search, "%s: no list() or search()", f.name)
	}
}

lua_eval :: proc(t: ^testing.T, code: string) -> string {
	L := new_lua("test")
	defer lua_close(L)
	if luaL_loadbufferx(L, raw_data(code), c.size_t(len(code)), "=test", nil) != LUA_OK || lua_pcall(L, 0, 1, 0) != LUA_OK {
		testing.expectf(t, false, "lua: %s", lua_string(L, -1))
		return ""
	}
	return strings.clone(lua_string(L, -1), context.temp_allocator)
}

@(test)
test_retro_lib :: proc(t: ^testing.T) {
	cases := [][2]string {
		{`return require("retro").clean_title("Legend of Zelda, The - A Link to the Past (USA) [!]")`, "The Legend of Zelda - A Link to the Past"},
		{`return require("retro").platform_from_path("D:\\Roms\\Sega Genesis\\Sonic.zip")`, "md"},
		{`return require("retro").platform_from_path("D:\\games_roms\\ps1\\Crash\\SCUS.cue")`, "ps1"},
		{`return require("retro").platform_from_path("E:\\stuff\\mario.sfc")`, "snes"},
		{`return require("retro").platform_from_system("Nintendo - Game Boy Advance.lpl")`, "gba"},
		{`return require("retro").disc_group("Final Fantasy VII (USA) (Disc 2)")`, "Final Fantasy VII (USA)"},
		{`return tostring(require("retro").disc_number("Final Fantasy VII (USA) (Disc 2)"))`, "2"},
		{`return require("retro").thumb_url("snes", "Mario & Luigi (USA)")`, "https://raw.githubusercontent.com/libretro-thumbnails/Nintendo_-_Super_Nintendo_Entertainment_System/master/Named_Boxarts/Mario%20_%20Luigi%20%28USA%29.png"},
		{`return require("retro").url_decode("Sonic%20%26%20Knuckles")`, "Sonic & Knuckles"},
	}
	for cs in cases {
		got := lua_eval(t, cs[0])
		testing.expectf(t, got == cs[1], "%s\n  got  %q\n  want %q", cs[0], got, cs[1])
	}
}
