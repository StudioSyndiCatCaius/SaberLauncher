-- GOG: your GOG library (online, once logged in) plus the GOG games installed on this PC.
-- Login uses GOG Galaxy's public OAuth client: "Log in" opens GOG in the browser; after signing
-- in, copy the address of the page you land on (it contains ?code=...) into "Login code" and
-- press "Finish login". Tokens are stored encrypted for your Windows user.

local gamesdb = require("gamesdb")
local pads = require("pads")

local CLIENT_ID = "46899977096215655"
local CLIENT_SECRET = "9d85c43b1482497dbbce61f6e4aa173a433796eeae2ca8c5f6129f2dc4de46d9"
local REDIRECT = "https://embed.gog.com/on_login_success?origin=client"

local function https(u)
	if u == nil or u == "" then return "" end
	if u:sub(1, 2) == "//" then return "https:" .. u end
	return u
end

local function save_tokens(t)
	Prop_Set("refresh_token", t.refresh_token or "")
	Prop_Set("access_token", t.access_token or "")
	Prop_Set("expires_at", tostring(os.time() + (t.expires_in or 3600) - 60))
end

local function token_request(params)
	local url = "https://auth.gog.com/token?client_id=" .. CLIENT_ID .. "&client_secret=" .. CLIENT_SECRET .. params
	local body, status, err = Http_Get(url)
	if not body then error("GOG login failed: " .. tostring(err)) end
	local t = Json_Decode(body)
	if not t or not t.access_token then
		error("GOG login failed (HTTP " .. tostring(status) .. "): " .. body:sub(1, 200))
	end
	save_tokens(t)
	return t.access_token
end

-- A valid access token, refreshed when needed; nil when not logged in.
local function access_token()
	local tok = Prop("access_token")
	local exp = tonumber(Prop("expires_at") or "0") or 0
	if tok and tok ~= "" and os.time() < exp then return tok end
	local rt = Prop("refresh_token")
	if not rt or rt == "" then return nil end
	return token_request("&grant_type=refresh_token&refresh_token=" .. Url_Encode(rt))
end

local function api(url)
	local tok = access_token()
	if not tok then return nil end
	local body, status = Http_Get(url, { Authorization = "Bearer " .. tok })
	if not body or status ~= 200 then
		Log("GOG " .. url .. " -> HTTP " .. tostring(status))
		return nil
	end
	return Json_Decode(body)
end

-- "https://cdn/.../setup_game_1.0.exe?token=..." -> "setup_game_1.0.exe"
local function url_file(url)
	local name = url:gsub("[?#].*$", ""):match("([^/]+)$") or ""
	return (name:gsub("%%(%x%x)", function(h) return string.char(tonumber(h, 16)) end))
end

-- the byte count in GOG's checksum file; the product listing only has rounded sizes
local function exact_size(sums)
	return tonumber(sums:match('<file[^>]-total_size="(%d+)"')) or 0
end

-- Games installed on this PC: goggame-<id>.info files in the games folder + GOG's registry entries.
local function local_installs()
	local found = {}
	local function from_info(dir)
		for _, f in ipairs(Dir_List(dir)) do
			local id = (not f.dir) and f.name:match("^goggame%-(%d+)%.info$")
			if id then
				local info = Json_Decode(File_Read(Path_Join(dir, f.name)) or "")
				if info and (info.rootGameId or id) == id then -- DLC has its own .info beside the game's
					local g = { id = id, title = info.name, path = dir, platform = "pc", drm = "free" }
					for _, task in ipairs(info.playTasks or {}) do
						if task.isPrimary and task.path then
							g.exe = task.path
							g.args = task.arguments
						end
					end
					found[id] = g
				end
			end
		end
	end
	local root = Prop("games_dir")
	if root and root ~= "" and Dir_Exists(root) then
		for _, d in ipairs(Dir_List(root)) do
			if d.dir then from_info(Path_Join(root, d.name)) end
		end
	end
	if Prop("use_registry") == "1" then
		for _, id in ipairs(Reg_Keys("HKLM\\SOFTWARE\\GOG.com\\Games")) do
			local key = "HKLM\\SOFTWARE\\GOG.com\\Games\\" .. id
			local path = Reg_Read(key, "path")
			local dlc = (Reg_Read(key, "dependsOn") or "") ~= ""
			if path and not dlc and Dir_Exists(path) and not found[id] then
				found[id] = {
					id = id,
					title = Reg_Read(key, "gameName") or id,
					path = path,
					exe = Reg_Read(key, "exeFile"),
					args = Reg_Read(key, "launchParam"),
					platform = "pc",
					drm = "free",
				}
			end
		end
	end
	return found
