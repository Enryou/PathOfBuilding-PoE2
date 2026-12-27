-- Stats sidebar, build meta (class/level/points) and main skill selection.
local ctx = ...

local function plain(s) return StripEscapes(tostring(s or "")) end

-- Turn a user value (number, numeric string or label) into an index of `labels`.
-- Accepts an exact label (case-insensitive) or a unique substring.
local function resolveIndex(value, labels, what)
	local n = tonumber(value)
	if n then
		if n % 1 == 0 and labels[n] then return n end
	elseif type(value) == "string" and value ~= "" then
		local want = value:lower()
		local partial = {}
		for i, label in ipairs(labels) do
			if label:lower() == want then return i end
			if label:lower():find(want, 1, true) then partial[#partial + 1] = i end
		end
		if #partial == 1 then return partial[1] end
	end
	local choices = {}
	for i, label in ipairs(labels) do choices[i] = i .. " " .. label end
	error(string.format("unknown %s '%s'; choose one of: %s", what, tostring(value), #choices > 0 and table.concat(choices, ", ") or "(none)"), 0)
end

---------------------------------------------------------------- meta
ctx.provideState("meta", function()
	local spec = build.spec
	local out = build.calcsTab.mainOutput or {}
	local used, ascUsed, _, _, ws1, ws2 = spec:CountAllocNodes()
	local classes = {}
	for id, class in pairs(spec.tree.classes) do
		local asc = {}
		-- class.classes[0] is "None"; the browser adds its own "No ascendancy" option.
		for i = 1, #class.classes do asc[i] = { id = i, name = class.classes[i].name } end
		classes[#classes + 1] = { id = id, name = class.name, ascendancies = asc }
	end
	table.sort(classes, function(a, b) return a.name < b.name end)
	return {
		buildName = build.buildName,
		className = spec.curClassName,
		classId = spec.curClassId,
		ascendClassName = spec.curAscendClassName,
		ascendClassId = spec.curAscendClassId,
		level = build.characterLevel,
		levelAuto = build.characterLevelAutoMode and true or false,
		treeVersion = spec.treeVersion,
		classes = classes,
		-- Same arithmetic as EstimatePlayerProgress (src/Modules/Build.lua:1027-1059).
		pointsUsed = used - math.min(ws1, ws2),
		pointsMax = 99 + build.maxWeaponSets + (out.ExtraPoints or 0),
		ascPointsUsed = ascUsed,
		ascPointsMax = 8,
		ws1 = ws1,
		ws2 = ws2,
		wsMax = build.maxWeaponSets + (out.PassivePointsToWeaponSetPoints or 0),
		act = build.Act,
	}
end)

---------------------------------------------------------------- sidebar stats
-- The statBox rows don't record which displayStats entry produced them, so replay the
-- conditions of AddDisplayStatList (src/Modules/Build.lua:2375-2470) to list, in order,
-- the entries that emit a normal stat row (the rows that carry actorName).
local function emittedStats(statList, actor)
	local list = {}
	if not actor then return list end
	local output = actor.output
	local flags = actor.mainSkill.activeEffect.statSet.skillFlags
	for _, sd in ipairs(statList) do
		if sd.stat and sd.stat ~= "SkillDPS" and not sd.hideStat and (not sd.flag or flags[sd.flag]) then
			local v = output[sd.stat]
			if v and sd.childStat then v = type(v) == "table" and v[sd.childStat] or nil end
			if v and ((sd.condFunc and sd.condFunc(v, output)) or (not sd.condFunc and v ~= 0)) then
				list[#list + 1] = { sd = sd, v = v }
			end
		end
	end
	return list
end

-- First number in a formatted sidebar value ("1,369.0^x808080 (+5%)" -> 1369).
local function parseValue(s)
	local num = plain(s):gsub(",", ""):match("^%s*([%-%+]?[%d%.]+)")
	return tonumber(num)
end

---------------------------------------------------------------- estimated thorns DPS
-- PoB has no thorns DPS: it shows the Thorns hit, but not how often thorns fire. This estimate splits it by source:
--   Retaliation: thorns hit x R, where R = enemy hits on you per second (assumed 1, PoB has no input for it),
--                in the Items tab's active weapon set
--   Barbs:       thorns hit x min(your hits/s, Barbs hits per retaliation x R), x2 for Barbs III (when PoB applies
--                Barbs to the attack); this and on-hit use the thorns hit in the attack's weapon set
--   On hit:      thorns hit x chance x your hits/s, from item lines "chance to deal your Thorns Damage to Enemies you
--                Hit with Melee Attacks" (e.g. Prized Pain; PoB leaves that line unsupported)
-- "Your hits/s" come from one melee attack (attack rate x hit chance x hits per use), offered per stat set (e.g. Rapid
-- Assault's Normal Strikes / Final Strike / Explosion) and per Sacrificial Flame count for Infernal Step. The client
-- picks the source and the attack as sub-selections of the Thorns main skill; the default attack (also used for the
-- change-log value) is the one with the most thorns-on-hit DPS without an assumed hit count.
-- Recomputed only when PoB rebuilds its output.
local THORNS_R = 1
local thornsCache = {}

local function onHitThornsChance()
	local chance = 0
	for slotName, slot in pairs(build.itemsTab.slots) do
		local item = not slotName:match("Swap") and slot.selItemId and build.itemsTab.items[slot.selItemId]
		if item then
			for _, ml in ipairs(item.explicitModLines or {}) do
				if item:CheckModLineVariant(ml) then
					local line = itemLib.applyRange(ml.line, ml.range or main.defaultItemAffixQuality or 0.5, ml.valueScalar)
					local n = line:match("(%d+)%% chance to deal your Thorns Damage to Enemies you Hit with Melee Attacks")
					if n then chance = chance + tonumber(n) / 100 end
				end
			end
		end
	end
	return chance
end

-- Barbs as PoB applies it to this skill (it only supports Strike skills), from the skill's effect list.
local function barbsOf(skill)
	for _, eff in ipairs(skill and skill.effectList or {}) do
		local ge = eff.grantedEffect
		if ge and ge.id and ge.id:match("^SupportBarbsPlayer") then
			for _, cs in ipairs(ge.statSets[1].constantStats or {}) do
				if cs[1] == "deal_thorns_damage_on_hit_for_X_hits_after_thorns_trigger" then return cs[2], 1 end
				if cs[1] == "deal_thorns_damage_twice_on_hit_for_X_hits_after_thorns_trigger" then return cs[2], 2 end
			end
		end
	end
end

-- A group can feed thorns-on-hit if one of its enabled skill gems is a melee attack.
local function isMeleeAttackGroup(group)
	if group.enabled == false then return false end
	for _, gem in ipairs(group.gemList) do
		local gd = gem.enabled ~= false and gem.gemData
		if gd and gd.tags and gd.tags.attack and gd.tags.melee and not (gd.grantedEffect and gd.grantedEffect.support) then return true end
	end
	return false
end

-- Hits per use where PoB's attack rate counts a whole sequence as one use. Rapid Assault: "a series of six rapid stabs"
-- (gem text): 5 normal stabs and the final stab; PoB's data has no stab count. -- verify this
local HITS_PER_USE = { RapidAssaultPlayer = { 5, 1, 1 } }
-- Stat sets that are part of one use, with hits each, for the burst view. Rapid Assault: 5 normal stabs and the final
-- stab; its Explosion only happens when a Detonator skill sets off the stuck spearheads (gem text). -- verify this
local BURST_PARTS = { RapidAssaultPlayer = { s1 = 5, s2 = 1 } }
-- Infernal Step: strikes per use and their speed grow with Sacrificial Flames (PoB reads the config multiplier).
-- Highest stack count offered. -- verify this (not in PoB's data)
local MAX_SACRIFICIAL_FLAMES = 3

-- Output of socket group gi as main skill, in a separate calculator pass (the sidebar's own output is untouched).
-- Uses the group's first active skill (the skill gem, not e.g. a support-granted skill selected in the dropdown).
-- opts.weaponSet: calculate in that weapon set; opts.statSet: stat set of that skill (e.g. Rapid Assault's
-- Final Strike); opts.flames: Sacrificial Flame stacks instead of the configured number.
local function groupOutput(gi, opts)
	opts = opts or {}
	local group = build.skillsTab.socketGroupList[gi]
	local calcs = build.calcsTab.calcs
	local oldMain = group.mainActiveSkill
	local src, id, hadTable, oldSet
	if opts.statSet then
		src, id = opts.statSet.src, opts.statSet.id
		hadTable = src.statSet ~= nil
		src.statSet = src.statSet or {}
		oldSet = src.statSet[id]
		src.statSet[id] = opts.statSet.index
	end
	group.mainActiveSkill = 1
	local ok, env = pcall(function()
		local e = calcs.initEnv(build, "CALCULATOR", { mainSocketGroup = gi, weaponSet = opts.weaponSet })
		if opts.flames then
			e.modDB.mods["Multiplier:SacrificialFlame"] = {} -- this env's list only; the config's mod objects are untouched
			e.modDB:NewMod("Multiplier:SacrificialFlame", "BASE", opts.flames, "Thorns estimate")
		end
		calcs.perform(e, true)
		return e
	end)
	group.mainActiveSkill = oldMain
	if opts.statSet then
		if hadTable then src.statSet[id] = oldSet else src.statSet = nil end
	end
	if not ok then return nil end
	return env.player.output, env.player.mainSkill, env.weaponSet
end

local function thornsEstimate()
	local mainOutput = build.calcsTab.mainOutput
	if not mainOutput then return nil end
	if thornsCache.output == mainOutput then return thornsCache.value end
	local groups = build.skillsTab.socketGroupList
	local thornsGi
	for i, g in ipairs(groups) do
		if g.source == "Thorns" then thornsGi = i break end
	end
	local value
	if thornsGi then
		-- The thorns hit depends on the weapon set (set items and passives), so take it in each attack's set.
		local hitBySet = {}
		local function thornsHit(set)
			local key = set or "active"
			if hitBySet[key] == nil then
				local out = groupOutput(thornsGi, { weaponSet = set })
				hitBySet[key] = out and out.AverageHit or 0
			end
			return hitBySet[key]
		end
		local hit = thornsHit(nil)
		local chance = onHitThornsChance()
		local attacks, default = {}, nil
		local function addVariant(i, g, out, skill, set, key, variant, hitsPerUse)
			local flags = skill.activeEffect.statSet.skillFlags or {}
			if not (flags.attack and (out.Speed or 0) > 0) then return end
			local hits = (out.Speed or 0) * (out.HitChance or 0) / 100 * hitsPerUse
			local barbsN, barbsMult = barbsOf(skill)
			local aHit = thornsHit(set)
			local name = skill.activeEffect.grantedEffect.name
			local base = g.label and g.label ~= "" and g.label ~= name and (name .. " (" .. g.label .. ")") or name
			attacks[#attacks + 1] = {
				id = i .. ":" .. key, group = i, name = name, variant = key, base = base,
				label = variant and (base .. ": " .. variant) or base,
				weaponSet = set, hit = aHit, hits = hits, hitsPerUse = hitsPerUse, melee = flags.melee and true or false,
				skillId = skill.activeEffect.grantedEffect.id, speed = out.Speed or 0, hitChance = (out.HitChance or 0) / 100,
				strikes = skill.skillData.averageBurstHits,
				barbsN = barbsN, barbsMult = barbsMult,
				barbs = barbsN and aHit * barbsMult * math.min(hits, barbsN * THORNS_R) or 0,
				-- the item lines only trigger on melee hits (e.g. not Rapid Assault's Explosion)
				onHit = flags.melee and aHit * chance * hits or 0,
			}
		end
		for i, g in ipairs(groups) do
			if i ~= thornsGi and isMeleeAttackGroup(g) then
				local out, skill, set = groupOutput(i)
				local flags = skill and skill.activeEffect and skill.activeEffect.statSet and skill.activeEffect.statSet.skillFlags or {}
				local types = skill and skill.skillTypes or {}
				-- Channelled and block skills (e.g. Raise Shield, which only hits via Shield Bash after a block) don't
				-- hit at their attack rate.
				local ge = skill and skill.activeEffect and skill.activeEffect.grantedEffect
				-- The melee flag comes from the stat set selected in PoB (e.g. Rapid Assault's Explosion is not melee), so
				-- skills with several stat sets are checked per stat set below.
				local multiSet = ge and #ge.statSets > 1
				if out and flags.attack and (flags.melee or multiSet) and not flags.minion and (out.Speed or 0) > 0
					and not types[SkillType.Channel] and not types[SkillType.ActiveBlock] then
					local perUse = HITS_PER_USE[ge.id]
					if ge.id == "InfernalStepPlayer" then
						for n = 0, MAX_SACRIFICIAL_FLAMES do
							local o, sk = groupOutput(i, { flames = n })
							if o then
								local strikes = sk.skillData.averageBurstHits
								addVariant(i, g, o, sk, set, "f" .. n, n .. (n == 1 and " flame" or " flames") .. (strikes and (", " .. strikes .. " strikes") or ""), 1)
							end
						end
					elseif multiSet then
						local src = skill.activeEffect.srcInstance
						for k, ss in ipairs(ge.statSets) do
							local o, sk = groupOutput(i, { statSet = { src = src, id = ge.id, index = k } })
							if o then addVariant(i, g, o, sk, set, "s" .. k, ss.label or ("part " .. k), perUse and perUse[k] or 1) end
						end
					else
						addVariant(i, g, out, skill, set, "main", nil, perUse and perUse[1] or 1)
					end
				end
			end
		end
		-- Burst: all thorns from one use of a skill, with Barbs primed by a retaliation just before; DPS = that x uses/s.
		local bursts = {}
		local function addBurst(a, label, hitsUse, meleeUse, usesPerSec)
			local barbsHits = a.barbsN and math.min(hitsUse, a.barbsN) or 0
			local barbs = a.barbsN and a.hit * a.barbsMult * barbsHits or 0
			local onHit = a.hit * chance * meleeUse
			bursts[#bursts + 1] = {
				id = a.group .. ":" .. a.variant, group = a.group, name = a.name, variant = a.variant, label = label,
				hit = a.hit, weaponSet = a.weaponSet, hitsUse = hitsUse, meleeUse = meleeUse, usesPerSec = usesPerSec,
				barbsN = a.barbsN, barbsMult = a.barbsMult, barbsHits = barbsHits, barbs = barbs, onHit = onHit,
				perUse = barbs + onHit, dps = (barbs + onHit) * usesPerSec,
			}
		end
		local byGroup, order = {}, {}
		for _, a in ipairs(attacks) do
			if not byGroup[a.group] then byGroup[a.group] = {} order[#order + 1] = a.group end
			table.insert(byGroup[a.group], a)
		end
		for _, gi in ipairs(order) do
			local list = byGroup[gi]
			local first = list[1]
			local parts = BURST_PARTS[first.skillId]
			if first.variant:match("^f") then
				-- Infernal Step: PoB's rate is per strike, averaged over the sequence; one use = all its strikes.
				for _, a in ipairs(list) do
					local strikes = a.strikes or 1
					addBurst(a, a.label, strikes * a.hitChance, a.melee and strikes * a.hitChance or 0, a.speed / strikes)
				end
			elseif parts then
				local hitsUse, meleeUse, base = 0, 0, nil
				for _, a in ipairs(list) do
					local n = parts[a.variant]
					if n then
						base = base or a
						hitsUse = hitsUse + n * a.hitChance
						if a.melee then meleeUse = meleeUse + n * a.hitChance end
					end
				end
				if base then
					local total = 0 for _, n in pairs(parts) do total = total + n end
					addBurst(base, base.base .. " (" .. total .. " hits, count from gem text)", hitsUse, meleeUse, base.speed)
				end
			else
				-- One hit per use; for skills with several stat sets, the first one.
				addBurst(first, first.base, first.hitChance, first.melee and first.hitChance or 0, first.speed)
			end
		end

		-- Default attack: the one with the most thorns-on-hit DPS (the steady baseline; retaliation and Barbs need the
		-- enemy to hit you first), leaving out variants whose hit count is only assumed from gem text (HITS_PER_USE).
		-- Number repeated names.
		local count, best = {}, 0
		for i, a in ipairs(attacks) do
			count[a.label] = (count[a.label] or 0) + 1
			if a.hitsPerUse == 1 and a.onHit > best then best, default = a.onHit, i end
		end
		for _, a in ipairs(attacks) do
			if count[a.label] > 1 then a.label = a.label .. " (group " .. a.group .. ")" end
		end
		local burstCount = {}
		for _, b in ipairs(bursts) do burstCount[b.label] = (burstCount[b.label] or 0) + 1 end
		for _, b in ipairs(bursts) do
			if burstCount[b.label] > 1 then b.label = b.label .. " (group " .. b.group .. ")" end
		end
		value = {
			group = thornsGi, hit = hit, R = THORNS_R, retaliation = hit * THORNS_R, chance = chance,
			attacks = attacks, default = default or (#attacks > 0 and 1 or nil), bursts = bursts,
		}
	end
	thornsCache.output, thornsCache.value = mainOutput, value
	return value
end

ctx.provideState("thorns", thornsEstimate)

-- Also report the baseline, thorns on hit with the default attack, in change deltas.
table.insert(ctx.trackedOutputs, 1, { key = "EstThornsDPS", label = "Thorns on hit DPS (est.)" })
local baseSnapshot = ctx.snapshotOutputs
function ctx.snapshotOutputs()
	local snap = baseSnapshot()
	local ok, e = pcall(thornsEstimate)
	if ok and e then
		local a = e.default and e.attacks[e.default]
		snap.EstThornsDPS = a and a.onHit or 0
	end
	return snap
end

ctx.provideState("stats", function()
	local env = build.calcsTab.mainEnv
	local emitted = {
		player = emittedStats(build.displayStats, env.player),
		minion = emittedStats(build.minionDisplayStats, env.minion),
	}
	local cursor = { player = 1, minion = 1 }
	local rows, seen = {}, {}
	local function uniqueKey(key)
		local k, n = key, 1
		while seen[k] do n = n + 1 k = key .. "#" .. n end
		seen[k] = true
		return k
	end
	for _, line in ipairs(build.controls.statBox.list) do
		if not line[1] then
			rows[#rows + 1] = { gap = true }
		elseif line[2] and line.actorName then
			local actor = line.actorName
			local list = emitted[actor]
			-- Advance to the next emitted entry whose label matches this row.
			local entry
			for i = cursor[actor], #list do
				local sd = list[i].sd
				if line[1] == (sd.color or "^7") .. sd.label .. ":" then
					entry = list[i]
					cursor[actor] = i + 1
					break
				end
			end
			local key
			if entry then
				key = entry.sd.stat .. (entry.sd.childStat and ("." .. entry.sd.childStat) or "")
			else
				key = line.breakdown or plain(line[1])
			end
			if actor == "minion" then key = "Minion:" .. key end
			rows[#rows + 1] = {
				label = (line[1]:gsub(":$", "")),
				value = line[2],
				key = uniqueKey(key),
				num = entry and type(entry.v) == "number" and entry.v or parseValue(line[2]),
				lowerIsBetter = entry and entry.sd.lowerIsBetter or nil,
				actor = actor,
			}
		elseif line[2] then
			-- Full DPS per-skill rows and label-only rows (Build.lua:2391-2412, 2482-2485).
			rows[#rows + 1] = {
				label = (line[1]:gsub(":$", "")),
				value = line[2],
				key = uniqueKey("Row:" .. plain(line[1]):gsub(":$", "")),
				num = parseValue(line[2]),
				actor = "player",
			}
		else
			-- label/value duplicate the text so clients that only know stat rows still render it.
			rows[#rows + 1] = { text = line[1], align = line.align, label = line[1], value = "" }
		end
	end
	for _, w in ipairs(build.controls.warnings.lines or {}) do
		rows[#rows + 1] = { warn = w }
	end
	return rows
end)

---------------------------------------------------------------- main skill
-- The sidebar dropdowns are refreshed on every OnFrame (Build.lua:1416, RefreshSkillSelectControls
-- at 2059), so after a recalc their lists and selIndex describe the current main skill.
local function optionList(control)
	local list = {}
	for i, item in ipairs(control.list) do
		list[i] = { index = i, label = plain(type(item) == "table" and item.label or item) }
	end
	return list
end
local function labelsOf(list)
	local labels = {}
	for i, item in ipairs(list) do labels[i] = item.label end
	return labels
end

local function mainSkillState()
	local groups = {}
	for i, g in ipairs(build.skillsTab.socketGroupList) do
		groups[i] = { index = i, label = plain(g.displayLabel or ("Group " .. i)) }
	end
	local st = { groups = groups, group = build.mainSocketGroup }
	if #groups == 0 then return st end
	local c = build.controls
	if c.mainSkill.shown then
		st.skills = optionList(c.mainSkill)
		st.skill = c.mainSkill.selIndex
	end
	if c.statSet.shown then
		st.parts = optionList(c.statSet)
		st.part = c.statSet.selIndex
	end
	if c.mainSkillMinionSkill.shown then
		st.minionSkills = optionList(c.mainSkillMinionSkill)
		st.minionSkill = c.mainSkillMinionSkill.selIndex
	end
	return st
end
ctx.provideState("mainSkill", mainSkillState)

local function markChanged()
	build.modFlag = true
	build.buildFlag = true
	ctx.recalc()
end

local function mainSrcInstance()
	local g = build.skillsTab.socketGroupList[build.mainSocketGroup]
	local active = g.displaySkillList and g.displaySkillList[g.mainActiveSkill or 1]
	if not active then error("the main skill group has no active skill", 0) end
	return active.activeEffect
end

ctx.register("setMainSkill", function(args)
	local groupList = build.skillsTab.socketGroupList
	if #groupList == 0 then error("there are no skill groups yet", 0) end
	local before = mainSkillState()
	if args.group ~= nil then
		-- CalcSetup silently clamps an out-of-range mainSocketGroup (CalcSetup.lua:1068), so validate here.
		local gi = resolveIndex(args.group, labelsOf(before.groups), "skill group")
		if gi ~= build.mainSocketGroup then
			build.mainSocketGroup = gi
			markChanged()
		end
	end
	if args.skill ~= nil then
		local ms = mainSkillState()
		if not ms.skills or #ms.skills == 0 then error("the main skill group has no active skills", 0) end
		local si = resolveIndex(args.skill, labelsOf(ms.skills), "skill")
		build.skillsTab.socketGroupList[build.mainSocketGroup].mainActiveSkill = si
		markChanged()
	end
	if args.part ~= nil then
		-- PoE2 stat sets replace skill parts (no PoE2 skill has parts); keyed by grantedEffect.id (Build.lua:382-389).
		local effect = mainSrcInstance()
		local labels = {}
		for i, set in ipairs(effect.grantedEffect.statSets) do labels[i] = plain(set.label) end
		local pi = resolveIndex(args.part, labels, "stat set")
		local src = effect.srcInstance
		src.statSet = src.statSet or {}
		src.statSet[effect.grantedEffect.id] = pi
		markChanged()
	end
	if args.minionSkill ~= nil then
		local ms = mainSkillState()
		if not ms.minionSkills then error("the main skill has no minion skills", 0) end
		local mi = resolveIndex(args.minionSkill, labelsOf(ms.minionSkills), "minion skill")
		mainSrcInstance().srcInstance.skillMinionSkill = mi
		markChanged()
	end

	local after = mainSkillState()
	if after.group == before.group and after.skill == before.skill and after.part == before.part and after.minionSkill == before.minionSkill then
		return nil, false
	end
	local function pick(list, i) return list and list[i] and list[i].label end
	local text = pick(after.groups, after.group) or "?"
	local skill = pick(after.skills, after.skill)
	if skill and skill ~= text then text = text .. " › " .. skill end
	if after.parts and #after.parts > 1 then text = text .. " (" .. pick(after.parts, after.part) .. ")" end
	if after.minionSkills then text = text .. ", minion: " .. (pick(after.minionSkills, after.minionSkill) or "?") end
	return after, "Main skill: " .. text
end, { mutates = true })

---------------------------------------------------------------- level and name
ctx.register("setLevel", function(args)
	local auto = args.auto == true or args.auto == "true"
	if auto or (args.auto ~= nil and args.level == nil) then
		if auto == (build.characterLevelAutoMode and true or false) then return nil, false end
		-- Same as the levelScalingButton (Build.lua:202-208).
		build.characterLevelAutoMode = auto
		build.controls.levelScalingButton.label = auto and "Auto" or "Manual"
		build.configTab:BuildModList()
		markChanged()
		return { level = build.characterLevel, auto = auto },
			auto and ("Level: auto (now " .. build.characterLevel .. ")") or ("Level: manual at " .. build.characterLevel)
	end
	local n = tonumber(args.level)
	if not n or n % 1 ~= 0 or n < 1 or n > 100 then error("level must be a whole number from 1 to 100 (or pass auto=true)", 0) end
	if n == build.characterLevel and not build.characterLevelAutoMode then return nil, false end
	local old = build.characterLevel
	-- The level box's change handler (Build.lua:209-216): sets the level, switches auto mode off, rebuilds config mods.
	build.controls.characterLevel:SetText(tostring(n), true)
	return { level = n, auto = false }, old == n and ("Level: manual at " .. n) or ("Level " .. old .. " → " .. n)
end, { mutates = true })

ctx.register("setBuildName", function(args)
	if type(args.name) == "string" and #args.name > 1000 then error("name is too long (max 100 characters)", 0) end
	local name = type(args.name) == "string" and ctx.trim(args.name) or ""
	if name == "" then error("name must be a non-empty string", 0) end
	if #name > 100 then error("name is too long (max 100 characters)", 0) end
	if name == build.buildName then return nil, false end
	local old = build.buildName
	build.buildName = name
	return { buildName = name }, "Renamed build '" .. tostring(old) .. "' → '" .. name .. "'"
end, { mutates = true })

---------------------------------------------------------------- loadouts
-- PoB's own loadout list and switch (src/Modules/Build.lua:628-1000). Its dropdown list also holds a heading and
-- menu entries, all starting with "^7^7".
local function loadoutState()
	build:SyncLoadouts(true)
	local control = build.controls.buildLoadouts
	local names, active = {}, nil
	for i, name in ipairs(control.list) do
		if name:sub(1, 4) ~= "^7^7" then
			names[#names + 1] = name
			if i == control.selIndex then active = name end
		end
	end
	return { names = names, active = active } -- active = nil: the active tree, skill, item and config sets don't belong together
end
ctx.provideState("loadouts", loadoutState)

local function groupKey(group)
	return group and (group.gemList[1] and group.gemList[1].nameSpec or group.source)
end

ctx.register("setLoadout", function(args)
	local st = loadoutState()
	if not isValueInArray(st.names, args.name) then error("there is no loadout with that name", 0) end
	if args.name == st.active then return nil, false end
	-- PoB keeps the main skill as a position in the skill list, which is another skill in another loadout.
	local mainKey = groupKey(build.skillsTab.socketGroupList[build.mainSocketGroup])
	build:SetActiveLoadout(build:GetLoadoutByName(args.name))
	ctx.recalc() -- adds the skills granted by this loadout's items
	for i, group in ipairs(build.skillsTab.socketGroupList) do
		if mainKey and groupKey(group) == mainKey then build.mainSocketGroup = i break end
	end
	return { active = args.name }, "Loadout: " .. args.name
end, { mutates = true })
