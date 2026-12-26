-- RetroArch: the games in your RetroArch playlists (.lpl), with box art from RetroArch's
-- downloaded thumbnails, or looked up online (lib/covers.lua) when they aren't on this PC.

local retro = require("retro")
local covers = require("covers")

local S = {
	name = "RetroArch",
	color = "#e8b45a",
	description = "Games from your RetroArch playlists, with libretro box art and logos.",
	properties = {
		{ key = "retroarch_dir", label = "RetroArch folder", type = "folder",
			hint = "Where retroarch.cfg lives. Empty = look in the usual places (AppData, C:\\RetroArch-Win64, Steam)." },
		{ key = "favorites", label = "Include favorites", type = "bool", default = true },
		{ key = "missing", label = "Include games whose file is missing", type = "bool", default = false,
			hint = "Playlists keep entries for files on drives that aren't plugged in." },
		{ key = "found", label = "Found", type = "info" },
	},
}

local function has_cfg(dir)
	return dir and dir ~= "" and File_Exists(Path_Join(dir, "retroarch.cfg"))
end

local function find_retroarch()
	local p = Prop("retroarch_dir")
	if has_cfg(p) then return p end
	local tries = {
		Path_Join(Env("APPDATA"), "RetroArch"),
		"C:\\RetroArch-Win64",
		"C:\\RetroArch",
		Path_Join(Env("ProgramFiles"), "RetroArch"),
	}
	local steam = Reg_Read("HKCU\\Software\\Valve\\Steam", "SteamPath")
	if steam then table.insert(tries, Path_Join((steam:gsub("/", "\\")), "steamapps\\common\\RetroArch")) end
	for _, d in ipairs(tries) do
		if has_cfg(d) then return d end
	end
	return nil
end

-- retroarch.cfg: key = "value"
local function read_cfg(dir)
	local cfg = {}
	for line in (File_Read(Path_Join(dir, "retroarch.cfg")) or ""):gmatch("[^\r\n]+") do
		local k, v = line:match('^%s*([%w_]+)%s*=%s*"(.-)"')
		if k then cfg[k] = v end
	end
	return cfg
end

-- a cfg path: "default" / "" -> fallback; ":\x" is relative to the RetroArch folder
local function cfg_dir(cfg, key, base, fallback)
	local v = cfg[key]
	if not v or v == "" or v == "default" then return Path_Join(base, fallback) end
	if v:sub(1, 1) == ":" then return Path_Join(base, v:sub(2)) end
	if v:sub(1, 1) == "~" then return Path_Join(Env("USERPROFILE"), v:sub(2)) end
	return (v:gsub("/", "\\"))
end

-- items {path, label, db_name} from a playlist (JSON, or the old 6-lines-per-entry format)
local function read_playlist(file)
	local text = File_Read(file)
	if not text then return {} end
	if text:match("^%s*{") then
		local j = Json_Decode(text)
		return (j and j.items) or {}
	end
	local items, lines = {}, {}
	for line in (text .. "\n"):gmatch("(.-)\r?\n") do table.insert(lines, line) end
	for i = 1, #lines - 5, 6 do
		table.insert(items, { path = lines[i], label = lines[i + 1], db_name = lines[i + 5] })
	end
	return items
end

function S.list(self)
	local dir = find_retroarch()
	if not dir then
		Prop_Set("found", "RetroArch not found: set its folder above.")
		return {}
	end
	local cfg = read_cfg(dir)
	local pl_dir = cfg_dir(cfg, "playlist_directory", dir, "playlists")
	local th_dir = cfg_dir(cfg, "thumbnails_directory", dir, "thumbnails")
	local want_fav = Prop("favorites") ~= "0"
	local want_missing = Prop("missing") == "1"

	local games, seen, nlists = {}, {}, 0
	for _, f in ipairs(Dir_List(pl_dir)) do
		local name = f.name
		local builtin = name:match("^content_") ~= nil
		if not f.dir and name:lower():match("%.lpl$") and (not builtin or (want_fav and name == "content_favorites.lpl")) then
			nlists = nlists + 1
			local list_system = name:gsub("%.lpl$", "")
			for _, it in ipairs(read_playlist(Path_Join(pl_dir, name))) do
				local path = (it.path or ""):gsub("/", "\\")
				local file = path:match("^(.-)#") or path -- "x.zip#inner.sfc"
				local label = it.label
				if not label or label == "" then label = retro.stem(file) end
				local system = (it.db_name and it.db_name ~= "" and it.db_name:gsub("%.lpl$", "")) or list_system
				if builtin and (not it.db_name or it.db_name == "") then system = nil end
				if file ~= "" and not seen[path:lower()] and (want_missing or File_Exists(file)) then
					seen[path:lower()] = true
					local g = {
						id = path,
						title = retro.clean_title(label),
						label = label,
						platform = retro.platform_from_system(system) or retro.platform_from_path(file) or "",
						roms = { file },
					}
					if system then
						local thumb = retro.thumb_name(label) .. ".png"
						local box = Path_Join(th_dir, system, "Named_Boxarts", thumb)
						local logo = Path_Join(th_dir, system, "Named_Logos", thumb)
						g.cover = covers.is_picture(box) and box or nil
						g.logo = File_Exists(logo) and logo or nil
					end
					table.insert(games, g)
				end
			end
		end
	end
	Prop_Set("found", string.format("%s: %d games in %d playlists", dir, #games, nlists))
	return games
end

-- Art for the games RetroArch has none for. The playlist's label is the best name to look for.
function S.details(self, game)
	return covers.details(game, { game.label ~= "" and game.label or nil })
end

return S
