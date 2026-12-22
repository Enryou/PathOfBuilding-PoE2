-- Character import from a Path of Exile account, through PoB's own importer (src/Classes/ImportTab.lua).
-- The daemon has no network: the web server signs in, downloads GET /character/poe2/<name> and passes
-- the response text here as args.character.
local ctx = ...
local dkjson = require("dkjson")

local MAX_CHARACTER = 4 * 1024 * 1024

local function flag(args, key, default)
	local v = args[key]
	if v == nil then return default end
	if type(v) ~= "boolean" then error(key .. " must be true or false", 0) end
	return v
end

local function describe()
	local spec = build.spec
	local asc = spec.curAscendClassName
	return string.format("%s%s level %d", spec.curClassName or "?",
		(asc and asc ~= "None") and (" " .. asc) or "", build.characterLevel or 0)
end

-- args: character = API response text; tree, items (what to import, default both); newBuild (default true);
-- clearJewels, clearItems, clearSkills (default true), ignoreWeaponSwap (default false): PoB's import checkboxes.
ctx.register("importCharacter", function(args)
	if type(args.character) ~= "string" then error("character data missing (the web server downloads it)", 0) end
	if #args.character > MAX_CHARACTER then error("character data is too large", 0) end
	local tree, items = flag(args, "tree", true), flag(args, "items", true)
	if not tree and not items then error("choose the passive tree, the items and skills, or both", 0) end
	local opts = {
		newBuild = flag(args, "newBuild", true),
		clearJewels = flag(args, "clearJewels", true),
		clearItems = flag(args, "clearItems", true),
		clearSkills = flag(args, "clearSkills", true),
		ignoreWeaponSwap = flag(args, "ignoreWeaponSwap", false),
	}
	local ok, data = pcall(dkjson.decode, args.character)
	local char = ok and type(data) == "table" and data.character
	-- The fields PoB's importer indexes without checking (ImportTab.lua:939, :1121).
	if type(char) ~= "table" or type(char.name) ~= "string" or type(char.level) ~= "number"
		or type(char.passives) ~= "table" or type(char.equipment) ~= "table" or type(char.jewels) ~= "table" then
		error("not a character from the Path of Exile API", 0)
	end
	local name = ctx.trim(char.name)
	if name == "" or #name > 100 or name:find("%c") then error("unexpected character name in the API response", 0) end

	if opts.newBuild then loadBuildFromXML(nil, name) end
	local tab = build.importTab
	tab.controls.charImportTreeClearJewels.state = opts.clearJewels
	tab.controls.charImportItemsClearItems.state = opts.clearItems
	tab.controls.charImportItemsClearSkills.state = opts.clearSkills
	tab.controls.charImportItemsIgnoreWeaponSwap.state = opts.ignoreWeaponSwap
	local messages = {}
	local function run(fn)
		tab.charImportStatus = nil
		local first = #messages + 1
		-- PoB lists unrecognised gems only in a popup, which the daemon has no screen for: keep its text.
		local openPopup = main.OpenMessagePopup
		main.OpenMessagePopup = function(_, _, msg) messages[#messages + 1] = StripEscapes(tostring(msg)) end
		local ok, err = pcall(fn, tab, char)
		main.OpenMessagePopup = openPopup
		if not ok then error(err, 0) end
		-- PoB colour codes (^7, ^xRRGGBB) are for its own UI.
		if type(tab.charImportStatus) == "string" then
			table.insert(messages, first, StripEscapes(tab.charImportStatus))
		end
	end
	if tree then run(tab.ImportPassiveTreeAndJewels) end
	-- As PoB's own import does between the two steps (ImportTab.lua:335): the item import reads the
	-- weapon set count from the calculated tree.
	if tree and items then build.calcsTab:BuildOutput() end
	if items then run(tab.ImportItemsAndSkills) end
	ctx.recalc()
	return { name = name, newBuild = opts.newBuild, messages = messages },
		string.format("Imported character %s (%s)%s", name, describe(), opts.newBuild and " into a new build" or "")
end, { mutates = true })

-- The account API names classes by internal id ("Duelist2"); PoB's tree maps them (src/Classes/PassiveTree.lua:129).
ctx.register("ascendancyNames", function()
	local names = {}
	for id, m in pairs(build.latestTree.internalAscendNameMap) do
		names[id] = { class = m.class.name, ascendancy = m.ascendClass.name }
	end
	return { names = names }
end)
