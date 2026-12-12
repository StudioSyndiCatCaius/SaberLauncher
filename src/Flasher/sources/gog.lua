-- GOG: your GOG library (online, once logged in) plus the GOG games installed on this PC.
-- Login uses GOG Galaxy's public OAuth client: "Log in" opens GOG in the browser; after signing
-- in, copy the address of the page you land on (it contains ?code=...) into "Login code" and
-- press "Finish login". Tokens are stored encrypted for your Windows user.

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

-- Games installed on this PC: goggame-<id>.info files in the games folder + GOG's registry entries.
local function local_installs()
	local found = {}
	local function from_info(dir)
		for _, f in ipairs(Dir_List(dir)) do
			local id = (not f.dir) and f.name:match("^goggame%-(%d+)%.info$")
			if id then
				local info = Json_Decode(File_Read(Path_Join(dir, f.name)) or "")
				if info then
					local g = { id = id, title = info.name, path = dir, platform = "pc" }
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
			if path and Dir_Exists(path) and not found[id] then
				found[id] = {
					id = id,
					title = Reg_Read(key, "gameName") or id,
					path = path,
					exe = Reg_Read(key, "exeFile"),
					args = Reg_Read(key, "launchParam"),
					platform = "pc",
				}
			end
		end
	end
	return found
end

return {
	name = "GOG",
	description = "Your GOG library and the GOG games installed on this PC. Log in to list everything you own; without logging in, only installed games are listed.",

	properties = {
		{ key = "account", label = "Account", type = "info" },
		{ key = "login_code", label = "Login code", hint = "After \"Log in\": paste the address of the page GOG lands on (or just its code=...)." },
		{ key = "games_dir", label = "GOG games folder", type = "folder", default = "C:\\GOG Games", hint = "Installed games are found here (goggame-*.info files)." },
		{ key = "use_registry", label = "Also check GOG Galaxy's registry", type = "bool", default = true },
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

	-- Box art, logo and icon from GOG's games database when the game is added to My Configs.
	details = function(self, game)
		local body = Http_Get("https://gamesdb.gog.com/platforms/gog/external_releases/" .. game.id)
		local r = body and Json_Decode(body)
		if not r or not r.game then return nil end
		local g = r.game
		local function img(x)
			if type(x) ~= "table" or not x.url_format then return nil end
			return (x.url_format:gsub("{formatter}", ""):gsub("{ext}", "png"))
		end
		local out = {
			cover = img(g.vertical_cover),
			logo = img(g.logo),
			icon = img(g.square_icon) or img(g.icon),
		}
		if type(g.summary) == "table" then out.description = g.summary["*"] or g.summary["en-US"] end
		if type(g.first_release_date) == "string" then out.year = g.first_release_date:sub(1, 4) end
		if type(g.genres) == "table" then
			local tags = {}
			for _, genre in ipairs(g.genres) do
				local n = type(genre.name) == "table" and (genre.name["*"] or genre.name["en-US"]) or nil
				if n then tags[#tags + 1] = n end
			end
			if #tags > 0 then out.tags = tags end
		end
		return out
	end,
}
