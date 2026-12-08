-- Configuration tab: option list, set/reset values, custom modifier blocks.
local ctx = ...

-- The same cached table ConfigTab builds its controls from (src/Classes/ConfigTab.lua:13).
local varList = require("Modules.ConfigOptions")

local NUMBER_TYPES = { count = true, countAllowZero = true, integer = true, float = true }
local MAX_CUSTOM_MODS = 20000

local function plain(s) return StripEscapes(tostring(s or "")) end

local function configSet()
	local ct = build.configTab
	-- Always go through configSets: ct.input is re-aliased by SetActiveConfigSet (ConfigTab.lua:1418).
	return ct.configSets[ct.activeConfigSetId]
end

-- Value a fresh config tab gives the option (ConfigTab.lua:715-721).
local function constructorDefault(vd)
	if vd.defaultIndex then return vd.list[vd.defaultIndex].val end
	return vd.defaultState
end

local function isNonDefault(var)
	local cur = configSet().input[var]
	return cur ~= nil and cur ~= build.configTab:GetDefaultState(var, type(cur))
end

local function displayValue(vd, v)
	if v == nil then return "default" end
	if vd.type == "check" then return v and "yes" or "no" end
	if vd.type == "list" then
		for _, item in ipairs(vd.list) do
			if item.val == v then return plain(item.label or item.val) end
		end
	end
	return tostring(v)
end

