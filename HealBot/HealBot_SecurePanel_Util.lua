-- HealBot_SecurePanel_Util
-- Self-contained helpers for the SecurePanel visual layer. These functions read
-- only the WoW API, HealBot's global config/localization, and their OWN private
-- caches -- none of the mutable SecurePanel frame state (headers/visual/etc.).
-- That independence is what lets them live in a separate file: WoW 3.3.5 loads
-- every TOC/XML <Script> into ONE global namespace, but `local` definitions are
-- file-scoped, so shared code must be exposed through a global table (HBSD) and
-- re-aliased as same-named locals in the main file.
--
-- Loaded BEFORE HealBot_SecurePanel.lua (see HealBot_Action.xml).

HBSD = HBSD or {}

-- name -> icon texture path, learned from live UnitAura queries while we can see
-- them. Used to keep HoT icons rendering when a dead player can't read others'
-- auras (see HBSD.LiveAuraTex).
local hbsdTexCache = {}

-- Per-unit aura snapshot: ONE UnitAura scan per unit per short interval, cached
-- as a name -> {tex,count} lookup. The visual layer asks for the texture AND the
-- stack count of every icon on a bar every updater tick; scanning the aura list
-- once per icon was O(icons x auras) per bar (100k+ UnitAura calls/sec in a
-- raid), which cost real FPS. GetTime() does not advance within a frame, so all
-- per-icon lookups in one tick share a single scan.
local auraSnap = {}
local SNAP_TTL = 0.1
function HBSD.AuraSnapshot(unit)
    if not (unit and UnitAura) then return nil end
    local now = GetTime()
    local s = auraSnap[unit]
    if s and (now - s.t) < SNAP_TTL then return s.byName end
    local byName = {}
    for _, filter in ipairs({ "HELPFUL", "HARMFUL" }) do
        local harmful = (filter == "HARMFUL")
        local i = 1
        while true do
            -- Sirus client UnitAura layout: 1=name, 3=texture, 4=count,
            -- 5=dispelType, 7=expirationTime.
            local n, _, icon, count, dispelType, _, expTime = UnitAura(unit, i, filter)
            if not n then break end
            if not byName[n] then
                byName[n] = {
                    tex = icon, count = count or 1,
                    harmful = harmful, dispelType = dispelType, expTime = expTime,
                }
            end
            i = i + 1
        end
    end
    auraSnap[unit] = { t = now, byName = byName }
    return byName
end

