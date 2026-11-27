// Saber Recomper: no arguments = GUI, otherwise a CLI (used by the Saber channel).
package saber_recomp

import "core:fmt"
import "core:os"
import "core:strings"

gui_mode := false

USAGE :: `Saber Recomper - static recompiler for Saber Game Launcher

  SaberRecomper.exe                          open the GUI
  SaberRecomper.exe recomp <rom> [options]   recompile a ROM into a native exe
      --out <dir>      games folder (the game goes to <dir>/<Title>/), default ./output
      --title <name>   game title, default from the file name
      --module <id>    force a module (default: by extension)
      --pack <id>      install this game pack (several recomps can take the same ROM)
      --odin <path>    odin.exe or its folder
      --status <file>  keep a key=value status file updated (for the Saber channel)
  SaberRecomper.exe modules                  list modules
  SaberRecomper.exe catalog                  list recomps: id, kind (pack|module), game, name, platform
  SaberRecomper.exe find --out <file> (--pack <id> | --module <id>) <dir>...
                                           search folders (recursively) for ROMs a recomp can use
  SaberRecomper.exe pick-folder --out <file> folder dialog; writes the path ("" = cancelled)
  SaberRecomper.exe pick-rom --out <file>    ROM file dialog; writes the path ("" = cancelled)
`

main :: proc() {
	args := os.args[1:]
	if len(args) == 0 {
		gui_mode = true
		gui_run()
		return
	}
	attach_parent_console()
	switch args[0] {
	case "modules":
		for m in MODULES do fmt.printfln("%-8s %-10s %s", m.id, m.name, strings.join(m.exts, " ", context.temp_allocator))
		for p in load_packs() do fmt.printfln("%-8s %-10s %s  (pack: %s)", p.id, p.platform, strings.join(p.exts, " ", context.temp_allocator), p.title)
	case "match":
		// match --out <file> <rom>...: one line per ROM "<path>\t<pack id>\t<pack title>" ("-" = none).
		// Written to <file>.part, then renamed, so a reader never sees half a list.
		out := ""
		roms: [dynamic]string
		for i := 1; i < len(args); i += 1 {
			if args[i] == "--out" && i + 1 < len(args) {out = args[i + 1]; i += 1} else do append(&roms, args[i])
		}
		packs := load_packs()
		b := strings.builder_make()
		for r in roms {
			id, title := "-", "-"
			if pack_handles_ext(packs[:], r) {
				if p, ok := pack_for_file(packs[:], r); ok do id, title = p.id, p.title
			}
			fmt.sbprintf(&b, "%s\t%s\t%s\n", r, id, title)
			free_all(context.temp_allocator)
		}
		if out == "" {
			fmt.print(strings.to_string(b))
		} else {
			part := strings.concatenate({out, ".part"})
			_ = os.write_entire_file(part, strings.to_string(b))
			os.remove(out)
			_ = os.rename(part, out)
		}
	case "catalog":
		for p in load_packs() do fmt.printfln("%s\tpack\t%s\t%s\t%s", p.id, p.game, p.name, p.platform)
		for m in MODULES do fmt.printfln("%s\tmodule\t%s games\t%s Recompiler\t%s", m.id, m.name, m.name, m.id)
	case "find":
		// one ROM path per line, written via .part + rename; an empty file = nothing found
		out, pack_id, module_id := "", "", ""
		dirs: [dynamic]string
		for i := 1; i < len(args); i += 1 {
			switch {
			case args[i] == "--out" && i + 1 < len(args): out = args[i + 1]; i += 1
			case args[i] == "--pack" && i + 1 < len(args): pack_id = args[i + 1]; i += 1
			case args[i] == "--module" && i + 1 < len(args): module_id = args[i + 1]; i += 1
			case: append(&dirs, args[i])
			}
		}
		hits: [dynamic]string
		if pack_id != "" {
			for p in load_packs() do if p.id == pack_id do hits = find_roms(dirs[:], p, p.exts)
		} else if m, ok := module_for(module_id); ok {
			hits = find_roms(dirs[:], nil, m.exts)
		}
		b := strings.builder_make()
		for h in hits do fmt.sbprintf(&b, "%s\n", h)
		if out == "" {fmt.print(strings.to_string(b)); return}
		part := strings.concatenate({out, ".part"})
		_ = os.write_entire_file(part, strings.to_string(b))
		os.remove(out)
		_ = os.rename(part, out)
	case "pick-folder", "pick-rom":
		// for the Saber channel (it has no dialogs): the answer goes to <file> via .part + rename
		out := ""
		for i := 1; i + 1 < len(args); i += 1 do if args[i] == "--out" do out = args[i + 1]
		p: string
		if args[0] == "pick-folder" {
			p, _ = pick_folder_dialog("Add a ROM folder to Saber Recomper")
		} else {
			p, _ = open_file_dialog("Add a ROM to Saber Recomper", "ROMs|*.ch8;*.c8;*.chip8;*.sfc;*.smc;*.z64;*.n64;*.v64|All files|*.*")
		}
		if out == "" {fmt.println(p); return}
		part := strings.concatenate({out, ".part"})
		_ = os.write_entire_file(part, transmute([]u8)p)
		os.remove(out)
		_ = os.rename(part, out)
	case "recomp":
		j := new(Job)
		for i := 1; i < len(args); i += 1 {
			a := args[i]
			val :: proc(args: []string, i: ^int) -> string {
				i^ += 1
				return i^ < len(args) ? args[i^] : ""
			}
			switch a {
			case "--out": j.out_root = val(args, &i)
			case "--title": j.title = val(args, &i)
			case "--module": j.module_id = val(args, &i)
			case "--pack": j.pack_id = val(args, &i)
			case "--odin": j.odin = val(args, &i)
			case "--status": j.status_path = val(args, &i)
			case:
				if strings.has_prefix(a, "--") {
					fmt.eprintfln("unknown option %s\n\n%s", a, USAGE)
					os.exit(2)
				}
				j.rom_path = a
			}
		}
		if j.rom_path == "" {
			fmt.eprintln(USAGE)
			os.exit(2)
		}
		os.exit(run_job(j) ? 0 : 1)
	case:
		fmt.println(USAGE)
	}
}
