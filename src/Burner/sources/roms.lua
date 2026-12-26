-- ROM Folders: scans folders of ROMs / disc images, guessing each game's platform from its folder
-- ("SNES", "Sega Genesis", "ps1"...) or its extension, with box art looked up online (lib/covers.lua).
-- Layouts that work: <root>\<platform>\<rom>, <root>\<platform>\<game folder>\<files> (one game
-- per folder: discs, updates, DLC) and loose ROMs with platform-specific extensions.

local retro = require("retro")
local covers = require("covers")

local S = {
	name = "ROM Folders",
	color = "#e88a6a",
	description = "ROMs and disc images in your folders, sorted by platform, with libretro box art.",
	properties = {
		{ key = "roms_dir", label = "ROM folder", type = "folder",
			hint = "Empty = Saber's games_roms folder next to the Burner." },
		{ key = "more_dirs", label = "More folders", type = "string",
			hint = "Extra folders to scan, separated by ;" },
		{ key = "depth", label = "Folder depth", type = "number", default = 4 },
		{ key = "found", label = "Found", type = "info" },
	},
}

-- disc files that a .cue / .m3u next to them already covers
local COVERED_BY_CUE = { bin = true, img = true, iso = false }

local function scan_dir(dir, depth, platform, out)
	local entries = Dir_List(dir)
	local files, has_m3u, has_cue = {}, false, false
	for _, e in ipairs(entries) do
		if not e.dir then
			local ext = retro.ext(e.name)
			if retro.rom_exts[ext] then
				table.insert(files, e.name)
				if ext == "m3u" then has_m3u = true end
				if ext == "cue" or ext == "gdi" then has_cue = true end
			end
		end
	end
	-- keep what a launcher should open: the .m3u for multi-disc sets, else .cue over its tracks
	local roms = {}
	for _, name in ipairs(files) do
		local ext = retro.ext(name)
		local skip = (has_m3u and ext ~= "m3u" and (ext == "cue" or ext == "chd" or ext == "gdi" or COVERED_BY_CUE[ext]))
			or (has_cue and COVERED_BY_CUE[ext])
		if not skip then table.insert(roms, name) end
	end
	table.sort(roms)
	out(dir, roms, platform)
	if depth > 0 then
		for _, e in ipairs(entries) do
			if e.dir and e.name:sub(1, 1) ~= "." and e.name:sub(1, 1) ~= "_" then
				local p = retro.platform_from_folder(e.name)
				scan_dir(Path_Join(dir, e.name), depth - 1, p or platform, out)
			end
		end
	end
end

local function first_file(...)
	for _, p in ipairs({ ... }) do
		if File_Exists(p) then return p end
	end
	return nil
end

-- art next to the game wins: <game folder>\_Saber\box.png / logo.png (Saber's layout) or
-- <rom name>.png / .jpg beside the ROM; else details() looks for it
local function make_game(platform, title, label, roms, id, art_dir, art_stem)
	local saber = art_dir and Path_Join(art_dir, "_Saber")
	local cover = saber and first_file(Path_Join(saber, "box.png"), Path_Join(saber, "box.jpg"))
	local logo = saber and first_file(Path_Join(saber, "logo.png"))
	if not cover and art_stem then
		cover = first_file(art_stem .. ".png", art_stem .. ".jpg", art_stem .. ".jpeg", art_stem .. ".webp")
	end
	return {
		id = id,
		title = retro.clean_title(title),
		platform = platform or "",
		roms = roms,
		label = label,
		cover = cover,
		logo = logo,
	}
end

function S.list(self)
	local roots = {}
	local root = Prop("roms_dir")
	if not root or root == "" then root = Path_Join(APP_DIR, "games_roms") end
	table.insert(roots, root)
	for d in (Prop("more_dirs") or ""):gmatch("[^;]+") do
		d = d:gsub("^%s+", ""):gsub("%s+$", "")
		if d ~= "" then table.insert(roots, d) end
	end
	local depth = tonumber(Prop("depth") or "4") or 4

	local games, scanned = {}, 0
	for _, r in ipairs(roots) do
		if Dir_Exists(r) then
			scanned = scanned + 1
			Status("Scanning " .. r)
			scan_dir(r, depth, retro.platform_from_folder(retro.basename(r)), function(dir, roms, platform)
				if #roms == 0 then return end
				local folder = retro.basename(dir)
				local folder_is_platform = retro.platform_from_folder(folder) ~= nil or dir == r
				if not folder_is_platform and platform then
					-- a game folder: everything in it is one game
					local paths = {}
					for _, n in ipairs(roms) do table.insert(paths, Path_Join(dir, n)) end
					table.insert(games, make_game(platform, folder, folder, paths, dir, dir, nil))
					return
				end
				-- loose ROMs: one game each, discs of one game grouped
				local groups, order = {}, {}
				for _, n in ipairs(roms) do
					local path = Path_Join(dir, n)
					local p = platform or retro.ext_platform[retro.ext(n)]
					if p then
						local key = p .. "|" .. retro.disc_group(retro.stem(n)):lower()
						if not groups[key] then
							groups[key] = { platform = p, label = retro.disc_group(retro.stem(n)), files = {} }
							table.insert(order, key)
						end
						table.insert(groups[key].files, { path = path, disc = retro.disc_number(n) or 0 })
					end
				end
				for _, key in ipairs(order) do
					local g = groups[key]
					table.sort(g.files, function(a, b) return a.disc < b.disc end)
					local paths = {}
					for _, f in ipairs(g.files) do table.insert(paths, f.path) end
					-- thumbnails are named after the full No-Intro name (minus the disc tag)
					local first = g.files[1].path
					table.insert(games, make_game(g.platform, g.label, g.label, paths, first, nil,
						Path_Join(dir, retro.stem(first))))
				end
			end)
		end
	end
	Prop_Set("found", string.format("%d games in %d folder%s", #games, scanned, scanned == 1 and "" or "s"))
	return games
end

function S.details(self, game)
	return covers.details(game, { game.label ~= "" and game.label or nil })
end

return S
