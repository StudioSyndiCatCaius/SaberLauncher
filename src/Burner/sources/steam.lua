-- Steam: the games installed in every Steam library folder on this PC, plus everything on the
-- account once a Web API key is set. Each installed game's folder is checked for DRM (Game_Scan):
-- games that don't need Steam are listed as PC games, the rest as STEAM games.

local vdf = require("vdf")
local gamesdb = require("gamesdb")
local pads = require("pads")

local REG = "HKCU\\Software\\Valve\\Steam"
local COMPLETE = 4 -- StateFlags: fully installed
-- files missing / corrupt, update running / paused / started: the folder can't be trusted
local UNSETTLED = 32 | 128 | 256 | 512 | 1024

-- things in the library that aren't games
local function is_tool(id, name)
	return id == "228980" or name:find("^Proton[%s%-]") or name:find("^Steam Linux Runtime") or name:find("^Steamworks Common")
end

local function steam_dir()
	local dir = Prop("steam_dir")
	if not dir or dir == "" then dir = Reg_Read(REG, "SteamPath") or Reg_Read("HKLM\\SOFTWARE\\Valve\\Steam", "InstallPath") end
	if not dir then return nil end
	dir = dir:gsub("/", "\\")
	return Dir_Exists(dir) and dir or nil
end