end

-- GOG only says that controllers work, not how well: "partial". Its tags have gaps, so no tag means
-- nothing.
local function gog_controller(id)
	local body, status = Http_Get("https://api.gog.com/v2/games/" .. id .. "?locale=en-US")
	local r = body and status == 200 and Json_Decode(body)
	if not r or type(r._embedded) ~= "table" or type(r._embedded.features) ~= "table" then return nil end
	for _, f in ipairs(r._embedded.features) do
		if f.id == "controller_support" then return "partial" end
	end
	return nil
end

return {
	name = "GOG",
	color = "#c08cf5",
	store = true,
	connect = { prop = "account", label = "Log in", text = "Log in to GOG to see and install everything you own. Only games on this PC are listed now." },
	description = "Your GOG library and the GOG games on this PC. GOG games have no DRM, so they all burn as PC games. Log in to list and install everything you own.",

	properties = {
		{ key = "account", label = "Account", type = "info" },
		{ key = "login_code", label = "Login code", hint = "After \"Log in\": paste the address of the page GOG lands on (or just its code=...)." },
		{ key = "games_dir", label = "GOG games folder", type = "folder", default = "C:\\GOG Games", hint = "New games are installed here. Games already in it are found too." },
		{ key = "keep_installers", label = "Keep installers", type = "bool", default = false, hint = "Don't delete the downloaded installer after installing." },
		{ key = "use_registry", label = "Find games installed elsewhere", type = "bool", default = true },
		{ key = "owned_only_installed", label = "Only list installed games", type = "bool", default = false },
		{ key = "refresh_token", type = "hidden" },
		{ key = "access_token", type = "hidden" },
		{ key = "expires_at", type = "hidden" },
	},

	actions = {
		{
			label = "Log in",
			run = function(self)
				Open_Url("https://auth.gog.com/auth?client_id=" .. CLIENT_ID .. "&redirect_uri=" .. Url_Encode(REDIRECT) .. "&response_type=code&layout=client2")
				Status("Sign in in the browser, then paste the page address into Login code")
				Log("Opened GOG's login page. After signing in, copy the address of the page you land on into \"Login code\" and press \"Finish login\".")
			end,
		},
		{
			label = "Finish login",
			run = function(self)
				local code = Prop("login_code") or ""
				code = code:match("code=([^&%s]+)") or code:match("^%s*(%S+)%s*$")
				if not code or code == "" then error("Paste the login code (or the whole page address) first") end
				local tok = token_request("&grant_type=authorization_code&code=" .. Url_Encode(code) .. "&redirect_uri=" .. Url_Encode(REDIRECT))
				Prop_Set("login_code", "")
				local body = Http_Get("https://embed.gog.com/userData.json", { Authorization = "Bearer " .. tok })
				local user = body and Json_Decode(body)
				local name = user and user.username or "GOG user"
				Prop_Set("account", "Logged in as " .. name)
				Status("Logged in as " .. name)
				Log("Logged in as " .. name .. ". Press Refresh games.")
			end,
		},
		{
			label = "Log out",
			run = function(self)
				Prop_Set("refresh_token", "")
				Prop_Set("access_token", "")
				Prop_Set("expires_at", "")
				Prop_Set("account", "")
				Status("Logged out")
			end,
		},
	},

	list = function(self)
		local installed = local_installs()
		local games, seen = {}, {}
		local only_installed = Prop("owned_only_installed") == "1"
		if access_token() and not only_installed then
			local page, pages = 1, 1
			repeat
				local r = api("https://embed.gog.com/account/getFilteredProducts?mediaType=1&sortBy=title&page=" .. page)
				if not r then break end
				pages = r.totalPages or 1
				for _, p in ipairs(r.products or {}) do
					local id = tostring(p.id)
					local inst = installed[id] or {}
					games[#games + 1] = {
						id = id,
						title = p.title,
						platform = "pc",
						cover = p.image and (https(p.image) .. "_392.jpg") or "",
						path = inst.path,
						exe = inst.exe,
						args = inst.args,
						drm = "free",
						tags = p.category ~= "" and p.category or nil,
					}
					seen[id] = true
				end
				Status(("Loading library… page %d / %d"):format(page, pages))
				page = page + 1
			until page > pages
		end
		for id, g in pairs(installed) do
			if not seen[id] then games[#games + 1] = g end
		end
		Status("")
		return games
	end,

	details = function(self, game)
		local d, steam_id = gamesdb.details("gog", game.id)
		d = d or {}
		local steam = steam_id and pads.one(steam_id)
		if steam ~= "full" and steam ~= "partial" then steam = gog_controller(game.id) or steam end
		d.controller = steam
		return d
	end,

	-- Downloads the offline installer (GOG splits big ones), checks it, runs it.
	install = function(self, game)
		if not access_token() then error("Log in to GOG in Settings first") end
		local root = Prop("games_dir")
		if not root or root == "" then error("Pick a GOG games folder in Settings first") end
		local r = api("https://api.gog.com/products/" .. game.id .. "?expand=downloads")
		local pick
		for _, inst in ipairs(r and r.downloads and r.downloads.installers or {}) do
			if inst.os == "windows" and (not pick or inst.language == "en") then pick = inst end
		end
		if not pick then error("GOG has no Windows installer for this game") end

		local names, setup = {}, nil
		for i, f in ipairs(pick.files) do
			local part = ("Downloading %d of %d"):format(i, #pick.files)
			-- links expire, so each is asked for right before its download
			local link = api(f.downlink)
			if not link or not link.downlink then error("GOG didn't give a download link") end
			local sums = link.checksum and link.checksum ~= "" and Http_Get(link.checksum) or ""
			local name = sums:match('<file[^>]-name="([^"]+)"') or url_file(link.downlink)
			local path, err = Http_Download(link.downlink, name, exact_size(sums), part)
			if not path then error(err) end
			local md5 = sums:match('<file[^>]-md5="(%x+)"')
			if md5 then
				local got, why = File_Md5(name, "Checking " .. i .. " of " .. #pick.files)
				if not got then error(why) end
				if got ~= md5:lower() then
					File_Delete(name)
					error("The download of " .. name .. " is damaged. Try again.")
				end
			else
				Log("GOG gave no checksum for " .. name)
			end
			names[#names + 1] = name
			if name:lower():match("%.exe$") then setup = setup or name end
		end
		if not setup then error("GOG's download has no installer in it") end

		local dir = Path_Join(root, (game.title:gsub('[<>:"/\\|%?%*%c]', ""):gsub("[%. ]+$", "")))
		local code, err = Run_Installer(setup, '/SILENT /SP- /SUPPRESSMSGBOXES /NORESTART /DIR="' .. dir .. '"', "Installing")
		if not code then error(err) end
		if code ~= 0 then error("The installer stopped (code " .. code .. ")") end
		if Prop("keep_installers") ~= "1" then
			for _, n in ipairs(names) do File_Delete(n) end
		end
	end,
}
