-- Items subsystem: equipped slots, adding/editing/removing items, unique/base search and item comparison.
local ctx = ...

-- Slots listed in state even when empty.
local ALWAYS = {}
for _, name in ipairs({ "Weapon 1", "Weapon 2", "Helmet", "Body Armour", "Gloves", "Boots", "Amulet", "Ring 1", "Ring 2",
	"Belt", "Charm 1", "Charm 2", "Charm 3", "Flask 1", "Flask 2" }) do
	ALWAYS[name] = true
end

local function plain(s)
	return (s:gsub("%^x%x%x%x%x%x%x", ""):gsub("%^%d", ""))
end

local function nameOf(item)
	return item.title or item.name
end

local function slotDisplay(slot)
	if slot.nodeId then return slot.slotName .. " (" .. slot.label .. ")" end
	return slot.slotName
end

-- Weapon set the calc actually uses. It follows the main socket group, not only the I/II toggle
-- (SkillsTab.lua:1398 GetSocketGroupWeaponSet), so prefer it over useSecondWeaponSet.
local function envWeaponSet(it)
	local env = build.calcsTab.mainEnv
	return env and env.weaponSet or (it.activeItemSet.useSecondWeaponSet and 2 or 1)
end

-- Whether a slot can currently hold an item that matters. Call it:UpdateSockets() first:
-- tree sockets report inactive=nil until then (ItemsTab.lua:1740).
local function isActive(it, slot)
	if slot.nodeId then return not slot.inactive end
	if slot.parentSlot then
		-- Item jewel sockets: slot.inactive is only refreshed by Populate (ItemSlotControl.lua:139), so derive it.
		local parentItem = it.items[slot.parentSlot.selItemId]
		local n = tonumber(slot.slotName:match("(%d+)$"))
		return parentItem ~= nil and (parentItem.jewelSocketCount or 0) >= n
	end
	return slot.weaponSet ~= nil or slot:IsShown() -- hidden: Ring 3 without AdditionalRingSlot
end