-- Lines of a custom modifier block that PoB silently drops (same parsing as ConfigTab.lua:1200-1215).
local function unsupportedLines(text)
	local bad = {}
	for line in (text or ""):gmatch("([^\n]*)\n?") do
		local stripped = ctx.trim(StripEscapes(line))
		if stripped ~= "" then
			local mods, extra = modLib.parseMod(stripped)
			if not mods or extra then bad[#bad + 1] = stripped end
		end
	end
	return bad
end

-- Find the varList row for a var name (exact, then case-insensitive, then unique label match).
local function findVar(name)
	if type(name) ~= "string" or name == "" then error("var must be a config option name, e.g. 'conditionEnemyShocked'", 0) end
	for _, vd in ipairs(varList) do
		if vd.var == name then return vd end
	end
	local want = name:lower():gsub("[:?%s]+$", "")
	local byLabel, near = {}, {}
	for _, vd in ipairs(varList) do
		if vd.var then
			if vd.var:lower() == want then return vd end
			local label = plain(vd.label):lower():gsub("[:?%s]+$", "")
			if label == want then byLabel[#byLabel + 1] = vd end
			if (label:find(want, 1, true) or vd.var:lower():find(want, 1, true)) and #near < 10 then
				near[#near + 1] = vd.var .. " (" .. plain(vd.label) .. ")"
			end
		end
	end
	if #byLabel == 1 then return byLabel[1] end
	error("unknown config option '" .. name .. "'" .. (#near > 0 and ("; did you mean: " .. table.concat(near, ", ")) or "; use configOptions to list them"), 0)
end

local function coerce(vd, value)
	if value == nil then return constructorDefault(vd) end
	if vd.type == "check" then
		if type(value) == "boolean" then return value end
		local s = tostring(value):lower()
		if s == "true" or s == "yes" or s == "on" or s == "1" then return true end
		if s == "false" or s == "no" or s == "off" or s == "0" then return false end
		error(vd.var .. " is a checkbox: use true or false", 0)
	elseif NUMBER_TYPES[vd.type] then
		if value == "" then return constructorDefault(vd) end
		local n = tonumber(value)
		-- Mirror the edit box filters (ConfigTab.lua:315): count "%D", integer/countAllowZero "^%-%d", float "^%d.".
		local wholeNeeded = vd.type ~= "float"
		local negativeOk = vd.type == "integer" or vd.type == "countAllowZero"
		if not n or n ~= n or n == math.huge or n == -math.huge
			or (wholeNeeded and n % 1 ~= 0) or (not negativeOk and n < 0) then
			error(string.format("%s needs %s%s number (or null to reset)", vd.var,
				negativeOk and "a" or "a non-negative", wholeNeeded and " whole" or ""), 0)
		end
		return n
	elseif vd.type == "list" then
		for _, item in ipairs(vd.list) do
			if item.val == value then return item.val end
		end
		local s = tostring(value):lower()
		for _, item in ipairs(vd.list) do
			if tostring(item.val):lower() == s or plain(item.label or item.val):lower() == s then return item.val end
		end
		local choices = {}
		for i, item in ipairs(vd.list) do choices[i] = tostring(item.val) .. " (" .. plain(item.label or item.val) .. ")" end
		error("invalid value '" .. tostring(value) .. "' for " .. vd.var .. "; choose one of: " .. table.concat(choices, ", "), 0)
	end
	error(vd.var .. " has unsupported type " .. tostring(vd.type), 0)
end

local function applyConfig(vd, newValue)
	local input = configSet().input
	if input[vd.var] == newValue then return nil, false end
	input[vd.var] = newValue
	-- BuildModList is what makes the calcs see the new value; buildFlag alone does nothing (map_4 recipe 2).
	build.configTab:BuildModList()
	build.buildFlag = true
	return { var = vd.var, value = newValue }, "Config: " .. plain(vd.label):gsub(":$", "") .. " → " .. displayValue(vd, newValue)
end

---------------------------------------------------------------- read-only option list
ctx.register("configOptions", function(args)
	local ct = build.configTab
	local set = configSet()
	local all = args.all == true
	local sections, current = {}, nil
	local si, k = 0, 0
	for idx, vd in ipairs(varList) do
		if vd.section then
			si, k = si + 1, 0
			current = { name = vd.section, rows = {} }
			sections[#sections + 1] = current
		else
			k = k + 1
			-- Each non-section row has exactly one control, appended in order to its section's
			-- varControlList (ConfigTab.lua:843-851). Its visibility closures are the only gate logic.
			local control = ct.sectionList[si].varControlList[k]
			local shown = control:IsShown() and true or false
			local row = { idx = idx, label = plain(vd.label), shown = shown }
			if vd.var then
				row.var = vd.var
				row.type = vd.type
				row.value = set.input[vd.var]
				row.placeholder = set.placeholder[vd.var]
				row.default = ct:GetDefaultState(vd.var, type(row.value))
				-- Red border = set to a non-default value whose condition isn't met (ConfigTab.lua:737-743).
				row.invalid = control.borderFunc and select(1, control.borderFunc()) == 0.753 or false
				if vd.type == "list" then
					row.list = {}
					for i, item in ipairs(vd.list) do row.list[i] = { val = item.val, label = plain(item.label or item.val) } end
				end
			end
			if type(vd.tooltip) == "string" then
				row.tooltip = plain(vd.tooltip)
			elseif type(vd.tooltip) == "function" then
				local ok, text = pcall(vd.tooltip, ct.modList, build)
				if ok and type(text) == "string" then row.tooltip = plain(text) end
			end
			-- The duplicate var at ConfigOptions.lua:1669/1672 means two rows can share a var: key rows by idx.
			if all or shown or (vd.var and isNonDefault(vd.var)) then
				current.rows[#current.rows + 1] = row
			end
		end
	end
	local list = {}
	for _, s in ipairs(sections) do
		if #s.rows > 0 then list[#list + 1] = s end
	end
	return { rev = ctx.rev, all = all, sections = list }
end)

---------------------------------------------------------------- state
ctx.provideState("config", function()
	local ct = build.configTab
	local set = configSet()
	local nonDefault, seen = {}, {}
	for _, vd in ipairs(varList) do
		if vd.var and not seen[vd.var] and isNonDefault(vd.var) then
			seen[vd.var] = true
			nonDefault[#nonDefault + 1] = { var = vd.var, label = plain(vd.label):gsub(":$", ""), value = set.input[vd.var] }
		end
	end
	local blocks = {}
	for i, b in ipairs(set.customModsList or {}) do
		blocks[i] = { title = b.title or ("Group " .. i), enabled = b.enabled ~= false, text = b.text or "", unsupported = unsupportedLines(b.text) }
	end
	return {
		nonDefault = nonDefault,
		customMods = blocks,
		activeConfigSet = { id = ct.activeConfigSetId, title = set.title or "Default" },
	}
end)

---------------------------------------------------------------- mutations
ctx.register("setConfig", function(args)
	local vd = findVar(args.var)
	return applyConfig(vd, coerce(vd, args.value))
end, { mutates = true })

ctx.register("resetConfig", function(args)
	local vd = findVar(args.var)
	return applyConfig(vd, constructorDefault(vd))
end, { mutates = true })

ctx.register("setCustomMods", function(args)
	if type(args.text) ~= "string" then error("text must be a string (one modifier per line)", 0) end
	if #args.text > MAX_CUSTOM_MODS then error("text is too long (max " .. MAX_CUSTOM_MODS .. " characters)", 0) end
	local text = args.text:gsub("\r\n?", "\n")
	ctx.checkLines(text, "custom modifier text")
	local list = configSet().customModsList
	local bi = tonumber(args.block or 1)
	if not bi or not list[bi] then
		error("unknown custom modifier block " .. tostring(args.block) .. "; there are " .. #list .. " (1-" .. #list .. ")", 0)
	end
	local block = list[bi]
	local unsupported = unsupportedLines(text)
	if block.text == text then return nil, false end
	block.text = text
	build.configTab:BuildModList()
	build.buildFlag = true
	local count = 0
	for line in text:gmatch("[^\n]+") do
		if line:match("%S") then count = count + 1 end
	end
	local summary = string.format("Custom modifiers%s: %d line%s", #list > 1 and (" (" .. (block.title or bi) .. ")") or "",
		count, count == 1 and "" or "s")
	if #unsupported > 0 then summary = summary .. string.format(" (%d unsupported)", #unsupported) end
	return { block = bi, lines = count, unsupported = unsupported }, summary
end, { mutates = true })
