-- Controller support of Steam games, from Steam's store ("full", "partial" or "none").
local M = {}

local FULL, PARTIAL = 28, 18 -- store categories
local BATCH = 50
local KEEP = 30 * 24 * 3600 -- games gain controller support with updates: ask again after a month

local function ask(ids)
	local list = {}
	for i, id in ipairs(ids) do list[i] = { appid = math.tointeger(tonumber(id)) } end
	local request = Json_Encode({
		ids = list,
		context = { language = "english", country_code = "US" },
		data_request = { include_basic_info = false },
	})
	local body, status = Http_Get("https://api.steampowered.com/IStoreBrowseService/GetItems/v1/?input_json=" .. Url_Encode(request))
	local r = body and status == 200 and Json_Decode(body)
	if not r or not r.response then return nil end
	local out = {}
	for _, item in ipairs(r.response.store_items or {}) do
		-- games gone from the store come back without categories: not known, rather than "none"
		if item.success == 1 and item.appid and item.categories then
			local pad = "none"
			for _, c in ipairs(item.categories.controller_categoryids or {}) do
				if c == FULL then
					pad = "full"
				elseif c == PARTIAL and pad ~= "full" then
					pad = "partial"
				end
			end
			out[tostring(item.appid)] = pad
		end
	end
	return out
end

-- One game, not remembered (details() results are). nil = not known
function M.one(id)
	local r = id and tonumber(id) and ask({ id })
	return r and r[tostring(id)] or nil
end

-- Many app ids -> { [id] = "full" | "partial" | "none" }; answers are kept in the source's cache.
function M.many(ids)
	local old = Json_Decode(Cache_Read("controllers.json") or "{}") or {}
	local now, new, missing = os.time(), {}, {}
	for _, id in ipairs(ids) do
		local o = old[id]
		new[id] = o
		if not o or now - (o.at or 0) > KEEP then missing[#missing + 1] = id end
	end
	for i = 1, #missing, BATCH do
		local part = table.move(missing, i, math.min(i + BATCH - 1, #missing), 1, {})
		local got = ask(part)
		if not got then
			Log("Steam's store didn't answer: controller support is missing for some games")
			break
		end
		for _, id in ipairs(part) do new[id] = { pad = got[id] or "", at = now } end
	end
	Cache_Write("controllers.json", Json_Encode(new))
	local out = {}
	for id, o in pairs(new) do
		if o.pad ~= "" then out[id] = o.pad end
	end
	return out
end

return M