-- Slots this item could go in, in display order. forAuto restricts weapon slots to the set the calc uses,
-- like the item tooltip's compare list (ItemsTab.lua:4441).
local function eligibleSlots(it, item, forAuto)
	local ws = forAuto and envWeaponSet(it)
	local list = {}
	for _, slot in ipairs(it.orderedSlots) do
		if it:IsItemValidForSlot(item, slot.slotName) and isActive(it, slot)
			and (not forAuto or not slot.weaponSet or slot.weaponSet == ws) then
			list[#list + 1] = slot
		end
	end
	return list
end

local function slotNames(list)
	local names = {}
	for i, slot in ipairs(list) do names[i] = slot.slotName end
	return #names > 0 and table.concat(names, ", ") or "none"
end

-- Case-insensitive slot name lookup; a bare number means a tree socket node id.
local function findSlot(it, name)
	if type(name) == "number" then name = "Jewel " .. name end
	if type(name) ~= "string" then return nil end
	local want = name:lower():gsub("^%s+", ""):gsub("%s+$", "")
	for slotName, slot in pairs(it.slots) do
		if slotName:lower() == want then return slot end
	end
end

-- Explicit slot (validated) or the first empty eligible slot, else the first eligible one.
local function pickSlot(it, item, slotArg)
	if slotArg ~= nil and slotArg ~= "" and slotArg ~= "auto" then
		local slot = findSlot(it, slotArg)
		if slot and it:IsItemValidForSlot(item, slot.slotName) and isActive(it, slot) then return slot end
		error(("%s can't go in slot '%s'. Valid slots: %s"):format(nameOf(item), tostring(slotArg), slotNames(eligibleSlots(it, item))), 0)
	end
	local list = eligibleSlots(it, item, true)
	for _, slot in ipairs(list) do
		if slot.selItemId == 0 then return slot end
	end
	if not list[1] then error(("No usable slot for %s (%s)"):format(nameOf(item), tostring(item.type)), 0) end
	return list[1]
end

local function getItem(it, id)
	local item = it.items[tonumber(id) or -1]
	if not item then error(("No item with id %s"):format(tostring(id)), 0) end
	return item
end

-- Parse pasted item text. PoB treats text without a 'Rarity:' line as a unique in wiki format
-- ('Title\nBase\n...', Item.lua:478), so text starting with a bare base name is made a rare instead.
local function parseRaw(raw)
	if type(raw) ~= "string" or not raw:match("%S") then error("raw item text is required", 0) end
	local note
	if not ("\n" .. raw):match("\n%s*Rarity:") then
		local first = raw:match("^%s*([^\r\n]*%S)")
		-- data.itemBases is keyed by metadata path since the 1.0 export; look bases up by display name.
		if data.getItemBase(first) then
			raw = "Rarity: RARE\nNew Item\n" .. raw
			note = "no Rarity line: parsed as a rare"
		end
	end
	local item = new("Item"):Item(raw)
	if not item.base then
		-- The base is the line after the Rarity line for normal/magic items, the one after the name otherwise.
		local r = 0
		for i, line in ipairs(item.rawLines) do
			if line:match("^Rarity:") then r = i break end
		end
		local guess = item.rawLines[r + ((item.rarity == "NORMAL" or item.rarity == "MAGIC") and 1 or 2)]
		error(("Unknown base type%s. Use a PoE2 base name (searchBases can look one up)"):format(
			guess and (" '" .. guess .. "'") or ""), 0)
	end
	if not note and not ("\n" .. raw):match("\n%s*Rarity:") and not main.uniqueDB.list[item.name] then
		note = "no Rarity line: parsed as a unique"
	end
	return item, note
end

local function uniqueNames()
	while main.uniqueDB.loading do ctx.frame() end -- loaded by a coroutine on OnFrame (Main.lua:291)
	local names = {}
	for name in pairs(main.uniqueDB.list) do names[#names + 1] = name end
	table.sort(names)
	return names
end

-- Match by full 'Title, Base', then title, then a single substring match.
local function findUnique(query)
	if type(query) ~= "string" or not query:match("%S") then error("unique name is required", 0) end
	local q = query:lower()
	local byTitle, bySub = {}, {}
	for _, name in ipairs(uniqueNames()) do
		local u = main.uniqueDB.list[name]
		if name:lower() == q then return u end
		if u.title and u.title:lower() == q then byTitle[#byTitle + 1] = name end
		if name:lower():find(q, 1, true) then bySub[#bySub + 1] = name end
	end
	local hits = #byTitle > 0 and byTitle or bySub
	if #hits == 1 then return main.uniqueDB.list[hits[1]] end
	if #hits == 0 then error(("No unique matching '%s'"):format(query), 0) end
	local shown = {}
	for i = 1, math.min(#hits, 10) do shown[i] = hits[i] end
	error(("'%s' matches %d uniques: %s%s"):format(query, #hits, table.concat(shown, "; "), #hits > 10 and "; ..." or ""), 0)
end

-- A fresh copy of a unique DB entry (never touch the shared DB item), with an optional variant.
local function makeUnique(dbItem, variant)
	local item = new("Item"):Item(dbItem.raw)
	if variant ~= nil and variant ~= "" then
		if not item.variantList then error(nameOf(item) .. " has no variants", 0) end
		if item:HasVariantGroups() then error(nameOf(item) .. " uses variant groups, which equipUnique can't select yet", 0) end
		local idx = tonumber(variant)
		if not idx then
			for i, v in ipairs(item.variantList) do
				if v:lower() == tostring(variant):lower() then idx = i end
			end
		end
		if not idx or not item.variantList[idx] then
			local opts = {}
			for i, v in ipairs(item.variantList) do opts[i] = i .. "=" .. v end
			error(("Unknown variant '%s' for %s. Variants: %s"):format(tostring(variant), nameOf(item), table.concat(opts, ", ")), 0)
		end
		item.variant = idx
		item:BuildAndParseRaw()
	end
	item:NormaliseQuality()
	return item
end

-- Candidate item from {raw} or {name[, variant]} (unique DB).
local function candidateFromArgs(args)
	if args.raw ~= nil and args.raw ~= "" then
		local item, note = parseRaw(args.raw)
		item:NormaliseQuality()
		return item, note
	end
	if args.name ~= nil then return makeUnique(findUnique(args.name), args.variant) end
	error("pass raw (item text) or name (a unique)", 0)
end

-- PopulateSlots silently clears selections that became invalid (e.g. a shield after equipping a bow,
-- ItemSlotControl.lua:134). Returns a summary suffix naming them.
local function finish(it)
	local before = {}
	for name, slot in pairs(it.slots) do before[name] = slot.selItemId end
	it:PopulateSlots()
	it:AddUndoState()
	build.buildFlag = true
	local lost = {}
	for _, slot in ipairs(it.orderedSlots) do
		local old = before[slot.slotName]
		if old ~= 0 and slot.selItemId ~= old and it.items[old] then
			lost[#lost + 1] = nameOf(it.items[old]) .. " from " .. slotDisplay(slot)
		end
	end
	return #lost > 0 and ("; unequipped " .. table.concat(lost, ", ")) or ""
end

local function equipNew(it, item, slot, note)
	local old = it.items[slot.selItemId]
	it:AddItem(item, true)
	slot:SetSelItemId(item.id)
	local suffix = finish(it)
	local summary = ("Equipped %s in %s%s%s%s"):format(nameOf(item), slotDisplay(slot),
		old and (" (replacing " .. nameOf(old) .. ")") or "", suffix, note and (" [" .. note .. "]") or "")
	return { id = item.id, slot = slot.slotName }, summary
end

---------------------------------------------------------------- state

local function modLines(item)
	local out = {}
	-- Tooltip order (ItemsTab.lua:4048). Rune lines also carry enchant=true, so the list decides the section.
	for _, sec in ipairs({ { "enchantModLines", "enchant" }, { "runeModLines", "rune" },
		{ "implicitModLines", "implicit" }, { "explicitModLines", "explicit" } }) do
		for _, ml in ipairs(item[sec[1]] or {}) do
			local text = item:GetModLineVariantCount(ml) > 0 and itemLib.formatModLine(ml) -- nil: zero-value line
			if text then
				out[#out + 1] = { text = plain(text), section = sec[2], crafted = ml.crafted or nil, fractured = ml.fractured or nil,
					desecrated = ml.desecrated or nil, mutated = ml.mutated or nil, unsupported = ml.extra ~= nil or nil }
			end
		end
	end
	return out
end

local function itemInfo(item)
	return { id = item.id, name = item.name, title = item.title, baseName = item.baseName, rarity = item.rarity, type = item.type,
		quality = item.quality, levelReq = item.requirements and item.requirements.level, lines = modLines(item) }
end

ctx.provideState("items", function()
	local it = build.itemsTab
	it:UpdateSockets()
	local ws = envWeaponSet(it)
	local useSecond = it.activeItemSet.useSecondWeaponSet and true or false
	local slots, held = {}, {}
	for _, slot in ipairs(it.orderedSlots) do
		local item = it.items[slot.selItemId]
		local name = slot.slotName
		local active = isActive(it, slot)
		local listed
		if ALWAYS[name] or item then
			listed = true
		elseif slot.weaponSet == 2 and not slot.parentSlot then
			listed = useSecond or ws == 2
		elseif name:match("^Arm %d") or name:match("^Leg %d") then
			listed = false -- always "shown" in PoB but only used by Transcendent limbs; listed when occupied
		else
			listed = active
		end
		if listed then
			local row = { slot = name, label = slot.label, weaponSet = slot.weaponSet, nodeId = slot.nodeId,
				parent = slot.parentSlot and slot.parentSlot.slotName, inactive = (not active) or nil }
			if item then
				row.item = itemInfo(item)
				held[item.id] = true
			end
			slots[#slots + 1] = row
		end
	end
	local unequipped = {}
	for _, id in ipairs(it.itemOrderList) do
		local item = it.items[id]
		if item and not held[id] then
			unequipped[#unequipped + 1] = { id = id, name = item.name, rarity = item.rarity, type = item.type }
		end
	end
	return { weaponSet = ws, useSecondWeaponSet = useSecond, slots = slots, unequipped = unequipped }
end)

---------------------------------------------------------------- mutating commands

ctx.register("equipItem", function(args)
	local it = build.itemsTab
	it:UpdateSockets()
	local item, note = parseRaw(args.raw)
	item:NormaliseQuality() -- as drag/drop and the DB list do (ItemSlotControl.lua:157)
	return equipNew(it, item, pickSlot(it, item, args.slot), note)
end, { mutates = true })

ctx.register("equipUnique", function(args)
	local it = build.itemsTab
	it:UpdateSockets()
	local item = makeUnique(findUnique(args.name), args.variant)
	local note = args.variant ~= nil and args.variant ~= "" and ("variant " .. item.variantList[item.variant]) or nil
	return equipNew(it, item, pickSlot(it, item, args.slot), note)
end, { mutates = true })

ctx.register("equipExisting", function(args)
	local it = build.itemsTab
	it:UpdateSockets()
	local item = getItem(it, args.id)
	local slot = pickSlot(it, item, args.slot)
	if slot.selItemId == item.id then return nil, false end
	-- Move rather than duplicate: clear any other slot holding this item.
	local from = {}
	for _, other in ipairs(it.orderedSlots) do
		if other.selItemId == item.id then
			other:SetSelItemId(0)
			from[#from + 1] = slotDisplay(other)
		end
	end
	local old = it.items[slot.selItemId]
	slot:SetSelItemId(item.id)
	local suffix = finish(it)
	return { id = item.id, slot = slot.slotName }, ("%s %s %s %s%s%s"):format(#from > 0 and "Moved" or "Equipped", nameOf(item),
		#from > 0 and ("from " .. table.concat(from, ", ") .. " to") or "in", slotDisplay(slot),
		old and (" (replacing " .. nameOf(old) .. ")") or "", suffix)
end, { mutates = true })

ctx.register("unequip", function(args)
	local it = build.itemsTab
	local slot = findSlot(it, args.slot)
	if not slot then error(("Unknown slot '%s'"):format(tostring(args.slot)), 0) end
	local old = it.items[slot.selItemId]
	if not old then return nil, false end
	slot:SetSelItemId(0)
	local suffix = finish(it)
	return { slot = slot.slotName }, ("Unequipped %s from %s%s"):format(nameOf(old), slotDisplay(slot), suffix)
end, { mutates = true })

ctx.register("deleteItem", function(args)
	local it = build.itemsTab
	local item = getItem(it, args.id)
	local from = {}
	for _, slot in ipairs(it.orderedSlots) do
		if slot.selItemId == item.id then from[#from + 1] = slotDisplay(slot) end
	end
	it:DeleteItem(item) -- clears every slot/item set/spec.jewels entry; PopulateSlots + AddUndoState inside
	build.buildFlag = true -- DeleteItem only sets it when the item was equipped (ItemsTab.lua:1860)
	return { id = item.id }, ("Deleted %s%s"):format(nameOf(item), #from > 0 and (" from " .. table.concat(from, ", ")) or "")
end, { mutates = true })

ctx.register("replaceItem", function(args)
	local it = build.itemsTab
	local old = getItem(it, args.id)
	local item, note = parseRaw(args.raw)
	if item:BuildRaw() == old:BuildRaw() then return nil, false end
	-- In place, like Edit Item Text -> Save (ItemsTab.lua:2891): same id keeps the slots; no quality normalising.
	item.id = old.id
	it:AddItem(item, true)
	local suffix = finish(it)
	local what = nameOf(item) == nameOf(old) and nameOf(item) or (nameOf(old) .. " -> " .. nameOf(item))
	return { id = item.id }, ("Edited %s%s%s"):format(what, suffix, note and (" [" .. note .. "]") or "")
end, { mutates = true })

ctx.register("setWeaponSwap", function(args)
	local it = build.itemsTab
	local v = args.useSecond
	if v == 2 or v == "2" or v == "II" then v = true elseif v == 1 or v == "1" or v == "I" then v = false end
	if type(v) ~= "boolean" then error("useSecond must be true/false (or 1/2)", 0) end
	if (it.activeItemSet.useSecondWeaponSet and true or false) == v then return nil, false end
	it.activeItemSet.useSecondWeaponSet = v
	it:AddUndoState()
	build.buildFlag = true
	return { useSecondWeaponSet = v }, "Switched to weapon set " .. (v and "II" or "I")
end, { mutates = true })

---------------------------------------------------------------- read-only commands

-- Mirrors buildMode:CompareStatList (Build.lua:2585). before/after are scaled like diff (x100 for pc, x100-100 for mod).
local function diffList(statList, actor, base, new)
	local res = {}
	for _, sd in ipairs(statList) do
		if sd.stat and (not sd.flag or actor.mainSkill.activeEffect.statSet.skillFlags[sd.flag]) and not sd.childStat and sd.stat ~= "SkillDPS" then
			local v1, v2 = new[sd.stat] or 0, base[sd.stat] or 0
			local diff = v1 - v2
			if sd.stat == "FullDPS" and not new[sd.stat] then diff = 0 end
			if (diff > 0.001 or diff < -0.001) and (not sd.condFunc or sd.condFunc(v1, new) or sd.condFunc(v2, base)) then
				local scale = (sd.pc or sd.mod) and 100 or 1
				local offset = sd.mod and -100 or 0
				res[#res + 1] = { stat = sd.stat, label = sd.label, before = v2 * scale + offset, after = v1 * scale + offset,
					diff = diff * scale, fmt = sd.fmt, better = (sd.lowerIsBetter and diff < 0) or (not sd.lowerIsBetter and diff > 0),
					pct = (sd.compPercent and v1 ~= 0 and v2 ~= 0) and (v1 / v2 * 100 - 100) or nil }
			end
		end
	end
	return res
end

-- Player (and minion, when the main skill has one) diff rows between two misc-calculator outputs.
-- Shared with skills.lua via ctx; resolve it at call time (modules load in order).
-- No out.Minion (e.g. the minion gem itself disabled) means the minion is gone: diff against all-zero
-- stats (zero rather than nil so condFuncs like `v ~= o.TotalDPS` don't add duplicate DPS rows).
local ZERO_OUTPUT = setmetatable({}, { __index = function() return 0 end })
function ctx.statDiff(base, out)
	local env = build.calcsTab.mainEnv
	local minion
	if env.player.mainSkill.minion and base.Minion then
		minion = diffList(build.minionDisplayStats, env.minion, base.Minion, out.Minion or ZERO_OUTPUT)
	end
	return diffList(build.displayStats, env.player, base, out), minion
end

ctx.register("compareItem", function(args)
	local it = build.itemsTab
	it:UpdateSockets()
	local item = candidateFromArgs(args)
	local slots
	if args.slot ~= nil and args.slot ~= "" and args.slot ~= "auto" then
		slots = { pickSlot(it, item, args.slot) }
	else
		slots = eligibleSlots(it, item, true)
		if not slots[1] then error(("No usable slot for %s (%s)"):format(nameOf(item), tostring(item.type)), 0) end
	end
	local calcFunc, calcBase = build.calcsTab:GetMiscCalculator()
	local compares = {}
	for _, slot in ipairs(slots) do
		local out = calcFunc({ repSlotName = slot.slotName, repItem = item })
		local old = it.items[slot.selItemId]
		local c = { slot = slot.slotName, label = slot.label, replacing = old and old.name }
		c.diffs, c.minion = ctx.statDiff(calcBase, out)
		compares[#compares + 1] = c
	end
	return { item = { name = item.name, rarity = item.rarity, type = item.type }, compares = compares }
end)

-- What the build loses if the item in `slot` is removed (repItem = nil empties the slot in the calc).
-- Differs from a real unequip in two cases: unequip's PopulateSlots also drops items that become invalid
-- (removing a bow drops its quiver), and granted-skill groups (a weapon's Default Attack) are only
-- added/removed by a MAIN recalc (CalcSetup.lua:1850-2124).
ctx.register("removalImpact", function(args)
	local it = build.itemsTab
	local slot = findSlot(it, args.slot)
	if not slot then error(("Unknown slot '%s'"):format(tostring(args.slot)), 0) end
	local item = it.items[slot.selItemId]
	if not item then error(slotDisplay(slot) .. " is empty", 0) end
	local calcFunc, calcBase = build.calcsTab:GetMiscCalculator()
	local res = { rev = ctx.rev, slot = slot.slotName, item = { id = item.id, name = nameOf(item) } }
	res.diffs, res.minion = ctx.statDiff(calcBase, calcFunc({ repSlotName = slot.slotName }))
	return res
end)

ctx.register("searchUniques", function(args)
	local it = build.itemsTab
	it:UpdateSockets()
	local q = type(args.q) == "string" and args.q:lower() or ""
	local limit = tonumber(args.limit) or 25
	local res = {}
	for _, name in ipairs(uniqueNames()) do
		if #res >= limit then break end
		if name:lower():find(q, 1, true) then
			local u = main.uniqueDB.list[name]
			local slots = {}
			for i, slot in ipairs(eligibleSlots(it, u)) do slots[i] = slot.slotName end
			res[#res + 1] = { name = name, title = u.title, base = u.baseName, type = u.type, slots = slots, variants = u.variantList }
		end
	end
	return res
end)

ctx.register("searchBases", function(args)
	local q = type(args.q) == "string" and args.q:lower() or ""
	local limit = tonumber(args.limit) or 25
	local names = {}
	-- Each list is sorted best default first, non-hidden before hidden (Modules/Data.lua).
	for name, list in pairs(data.itemBasesByName) do
		if not list[1].hidden and name:lower():find(q, 1, true) then names[#names + 1] = name end
	end
	table.sort(names)
	local res = {}
	for i = 1, math.min(#names, limit) do
		local base = data.itemBasesByName[names[i]][1]
		res[i] = { name = names[i], type = base.type, subType = base.subType, levelReq = base.req and base.req.level }
	end
	return res
end)

ctx.register("itemRaw", function(args)
	local item = getItem(build.itemsTab, args.id)
	return { id = item.id, raw = item:BuildRaw() }
end)