-- Stack count of a named aura on a unit (HELPFUL then HARMFUL). HealBot's own
-- stack tables are file-local, so we read bCount straight from UnitAura (via the
-- per-unit snapshot so repeated lookups on one bar don't rescan the aura list).
function HBSD.AuraStacks(unit, name)
    if not (unit and name) then return 0 end
    local byName = HBSD.AuraSnapshot(unit)
    local e = byName and byName[name]
    return e and e.count or 0
end

-- The heal spell used for range checks, chosen by class (mirrors HealBot's
-- HealBot_Action_SetrSpell, whose HealBot_hSpell is file-local and unreadable
-- from here). Cached; recomputed if the class global changes.
local hbsdRangeSpell, hbsdRangeClass
function HBSD.RangeSpell()
    local cls = rawget(_G, "HealBot_PlayerClassEN") or (select(2, UnitClass("player")))
    if hbsdRangeSpell and hbsdRangeClass == cls then return hbsdRangeSpell end
    hbsdRangeClass = cls
    local g = rawget
    local sp
    if cls and strsub(cls, 1, 4) == "DRUI" then sp = g(_G, "HEALBOT_REJUVENATION")
    elseif cls and strsub(cls, 1, 4) == "HUNT" then sp = g(_G, "HEALBOT_MENDPET")
    elseif cls and strsub(cls, 1, 4) == "PALA" then sp = g(_G, "HEALBOT_HOLY_LIGHT")
    elseif cls and strsub(cls, 1, 4) == "PRIE" then sp = g(_G, "HEALBOT_LESSER_HEAL")
    elseif cls and strsub(cls, 1, 4) == "SHAM" then sp = g(_G, "HEALBOT_HEALING_WAVE")
    elseif cls and strsub(cls, 1, 4) == "WARL" then sp = g(_G, "HEALBOT_HEALTH_FUNNEL")
    else sp = nil end
    hbsdRangeSpell = sp
    return sp
end

-- Whether the player can currently reach `unit` with a heal. Uses HealBot's
-- range check (which folds in the "Peacemaker" friendly-NPC case) with our own
-- class heal spell. Returns true (reachable), false (out of range), or nil
-- (unknown -> treat as in range so we never wrongly dim a healable bar).
function HBSD.InHealRange(unit)
    if unit == "player" then return true end
    local spell = HBSD.RangeSpell()
    if not (HealBot_UnitInRange and spell) then return nil end
    -- pcall: HealBot_UnitInRange -> IsSpellInRange can raise for certain
    -- spells/units on this client; an error here would abort the whole visual
    -- update (losing the mana bar below), so swallow it and treat as unknown.
    local ok, r = pcall(HealBot_UnitInRange, spell, unit)
    if not ok then return nil end
    -- 1=in range. 0=out of range. -1=out of range AND not visible (too far /
    -- off the map) -- classic HealBot fades these too, so treat as out of range.
    -- Only a genuine nil (no spell / API error) is "unknown" -> reachable.
    if r == 1 then return true
    elseif r == 0 or r == -1 then return false end
    return nil
end

-- Strict reachability for DIMMING. Unlike InHealRange (which folds in HealBot's
-- friendly-NPC case and treats "not castable" as reachable), this dims ONLY when
-- our heal spell is genuinely castable on the unit but too far:
--   IsSpellInRange == 1 -> true (in range)
--   IsSpellInRange == 0 -> false (castable but too far -> dim)
--   IsSpellInRange == nil -> nil (can't target this unit at all -> don't dim)
-- This is what lets a friendly NPC we can't heal (nil) stay bright while a real
-- group member out of heal distance (0) fades.
function HBSD.TargetInRange(unit)
    if unit == "player" then return true end
    local spell = HBSD.RangeSpell()
    if not (spell and IsSpellInRange) then return nil end
    local ok, r = pcall(IsSpellInRange, spell, unit)
    if not ok then return nil end
    if r == 1 then return true
    elseif r == 0 then return false end
    return nil
end

-- Whether a friendly unit's bar should be FADED as "out of heal reach".
-- This unifies the two failure modes of the 3.3.5 range API:
--   * IsSpellInRange == 0  -> castable-but-too-far. Always dim (any friendly).
--   * IsSpellInRange == nil -> the spell can't resolve a distance for this unit.
--     On 3.3.5 this is what you get for a RAID/PARTY member who is too far to be
--     loaded on the client (off-screen / across the map). Those ARE real heal
--     targets that are simply unreachable, so we DIM them. But a non-group unit
--     (a friendly NPC we can't heal, e.g. a quest guard) also returns nil and
--     must stay BRIGHT. So nil dims ONLY for group members.
-- Group membership is the discriminator: raidN/partyN/pet/self are group units;
-- a bare "target" pointing at an NPC is not.
function HBSD.ShouldDimUnit(unit)
    if unit == "player" then return false end
    local r = HBSD.TargetInRange(unit)
    if r == false then return true end        -- too far, castable: dim anyone
    if r == true then return false end         -- in range: never dim
    -- r == nil: dim only if this unit is actually in our group.
    local inGroup = (UnitInRaid and UnitInRaid(unit)) or (UnitInParty and UnitInParty(unit))
    return inGroup and true or false
end

-- The class resurrection spell (priest Resurrection / druid Revive / paladin
-- Redemption / shaman Ancestral Spirit). Built directly from the localization
-- constants by class -- HealBot's SmartCast_Res is only populated after its own
-- init and can be nil here, so we don't rely on it. Cached; recomputed if the
-- class changes. Returns nil for classes with no resurrection.
local hbsdResSpell, hbsdResClass
function HBSD.ResSpell()
    local cls = rawget(_G, "HealBot_PlayerClassEN") or (select(2, UnitClass("player")))
    if hbsdResSpell and hbsdResClass == cls then return hbsdResSpell end
    hbsdResClass = cls
    local g = rawget
    local sp
    if cls and strsub(cls, 1, 4) == "PRIE" then sp = g(_G, "HEALBOT_RESURRECTION")
    elseif cls and strsub(cls, 1, 4) == "DRUI" then sp = g(_G, "HEALBOT_REVIVE")
    elseif cls and strsub(cls, 1, 4) == "PALA" then sp = g(_G, "HEALBOT_REDEMPTION")
    elseif cls and strsub(cls, 1, 4) == "SHAM" then sp = g(_G, "HEALBOT_ANCESTRALSPIRIT")
    else sp = nil end
    if not (sp and sp ~= "") then sp = nil end
    hbsdResSpell = sp
    return sp
end

-- Whether the player can currently reach `unit` with the resurrection spell.
-- Returns true (in range), false (dead-friendly but too far to res), or nil
-- (unknown -> treated as in range so we never wrongly flag a res-able bar).
function HBSD.InResRange(unit)
    if unit == "player" then return true end
    local spell = HBSD.ResSpell()
    if not (HealBot_UnitInRange and spell) then return nil end
    local ok, r = pcall(HealBot_UnitInRange, spell, unit)
    if not ok then return nil end
    if r == 1 then return true
    elseif r == 0 then return false end
    return nil
end

-- Power-bar color by power type (mirrors HealBot_Action_GetManaBarCol).
function HBSD.PowerColor(unit)
    local z = UnitPowerType and UnitPowerType(unit) or 0
    if z == 0 then return 0.1, 0.1, 1 end       -- Mana
    if z == 1 then return 1, 0.1, 0.1 end        -- Rage
    if z == 3 then return 1, 0.9, 0.4 end        -- Focus
    if z == 4 then return 0, 1, 1 end            -- Happiness
    if z == 6 then return 0.1, 0.8, 1 end        -- Rune
    return 1, 1, 0                                -- Energy
end

-- Dispellable-debuff support -------------------------------------------------
-- Which debuff TYPES the player can dispel, derived from the dispel spells the
-- player has actually learned (active-spec spellbook). Mirrors HealBot's
-- HealBot_Debuff_Types map but restricted to the real 3.3.5 class dispels.
-- Keys are the English debuff-type names (HEALBOT_*_en), the same keys HealBot
-- uses for CDCBarColour, so we can reuse the user's per-type bar colors.
local DISPEL_SPELL_TYPES   -- built lazily: { [localizedSpellName] = {types...} }
local dispelTypesCache     -- { [typeName] = true } for the current player
local dispelCacheTime = 0

function HBSD.BuildDispelSpellMap()
    if DISPEL_SPELL_TYPES then return DISPEL_SPELL_TYPES end
    local D = {}
    local function add(spellName, ...)
        if not spellName then return end
        local t = D[spellName]
        if not t then t = {}; D[spellName] = t end
        for i = 1, select("#", ...) do
            local ty = select(i, ...)
            if ty then t[#t + 1] = ty end
        end
    end
    local MAGIC   = rawget(_G, "HEALBOT_MAGIC_en")   or "Magic"
    local CURSE   = rawget(_G, "HEALBOT_CURSE_en")   or "Curse"
    local POISON  = rawget(_G, "HEALBOT_POISON_en")  or "Poison"
    local DISEASE = rawget(_G, "HEALBOT_DISEASE_en") or "Disease"
    add(rawget(_G, "HEALBOT_PURIFY"),         DISEASE, POISON)                 -- Priest
    add(rawget(_G, "HEALBOT_CLEANSE"),        DISEASE, POISON, MAGIC)          -- Paladin
    add(rawget(_G, "HEALBOT_CURE_POISON"),    POISON)                          -- Paladin
    add(rawget(_G, "HEALBOT_ABOLISH_POISON"), POISON)                          -- Druid
    add(rawget(_G, "HEALBOT_CURE_DISEASE"),   DISEASE)                         -- Priest
    add(rawget(_G, "HEALBOT_ABOLISH_DISEASE"),DISEASE)                         -- Priest
    add(rawget(_G, "HEALBOT_DISPEL_MAGIC"),   MAGIC)                           -- Mage/Warlock
    add(rawget(_G, "HEALBOT_REMOVE_CURSE"),   CURSE)                           -- Priest/Mage/Warlock
    add(rawget(_G, "HEALBOT_CURE_TOXINS"),    DISEASE, POISON)                 -- Shaman
    add(rawget(_G, "HEALBOT_CLEANSE_SPIRIT"), DISEASE, POISON, CURSE)          -- Shaman
    DISPEL_SPELL_TYPES = D
    return D
end

-- Set of debuff types the player can currently dispel. Rebuilt at most every
-- couple of seconds (spellbook scan is cheap but we avoid doing it per-frame).
function HBSD.DispelableTypes()
    local now = GetTime()
    if dispelTypesCache and (now - dispelCacheTime) < 2 then return dispelTypesCache end
    dispelCacheTime = now
    local map = HBSD.BuildDispelSpellMap()
    local set = {}
    if GetSpellName then
        local i = 1
        while true do
            local n = GetSpellName(i, "spell")
            if not n then break end
            local types = map[n]
            if types then
                for k = 1, #types do set[types[k]] = true end
            end
            i = i + 1
        end
    end
    dispelTypesCache = set
    return set
end

-- Scan a unit's harmful auras for debuffs whose type the player can dispel.
-- Returns a list of { tex, name, type, sec } plus the first type found (for the
-- bar color). dispelType is the 5th UnitAura return on this client (rank layout,
-- same index HealBot reads).
function HBSD.ScanDispellables(unit)
    local out, firstType = {}, nil
    if not (unit and UnitExists(unit) and UnitAura) then return out, nil end
    local can = HBSD.DispelableTypes()
    if not next(can) then return out, nil end
    local now = GetTime()
    -- Read from the shared per-unit snapshot (one UnitAura scan per unit per
    -- tick) instead of a second full scan. The snapshot is keyed by name, so the
    -- dispellable list order is the aura-list order on first insert.
    local byName = HBSD.AuraSnapshot(unit)
    if not byName then return out, nil end
    for name, e in pairs(byName) do
        if e.harmful and e.dispelType and can[e.dispelType] then
            local sec = e.expTime and math.floor(e.expTime - now) or -1
            out[#out + 1] = { tex = e.tex, name = name, type = e.dispelType, sec = sec }
            if not firstType then firstType = e.dispelType end
        end
    end
    return out, firstType
end

-- Scan an ENEMY unit's beneficial auras for ones the player can remove/steal:
-- Magic-type buffs (Spellsteal for mages, Purge for shamans, etc). Returns a
-- list of { tex, name, sec }. We only care about Magic-type since that's what
-- the steal/purge spells target.
function HBSD.ScanStealables(unit)
    local out = {}
    if not (unit and UnitExists(unit) and UnitAura) then return out end
    local now = GetTime()
    local i = 1
    while true do
        local name, _, tex, _, dispelType, _, expTime = UnitAura(unit, i, "HELPFUL")
        if not name then break end
        if dispelType == "Magic" then
            local sec = expTime and math.floor(expTime - now) or -1
            out[#out + 1] = { tex = tex, name = name, sec = sec }
        end
        i = i + 1
    end
    return out
end

-- True for a unit token that names a PET/NPC (our own pet, or a raid/party
-- pet token). HealBot's HoT/debuff tracking engine keys off real player GUIDs
-- and knows nothing about these, so the standard Blizzard frames show harmful
-- auras on them that our curated HoT row never surfaces (e.g. the custom
-- event debuffs of a possession mini-game). We scan those units directly.
function HBSD.IsPetToken(unit)
    if not unit then return false end
    return unit == "pet" or unit:find("pet", 1, true) ~= nil
end

-- True when the unit is a player currently possessing an NPC (vehicle UI).
-- During a possession mini-game, custom event debuffs are applied to the
-- PLAYER (raidN/partyN), not to the NPC (raidpetN). HealBot's curated HoT
-- engine doesn't know about these debuffs, so we must scan them directly.
function HBSD.IsVehicleUnit(unit)
    if not (unit and UnitHasVehicleUI) then return false end
    return UnitHasVehicleUI(unit) and true or false
end

-- The unit token to DISPLAY/HEAL for a given secure-button unit. During a
-- possession/vehicle mini-game a raid/party member controls an NPC, and the
-- client's own SecureUnitButtonTemplate remaps raidN->raidpetN (player->pet) at
-- click time when the button has toggleForVehicle set. We mirror that here so
-- the bar shows the NPC's name/HP/auras instead of the (hidden) player token,
-- keeping the bar in its group-grid slot rather than dropping it. Returns the
-- pet token only when the unit is a real raidN/partyN/player AND is in a
-- vehicle; otherwise the unit unchanged.
function HBSD.DisplayUnit(unit)
    if not (unit and UnitHasVehicleUI) then return unit end
    if not UnitHasVehicleUI(unit) then return unit end
    -- player -> pet, raidN -> raidpetN, partyN -> partypetN (same gsub the
    -- client uses in SecureButton_GetModifiedUnit).
    local pet = unit:gsub("^[pP][lL][aA][yY][eE][rR]", "pet")
    if pet == unit then
        pet = unit:gsub("^([%a]+)([%d]+)", "%1pet%2")
    end
    if pet ~= unit and UnitExists and UnitExists(pet) then return pet end
    return unit
end

-- Whether a bar's unit should show its HoT/debuff icon row AT ALL right now.
-- During a possession mini-game the local player controls an NPC, and the
-- mini-game's auras are applied to the NPC tokens (raidpetN/partypetN), NOT to
-- the player tokens (raidN/partyN/player). HealBot's HoT/debuff engine keys off
-- the players' GUIDs and is left with stale/garbage entries for the possessing
-- members -- which rendered orphan icons, timer-only icons with no texture, and
-- icons for auras the unit doesn't actually have. So while possessing, keep the
-- icon rows ONLY on the NPC/pet tokens (the controllable units) and suppress
-- them on every player bar. Outside a possession this is always true.
function HBSD.ShouldShowBarIcons(unit)
    if not (UnitHasVehicleUI and UnitHasVehicleUI("player")) then return true end
    return HBSD.IsPetToken(unit)
end

-- Scan a unit's harmful auras DIRECTLY from the client (not HealBot's curated
-- list) and return { tex, name, sec, count } for each. Used for pet/NPC tokens
-- where HealBot tracks nothing. Same positional UnitAura layout as
-- ScanDispellables on this client (1=name,3=texture,4=count,7=expirationTime).
function HBSD.ScanHarmfulAuras(unit)
    local out = {}
    if not (unit and UnitExists(unit) and UnitAura) then return out end
    local now = GetTime()
    local byName = HBSD.AuraSnapshot(unit)
    if not byName then return out end
    for name, e in pairs(byName) do
        if e.harmful and e.tex and e.tex ~= "" then
            local sec = e.expTime and math.floor(e.expTime - now) or -1
            out[#out + 1] = { tex = e.tex, name = name, sec = sec, count = e.count or 1 }
        end
    end
    return out
end

-- Scan BOTH harmful and helpful auras directly. The possession mini-game mixes
-- the two: some markers are real debuffs (chill, etc.) while others (e.g. the
-- "care of the kindly heart" care buff) are HELPFUL. The standard frames show
-- both, so for pet/vehicle tokens we mirror that. Harmful first (more urgent),
-- then helpful, de-duplicated by name.
function HBSD.ScanAllAuras(unit)
    local out = {}
    if not (unit and UnitExists(unit) and UnitAura) then return out end
    local now = GetTime()
    local byName = HBSD.AuraSnapshot(unit)
    if not byName then return out end
    for name, e in pairs(byName) do
        if e.tex and e.tex ~= "" then
            local sec = e.expTime and math.floor(e.expTime - now) or -1
            out[#out + 1] = { tex = e.tex, name = name, sec = sec, count = e.count or 1, harmful = e.harmful }
        end
    end
    return out
end

-- Resolve an aura's icon texture LIVE from the unit's own buff/debuff list by
-- name. HealBot's cached HealBot_Icon_Texture is populated lazily and can be
-- empty/stale for auras cast by OTHER players (their HoTs are tracked but the
-- texture was never cached), which left a count with no icon. Querying the
-- actual aura returns the correct texture on this client.
function HBSD.LiveAuraTex(unit, name)
    if not (unit and name and UnitAura) then return nil end
    local byName = HBSD.AuraSnapshot(unit)
    local e = byName and byName[name]
    if e and e.tex and e.tex ~= "" then
        hbsdTexCache[name] = e.tex
        return e.tex
    end
    -- Live query failed to find it. On 3.3.5 a DEAD player stops receiving
    -- other units' aura data, so the snapshot is empty even though the HoT is
    -- still active (its timer keeps ticking from HealBot's cache). Return the
    -- texture we cached while alive so the icon doesn't blank out until resurrect.
    return hbsdTexCache[name]
end

-- Bar color for a dispellable debuff type, from the user's CDCBarColour config.
function HBSD.DispelBarColor(dispelType)
    local col = HealBot_Config and HealBot_Config.CDCBarColour and HealBot_Config.CDCBarColour[dispelType]
    if col then return col.R or col.r, col.G or col.g, col.B or col.b end
    return nil
end

-- Health text matching HealBot's BarHealthType / BarHealthNumFormat settings.
-- BarHealthType: 1=number, 2=missing, 3=percent. NumFormat1 selects the number
-- of decimal places + K/k suffix; NumFormat2 selects the surrounding brackets.
-- (Mirrors HealBot_Action_sethbNumberFormat + HealBot_Action_HBText.)
function HBSD.FormatHealth(hp, maxhp)
    local cfg = Healbot_Config_Skins
    if not (cfg and maxhp and maxhp > 0) then return "" end
    local skin = cfg.Current_Skin
    local showHealth = cfg.ShowHealthOnBar and cfg.ShowHealthOnBar[skin]
    if showHealth ~= 1 then return "" end
    local htype = (cfg.BarHealthType and cfg.BarHealthType[skin]) or 3

    -- Number formatting parameters (only used for the numeric types).
    local nf1 = (cfg.BarHealthNumFormat1 and cfg.BarHealthNumFormat1[skin]) or 1
    local places
    if nf1 == 2 or nf1 == 5 or nf1 == 8 then places = 0
    elseif nf1 == 3 or nf1 == 6 or nf1 == 9 then places = 1
    elseif nf1 == 4 or nf1 == 7 or nf1 == 10 then places = 2
    else places = -1 end
    local suffix
    if nf1 > 1 and nf1 < 5 then suffix = "K"
    elseif nf1 > 4 and nf1 < 8 then suffix = "k"
    else suffix = "" end
    if places == -1 then suffix = "" end
    local nf2 = (cfg.BarHealthNumFormat2 and cfg.BarHealthNumFormat2[skin]) or 1
    local surL, surR
    if nf2 == 2 then surL, surR = "(", ")"
    elseif nf2 == 3 then surL, surR = "[", "]"
    elseif nf2 == 4 then surL, surR = "{", "}"
    elseif nf2 == 5 then surL, surR = "<", ">"
    elseif nf2 == 6 then surL, surR = "~", ""
    elseif nf2 == 7 then surL, surR = ":", ":"
    elseif nf2 == 8 then surL, surR = "*", "*"
    else surL, surR = "", "" end

    local function roundK(v)
        local k = v / 1000
        if places <= 0 then return tostring(math.floor(k + 0.5)) end
        return string.format("%." .. places .. "f", k)
    end

    if htype == 1 then
        if places > -1 then return surL .. roundK(hp) .. suffix .. surR
        else return surL .. hp .. surR end
    elseif htype == 2 then
        local miss = hp - maxhp
        if places > -1 then
            local s = (miss > 0) and ("+" .. roundK(miss)) or roundK(miss)
            return surL .. s .. suffix .. surR
        else
            return surL .. miss .. surR
        end
    else
        return surL .. math.floor(hp / maxhp * 100) .. "%" .. surR
    end
end

-- Fit `text` into `maxw` pixels on the given FontString, appending an ellipsis
-- when truncated. 3.3.5 FontStrings have no built-in ellipsis and GetStringWidth
-- only measures the FontString's OWN current text, so we set the text, measure,
-- and trim in place. UTF-8 aware so Cyrillic names don't get cut mid-character.
function HBSD.FitName(fs, text, maxw)
    fs:SetText(text)
    if not text or text == "" then return end
    if maxw <= 0 then return end
    if fs:GetStringWidth() <= maxw then return end
    local ell = "..."
    local cut = #text
    while cut > 1 do
        cut = cut - 1
        local b = text:byte(cut)
        if b and b >= 0x80 and b < 0xC0 then
            while cut > 1 do
                cut = cut - 1
                local bb = text:byte(cut)
                if (bb and bb < 0x80) or (bb and bb >= 0xC0) then break end
            end
        end
        fs:SetText(text:sub(1, cut) .. ell)
        if fs:GetStringWidth() <= maxw then return end
    end
    fs:SetText(ell)
end