local function library_folders(steam)
	local dirs, seen = {}, {}
	local function add(d)
		local key = d:lower():gsub("[\\/]+$", "")
		if not seen[key] and Dir_Exists(Path_Join(d, "steamapps")) then
			seen[key] = true
			dirs[#dirs + 1] = d
		end
	end
	add(steam)
	local f = vdf.read(Path_Join(steam, "steamapps", "libraryfolders.vdf"))
	for _, lib in pairs(f and f.libraryfolders or {}) do
		if type(lib) == "table" and type(lib.path) == "string" then add(lib.path) end
	end
	return dirs
end

-- Steam's own copy of the art: librarycache\<id>\[<hash>\]<name>
local function cached_art(steam, id, name)
	local dir = Path_Join(steam, "appcache", "librarycache", id)
	local p = Path_Join(dir, name)
	if File_Exists(p) then return p end
	for _, e in ipairs(Dir_List(dir)) do
		if e.dir then
			p = Path_Join(dir, e.name, name)
			if File_Exists(p) then return p end
		end
	end
	return nil
end

local function cdn(id, name)
	return "https://shared.steamstatic.com/store_item_assets/steam/apps/" .. id .. "/" .. name
end

local function new_game(steam, id, title)
	return {
		id = id,
		title = title,
		platform = "steam",
		cover = cached_art(steam, id, "library_600x900.jpg") or cached_art(steam, id, "library_capsule.jpg") or cdn(id, "library_600x900.jpg"),
		logo = cached_art(steam, id, "logo.png") or cdn(id, "logo.png"),
	}
end

-- One appmanifest -> a game (installed or, with a note, not quite), or nil
local function from_manifest(steam, lib, file, scans)
	local path = Path_Join(lib, "steamapps", file)
	local m = vdf.read(path)
	m = m and m.appstate
	if not m or not m.appid or not m.name or not m.installdir or is_tool(m.appid, m.name) then return nil end
	local g = new_game(steam, m.appid, m.name)
	local dir = Path_Join(lib, "steamapps", "common", m.installdir)
	local state = tonumber(m.stateflags) or 0
	if state & COMPLETE == 0 or not Dir_Exists(dir) then return g end
	if state & UNSETTLED ~= 0 then
		g.note = "Steam is in the middle of updating this game. Let it finish first."
		return g
	end
	-- the check reads every exe, so its result is kept until Steam changes the game
	local key = table.concat({ dir, m.buildid or "", m.lastupdated or "" }, "|")
	local scan = scans.old[m.appid]
	if not scan or scan.key ~= key then
		Status("Checking " .. m.name)
		scan = Game_Scan(dir, m.name)
		scan.key = key
	end
	scans.new[m.appid] = scan
	-- a folder with only leftovers in it: Steam still says installed, the game is gone
	local expected = tonumber(m.sizeondisk) or 0
	if scan.files == 0 or scan.bytes < expected * 0.5 then
		g.note = "Steam lists this game as installed, but most of its files are missing."
		return g
	end
	g.path = dir
	g.exe = scan.exe
	g.bytes = scan.bytes
	g.drm = scan.drm
	g.note = scan.reason
	g.manifest = path
	if scan.drm == "free" or scan.drm == "optional" then g.platform = "pc" end
	return g
end

-- The account last signed in to Steam on this PC.
local function steam_id(steam)
	local id = (Prop("steam_id") or ""):match("%d+")
	if id then return id end
	local f = vdf.read(Path_Join(steam, "config", "loginusers.vdf"))
	local best, best_time = nil, -1
	for uid, u in pairs(f and f.users or {}) do
		if type(u) == "table" then
			local t = tonumber(u.timestamp) or 0
			if u.mostrecent == "1" then t = math.huge end
			if t > best_time then best, best_time = uid, t end
		end
	end
	return best
end

local function owned_games(steam)
	local key = (Prop("api_key") or ""):match("%x+")
	if not key then return nil end
	local id = steam_id(steam)
	if not id then error("No Steam account found on this PC. Sign in to Steam, or fill in the Steam ID.") end
	Status("Loading your Steam library")
	local body, status = Http_Get("https://api.steampowered.com/IPlayerService/GetOwnedGames/v1/?key=" .. key
		.. "&steamid=" .. id .. "&include_appinfo=1&include_played_free_games=1&format=json")
	if status == 401 or status == 403 then error("Steam didn't accept the Web API key.") end
	if not body or status ~= 200 then error("Steam's library service didn't answer (HTTP " .. tostring(status) .. ")") end
	local r = Json_Decode(body)
	local games = r and r.response and r.response.games
	if not games then
		Log("Steam returned no games: with a private profile, the key must belong to the same account.")
		return {}
	end
	return games
end

return {
	name = "Steam",
	color = "#66a3f2",
	store = true,
	connect = { prop = "api_key", label = "Add a key", text = "Add a free Web API key to see and install everything you own. Only games Steam has on this PC are listed now." },
	description = "The Steam games on this PC, and your whole library with a Web API key. Games that turn out to run without Steam burn like any PC game; the others stay Steam games.",

	properties = {
		{ key = "account", label = "Library", type = "info" },
		{ key = "api_key", label = "Web API key", type = "secret", hint = "Optional: lists games you own but haven't installed. Free from steamcommunity.com/dev/apikey." },
		{ key = "steam_id", label = "Steam ID", hint = "Empty = the account signed in to Steam on this PC." },
		{ key = "steam_dir", label = "Steam folder", type = "folder", hint = "Empty = found automatically." },
	},

	actions = {
		{ label = "Get a key", run = function() Open_Url("https://steamcommunity.com/dev/apikey") end },
		{ label = "Check for DRM again", run = function()
			Cache_Write("scans.json", "{}")
			Status("Refresh to check every game again")
		end },
	},

	list = function(self)
		local steam = steam_dir()
		if not steam then
			Prop_Set("account", "Steam isn't installed on this PC")
			return {}
		end
		local scans = { old = Json_Decode(Cache_Read("scans.json") or "{}") or {}, new = {} }
		local games, by_id, installed = {}, {}, 0
		for _, lib in ipairs(library_folders(steam)) do
			for _, f in ipairs(Dir_List(Path_Join(lib, "steamapps"))) do
				if not f.dir and f.name:match("^appmanifest_%d+%.acf$") then
					local g = from_manifest(steam, lib, f.name, scans)
					-- the same game can have a stale manifest in another library
					if g and (not by_id[g.id] or (g.path and not by_id[g.id].path)) then by_id[g.id] = g end
				end
			end
		end
		Cache_Write("scans.json", Json_Encode(scans.new))
		for _, g in pairs(by_id) do
			games[#games + 1] = g
			if g.path then installed = installed + 1 end
		end

		-- the library failing to load doesn't hide what's installed
		local ok, owned = pcall(owned_games, steam)
		if not ok then
			Log("error: " .. tostring(owned))
			Prop_Set("account", tostring(owned):gsub("^.-%.lua:%d+: ", ""))
		elseif owned then
			for _, o in ipairs(owned) do
				local id = tostring(o.appid)
				if not by_id[id] and o.name and o.name ~= "" and not is_tool(id, o.name) then
					by_id[id] = true
					games[#games + 1] = new_game(steam, id, o.name)
				end
			end
			Prop_Set("account", ("%d games, %d installed"):format(#games, installed))
		else
			Prop_Set("account", ("%d installed (add a key to list the rest)"):format(installed))
		end
		Status("Checking controller support")
		local ids = {}
		for i, g in ipairs(games) do ids[i] = g.id end
		local known, support = pcall(pads.many, ids)
		if known then
			for _, g in ipairs(games) do g.controller = support[g.id] end
		else
			Log("error: " .. tostring(support))
		end
		Status("")
		return games
	end,

	details = function(self, game)
		local d = gamesdb.details("steam", game.id)
		-- Steam's own cover and logo are what people know the game by
		if d and game.cover ~= "" and not game.cover:find("^http") then d.cover = nil end
		if d and game.logo ~= "" and not game.logo:find("^http") then d.logo = nil end
		return d
	end,

	install = function(self, game)
		Open_Url("steam://install/" .. game.id)
		return "external"
	end,
}
