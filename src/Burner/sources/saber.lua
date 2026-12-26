-- Saber's own library: the PC games in APP\games (each with a _Saber folder). Its ROMs come from
-- the ROM Folders source.

local gamesdb = require("gamesdb")
local pads = require("pads")

-- "Liberty Belle™" == "liberty belle"
local function plain(s)
	return (s:lower():gsub("[^%w\128-\255]", ""):gsub("\226\132\162", ""):gsub("\194\174", ""))
end

return {
	name = "Saber",
	color = "#5cccff",
	description = "PC games installed in Saber's library. Facts and controller support are looked up on Steam by the game's title.",

	properties = {
		{ key = "games_dir", label = "Games folder", type = "folder", hint = "Empty = the games folder next to the Burner." },
	},

	list = function(self)
		local root = Prop("games_dir")
		if not root or root == "" then root = Path_Join(APP_DIR, "games") end
		local games = {}
		for _, d in ipairs(Dir_List(root)) do
			local dir = Path_Join(root, d.name)
			local ini = d.dir and Ini_Read(Path_Join(dir, "_Saber", "saber.ini"))
			if ini then
				local s = {}
				for _, section in pairs(ini) do
					for k, v in pairs(section) do s[k] = v end
				end
				local function art(name, default)
					local p = Path_Join(dir, "_Saber", (name and name ~= "") and name or default)
					return File_Exists(p) and p or nil
				end
				-- a Steam card holds no game, only the way to start it
				if (s.platform or "") == "" then
					games[#games + 1] = {
						id = d.name,
						title = (s.title and s.title ~= "") and s.title or d.name,
						platform = "pc",
						path = dir,
						exe = s.exe,
						args = s.args,
						tags = s.tags,
						cover = art(s.box, "box.png"),
						logo = art(s.logo, "logo.png"),
						icon = art(s.icon, "icon.png"),
					}
				end
			end
		end
		return games
	end,

	-- These games have no store id: only an exact title match on Steam counts.
	details = function(self, game)
		local body, status = Http_Get("https://store.steampowered.com/api/storesearch/?cc=US&l=en&term=" .. Url_Encode(game.title))
		local r = body and status == 200 and Json_Decode(body)
		for _, item in ipairs(r and r.items or {}) do
			if item.type == "app" and item.name and plain(item.name) == plain(game.title) then
				local d = gamesdb.details("steam", tostring(item.id)) or {}
				-- the game's own art and tags stay
				if game.cover ~= "" then d.cover = nil end
				if game.logo ~= "" then d.logo = nil end
				if game.icon ~= "" then d.icon = nil end
				if game.tags ~= "" then d.tags = nil end
				d.controller = pads.one(item.id)
				return d
			end
		end
		return nil
	end,
}
