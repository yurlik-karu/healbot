-- HealBot_SecurePanel
-- Stage 2/3 of the SecureGroupHeader migration.
--
-- Architecture (the only one that survives WoW's Secure UI):
--   * A Blizzard SecureGroupHeader creates the SECURE unit buttons. Those
--     buttons are kept completely untouched by our tainted Lua: no tainted
--     script handlers, no tainted child frames, no tainted initialConfigFunction.
--     They carry only "unit" (set by the trusted header) and the click
--     attributes (type1/spell1/... via SetAttribute, which is allowed and does
--     NOT taint). Their OnClick is Blizzard's own SecureUnitButton_OnClick,
--     declared in the template XML (trusted), so click-cast works in combat.
--   * All the VISUALS (name, health bar, border, buff icons) and the TOOLTIP
--     live on a SEPARATE layer of ordinary (tainted) frames drawn on top of the
--     secure buttons. Those frames do nothing secure, so tainting them is fine.
--     They have the mouse disabled, so clicks/hover reach the secure button
--     underneath; the tooltip is driven by watching GetMouseFocus().
--
-- This runs ALONGSIDE the classic HealBot panel and is OFF by default; /hbsec.

HealBot_SecurePanel = HealBot_SecurePanel or {}
HealBot_SecurePanel.VERSION = "v208-instant-cast-0.5s-expiry"
HealBot_SecurePanel.TESTMODE = false   -- Blizzard template proven click-safe; use the real engine
HealBot_SecurePanel.TESTSPELL = "Малая волна исцеления"
if DEFAULT_CHAT_FRAME then
    DEFAULT_CHAT_FRAME:AddMessage("|cffff8800[HBSP] loaded " .. HealBot_SecurePanel.VERSION .. "|r")
end

local header = nil        -- primary secure header (== headers[1]); owns secure buttons
local headers = {}        -- ordered list of active secure headers (flat=1, subgroups=1..8 + pets)
local HEADERS = {}        -- fixed pool of secure headers + labels, created once
local labels = {}         -- tainted label frames, one per header (index-aligned with headers)
local visual = nil        -- tainted container for the visual layer
local handle = nil        -- movable drag grip (tainted) that repositions header
local targetBtn = nil     -- standalone secure button bound to unit="target"
local targetLabel = nil   -- tainted label above the target cell ("Моя цель")
-- Pets: a TRUSTED Blizzard SecureGroupPetHeader (SecureRaidPetHeaderTemplate).
-- Its secure update iterates the raid/party roster and shows one child per
-- existing raidpetN/partypetN token, reflowing automatically on
-- PARTY_MEMBERS_CHANGED -- even in combat. This replaces the old pool of
-- standalone pet buttons anchored to tainted frames, which could NOT reflow in
-- combat (moving them / SetAttribute was protected), leaving holes and missing
-- bars when possession NPCs appeared or died mid-fight.
local petHeader = nil     -- trusted SecureGroupPetHeader frame (owns the pet children)
local petsLabel = nil     -- "Питомцы" label above the pet header
local tailAnchor = nil    -- tainted frame the pet header anchors to (the tail column)
local focusBtn = nil      -- standalone secure button bound to unit="focus"
local enabled = false
local MAX = 40
-- Classic-style cast highlight: the name of the unit I'm currently casting on.
-- Set by UNIT_SPELLCAST_SENT (fires at cast start) and cleared on STOP/FAILED/
-- INTERRUPTED. SyncVisual lightens the bar whose name matches, so the target
-- reads slightly lighter for the whole cast -- exactly like the classic panel.
-- Declared here (before SyncVisual) so it is an upvalue there; the event frame
-- that drives it is created near the bottom of the file.
local castTargetName = nil
-- For INSTANT casts there is no UNIT_SPELLCAST_STOP (that only fires for spells
-- with a cast bar), so the highlight would stick. We give SENT a short expiry
-- (~1 GCD); a real cast bar fires UNIT_SPELLCAST_START, which cancels the expiry
-- so the bar stays lit until STOP. Cleared in SyncVisual when it lapses.
local castTargetExpiry = nil
-- Plan A (tainted overlay): the SecureGroupHeader children are PROTECTED, so
-- their click binds cannot be updated when the roster reflows mid-combat (a bar
-- re-pointed from raid10 to raid15 keeps its old bind -> stale heals). Classic
-- HealBot never breaks because its buttons are TAINTED and rebound every frame.
-- Fix: for every shown secure child we place a TAINTED click button
-- (HealBot_SecureBarTemplate, Blizzard's trusted SecureUnitButton_OnClick)
-- exactly over it, assign the child's current unit, and rebind it EVERY tick --
-- allowed in combat because the overlay is tainted. The protected child becomes
-- a pure layout/roster oracle (it still drives positions and the unit list);
-- the overlay is the frame the mouse actually hits and casts from.
-- Plan A (tainted overlay): DISABLED. A SecureUnitButtonTemplate frame inherits
-- SecureFrameTemplate, which Blizzard declares protected="true" -- so EVERY such
-- frame is protected regardless of who creates it. Its SetAttribute/SetPoint/Show
-- are blocked during combat-lockdown, exactly like the header children. There is
-- no "tainted SecureUnitButtonTemplate" to rebind in combat; the overlay only
-- re-triggered the lockdown. The real fix is token-stable binds (see handoff).
local USE_OVERLAY = false
local overlayGroup = {}   -- tainted click buttons over group children, keyed by gidx
local overlayPet = {}     -- tainted click buttons over pet children, keyed by child slot
-- When the player's talent spec changes, HealBot rebuilds its binds from
-- HealBot_Config.CurrentSpec and clears the shared attribute cache. Our buttons
-- keep the same unit then, so we must force a rebind. We rebind over a few
-- ticks so we run AFTER the classic updater clears the shared cache.
local rebindCountdown = 0
local lastBonusOffset = nil   -- action-test: rebind when the bonus bar offset changes (sitting in an NPC)
local lastSpec = nil
local lastPosKey = nil
-- Bumped on every talent-spec switch and added to each button's id, so the id
-- (and therefore HealBot's hbAttribsMinReset cache key) is FRESH after a spec
-- change. Without this, SetAllButtonAttribs sees the cache entry still true from
-- the PREVIOUS spec's bind and skips rewriting the attributes -- the buttons keep
-- firing the old spec's spells (e.g. M5 still runs the old spec's "assign main
-- assist" macro) even though the tooltip already shows the new spec's spells.
local rebindEpoch = 0
-- @slotN -> spell resolver. Resolves a BONUS action-bar slot to its REAL spellID
-- (and name) via the action tooltip. GameTooltip:SetAction(abs) loads the slot's
-- spell; GameTooltip:GetSpell() then returns (name, rank, spellID) with the TRUE
-- spell id (see Custom_TalentUI / ItemRef usage). This client's GetActionInfo
-- returns nil name/id for bonus slots, so the tooltip is the reliable source.
-- Returning the ID lets @slotN cast via type="spell" with a NUMERIC spell ->
-- CastSpellByID(id, unit): casts the NPC's exact spell (NOT the player's same-named
-- one, which broke the shaman) on the CLICKED BAR's unit (hover, no target change).
-- Falls back to the name (CastSpellByName) when no id resolves. Cached per
-- (offset, slot) because the tooltip read is heavy and SetButtonAttrib runs for
-- every button x modifier x bind. See HealBot_Action_SetButtonAttrib.
local bonusSlotSpell = {}   -- [offset] -> { [slotNo] = {id=,name=} or false }
function HealBot_SecurePanel.BonusSlotSpell(slotNo)
    local off = (GetBonusBarOffset and GetBonusBarOffset()) or 0
    local bySlot = bonusSlotSpell[off]
    if not bySlot then bySlot = {}; bonusSlotSpell[off] = bySlot end
    local cached = bySlot[slotNo]
    if cached ~= nil then return cached end
    local abs = slotNo + (5 + off) * 12
    local id, nm
    local atype, id1, subtype, spellID = (GetActionInfo and GetActionInfo(abs))
    if spellID then id = spellID end
    if subtype and subtype ~= "" then nm = subtype
    elseif id and GetSpellInfo then nm = GetSpellInfo(id)
    elseif id1 and atype == "spell" and GetSpellInfo then nm = GetSpellInfo(id1) end
    if (not id or not nm) and GameTooltip and GameTooltip.SetAction then
        if GameTooltip.SetOwner then GameTooltip:SetOwner(UIParent, "ANCHOR_NONE") end
        GameTooltip:SetAction(abs)
        if GameTooltip.GetSpell then
            local sName, _, sID = GameTooltip:GetSpell()
            if sID and sID > 0 then id = sID end
            if (not nm or nm == "") and sName and sName ~= "" then nm = sName end
        end
        if not nm or nm == "" then
            local l1 = _G["GameTooltipTextLeft1"]
            local t = (l1 and l1.GetText and l1:GetText())
            if t and t ~= "" then nm = t end
        end
        GameTooltip:Hide()
    end
    local res
    if id or (nm and nm ~= "") then res = { id = id, name = (nm and nm ~= "" and nm) or false }
    else res = false end
    bySlot[slotNo] = res
    return res
end
local lastSkin = nil
local lastUpc = nil
local lastLayoutKey = nil
local lastGroupSig = nil
local lastGridSig = nil
local possessSwap = false   -- true while possessing: group headers hidden, pets are the main grid

-- Possession/vehicle mini-games (Sirus): the player controls an NPC, so the
-- "player" unit IS the NPC (its name/HP). We cache the real player's name while
-- NOT possessing, so while possessing we can still label the self-bar with the
-- PLAYER's name (so you know which bar is yours) while the bar shows the NPC's
-- HP (which is what actually takes damage in the mini-game).
local realPlayerName = nil
local function HBSD_IsPossessing()
    return (UnitHasVehicleUI and UnitHasVehicleUI("player")) and true or false
end

local ClassIconCoord = {
    WARRIOR = {1,1}, MAGE = {1,2}, ROGUE = {1,3}, DRUID = {1,4},
    HUNTER = {2,1}, SHAMAN = {2,2}, PRIEST = {2,3}, WARLOCK = {2,4},
    PALADIN = {3,1}, DEATHKNIGHT = {3,2}, DEFAULT = {4,4},
}

-- Raid target marker (метка) textures, same files the classic panel uses.
local RaidTargetTextures = {
    "Interface\\AddOns\\HealBot\\Images\\Star.tga",
    "Interface\\AddOns\\HealBot\\Images\\Circle.tga",
    "Interface\\AddOns\\HealBot\\Images\\Diamond.tga",
    "Interface\\AddOns\\HealBot\\Images\\Triangle.tga",
    "Interface\\AddOns\\HealBot\\Images\\Moon.tga",
    "Interface\\AddOns\\HealBot\\Images\\Square.tga",
    "Interface\\AddOns\\HealBot\\Images\\Cross.tga",
    "Interface\\AddOns\\HealBot\\Images\\Skull.tga",
}
-- Per-marker on/off skin toggles (mirrors HealBot_RaidTargetChecked). Returns the
-- marker texture path if this marker index is enabled in the current skin, else nil.
local function RaidTargetTexFor(iconID)
    if not iconID or iconID < 1 or iconID > 8 then return nil end
    local cfg = Healbot_Config_Skins
    if not cfg then return nil end
    if cfg.ShowRaidIcon[cfg.Current_Skin] ~= 1 then return nil end
    local keys = { "ShowRaidIconStar","ShowRaidIconCircle","ShowRaidIconDiamond","ShowRaidIconTriangle",
                   "ShowRaidIconMoon","ShowRaidIconSquare","ShowRaidIconCross","ShowRaidIconSkull" }
    local k = keys[iconID]
    if k and cfg[k] and cfg[k][cfg.Current_Skin] == 1 then return RaidTargetTextures[iconID] end
    return nil
end

-- One visual button: pure display, mouse disabled so the secure button gets
-- the click. Built once per slot and reused.
local function MakeVisualButton(parent)
    local f = CreateFrame("Frame", nil, parent)
    f:SetBackdrop({
        bgFile = "Interface\\Buttons\\WHITE8X8",
        edgeFile = "Interface\\Buttons\\WHITE8X8", edgeSize = 1,
        insets = { left = 0, right = 0, top = 0, bottom = 0 },
    })
    f:SetBackdropColor(0.1, 0.1, 0.1, 1)
    f:SetBackdropBorderColor(0, 0, 0, 1)
    f:EnableMouse(false)

    local hb = CreateFrame("StatusBar", nil, f)
    hb:SetAllPoints(f)
    hb:SetStatusBarTexture("Interface\\TargetingFrame\\UI-StatusBar")
    hb:SetMinMaxValues(0, 1)
    hb:SetValue(1)
    hb:SetStatusBarColor(0, 1, 0, 0.7)
    -- StatusBar is mouse-enabled by default; disable it so clicks/hover pass
    -- through to the secure button underneath (otherwise it steals focus).
    hb:EnableMouse(false)
    f.hb = hb

    -- Mana/power bar: a strip at the very bottom of the button (like HealBot's
    -- bar2), anchored to the frame's bottom edge with an explicit height so it
    -- always reaches the bottom and never collapses. The HP bar's bottom is
    -- raised by bar2size so the two never overlap. Hidden when bar2size is 0 or
    -- the unit has no power.
    local mb = CreateFrame("StatusBar", nil, f)
    mb:SetStatusBarTexture("Interface\\TargetingFrame\\UI-StatusBar")
    mb:SetMinMaxValues(0, 100)
    mb:SetValue(100)
    mb:SetHeight(0)
    mb:SetPoint("BOTTOMLEFT", f, "BOTTOMLEFT", 0, 0)
    mb:SetPoint("BOTTOMRIGHT", f, "BOTTOMRIGHT", 0, 0)
    mb:EnableMouse(false)
    mb:Hide()
    -- Draw the mana strip ABOVE the HP bar so they can never occlude each other
    -- (both are StatusBars on the same parent; an explicit higher level wins).
    mb:SetFrameLevel(hb:GetFrameLevel() + 1)
    f.mb = mb

    -- Overlay frame created AFTER the statusbars so it (and its child textures)
    -- draw ON TOP of them. Textures parented directly to f would render BELOW
    -- the StatusBar child frames, hiding the icons.
    local ovl = CreateFrame("Frame", nil, f)
    ovl:SetAllPoints(f)
    ovl:EnableMouse(false)
    f.ovl = ovl

    -- Class icon + labels live on the overlay frame (same layer as the HoT
    -- icons) with a HIGHER draw sublevel, so they render above the icons.
    -- (Text on the base frame would render below the ovl child frame.)
    local ci = ovl:CreateTexture(nil, "OVERLAY")
    ci:SetDrawLayer("OVERLAY", 3)
    ci:SetHeight(16); ci:SetWidth(16)
    ci:SetPoint("LEFT", f, "LEFT", 2, 0)
    ci:SetTexture("Interface\\AddOns\\HealBot\\Images\\icon_class.tga")
    ci:Hide()
    f.ci = ci

    local nm = ovl:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    nm:SetDrawLayer("OVERLAY", 3)
    nm:SetJustifyH("LEFT")
    nm:SetTextColor(1, 1, 1)
    f.nm = nm

    local pc = ovl:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    pc:SetDrawLayer("OVERLAY", 3)
    pc:SetJustifyH("RIGHT")
    pc:SetTextColor(1, 1, 1)
    f.pc = pc

    -- HoT/debuff icon pool (slots 1..14 bottom-left row, 15 bottom-right).
    -- Filled lazily in SyncIcons by reusing HealBot's aura scan tables.
    f.icons = {}

    f:Hide()
    return f
end

-- Lazily build one icon (texture + count text) for a visual button slot.
local function GetVisualIcon(vb, idx)
    local ic = vb.icons[idx]
    if ic then return ic end
    local tex = vb.ovl:CreateTexture(nil, "OVERLAY")
    tex:SetDrawLayer("OVERLAY", 2)
    tex:Hide()
    local cnt = vb.ovl:CreateFontString(nil, "OVERLAY", "NumberFontNormalSmall")
    cnt:SetDrawLayer("OVERLAY", 4)   -- above the icon texture (sublevel 2)
    cnt:SetTextColor(1, 1, 1)
    cnt:Hide()
    local stk = vb.ovl:CreateFontString(nil, "OVERLAY", "NumberFontNormalSmall")
    stk:SetDrawLayer("OVERLAY", 4)
    stk:SetTextColor(1, 1, 0)
    stk:Hide()
    ic = { tex = tex, cnt = cnt, stk = stk }
    vb.icons[idx] = ic
    return ic
end

-- Lazily build one dispellable-debuff icon (texture + count text) on a separate
-- pool anchored to the LEFT edge, so it never collides with the HoT row.
local function GetVisualDispelIcon(vb, idx)
    vb.dicons = vb.dicons or {}
    local ic = vb.dicons[idx]
    if ic then return ic end
    local tex = vb.ovl:CreateTexture(nil, "OVERLAY")
    tex:SetDrawLayer("OVERLAY", 2)
    tex:Hide()
    local cnt = vb.ovl:CreateFontString(nil, "OVERLAY", "NumberFontNormalSmall")
    cnt:SetDrawLayer("OVERLAY", 4)
    cnt:SetTextColor(1, 1, 1)
    cnt:Hide()
    -- Stack-count text (bottom-LEFT, yellow), mirroring the HoT row. Kept
    -- separate from `cnt` (the duration timer, bottom-RIGHT) so both can show.
    local stk = vb.ovl:CreateFontString(nil, "OVERLAY", "NumberFontNormalSmall")
    stk:SetDrawLayer("OVERLAY", 4)
    stk:SetTextColor(1, 1, 0)
    stk:Hide()
    ic = { tex = tex, cnt = cnt, stk = stk }
    vb.dicons[idx] = ic
    return ic
end

local function GetVisualButton(i)
    if not visual.vb[i] then visual.vb[i] = MakeVisualButton(visual) end
    return visual.vb[i]
end

-- Visual buttons for the PET HEADER's children, in a pool separate from the
-- group grid's visual.vb[1..MAX] so a pet bar never overwrites a group bar's
-- visual. Indexed by the child's slot number (child1 -> petvb[1], ...).
local function GetPetVisualButton(i)
    if not visual.petvb then visual.petvb = {} end
    if not visual.petvb[i] then visual.petvb[i] = MakeVisualButton(visual) end
    return visual.petvb[i]
end

-- Forward declarations: the overlay sync below binds clicks, but BindClicks /
-- ApplyResBind are defined further down. Declare the locals here so the overlay
-- functions capture them (same pattern as `local SyncIcons` below).
local BindClicks, ApplyResBind

-- TAINTED overlay click button (Plan A). Created by our (tainted) code from
-- Blizzard's HealBot_SecureBarTemplate, which inherits SecureUnitButtonTemplate
-- and whose OnClick is Blizzard's trusted SecureUnitButton_OnClick -- so a click
-- casts in combat (the click path never touches tainted code), yet because the
-- frame is tainted, SetAttribute/SetPoint/unit-assignment are all allowed during
-- combat-lockdown. This is exactly the classic HealBot pattern, applied as a
-- transparent click layer over each protected SecureGroupHeader child.
local function MakeOverlayButton(parent)
    local b = CreateFrame("Button", nil, parent, "HealBot_SecureBarTemplate")
    b:EnableMouse(true)
    b:EnableMouseWheel(false)
    -- Parented directly to UIParent (not the visual container) at a frame level
    -- ABOVE the secure header (25) so the overlay -- not the protected child it
    -- sits over -- is the mouse focus and tooltip target. Within the LOW strata,
    -- frames sort by level, so a UIParent child at 26 draws above the header's
    -- children; a child of the level-21 visual container would draw BELOW them.
    b:SetFrameStrata("LOW")
    b:SetFrameLevel(26)
    b.hbsp_overlay = true
    -- Same vehicle/NPC remap the protected children use: a member possessing an
    -- NPC is healed as that NPC (raidpetN/pet) at click time.
    b:SetAttribute("toggleForVehicle", true)
    b:SetWidth(1); b:SetHeight(1)
    b:Hide()
    return b
end

local function GetOverlayButton(pool, i)
    if not pool[i] then pool[i] = MakeOverlayButton(UIParent) end
    return pool[i]
end

-- Place one overlay button over a secure child and (re)bind it to that child's
-- CURRENT unit. Runs every tick, in combat too. Positioning follows the child's
-- live geometry; the bind is refreshed whenever the underlying unit token
-- changes, which is precisely the reflow case the protected child could not
-- handle on its own.
--
-- IMPORTANT: the overlay is NEVER anchored to the secure child. Anchoring a
-- SecureUnitButtonTemplate frame to a protected frame is itself a secure
-- violation in combat (that is what triggered the "HealBot blocked" lockdown).
-- Instead we read the child's screen rect (GetLeft/Right/Top/Bottom -- reading
-- geometry is always allowed) and anchor the overlay to UIParent with absolute
-- offsets, so the overlay stays a plain tainted frame positioned by tainted code.
local function SyncOverlay(ov, child, index)
    if not (child and child:IsShown()) then ov:Hide(); return end
    local l, r, t, b = child:GetLeft(), child:GetRight(), child:GetTop(), child:GetBottom()
    if not l then ov:Hide(); return end
    -- TEMP DIAG: pcall each protected-capable op so the FIRST secure violation
    -- prints its exact message + which op fired, instead of the generic lockdown.
    local function op(label, fn, ...)
        local ok, err = pcall(fn, ...)
        if not ok and not HealBot_SecurePanel._diagDone then
            HealBot_SecurePanel._diagDone = true
            DEFAULT_CHAT_FRAME:AddMessage("|cffff4444[HBSP-DIAG] " .. label .. ": " .. tostring(err) .. "|r")
        end
    end
    if ov._ancL ~= l or ov._ancR ~= r or ov._ancT ~= t or ov._ancB ~= b then
        ov._ancL, ov._ancR, ov._ancT, ov._ancB = l, r, t, b
        op("ClearAllPoints", ov.ClearAllPoints, ov)
        op("SetPoint", ov.SetPoint, ov, "BOTTOMLEFT", UIParent, "BOTTOMLEFT", l, b)
        op("SetPoint2", ov.SetPoint, ov, "TOPRIGHT", UIParent, "BOTTOMLEFT", r, t)
    end
    op("Show", ov.Show, ov)
    op("GetAttr", ov.GetAttribute, ov, "unit")
    local cu = SecureButton_GetUnit(child)
    if ov:GetAttribute("unit") ~= cu then op("SetUnit", ov.SetAttribute, ov, "unit", cu) end
    op("BindClicks", BindClicks, ov, index)
    op("ApplyResBind", ApplyResBind, ov)
end

-- Forward declaration: defined after SyncVisual, called from within it.
local SyncIcons
local lastIconDbg = "never"

-- Self-contained helpers (aura stacks, range/res spells, power-bar color) live
-- in HealBot_SecurePanel_Util.lua and are exposed on the global HBSD table.
-- Aliased as same-named locals here so the call sites below stay unchanged.
local AuraStacks        = HBSD.AuraStacks
local HBSD_RangeSpell   = HBSD.RangeSpell
local HBSD_TargetInRange = HBSD.TargetInRange
local HBSD_ShouldDimUnit = HBSD.ShouldDimUnit
local HBSD_ResSpell     = HBSD.ResSpell
local HBSD_InResRange   = HBSD.InResRange

-- "Being resurrected" detection: reuse HealBot's own authoritative tracker
-- (HealBot_Ressing, populated via its healer comms + its own casts). The 3.3.5
-- combat log can't reveal other players' res casts in time (SPELL_CAST_START
-- isn't broadcast for others and SUCCESS arrives after the target is alive),
-- so HealBot's cross-healer comms is the only reliable source.
-- GUID -> expiry time for the player's OWN in-flight resurrection cast. The
-- 3.3.5 combat log broadcasts SPELL_CAST_START for our own spells, so we can
-- flag the target ourselves; other healers are covered by HealBot's comms.
local ownRes = {}
local ownMassResExpiry = 0
local lastResCast = "none"
local RES_SPELL_IDS = { [2006] = true, [50769] = true, [7328] = true, [2008] = true, [20484] = true }
local MASS_RES_SPELL_ID = 21204  -- Mass Resurrection (priest)

local function HBSD_BeingRessd(unit)
    if not UnitIsDeadOrGhost then return false end
    if not (UnitIsDeadOrGhost(unit) and not (UnitIsFeignDeath and UnitIsFeignDeath(unit))) then return false end
    -- Another healer running HealBot: broadcast via its CTRA comms tracker.
    if HealBot_RetHealBot_Ressing and HealBot_UnitGUID then
        local g = HealBot_UnitGUID(unit)
        if g then
            local ok, r = pcall(HealBot_RetHealBot_Ressing, g)
            if ok and r ~= nil and r ~= false then return true end
        end
    end
    -- Mass resurrection (AoE, no destGUID): flag every dead friendly briefly.
    if ownMassResExpiry > GetTime() then return true end
    -- Our own in-flight single-target res cast (short-lived, set by the
    -- combat-log frame).
    if HealBot_UnitGUID then
        local g = HealBot_UnitGUID(unit)
        local exp = g and ownRes[g]
        if exp then
            if exp > GetTime() then return true else ownRes[g] = nil end
        end
    end
    return false
end

-- More self-contained helpers from HealBot_SecurePanel_Util.lua (see above).
local PowerColor        = HBSD.PowerColor
local BuildDispelSpellMap = HBSD.BuildDispelSpellMap
local DispelableTypes   = HBSD.DispelableTypes
local ScanDispellables  = HBSD.ScanDispellables
local ScanStealables    = HBSD.ScanStealables
local HBSD_LiveAuraTex  = HBSD.LiveAuraTex
local HBSD_IsPetToken   = HBSD.IsPetToken
local HBSD_IsVehicleUnit = HBSD.IsVehicleUnit
local HBSD_DisplayUnit = HBSD.DisplayUnit
local HBSD_ShouldShowBarIcons = HBSD.ShouldShowBarIcons
local HBSD_ScanAllAuras = HBSD.ScanAllAuras
local HBSD_ScanHarmfulAuras = HBSD.ScanHarmfulAuras
local DispelBarColor    = HBSD.DispelBarColor
local HBSD_FormatHealth = HBSD.FormatHealth

-- Render the dispellable-debuff icons along the LEFT edge of the bar (HealBot
-- puts its tracked-debuff icon on the opposite side from the HoT row). Uses the
-- list ScanDispellables stashed on the button in SyncVisual.
local MAX_DISPEL_ICONS = 6

-- Shared fit for one icon zone: pick the largest icon size (<= pref) that keeps
-- n icons inside availW x availH using up to maxRows rows; if even MIN_ICON can't
-- fit, use MIN_ICON and fit as many columns as possible. Returns iScale, perRow,
-- maxFitRows. Pure (no panel state) so both the dispellable and HoT rows reuse it.
local function FitIconGrid(n, availW, availH, pref, MIN_ICON, GAP, maxRows)
    if n <= 0 then return pref, 1, 1 end
    if availW < MIN_ICON then availW = MIN_ICON end
    if availH < MIN_ICON then availH = MIN_ICON end
    local function sizeForCols(per)
        if per <= 0 then return pref end
        return math.floor((availW - (per - 1) * GAP) / per)
    end
    local function sizeForRows(rows)
        if rows <= 1 then return availH end
        return math.floor((availH - (rows - 1) * GAP) / rows)
    end
    local bestSize, bestPer = 0, math.max(1, n)
    for rows = 1, maxRows do
        local per = math.ceil(n / rows)
        local s = math.min(pref, sizeForCols(per), sizeForRows(rows))
        if s >= MIN_ICON and (s > bestSize or (s == bestSize and rows < math.ceil(n / bestPer))) then
            bestSize, bestPer = s, per
        end
    end
    local iScale, perRow
    if bestSize >= MIN_ICON then
        iScale, perRow = bestSize, bestPer
    else
        iScale = MIN_ICON
        perRow = math.max(1, math.floor((availW + GAP) / (MIN_ICON + GAP)))
    end
    local maxFitRows = math.max(1, math.floor((availH + GAP) / (iScale + GAP)))
    if maxFitRows > maxRows then maxFitRows = maxRows end
    return iScale, perRow, maxFitRows
end

-- Width of the reserved LEFT zone for the dispellable-debuff row, shared by both
-- rows so they agree on the boundary (no cyclic dependency). Depends only on the
-- dispellable COUNT and the configured icon size, capped to 45% of the bar width
-- so the HoT row always keeps usable space. Returns 0 when there are no debuffs.
local function DispelZoneWidth(vb, bheight, scale)
    local W = vb:GetWidth() or 0
    local ndisp = #(vb.dispellables or {})
    if ndisp > MAX_DISPEL_ICONS then ndisp = MAX_DISPEL_ICONS end
    if ndisp <= 0 or W <= 0 then return 0 end
    local pref = (bheight * scale) - 2
    if pref < 8 then pref = 8 end
    local needed = 1 + ndisp * (pref + 1)
    local cap = math.floor(W * 0.45)
    if needed > cap then needed = cap end
    return needed
end

-- Resolve an icon item's texture, falling back to HealBot's own cached icon by
-- spell name when the direct UnitAura scan returned an empty texture. On this
-- Sirus client some auras on an NPC/pet token report a blank icon (the aura
-- exists -- timer/stacks render -- but the texture field is empty); HealBot's
-- HealBot_Icon_Texture cache has the real path. Mirrors the standard player-HoT
-- path's fallback so pet/NPC icons aren't blank.
local function HBSD_IconTex(item)
    local tex = item.tex
    if (not tex or tex == "") and item.name and HealBot_Icon_Texture then
        tex = HealBot_Icon_Texture(item.name)
    end
    return tex
end

local function RenderDispellables(vb)
    -- Same rationale as SyncIcons: during a possession mini-game, only the
    -- NPC/pet tokens carry real auras, so hide the dispellable row on player bars.
    local unit = vb._unit
    if unit and not HBSD_ShouldShowBarIcons(unit) then
        for i = 1, MAX_DISPEL_ICONS do
            if vb.dicons and vb.dicons[i] then vb.dicons[i].tex:Hide(); vb.dicons[i].cnt:Hide(); vb.dicons[i].stk:Hide() end
        end
        return 0
    end
    local list = vb.dispellables or {}
    local cfg = Healbot_Config_Skins
    local sk = cfg and cfg.Current_Skin
    local bheight = (cfg and cfg.bheight and cfg.bheight[sk]) or 22
    local scale = (cfg and cfg.IconScale and cfg.IconScale[sk]) or 0.7
    local pref = (bheight * scale) - 2
    if pref < 8 then pref = 8 end
    local MIN_ICON = 8
    local GAP = 1
    local x2 = cfg.HoTx2Bar and cfg.HoTx2Bar[sk] == 1
    local durShow = (cfg and cfg.IconTextDurationShow and cfg.IconTextDurationShow[sk]) or 9
    local durWarn = (cfg and cfg.IconTextDurationWarn and cfg.IconTextDurationWarn[sk]) or 3
    local textScale = (cfg and cfg.IconTextScale and cfg.IconTextScale[sk]) or 0.75
    -- Lift above the mana strip (set by SyncVisual before this runs) so the
    -- left dispellable icons don't cover the power bar.
    local manaH = vb._manaH or 0
    -- Fit the debuffs inside the reserved LEFT zone (shared width with the HoT
    -- row via DispelZoneWidth). Same adaptive fit as the HoT row: shrink and wrap
    -- to a 2nd row when many debuffs, hide the overflow past the row cap.
    local W = vb:GetWidth() or (bheight * 5)
    local barH = vb:GetHeight() or bheight
    local zoneW = DispelZoneWidth(vb, bheight, scale)
    local availW = zoneW - 1
    if availW < MIN_ICON then availW = MIN_ICON end
    local availH = barH - manaH - 2
    if availH < MIN_ICON then availH = MIN_ICON end
    local n = #list
    if n > MAX_DISPEL_ICONS then n = MAX_DISPEL_ICONS end
    local maxRows = x2 and 2 or 1
    local iScale, perRow, maxFitRows = FitIconGrid(n, availW, availH, pref, MIN_ICON, GAP, maxRows)
    local visible = perRow * maxFitRows
    if visible > MAX_DISPEL_ICONS then visible = MAX_DISPEL_ICONS end
    local shown = 0
    for i = 1, MAX_DISPEL_ICONS do
        local ic = GetVisualDispelIcon(vb, i)
        local item = (i <= visible) and list[i] or nil
        if item then
            ic.tex:SetTexture(HBSD_IconTex(item))
            ic.tex:SetTexCoord(0, 1, 0, 1)
            ic.tex:SetWidth(iScale); ic.tex:SetHeight(iScale)
            ic.tex:ClearAllPoints()
            -- Grow rightward from the left edge, wrapping to a 2nd row above the
            -- first, all inside the reserved zone, lifted above the mana strip.
            local col = (i - 1) % perRow
            local row = math.floor((i - 1) / perRow)
            ic.tex:SetPoint("BOTTOMLEFT", vb, "BOTTOMLEFT", 1 + col * (iScale + GAP), 1 + manaH + row * (iScale + GAP))
            ic.tex:SetAlpha(1)
            ic.tex:Show()
            if item.sec >= 0 and item.sec <= durShow then
                ic.cnt:SetFont(ic.cnt:GetFont(), math.max(8, iScale * textScale), "OUTLINE")
                ic.cnt:SetText(item.sec)
                if item.sec <= durWarn then ic.cnt:SetTextColor(1, 0, 0, 1)
                else ic.cnt:SetTextColor(1, 1, 1, 1) end
                ic.cnt:ClearAllPoints()
                ic.cnt:SetPoint("BOTTOMRIGHT", ic.tex, "BOTTOMRIGHT", 1, 0)
                ic.cnt:Show()
            else
                ic.cnt:Hide()
            end
            -- Stack count in the bottom-LEFT corner (yellow), like the HoT row.
            local stacks = AuraStacks(unit, item.name)
            if stacks and stacks > 1 then
                ic.stk:SetFont(ic.stk:GetFont(), math.max(8, iScale * textScale), "OUTLINE")
                ic.stk:SetText(stacks)
                ic.stk:SetTextColor(1, 1, 0, 1)
                ic.stk:ClearAllPoints()
                ic.stk:SetPoint("BOTTOMLEFT", ic.tex, "BOTTOMLEFT", 1, 0)
                ic.stk:Show()
            else
                ic.stk:Hide()
            end
            shown = shown + 1
        else
            ic.tex:Hide(); ic.cnt:Hide(); ic.stk:Hide()
        end
    end
    return shown
end

-- Name-fitting helper lives in HealBot_SecurePanel_Util.lua (HBSD.FitName).
local HBSD_FitName = HBSD.FitName

-- Position a visual button exactly over its secure button and refresh its look.
-- Anchoring a tainted frame to a secure frame with SetPoint only READS the
-- secure frame's geometry; it does not modify or taint it. This is simpler and
-- more robust than recomputing GetCenter coordinates.
local function SyncVisual(vb, secureBtn)
    if not secureBtn:IsShown() then vb:Hide(); return end
    -- Re-anchor the visual frame only when the secure button's geometry actually
    -- changed. ClearAllPoints+SetPoint every tick forces the whole visual subtree
    -- (health bar, mana bar, icon row) to re-layout 10x/sec per bar, which was a
    -- measurable FPS cost in raids. Geometry only moves on relayout/drag/resize.
    local l, r, t, b = secureBtn:GetLeft(), secureBtn:GetRight(), secureBtn:GetTop(), secureBtn:GetBottom()
    if l and (vb._ancL ~= l or vb._ancR ~= r or vb._ancT ~= t or vb._ancB ~= b) then
        vb._ancL, vb._ancR, vb._ancT, vb._ancB = l, r, t, b
        vb:ClearAllPoints()
        vb:SetPoint("TOPLEFT", secureBtn, "TOPLEFT", 0, 0)
        vb:SetPoint("BOTTOMRIGHT", secureBtn, "BOTTOMRIGHT", 0, 0)
    end

    local unit = SecureButton_GetUnit(secureBtn)
    if not unit or not UnitExists(unit) then vb:Hide(); return end
    -- Mirror the client's toggleForVehicle remap for the DISPLAY: a raid/party
    -- member (or self) who is possessing an NPC is shown/healed as that NPC
    -- (raidpetN/pet), so the bar keeps its group-grid slot instead of dropping
    -- out. The secure click path applies the same remap, so heals land on the NPC.
    local rawUnit = unit
    unit = HBSD_DisplayUnit(unit)
    vb._unit = unit
    vb._guid = (UnitGUID and UnitGUID(unit)) or nil
    vb:Show()
    vb:SetAlpha(1)

    -- Text sits at the TOP of the bar; HoT/debuff icons occupy the bottom row,
    -- so keeping the labels up top prevents the icons from covering them.
    vb.nm:SetPoint("TOPLEFT", vb, "TOPLEFT", 4, -2)
    vb.pc:SetPoint("TOPRIGHT", vb, "TOPRIGHT", -4, -2)

    local name = UnitName(unit) or "???"
    -- While possessing an NPC, the NPC token reports the NPC's name. For the
    -- SELF bar (rawUnit=="player"), show the real player's name instead (cached
    -- from before possession) so the bar is still identifiable as yours; the
    -- bar's HP already reflects the NPC you control. Other members' bars show
    -- their NPC's name (the controllable unit).
    if rawUnit == "player" and HBSD_IsPossessing() and realPlayerName then
        name = realPlayerName
    end
    vb._rawName = name
    vb.nm:SetText(name)

    -- Enemy flag (e.g. a mind-controlled raid member). Drives a pulsing red
    -- border via the visual layer's OnUpdate so a hostile "raid" unit is
    -- obvious even though it shares a class color with a healable one.
    vb.isEnemy = (UnitExists and UnitIsEnemy and UnitIsEnemy("player", unit)) and true or false

    -- Border: focus (gold) / target (yellow) / none (black). Enemies get their
    -- border from the pulse, so leave it here.
    if vb.isEnemy then
        -- handled by PulseEnemyBorders
    elseif UnitExists("focus") and UnitIsUnit(unit, "focus") then
        vb:SetBackdropBorderColor(1, 0.82, 0)
    elseif UnitExists("target") and UnitIsUnit(unit, "target") then
        vb:SetBackdropBorderColor(1, 1, 0)
    else
        vb:SetBackdropBorderColor(0, 0, 0, 1)
    end

    -- Left icon slot: a raid target marker (метка) takes priority over the class
    -- icon -- same position and size, so it works whether the class icon is on
    -- (marker replaces it) or off (marker sits just before the name). Mirrors the
    -- classic panel, which reuses the class-icon slot for the marker.
    local showClass = Healbot_Config_Skins
        and Healbot_Config_Skins.ShowClassOnBar[Healbot_Config_Skins.Current_Skin] == 1
        and Healbot_Config_Skins.ShowClassType[Healbot_Config_Skins.Current_Skin] == 1
    local _, cls = UnitClass(unit)
    local nmLeft = 4
    local _, fsize = vb.nm:GetFont()
    local iconSize = math.floor((fsize or 12) + 0.5)
    if iconSize < 8 then iconSize = 8 end
    local markerTex = RaidTargetTexFor(GetRaidTargetIndex and GetRaidTargetIndex(unit))
    if markerTex then
        vb.ci:SetTexture(markerTex)
        vb.ci:SetTexCoord(0, 1, 0, 1)
        vb.ci:SetWidth(iconSize); vb.ci:SetHeight(iconSize)
        vb.ci:Show()
        vb.ci:ClearAllPoints()
        vb.ci:SetPoint("TOPLEFT", vb, "TOPLEFT", 2, -2)
        vb.nm:ClearAllPoints()
        nmLeft = iconSize + 4
        vb.nm:SetPoint("TOPLEFT", vb, "TOPLEFT", nmLeft, -2)
    elseif showClass and cls then
        vb.ci:SetTexture("Interface\\AddOns\\HealBot\\Images\\icon_class.tga")
        local coord = ClassIconCoord[cls] or ClassIconCoord.DEFAULT
        local col, row = coord[1], coord[2]
        vb.ci:SetTexCoord((row-1)*0.25, row*0.25, (col-1)*0.25, col*0.25)
        -- Scale the class icon to the name text's font height so it never
        -- overhangs into the bottom debuff row. (When font settings get wired
        -- up later, the icon will follow the chosen text size automatically.)
        vb.ci:SetWidth(iconSize); vb.ci:SetHeight(iconSize)
        vb.ci:Show()
        vb.ci:ClearAllPoints()
        vb.ci:SetPoint("TOPLEFT", vb, "TOPLEFT", 2, -2)
        vb.nm:ClearAllPoints()
        nmLeft = iconSize + 4
        vb.nm:SetPoint("TOPLEFT", vb, "TOPLEFT", nmLeft, -2)
    else
        vb.ci:Hide()
        vb.nm:ClearAllPoints()
        nmLeft = 4
        vb.nm:SetPoint("TOPLEFT", vb, "TOPLEFT", nmLeft, -2)
    end

    -- Offline: greyed, health text replaced with the disconnect marker.
    if UnitIsConnected and not UnitIsConnected(unit) then
        vb.nm:SetTextColor(0.5, 0.5, 0.5)
        vb.pc:SetTextColor(0.5, 0.5, 0.5)
        vb.pc:SetText(HEALBOT_DISCONNECTED_TEXT or "<DC>")
        HBSD_FitName(vb.nm, vb._rawName, vb:GetWidth() - nmLeft - 4 - vb.pc:GetStringWidth() - 4)
        vb.hb:SetMinMaxValues(0, 1)
        vb.hb:SetValue(1)
        vb.hb:SetStatusBarColor(0.3, 0.3, 0.3, 0.6)
        vb.mb:Hide()
        vb._manaH = 0
        if vb._hpFull ~= true then
            vb.hb:ClearAllPoints()
            vb.hb:SetPoint("TOPLEFT", vb, "TOPLEFT", 0, 0)
            vb.hb:SetPoint("BOTTOMRIGHT", vb, "BOTTOMRIGHT", 0, 0)
            vb._hpFull = true
        end
        vb.dispellables = nil
        RenderDispellables(vb)
        return
    end

    local hp, maxhp = UnitHealth(unit), UnitHealthMax(unit)
    -- Reachability dimming (mirrors the classic panel's "Прозрачность Вне
    -- досягаемости"): a friendly unit we can't reach with a heal is faded so
    -- the healable targets stand out. Fading the whole visual frame (backdrop +
    -- fill + text + icons) is the clearest "can't reach this one" signal.
    -- HBSD.ShouldDimUnit handles the two 3.3.5 range outcomes: IsSpellInRange==0
    -- (castable-but-too-far -> dim anyone) and ==nil (unresolvable distance).
    -- nil dims ONLY group members -- on 3.3.5 a raid/party member who is too far
    -- to be loaded on the client returns nil, so without this they'd wrongly look
    -- healable; a non-group friendly NPC (also nil) stays bright.
    local dim = HBSD_ShouldDimUnit(unit)
    -- A dead friendly is judged by RESURRECTION range, not heal range: a heal
    -- spell can't land on a corpse (IsSpellInRange 0/nil) which would fade every
    -- body regardless of distance. Instead, a dead friendly stays bright when the
    -- res spell reaches them and dims when they're too far to res -- so a body
    -- next to you reads as "ress me" while a distant corpse still fades.
    if (not vb.isEnemy) and UnitIsDeadOrGhost and UnitIsDeadOrGhost(unit) then
        local inRes = HBSD_InResRange(unit)
        dim = (inRes == false)   -- bright when in res range or unknown, dim only when confirmed too far
    end
    local cfg = Healbot_Config_Skins
    local sk = cfg and cfg.Current_Skin
    local function getc(k, dflt)
        if cfg and cfg[k] and cfg[k][sk] ~= nil then return cfg[k][sk] end
        return dflt
    end
    if dim and not vb.isEnemy then
        -- Respect the skin's "вне досягаемости" alpha but keep a floor so the
        -- bar stays recognizable (we fade the whole frame, not just the fill).
        local a = getc("bardisa", 0.35)
        if a < 0.35 then a = 0.35 end
        vb:SetAlpha(a)
    else
        vb:SetAlpha(1)
    end
    vb._dimmed = (dim and not vb.isEnemy)

    -- Name color for dead friendlies (mirrors the classic panel): green while
    -- being resurrected, red when a resurrection is available, dark red for a
    -- ghost (can't be ressed yet). Living units keep the white name.
    local beingRes = HBSD_BeingRessd(unit)
    vb._beingRes = beingRes
    local deadFriendly = (not vb.isEnemy) and UnitIsDeadOrGhost and UnitIsDeadOrGhost(unit)
        and not (UnitIsFeignDeath and UnitIsFeignDeath(unit))
    if beingRes then
        vb.nm:SetTextColor(0.2, 1, 0.2)
    elseif deadFriendly then
        if UnitIsGhost and UnitIsGhost(unit) == 1 then
            vb.nm:SetTextColor(0.8, 0, 0)
        elseif HBSD_InResRange(unit) == false then
            -- Dead and reachable by heal-range check but too far for the
            -- resurrection spell: orange = "dead but you can't res from here".
            vb.nm:SetTextColor(1, 0.6, 0)
        else
            vb.nm:SetTextColor(1, 0.2, 0.2)
        end
    else
        vb.nm:SetTextColor(1, 1, 1)
    end
    vb.pc:SetTextColor(1, 1, 1)
    vb.pc:SetText(HBSD_FormatHealth(hp, maxhp))
    HBSD_FitName(vb.nm, vb._rawName, vb:GetWidth() - nmLeft - 4 - vb.pc:GetStringWidth() - 4)
    vb.hb:SetMinMaxValues(0, maxhp)
    vb.hb:SetValue(hp)
    local c = RAID_CLASS_COLORS and RAID_CLASS_COLORS[cls]
    if c then vb.hb:SetStatusBarColor(c.r, c.g, c.b, 0.7) end

    -- Dispellable debuffs: scan once here, stash on the button for SyncIcons,
    -- and (when the user enabled "цвет бара по дебафу") recolor the health bar
    -- to the debuff-type color, mirroring HealBot's CDC bar coloring.
    -- On a hostile unit this is pointless: those debuffs are your raid's damage
    -- on the boss, not something you can (or want to) dispel. Skip it entirely.
    local dispellables, firstType
    if vb.isEnemy then
        dispellables = {}
    else
        dispellables, firstType = ScanDispellables(unit)
    end
    vb.dispellables = dispellables
    if #dispellables > 0 and HealBot_Config and HealBot_Config.CDCshownHB == 1 then
        local dr, dg, db = DispelBarColor(firstType)
        if dr then vb.hb:SetStatusBarColor(dr, dg, db, 0.85) end
    end

    -- Cast highlight (classic look): the unit I'm currently casting on reads
    -- slightly LIGHTER for the whole cast. Blend the current fill toward white
    -- while this bar's name matches the cast target. Matched by name so it also
    -- works for pets/NPCs. Instant casts fire no STOP, so the target carries a
    -- short expiry (set on SENT, cleared on START) -- drop it once it lapses.
    if castTargetName and castTargetExpiry and GetTime() > castTargetExpiry then
        castTargetName = nil
        castTargetExpiry = nil
    end
    if castTargetName and vb._rawName == castTargetName then
        local r, g, b = vb.hb:GetStatusBarColor()
        vb.hb:SetStatusBarColor(r + (1 - r) * 0.45, g + (1 - g) * 0.45, b + (1 - b) * 0.45, 0.85)
    end

    -- Mana/power bar (bar3): height from bar2size, value = power %, color by
    -- power type. Hidden when bar2size is 0 or the unit has no power.
    local manaH = (cfg and cfg.bar2size and cfg.bar2size[cfg.Current_Skin]) or 0
    local maxmp = UnitManaMax(unit)
    if manaH > 0 and maxmp > 0 then
        vb._manaH = manaH
        vb.mb:SetHeight(manaH)
        vb.mb:SetMinMaxValues(0, maxmp)
        vb.mb:SetValue(UnitMana(unit))
        local mr, mg, mb = PowerColor(unit)
        vb.mb:SetStatusBarColor(mr, mg, mb, 0.9)
        vb.mb:Show()
        -- Raise the HP bar's bottom so it stops ABOVE the mana bar. Positive Y
        -- is up in WoW, so +manaH lifts the HP bottom off the mana strip (the
        -- old -manaH pushed HP DOWN past the button edge, covering the mana).
        if vb._hpFull ~= false then
            vb.hb:ClearAllPoints()
            vb.hb:SetPoint("TOPLEFT", vb, "TOPLEFT", 0, 0)
            vb.hb:SetPoint("BOTTOMRIGHT", vb, "BOTTOMRIGHT", 0, manaH)
            vb._hpFull = false
        end
    else
        vb.mb:Hide()
        vb._manaH = 0
        if vb._hpFull ~= true then
            vb.hb:ClearAllPoints()
            vb.hb:SetPoint("TOPLEFT", vb, "TOPLEFT", 0, 0)
            vb.hb:SetPoint("BOTTOMRIGHT", vb, "BOTTOMRIGHT", 0, 0)
            vb._hpFull = true
        end
    end

    SyncIcons(vb, unit)
    RenderDispellables(vb)
end

-- Render HoT/debuff icons onto a visual button by REUSING HealBot's aura scan
-- engine. HealBot already populates GUID-keyed tables (icons slot map + expiry
-- times) regardless of which panel is visible, and exposes them via the global
-- accessors HealBot_retHoTdetails / HealBot_Icon_Texture / HealBot_HoT_AlphaValue.
-- We never touch the secure buttons here; this is pure display on the tainted
-- visual layer.
local MAX_ICONS = 15

-- Lay out a prepared icon list ({ tex, sec, name, plus? }) along the bottom
-- edge of the button, honoring the skin's HoTposBar direction (==1 grows
-- left-to-right, otherwise right-to-left like HealBot's default), wrapping to a
-- 2nd row in double-row (x2) mode. Shared by the ally HoT path and the enemy
-- stealable-buff path.
local function LayoutIcons(vb, list, unit)
    local cfg = Healbot_Config_Skins
    local sk = cfg and cfg.Current_Skin
    local bheight = (cfg.bheight and cfg.bheight[sk]) or 22
    local scale = (cfg.IconScale and cfg.IconScale[sk]) or 0.7
    local pref = (bheight * scale) - 2
    if pref < 6 then pref = 6 end
    local MIN_ICON = 8
    local x2 = cfg.HoTx2Bar and cfg.HoTx2Bar[sk] == 1
    local rtl = not (cfg.HoTposBar and cfg.HoTposBar[sk] == 1)
    local durShow = (cfg.IconTextDurationShow and cfg.IconTextDurationShow[sk]) or 9
    local durWarn = (cfg.IconTextDurationWarn and cfg.IconTextDurationWarn[sk]) or 3
    local textScale = (cfg.IconTextScale and cfg.IconTextScale[sk]) or 0.75
    -- Lift the icon row above the mana/power strip so it never covers it. The
    -- mana bar lives at the very bottom of the button (height bar2size); the
    -- icons sit in the HP area just above it, like the classic panel.
    -- vb._manaH is set by SyncVisual (which runs before this) to the shown
    -- mana height, or 0 when the unit has no mana bar.
    local manaH = vb._manaH or 0

    -- ADAPTIVE FIT. The configured per-row count is fixed (14 / 7) and ignores the
    -- bar's actual width, so on narrow bars the row overflowed past the bar edge.
    -- Instead, pick the LARGEST icon size (up to the configured one) that keeps the
    -- whole set inside the bar's usable box (width x height above the mana strip),
    -- using up to 2 rows when the skin enables double-row. If even the minimum icon
    -- size can't fit them all, shrink to the minimum and HIDE the overflow.
    local n = #list
    if n > MAX_ICONS then n = MAX_ICONS end
    local W = vb:GetWidth() or (bheight * 5)
    local barH = vb:GetHeight() or bheight
    local GAP = 1
    local MARGIN = 2
    -- SPLIT-ZONES: the LEFT zone is reserved for the dispellable-debuff row (its
    -- width is shared with RenderDispellables via DispelZoneWidth so both agree on
    -- the boundary). When there are NO dispellables the zone is 0 and the HoT row
    -- uses the full bar width (minus a 1px edge margin).
    local dispellableW = DispelZoneWidth(vb, bheight, scale)
    local availW = W - MARGIN - dispellableW
    if availW < MIN_ICON then availW = MIN_ICON end
    local availH = barH - manaH - 2
    if availH < MIN_ICON then availH = MIN_ICON end

    local maxRows = x2 and 2 or 1
    local iScale, perRow, maxFitRows = FitIconGrid(n, availW, availH, pref, MIN_ICON, GAP, maxRows)
    local visible = perRow * maxFitRows
    if visible > MAX_ICONS then visible = MAX_ICONS end

    local placed = 0
    for i = 1, MAX_ICONS do
        local ic = GetVisualIcon(vb, i)
        local item = (i <= visible) and list[i] or nil
        if item then
            ic.tex:SetTexture(HBSD_IconTex(item))
            ic.tex:SetTexCoord(0, 1, 0, 1)
            ic.tex:SetWidth(iScale); ic.tex:SetHeight(iScale)
            -- HealBot_HoT_AlphaValue fades a HoT as it nears expiry (sec 0..6)
            -- but returns 0 for sec<0. In OUR direct scan sec<0 means "no
            -- expiration time" (a PERMANENT aura, e.g. the mini-game's
            -- Примерзание freeze), NOT expired -- so HealBot's fade made those
            -- icons invisible (alpha 0, no timer either). Apply the fade only in
            -- its intended 0..6 window; permanent auras stay full alpha.
            local alpha = 1
            if item.sec >= 0 and item.sec < 6 and HealBot_HoT_AlphaValue then
                alpha = HealBot_HoT_AlphaValue(item.sec)
            end
            ic.tex:SetAlpha(alpha)
            local col = ((i - 1) % perRow)          -- 0-based column
            local row = math.floor((i - 1) / perRow) -- 0-based row index
            ic.tex:ClearAllPoints()
            if rtl then
                ic.tex:SetPoint("BOTTOMRIGHT", vb, "BOTTOMRIGHT",
                    -1 - col * (iScale + 1), 1 + manaH + row * (iScale + 1))
            else
                ic.tex:SetPoint("BOTTOMLEFT", vb, "BOTTOMLEFT",
                    1 + dispellableW + col * (iScale + 1), 1 + manaH + row * (iScale + 1))
            end
            ic.tex:Show()
            -- Duration text below the icon, shown only within the configured
            -- window; red inside the warn window (mirrors HealBot).
            if item.sec >= 0 and item.sec <= durShow then
                ic.cnt:SetFont(ic.cnt:GetFont(), math.max(8, iScale * textScale), "OUTLINE")
                ic.cnt:SetText(item.sec)
                if item.sec <= durWarn then
                    -- Druid Swiftmend cue: for Rejuvenation/Regrowth about to
                    -- expire, green if Swiftmend is ready (you can still save
                    -- the target), red otherwise. Mirrors HealBot.
                    local green = false
                    local rej = rawget(_G, "HEALBOT_REJUVENATION")
                    local reg = rawget(_G, "HEALBOT_REGROWTH")
                    local sm = rawget(_G, "HEALBOT_SWIFTMEND")
                    if sm and (item.name == rej or item.name == reg) then
                        local start, dur = GetSpellCooldown(sm)
                        if start and dur and (start + dur) == 0 then green = true end
                    end
                    if green then
                        ic.cnt:SetTextColor(0, 1, 0, 1)
                    else
                        ic.cnt:SetTextColor(1, 0, 0, 1)
                    end
                else
                    ic.cnt:SetTextColor(1, 1, 1, 1)
                end
                ic.cnt:ClearAllPoints()
                ic.cnt:SetPoint("BOTTOMRIGHT", ic.tex, "BOTTOMRIGHT", 1, 0)
                ic.cnt:Show()
            else
                ic.cnt:Hide()
            end
            -- Stack count in the bottom-LEFT corner (yellow), or the shield's
            -- "+" marker (white) when both shield and Weakened Soul are up.
            local stacks = AuraStacks(unit, item.name)
            if item.plus then
                ic.stk:SetFont(ic.stk:GetFont(), math.max(8, iScale * textScale), "OUTLINE")
                ic.stk:SetText("+")
                ic.stk:SetTextColor(1, 1, 1, 1)
                ic.stk:ClearAllPoints()
                ic.stk:SetPoint("TOPRIGHT", ic.tex, "TOPRIGHT", 1, 0)
                ic.stk:Show()
            elseif stacks and stacks > 1 then
                ic.stk:SetFont(ic.stk:GetFont(), math.max(8, iScale * textScale), "OUTLINE")
                ic.stk:SetText(stacks)
                ic.stk:SetTextColor(1, 1, 0, 1)
                ic.stk:ClearAllPoints()
                ic.stk:SetPoint("BOTTOMLEFT", ic.tex, "BOTTOMLEFT", 1, 0)
                ic.stk:Show()
            else
                ic.stk:Hide()
            end
            placed = placed + 1
        else
            ic.tex:Hide(); ic.cnt:Hide(); ic.stk:Hide()
        end
    end
    lastIconDbg = string.format("%s | placed=%d iScale=%s x2=%s", lastIconDbg, placed, tostring(iScale), tostring(x2))
end

SyncIcons = function(vb, unit)
    -- While possessing an NPC, only the NPC/pet tokens carry the mini-game's
    -- auras. Suppress the icon row on every player bar so stale/garbage HoT
    -- entries don't render orphan or timer-only icons on the group grid.
    if not HBSD_ShouldShowBarIcons(unit) then
        for i = 1, MAX_ICONS do
            if vb.icons[i] then vb.icons[i].tex:Hide(); vb.icons[i].cnt:Hide(); vb.icons[i].stk:Hide() end
        end
        return
    end
    local cfg = Healbot_Config_Skins
    local sk = cfg and cfg.Current_Skin
    local show = cfg and cfg.ShowHoTicons and cfg.ShowHoTicons[sk] == 1
        and cfg.HoTonBar and cfg.HoTonBar[sk] ~= 0
    if not (show and HealBot_UnitGUID and HealBot_retHoTdetails) then
        lastIconDbg = string.format("gate: show=%s GUID=%s ret=%s",
            tostring(show), tostring(HealBot_UnitGUID ~= nil), tostring(HealBot_retHoTdetails ~= nil))
        for i = 1, MAX_ICONS do
            if vb.icons[i] then vb.icons[i].tex:Hide(); vb.icons[i].cnt:Hide(); vb.icons[i].stk:Hide() end
        end
        return
    end

    -- Enemy: the HoT/debuff row is meaningless (those are the debuffs YOUR
    -- raid stacked on the boss, which you can't and shouldn't dispel). Show
    -- only what's useful on a hostile target: Magic-type buffs you can steal
    -- or purge (Spellsteal / Purge). Build the same shape of list and reuse
    -- the layout below.
    if vb.isEnemy then
        local steal = ScanStealables(unit)
        local slist = {}
        for i = 1, #steal do
            local s = steal[i]
            if s.tex and s.tex ~= "" and s.sec >= 0 then
                slist[#slist + 1] = { tex = s.tex, sec = s.sec, name = s.name }
            end
        end
        lastIconDbg = string.format("enemy steal=%d", #slist)
        LayoutIcons(vb, slist, unit)
        return
    end

    -- Pet/NPC token OR a possessing (vehicle) player. HealBot's HoT/debuff
    -- engine keys off real player GUIDs and tracks nothing for pet tokens, and
    -- even for veh=true players it doesn't know the mini-game's custom auras
    -- (some are debuffs, some -- like the "care of the kindly heart" buff --
    -- are HELPFUL). For a NORMAL pet, only its own harmful auras matter -- its
    -- helpful buffs are its own and tell you nothing, so scan HARMFUL only.
    -- During a possession mini-game the NPC's helpful markers ARE meaningful,
    -- so scan both HARMFUL and HELPFUL there.
    if HBSD_IsPetToken(unit) or HBSD_IsVehicleUnit(unit) then
        local auras = HBSD_IsPossessing() and HBSD_ScanAllAuras(unit) or HBSD_ScanHarmfulAuras(unit)
        -- Split into the SAME two zones the normal (non-possession) panel uses:
        -- harmful auras go to the LEFT debuff row (vb.dispellables, drawn by
        -- RenderDispellables) and helpful buffs to the RIGHT HoT row (LayoutIcons).
        -- Previously everything was dumped into the single buff row, so a debuff
        -- (e.g. Frostbite/Примерзание) looked like a buff.
        local buffs, debuffs = {}, {}
        for i = 1, #auras do
            local a = auras[i]
            if a.harmful then debuffs[#debuffs + 1] = a
            else buffs[#buffs + 1] = a end
        end
        vb.dispellables = debuffs
        lastIconDbg = string.format("direct buffs=%d debuffs=%d unit=%s", #buffs, #debuffs, unit)
        LayoutIcons(vb, buffs, unit)
        return
    end

    local guid = HealBot_UnitGUID(unit)
    local icons, times
    if guid and HealBot_retHoTdetails then
        icons, times = HealBot_retHoTdetails(guid)
    end
    if not icons then
        lastIconDbg = string.format("no-icons unit=%s guid=%s", tostring(unit), tostring(guid))
        for i = 1, MAX_ICONS do
            if vb.icons[i] then vb.icons[i].tex:Hide(); vb.icons[i].cnt:Hide(); vb.icons[i].stk:Hide() end
        end
        return
    end
    lastIconDbg = "icons ok"

    -- Collect active icons into an ordered list. We do NOT reuse HealBot's
    -- internal slot numbers (15/16 are reserved for the debuff/raid-target icon
    -- and vary), we just take every active aura with a resolvable texture and
    -- lay them out sequentially ourselves.
    local now = GetTime()
    local list = {}
    local dbgNoTime, dbgNoTex = 0, 0
    -- HealBot treats Power Word: Shield + its Weakened Soul debuff as ONE icon:
    -- while the shield is up it shows the shield icon; the instant the shield
    -- drops it swaps to the Weakened Soul debuff icon (keeping the timer).
    -- HealBot_TrackWS is local, so we re-derive the same decision here by
    -- checking whether the shield buff is still on the unit.
    local pwsName = rawget(_G, "HEALBOT_POWER_WORD_SHIELD")
    local wsName = rawget(_G, "HEALBOT_DEBUFF_WEAKENED_SOUL")
    local showWS = (HealBot_Config and HealBot_Config.ShowWSicon == 1)
    -- Dispellable debuffs are drawn on the LEFT row (RenderDispellables). Skip
    -- them here so they don't also appear in this right-hand HoT row (HealBot
    -- shows each debuff on one side only). vb.dispellables is set by SyncVisual
    -- before this runs.
    local dispellableName = {}
    for i = 1, #(vb.dispellables or {}) do
        local d = vb.dispellables[i]
        if d and d.name then dispellableName[d.name] = true end
    end
    for hotID, slot in pairs(icons) do
        if slot and slot > 0 then
            local t = times and times[hotID]
            if not t then
                dbgNoTime = dbgNoTime + 1
            else
                local secLeft = math.floor(t - now)
                local _, sName = strsplit("!", hotID)
                -- Prefer the LIVE aura texture (always correct on this client);
                -- HealBot's cached HealBot_Icon_Texture can hold a stale/invalid
                -- path for auras cast by other players, which rendered a blank
                -- icon while still showing the timer/stack count.
                local tex = HBSD_LiveAuraTex(unit, sName)
                if not (tex and tex ~= "") then
                    tex = HealBot_Icon_Texture and HealBot_Icon_Texture(sName)
                end
                if not (tex and tex ~= "") then tex = nil end
                if secLeft < 0 then
                    -- expired
                elseif dispellableName[sName] then
                    -- shown on the left dispellable row already
                elseif pwsName and sName == pwsName and showWS then
                    -- Shield entry: if the shield buff is gone, swap to the
                    -- Weakened Soul debuff icon (mirrors HealBot's TrackWS=="-").
                    local shieldUp = UnitBuff and UnitBuff(unit, pwsName)
                    local wsUp = (wsName and UnitDebuff) and UnitDebuff(unit, wsName)
                    if not shieldUp then
                        local wsTex = (HealBot_Icon_Texture and HealBot_Icon_Texture(wsName))
                            or (UnitDebuff and select(3, UnitDebuff(unit, wsName)))
                        if wsTex then tex = wsTex end
                    end
                    if tex then
                        -- "+" marker while BOTH shield and Weakened Soul are up
                        -- (HealBot TrackWS=="+"): the target is still debuffed,
                        -- so a fresh shield would be partly wasted. When the
                        -- debuff drops but the shield holds, the "+" disappears
                        -- -> safe to re-shield.
                        list[#list + 1] = { tex = tex, sec = secLeft, name = sName,
                            plus = (shieldUp and wsUp) and true or nil }
                    else
                        dbgNoTex = dbgNoTex + 1
                    end
                elseif not tex then
                    dbgNoTex = dbgNoTex + 1
                else
                    list[#list + 1] = { tex = tex, sec = secLeft, name = sName }
                end
            end
        end
    end
    lastIconDbg = string.format("noTime=%d noTex=%d got=%d", dbgNoTime, dbgNoTex, #list)
    LayoutIcons(vb, list, unit)
end

-- Set click attributes on a secure button. SetAttribute is allowed from tainted
-- code and does NOT taint the frame. Only safe out of combat for protected
-- attributes, so we (re)bind when out of combat and the unit changed.
BindClicks = function(secureBtn, index)
    local unit = SecureButton_GetUnit(secureBtn)
    if secureBtn.hbsp_bound == unit and rebindCountdown <= 0 then return end
    secureBtn.hbsp_bound = unit
    secureBtn.hbsp_resbound = nil
    secureBtn.hbsp_saved = nil
    if not unit then return end

    -- High id base so HealBot's shared attribute-reset cache (keyed by button.id)
    -- never collides with the classic panel's buttons (ids 1..56). rebindEpoch is
    -- added so a spec switch gives every button a fresh id, forcing HealBot to
    -- rewrite its attributes instead of skipping on the stale cache entry.
    secureBtn.id = 1000 + index + rebindEpoch
    secureBtn.unit = unit

    -- Register the same mouse buttons the classic panel uses, so every bind
    -- (LMB/RMB/MMB/Button4/5 ...) works identically. RegisterForClicks is not a
    -- protected call, so this is safe from tainted code.
    if HealBot_SecurePanel.TESTMODE then
        secureBtn:RegisterForClicks("LeftButtonUp")
        secureBtn:SetAttribute("type1", "spell")
        secureBtn:SetAttribute("spell1", HealBot_SecurePanel.TESTSPELL or "Малая волна исцеления")
        return
    end

    -- Always register for the PRESS (ButtonDown) regardless of HealBot's
    -- ButtonCastMethod setting. In 3.3.5 the release (ButtonUp) path is
    -- unreliable for these secure header buttons (only fired on fast clicks),
    -- while the press path is consistent.
    secureBtn:RegisterForClicks("LeftButtonDown", "RightButtonDown", "MiddleButtonDown",
        "Button4Down", "Button5Down", "Button6Down", "Button7Down", "Button8Down",
        "Button9Down", "Button10Down", "Button11Down", "Button12Down", "Button13Down",
        "Button14Down", "Button15Down")

    if HealBot_Action_SetAllButtonAttribs then
        HealBot_Action_SetAllButtonAttribs(secureBtn, "Enabled")
    end

end

-- Bind the class resurrection spell to LMB while the unit is a dead friendly
-- (out of combat only -- SetAttribute on a secure button is protected in
-- combat, and resurrection is an out-of-combat action anyway). When the unit
-- revives we re-run the normal bind to restore the user's LMB heal. Called
-- every updater tick (guarded by `safe`), but it only touches attributes when
-- the dead/alive state actually changes, so it's cheap in steady state.
-- Attributes we overwrite on LMB for a resurrection bind. Blizzard's
-- SecureUnitButton_OnClick (3.3.5) prefers the HELP path (helpbutton1 ->
-- type-heal1/spell-heal1) over the plain type1/spell1 for friendly units, so
-- overriding only type1/spell1 leaves the normal heal spell firing. We must
-- redirect the whole help path to the res spell. The snapshot lets us restore
-- the user's real bind directly (bypassing HealBot's hbAttribsMinReset cache,
-- which would otherwise skip the restore and leave the res spell stuck).
local RES_ATTRS = {
    "type1", "spell1", "macro1", "item1",
    "helpbutton1", "type-heal1", "spell-heal1", "macro-heal1", "item-heal1",
}

ApplyResBind = function(secureBtn)
    local unit = SecureButton_GetUnit(secureBtn)
    if not unit then return end
    local dead = UnitIsDeadOrGhost and UnitIsDeadOrGhost(unit)
        and not (UnitIsFeignDeath and UnitIsFeignDeath(unit))
    local enemy = UnitIsEnemy and UnitIsEnemy("player", unit)
    local res = (dead and not enemy) and HBSD_ResSpell() or nil
    local want = res ~= nil
    if secureBtn.hbsp_resbound == want then return end

    if want then
        -- Snapshot the user's current LMB attributes once, before overriding,
        -- so we can restore them verbatim on revive.
        if not secureBtn.hbsp_saved then
            local saved = {}
            for _, a in ipairs(RES_ATTRS) do saved[a] = secureBtn:GetAttribute(a) end
            secureBtn.hbsp_saved = saved
        end
        secureBtn:SetAttribute("type1", "spell")
        secureBtn:SetAttribute("spell1", res)
        secureBtn:SetAttribute("macro1", nil)
        secureBtn:SetAttribute("item1", nil)
        -- Redirect the help path (what the click handler actually uses) to res.
        secureBtn:SetAttribute("helpbutton1", "heal1")
        secureBtn:SetAttribute("type-heal1", "spell")
        secureBtn:SetAttribute("spell-heal1", res)
        secureBtn:SetAttribute("macro-heal1", nil)
        secureBtn:SetAttribute("item-heal1", nil)
    else
        -- Restore the user's normal LMB binding for a now-alive unit directly.
        local saved = secureBtn.hbsp_saved
        if saved then
            for _, a in ipairs(RES_ATTRS) do secureBtn:SetAttribute(a, saved[a]) end
            secureBtn.hbsp_saved = nil
        elseif HealBot_Action_SetAllButtonAttribs then
            HealBot_Action_SetAllButtonAttribs(secureBtn, "Enabled")
        end
    end
    secureBtn.hbsp_resbound = want
end

-- The header is created by our (tainted) code, which is FINE. In WoW 3.3.5 a
-- click-cast is blocked when the OnClick HANDLER is tainted, not when the frame
-- is created by tainted code. That is why HealBot's own XML buttons (which use
-- Blizzard's trusted SecureUnitButton_OnClick) cast in combat, while our earlier
-- header did NOT: its children inherited an ADDON-defined template, and a
-- tainted template taints the OnClick handler attached through it.
--
-- Fix: give the children Blizzard's OWN SecureUnitButtonTemplate (trusted XML,
-- trusted OnClick). Then a tainted-created header with tainted-set attributes
-- still click-casts, because the click path never touches tainted code. We also
-- assign NO initialConfigFunction (a tainted one would run tainted code over
-- the child). Children are sized from the tainted side with SetWidth/SetHeight,
-- which are not protected calls.
-- Read the current skin's bar dimensions / layout, with safe fallbacks.
-- Size a secure header child from the tainted side. SetWidth/SetHeight are
-- PROTECTED on a secure button; the `safe` (not InCombatLockdown) guard covers
-- the normal case, but on this client a freshly (re)configured header child can
-- still be protected even when InCombatLockdown() reports false -- e.g. right
-- after a roster/zone transition while running -- which raised a protected-call
-- error. pcall makes the rare protected call fail silently; the child is already
-- sized by the secure initialConfigFunction at creation, so a skipped resize is
-- cosmetic and retried next safe tick.
local function SafeSizeChild(b, w, h)
    if not b then return end
    local ok = pcall(function() b:SetWidth(w); b:SetHeight(h) end)
    return ok
end

local function SkinDims()    local cfg = Healbot_Config_Skins
    local sk = cfg and cfg.Current_Skin
    local function get(k, dflt)
        if cfg and cfg[k] and cfg[k][sk] ~= nil then return cfg[k][sk] end
        return dflt
    end
    -- HealBot's classic row pitch is bheight + brspace + HealBot_AddHeight, but
    -- in the secure panel the mana/power strip and the icon rows live INSIDE the
    -- button, so the button itself is bheight + manaH tall and the only gap we
    -- need between rows is brspace. (add is kept only for the target-cell offset.)
    local add = rawget(_G, "HealBot_AddHeight") or 0
    local manaH = get("bar2size", 0)
    return {
        w = get("bwidth", 122),
        h = get("bheight", 22) + manaH,
        cols = get("numcols", 2),
        cspace = get("bcspace", 3),
        rspace = get("brspace", 0),
        add = add,
        showHeader = get("ShowHeader", 0),
        manaH = manaH,
    }
end

local function ConfigureHeader(h, entry)
    local d = SkinDims()
    h:SetAttribute("template", "SecureUnitButtonTemplate")
    h:SetAttribute("templateType", "Button")
    h:SetAttribute("xOffset", 0)
    -- For point TOP, configureChildren places the next bar at -yOffset below the
    -- previous. The mana strip and icons are inside the button now, so the row
    -- gap is just brspace (the button height already includes the mana strip).
    h:SetAttribute("yOffset", d.rspace)
    h:SetAttribute("point", "TOP")
    h:SetAttribute("sortMethod", "INDEX")
    -- Flat mode ("all") lays everyone out in the skin's columns. Group headers
    -- (raid subgroup / party / pets) are a SINGLE column each: the group blocks
    -- themselves form the grid (see the updater's block layout), so a group must
    -- not split into its own columns.
    if entry.kind == "all" then
        h:SetAttribute("maxColumns", d.cols)
        h:SetAttribute("unitsPerColumn", math.ceil(MAX / math.max(1, d.cols)))
    else
        h:SetAttribute("maxColumns", 1)
        h:SetAttribute("unitsPerColumn", MAX)
    end
    h:SetAttribute("columnSpacing", d.cspace)
    -- Size children from the header itself (Blizzard's secure code applies
    -- these when a child is created, including a unit that joins mid-combat,
    -- where our tainted SetWidth would be blocked). Without this a mid-combat
    -- join gets a 0-size (invisible) bar until the next out-of-combat relayout.
    h:SetAttribute("initial-width", d.w)
    h:SetAttribute("initial-height", d.h)
    h:SetAttribute("columnAnchorPoint", "LEFT")
    -- 3.3.5 honors neither initial-width/initial-height nor the XML <Size> on
    -- the dynamic path; the proven mechanism is initialConfigFunction, which
    -- Blizzard calls (in a secure context, so SetWidth works even in combat)
    -- for each child when it is created. It sizes the child from the live skin.
    h.initialConfigFunction = function(child)
        local dd = SkinDims()
        child:SetWidth(dd.w)
        child:SetHeight(dd.h)
        -- toggleForVehicle: when this child's unit is in a vehicle (possession
        -- mini-game), the client's secure click path remaps raidN->raidpetN so
        -- the bar heals the NPC. Runs in a secure context, so it applies even to
        -- a child created mid-combat.
        child:SetAttribute("toggleForVehicle", true)
    end
    -- Inclusion flags. entry.kind: "all" (flat), "raid" (one subgroup via
    -- groupFilter), "party" (the 5-man party + self), "pet" (all pets).
    if entry.kind == "pet" then
        h:SetAttribute("showRaid", false)
        h:SetAttribute("showParty", false)
        h:SetAttribute("showPlayer", false)
        h:SetAttribute("showSolo", false)
        h:SetAttribute("showPet", true)
        h:SetAttribute("groupFilter", nil)
    elseif entry.kind == "party" then
        h:SetAttribute("showRaid", false)
        h:SetAttribute("showParty", true)
        h:SetAttribute("showPlayer", true)
        h:SetAttribute("showSolo", false)
        h:SetAttribute("showPet", true)
        h:SetAttribute("groupFilter", nil)
    elseif entry.kind == "raid" then
        h:SetAttribute("showRaid", true)
        h:SetAttribute("showParty", false)
        h:SetAttribute("showPlayer", true)
        h:SetAttribute("showSolo", false)
        h:SetAttribute("showPet", true)
        h:SetAttribute("groupFilter", entry.filter)
    else  -- "all"
        h:SetAttribute("showRaid", true)
        h:SetAttribute("showParty", true)
        h:SetAttribute("showPlayer", true)
        h:SetAttribute("showSolo", true)
        h:SetAttribute("showPet", false)
        h:SetAttribute("groupFilter", nil)
    end
end

-- Which raid subgroups (1..8) currently have at least one member, with counts.
local function GroupsPresent()
    local present = {}
    local n = GetNumRaidMembers and GetNumRaidMembers() or 0
    if n == 0 then return present end
    for i = 1, n do
        local _, _, grp = GetRaidRosterInfo(i)
        if grp and grp >= 1 and grp <= 8 then
            present[grp] = (present[grp] or 0) + 1
        end
    end
    return present
end

-- A stable signature of the current header plan (mode + which subgroups are
-- present), so RebuildHeaders only runs when the plan actually changes.
local function PlanSignature(mode, present)
    if mode ~= "subgroups" then return mode end
    local parts = { mode }
    for g = 1, 8 do if present[g] then parts[#parts + 1] = g end end
    return table.concat(parts, ",")
end

-- (Re)build the active header stack for the current mode. Out of combat only.
-- mode "flat": one header (headers[1]) showing everyone. mode "subgroups":
-- headers[1..8] for the present raid subgroups + headers[9] for pets, stacked
-- top-to-bottom with a tainted label above each.
local activeHeaders = {}     -- ordered {h, label, entry, count} currently shown
local lastPlanSig = nil
local function RebuildHeaders(force)
    if InCombatLockdown and InCombatLockdown() then return end
    local d = SkinDims()
    local cfg = Healbot_Config_Skins
    local sk = cfg and cfg.Current_Skin
    local showHeader = cfg and cfg.ShowHeader and cfg.ShowHeader[sk] == 1
    local inRaid = (GetNumRaidMembers and GetNumRaidMembers() or 0) > 0
    local inParty = (GetNumPartyMembers and GetNumPartyMembers() or 0) > 0
    local mode
    if not showHeader then mode = "flat"
    elseif inRaid then mode = "subgroups"
    elseif inParty then mode = "party"
    else mode = "flat" end
    local present = GroupsPresent()
    local sig = PlanSignature(mode, present)
    if not force and sig == lastPlanSig and #activeHeaders > 0 then return end
    lastPlanSig = sig

    -- Build the plan: ordered list of {kind, filter, label, count}.
    local plan = {}
    if mode == "subgroups" then
        for g = 1, 8 do
            if present[g] then
                plan[#plan + 1] = {
                    kind = "raid", filter = tostring(g),
                    label = (HEALBOT_OPTIONS_GROUPHEALS or "Группа") .. " " .. g,
                    count = present[g],
                }
            end
        end
        -- Pets are NOT a separate block: a SecureGroupHeader shows a pet only
        -- when its owner is shown in the SAME header, so showPet=true on each
        -- group header places pets right after their owner (like the Sirus raid
        -- frames). A pets-only header would be empty (no owners in it).
    elseif mode == "party" then
        -- A 5-man party (LFG/dungeon) is one group; the classic panel labels it
        -- "Группа 1". Pets are folded into the same header (showPlayer covers
        -- self; hunter pets appear as their own bars in the group).
        plan[#plan + 1] = {
            kind = "party",
            label = (HEALBOT_OPTIONS_GROUPHEALS or "Группа") .. " 1",
            count = (GetNumPartyMembers and GetNumPartyMembers() or 0) + 1,
        }
    else
        plan[#plan + 1] = { kind = "all", label = nil, count = 0 }
    end

    -- Map plan entries onto the header pool (headers[1..POOL]). Show the first
    -- #plan headers, hide the rest.
    activeHeaders = {}
    for idx = 1, #HEADERS do
        local hd = HEADERS[idx]
        local e = plan[idx]
        if e then
            ConfigureHeader(hd.h, e)
            if e.label then hd.label.label:SetText(e.label); hd.label:Show() else hd.label:Hide() end
            activeHeaders[#activeHeaders + 1] = { h = hd.h, label = hd.label, entry = e }
        else
            hd.h:Hide()
            hd.label:Hide()
        end
    end

    -- Arrange the group blocks in a grid (see AnchorHeaderStack).
    AnchorHeaderStack()
    header = activeHeaders[1] and activeHeaders[1].h or HEADERS[1].h
end

-- Anchor the active header blocks in a grid like the classic panel: each group
-- is a single-column block (ConfigureHeader sets maxColumns=1), and `numcols`
-- blocks stack top-to-bottom in a column before wrapping to the next column to
-- the RIGHT. All columns are top-aligned; within a column each block hangs below
-- the previous one. A vertical gap equal to the label height keeps each group's
-- label off the bar above it. The first block hangs below the handle by the same
-- gap so its own label clears the handle.
--
-- This is the SINGLE source of truth for the header->handle anchor: both
-- RebuildHeaders and AnchorHeaderToHandle call it, so PositionFromConfig can
-- never re-anchor header[1] with a stale offset that would make group 1 climb
-- onto the handle.
function AnchorHeaderStack()
    if not handle then return end
    local tail = {}
    for _, a in ipairs(activeHeaders) do tail[#tail + 1] = a.h end
    AnchorGrid(tail)
    for _, a in ipairs(activeHeaders) do
        a.label:ClearAllPoints()
        a.label:SetPoint("BOTTOMLEFT", a.h, "TOPLEFT", 0, 1)
    end
end

-- The header whose BOTTOM is lowest on screen, so the target/focus cell anchors
-- below the whole grid (with the group grid, the last block isn't necessarily
-- the lowest -- columns can have different heights).
local function LastHeader()
    local lowest, bottom = header, -math.huge
    for _, a in ipairs(activeHeaders) do
        local b = a.h:GetBottom()
        if b and b < bottom then bottom = b; lowest = a.h end
    end
    return lowest or header
end

-- Lay out an ordered list of "blocks" (secure header frames, the target cell,
-- and pet cells) into the classic grid: `numcols` blocks stack top-to-bottom in
-- a column before wrapping to the next column to the RIGHT. All columns are
-- top-aligned; within a column each block hangs below the previous one in that
-- column, with a label-height gap so labels don't overlap the bar above. The
-- first block hangs below the handle by the same gap.
--
-- `tail` is the full ordered list of block frames (headers first, then target,
-- then pets). Anchoring is live (each block anchors to a sibling), so once
-- placed the blocks follow their neighbours as headers grow/shrink. Must run
-- out of combat only (SetPoint on a secure button is combat-protected).
function AnchorGrid(tail)
    if not handle then return end
    local d = SkinDims()
    local groupsPerCol = math.max(1, d.cols)
    local LABELH = 14
    local colTop = {}     -- column -> first block frame (for top-aligning new rows)
    local colPrev = {}    -- column -> last block placed (for stacking the next)
    for k, f in ipairs(tail) do
        if f then
            local col = math.ceil(k / groupsPerCol)
            local row = ((k - 1) % groupsPerCol) + 1
            f:ClearAllPoints()
            if col == 1 and row == 1 then
                f:SetPoint("TOPLEFT", handle, "BOTTOMLEFT", 0, -(LABELH + 2))
            elseif row == 1 then
                -- New column: top-align with the previous column's first block.
                f:SetPoint("TOPLEFT", colTop[col - 1], "TOPLEFT", (d.w + d.cspace), 0)
            else
                f:SetPoint("TOPLEFT", colPrev[col], "BOTTOMLEFT", 0, -(LABELH + 2))
            end
            colTop[col] = colTop[col] or f
            colPrev[col] = f
        end
    end
end

-- Anchor the group headers into the group grid (numcols blocks per column),
-- then place the target + pet blocks in their OWN dedicated column immediately
-- to the right of the group grid, stacked top-to-bottom and top-aligned with
-- column 1. Keeping target/pets out of the group column cycle makes their
-- position predictable (they no longer land on top of a group's label).
-- `groups` is the ordered list of group header frames; `tail` is the ordered
-- list of extra blocks (target, then pets). Out of combat only.
-- Position EVERY tail slot's tainted anchor frame: the pets (top-down) then the
-- target, all in a column to the right of the group grid's actual right edge,
-- top-aligned with the first group bar. Reading a secure frame's geometry is
-- allowed in combat and moving a NON-secure frame is never protected, so this
-- runs EVERY tick -- each tail button follows its own anchor, so the whole tail
-- tracks the grid and re-stacks without overlap even when the grid or pet count
-- changes mid-fight. Slots beyond the active tail are parked off-screen.
-- Position the tail column (the trusted pet header + the target below it) in the
-- column immediately to the right of the group grid, top-aligned with the first
-- group bar. The pet header is anchored to the NON-secure tailAnchor frame and
-- the target is anchored to the pet header's BOTTOM, both LIVE anchors set once
-- out of combat -- so as the pet header reflows its children in combat the target
-- follows automatically, with no protected call.
--
-- The group grid's width is fixed during combat (RebuildHeaders is out-of-combat
-- only), so the tail's X never needs to move mid-fight; we still skip the
-- protected ClearAllPoints/SetPoint on the anchored tailAnchor during lockdown
-- (anchoring a secure frame to a frame protects it). Re-anchors the moment
-- combat ends.
function PositionTailAnchor(petCount, showTarget)
    if not tailAnchor then return end
    if possessSwap then return end
    if InCombatLockdown and InCombatLockdown() then return end
    local d = SkinDims()
    local groups = {}
    for _, a in ipairs(activeHeaders) do groups[#groups + 1] = a.h end
    if #groups == 0 then return end
    -- Anchor the tail to the FIRST header (a secure frame). Reading a secure
    -- frame's geometry is allowed; SetPoint on the NON-secure tailAnchor is only
    -- protected because the secure pet header is anchored to it, hence the
    -- combat guard above. Because the tail rides the header, it follows the panel
    -- when dragged without depending on absolute screen coordinates.
    local fh = groups[1]
    local gridLeft, gridRight
    for _, f in ipairs(groups) do
        local l, r = f:GetLeft(), f:GetRight()
        if l and (not gridLeft or l < gridLeft) then gridLeft = l end
        if r and (not gridRight or r > gridRight) then gridRight = r end
    end
    local groupsPerCol = math.max(1, d.cols)
    local groupCols = math.ceil(#groups / groupsPerCol)
    local tailX
    if gridLeft and gridRight then
        tailX = (gridRight - gridLeft) + d.cspace
    else
        tailX = groupCols * (d.w + d.cspace)
    end
    -- Vertical offset from the header's TOP to the first group bar's TOP. Blizzard
    -- draws child1 a few px below the header frame's top; align the tail with the
    -- real first bar, not the header frame.
    local firstBarDy = 0
    local c1 = fh and fh:GetAttribute("child1")
    if c1 and c1.GetTop and fh.GetTop then
        local ct, ht = c1:GetTop(), fh:GetTop()
        if ct and ht then firstBarDy = ct - ht end
    end
    tailAnchor:ClearAllPoints()
    tailAnchor:SetPoint("TOPLEFT", fh, "TOPLEFT", tailX, firstBarDy)
    -- Target placement. targetBtn is a SECURE button, so its SetPoint is frozen
    -- during combat -- whatever anchor we set out of combat must survive the
    -- fight on its own. The pet header is a SECURE GROUP HEADER whose frame
    -- Blizzard resizes itself as pets appear/disappear (even mid-combat). So when
    -- pets are shown, anchor the target to petHeader:BOTTOMLEFT: it then rides the
    -- reflowing pets column automatically, and a pet that spawns in combat no
    -- longer overlaps the target (the flat-mode "pet climbs onto the target" bug).
    -- When NO pets are shown we must NOT use petHeader:BOTTOMLEFT -- a hidden
    -- header keeps its LAST height (e.g. tall from a previous minigame), so the
    -- target would float far down. In that case anchor to tailAnchor TOP (which
    -- is exactly the first pet row's position, so the target starts at the top of
    -- the tail column). petHeader is anchored to tailAnchor TOPLEFT at 0,0.
    if targetBtn then
        targetBtn:ClearAllPoints()
        if petHeader and petCount and petCount > 0 and petHeader:IsShown() then
            targetBtn:SetPoint("TOPLEFT", petHeader, "BOTTOMLEFT", 0, -(14 + 2))
        else
            targetBtn:SetPoint("TOPLEFT", tailAnchor, "TOPLEFT", 0, 0)
        end
    end
end

-- Count the pet header's currently-visible children. Used by the init/reload tail
-- placement (which has no live petCount from UpdatePets) so it does not anchor the
-- target under an empty-but-shown header and leave it floating on the header's
-- residual height.
local function countVisiblePets()
    if not (petHeader and petHeader:IsShown()) then return 0 end
    local n = 0
    for i = 1, MAX do local b = petHeader:GetAttribute("child" .. i); if b and b:IsShown() then n = n + 1 end end
    return n
end

-- The header pool is created once in CreateFrames; HEADERS is the pool table.


-- Mirror the classic panel's anchor exactly (see HealBot_Action_setPoint), so
-- the SecurePanel sits on top of the classic HealBot bars and follows the same
-- saved position. We must never anchor a secure frame to the movable
-- HealBot_Action frame (that silently fails), so we re-derive the same UIParent
-- anchor from the same config values instead.
-- Position the movable (non-secure) handle from the saved config. The header is
-- anchored to this handle, so moving the handle moves the whole plate.
local function PositionFromConfig()
    if not handle then return end
    local cfg = Healbot_Config_Skins
    if not cfg then return end
    local sk = cfg.Current_Skin
    local pt = cfg.Panel_Anchor[sk] or 1
    local x = cfg.PanelAnchorX[sk] or 0
    local y = cfg.PanelAnchorY[sk] or 0
    local anchors = {
        [1] = "TOPLEFT", [2] = "BOTTOMLEFT", [3] = "TOPRIGHT", [4] = "BOTTOMRIGHT",
        [5] = "TOP", [6] = "LEFT", [7] = "RIGHT", [8] = "BOTTOM",
    }
    handle:ClearAllPoints()
    handle:SetPoint(anchors[pt] or "TOPLEFT", "UIParent", "BOTTOMLEFT", x, y)
    AnchorHeaderToHandle()
end

-- Anchor the secure header(s) to the movable handle. SetPoint on a secure
-- header is combat-protected, so we do it only out of combat / once, and never
-- during a drag. After this, moving the handle drags the whole plate -- exactly
-- how the default raid frames / classic HealBot move a secure group header in
-- combat. Delegates to AnchorHeaderStack so the header->handle offset always
-- matches the current grid (a bar-height change can't desync them).
function AnchorHeaderToHandle()
    if not (handle and header) then return end
    if #activeHeaders > 0 then
        AnchorHeaderStack()
    else
        header:ClearAllPoints()
        header:SetPoint("TOPLEFT", handle, "BOTTOMLEFT", 0, -2)
    end
end

local POOL = 9   -- 8 raid subgroups + 1 pets header (flat mode uses only [1])

local function CreateFrames()
    if header then return end
    -- Header pool: POOL secure headers, each with a tainted label above it.
    -- Flat mode uses only pool[1]; subgroup mode shows a contiguous prefix.
    -- Created by tainted code but with a Blizzard template. Never anchor
    -- a secure frame to a movable frame; anchor to UIParent (same as classic).
    for idx = 1, POOL do
        local name = idx == 1 and "HealBot_SecurePanelHeader" or ("HealBot_SecurePanelHeader" .. idx)
        local h = CreateFrame("Frame", name, UIParent, "SecureRaidGroupHeaderTemplate")
        -- MEDIUM strata (same as the classic HealBot_Action panel) so the panel
        -- behaves like a normal window: other windows can cover it. The secure
        -- buttons stay above the visual layer via frame LEVEL within this strata.
        h:SetFrameStrata("LOW")
        -- The secure buttons must be ABOVE the visual layer so they reliably become
        -- the mouse focus (single-click cast + tooltip). They are transparent, so
        -- the visuals drawn below still show through.
        h:SetFrameLevel(25)
        h:SetWidth(320)
        h:SetHeight(440)
        h:Hide()
        -- Tainted label above the header (shown only in subgroup mode).
        local lab = CreateFrame("Frame", name .. "Label", UIParent)
        lab:SetFrameStrata("LOW")
        lab:SetFrameLevel(25)
        lab:SetHeight(14)
        lab:SetWidth(120)
        lab:Hide()
        local fs = lab:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
        fs:SetPoint("BOTTOMLEFT", lab, "BOTTOMLEFT", 0, 0)
        fs:SetTextColor(0.8, 0.8, 0.8)
        lab.label = fs
        HEADERS[idx] = { h = h, label = lab }
    end
    header = HEADERS[1].h
    -- Position is applied after the handle is created (header anchors to it).

    -- Visual layer: a separate tainted frame, higher level so it draws over the
    -- secure buttons. Mouse disabled per-button so clicks pass through.
    -- Visual layer: same TOOLTIP strata as the header (worked in v17).
    visual = CreateFrame("Frame", "HealBot_SecurePanelVisual", UIParent)
    visual:SetFrameStrata("LOW")
    visual:SetFrameLevel(21)
    visual:SetAllPoints(UIParent)
    visual:SetBackdrop(nil)
    visual.vb = {}

    -- Pulsing red border for hostile units (e.g. a mind-controlled raid member),
    -- so a "raid" unit that is actually an enemy stands out from its class-color
    -- twin. Driven from the tainted visual layer so it animates smoothly and
    -- works in combat. vb.isEnemy is set in SyncVisual each refresh.
    local pulseT = 0
    visual:SetScript("OnUpdate", function(self, elapsed)
        if not enabled then return end
        pulseT = pulseT + elapsed
        -- 0..1 brightness triangle wave (~1.2s period).
        local phase = (pulseT % 1.2) / 1.2
        local a = phase < 0.5 and (phase * 2) or (2 - phase * 2)
        local bright = 0.35 + 0.65 * a
        local function pulse(v)
            if v and v.isEnemy and v:IsShown() then
                v:SetBackdropBorderColor(1, 0.1, 0.1, bright)
            end
        end
        for i = 1, MAX do pulse(visual.vb[i]) end
        if visual.petvb then for i = 1, MAX do pulse(visual.petvb[i]) end end
        pulse(visual.targetVB)
    end)

    -- Drag handle: the secure header cannot be moved directly (Blizzard blocks
    -- dragging secure frames), so this small tainted grip is the anchor. It is
    -- parked at the header's top edge; dragging it rewrites the saved panel
    -- position (PanelAnchorX/Y) and re-anchors the header, so the move persists
    -- across sessions and also moves the classic panel (shared position).
    handle = CreateFrame("Frame", "HealBot_SecurePanelHandle", UIParent)
    handle:SetFrameStrata("LOW")
    handle:SetFrameLevel(30)
    handle:SetWidth(64)
    handle:SetHeight(18)
    handle:SetMovable(true)
    handle:EnableMouse(true)
    handle:RegisterForDrag("LeftButton")
    handle:SetClampedToScreen(true)
    handle:SetBackdrop({
        bgFile = "Interface\\Buttons\\WHITE8X8",
        edgeFile = "Interface\\Tooltips\\UI-Tooltip-Border",
        edgeSize = 8,
        insets = { left = 2, right = 2, top = 2, bottom = 2 },
    })
    handle:SetBackdropColor(0.1, 0.1, 0.1, 0.85)
    handle:SetBackdropBorderColor(0.6, 0.6, 0.6, 1)
    local hlabel = handle:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    hlabel:SetPoint("CENTER", handle, "CENTER", 0, 0)
    hlabel:SetText("HealBot")
    hlabel:SetTextColor(0.8, 0.8, 0.8)
    handle.label = hlabel
    -- Move the WHOLE plate live, in and out of combat, like the default raid
    -- frames / classic HealBot. The trick: the secure header is anchored to this
    -- movable handle ONCE (AnchorHeaderToHandle). StartMoving() moves the handle
    -- (a non-secure frame -- always allowed, even in combat), and the header --
    -- plus its secure children and the visual layer -- follow through the live
    -- anchor. We never SetPoint the header during the drag, so nothing is
    -- combat-protected. On drop we persist the handle's position to the config.
    handle:SetScript("OnDragStart", function(self) self:StartMoving() end)
    handle:SetScript("OnDragStop", function(self)
        self:StopMovingOrSizing()
        local cx, cy = self:GetCenter()
        if not cx then return end
        local nx = cx - self:GetWidth() / 2
        local ny = cy + self:GetHeight() / 2
        local cfg = Healbot_Config_Skins
        if cfg then
            local sk = cfg.Current_Skin
            cfg.Panel_Anchor[sk] = 1        -- TOPLEFT
            cfg.PanelAnchorX[sk] = nx
            cfg.PanelAnchorY[sk] = ny
        end
    end)
    -- Place the handle from the saved position and anchor the header to it.
    PositionFromConfig()

    -- Target cell: the group header only manages raid/party units, so the
    -- target gets its own standalone secure button (same template HealBot's
    -- focus button uses). unit="target" is static, set once at creation. It is
    -- anchored below the pets header (see below).
    -- ONE tainted positioning frame for the whole tail column. The trusted pet
    -- header is anchored to it (set once, out of combat); PositionTailAnchor
    -- moves this NON-secure frame every tick (moving a non-secure frame is never
    -- combat-protected), so the pet header -- and the target anchored below it --
    -- ride the group grid's right edge in combat without any protected call. The
    -- pet header reflows its OWN children in combat (Blizzard's secure update).
    tailAnchor = CreateFrame("Frame", "HealBot_SecurePanelTailAnchor", UIParent)
    tailAnchor:SetFrameStrata("LOW"); tailAnchor:SetFrameLevel(24)
    tailAnchor:SetWidth(1); tailAnchor:SetHeight(1); tailAnchor:EnableMouse(false)
    tailAnchor:SetPoint("TOPLEFT", UIParent, "TOPLEFT", -200, -200)

    -- Pets: a TRUSTED Blizzard pet group header. Its secure update lists every
    -- existing raidpetN/partypetN token and shows a child per token, reflowing on
    -- PARTY_MEMBERS_CHANGED even in combat -- the correct fix for the old pool of
    -- standalone pet buttons that could not move in combat (holes / missing bars
    -- when possession NPCs appeared or died mid-fight). Children use the same
    -- SecureUnitButtonTemplate as the group grid, so they get the same transparent
    -- secure click surface; the tainted visual layer draws the bars over them.
    petHeader = CreateFrame("Frame", "HealBot_SecurePanelPetHeader", UIParent, "SecureRaidPetHeaderTemplate")
    petHeader:SetFrameStrata("LOW")
    petHeader:SetFrameLevel(25)
    petHeader:SetAttribute("template", "SecureUnitButtonTemplate")
    petHeader:SetAttribute("templateType", "Button")
    petHeader:SetAttribute("point", "TOP")
    petHeader:SetAttribute("xOffset", 0)
    petHeader:SetAttribute("yOffset", 0)
    petHeader:SetAttribute("sortMethod", "INDEX")
    petHeader:SetAttribute("maxColumns", 1)
    petHeader:SetAttribute("unitsPerColumn", MAX)
    petHeader:SetAttribute("columnAnchorPoint", "LEFT")
    -- showRaid + showParty + showPlayer: in a raid it lists raidpet1..N (which
    -- includes the player's own NPC token); in a party it lists partypet1..N plus
    -- the player's own "pet" (start index 0 requires showPlayer).
    petHeader:SetAttribute("showRaid", true)
    petHeader:SetAttribute("showParty", true)
    petHeader:SetAttribute("showPlayer", true)
    petHeader:SetAttribute("showSolo", false)
    -- Size each child from the live skin in a SECURE context (runs even in combat
    -- for a token that appears mid-fight), same mechanism as the group headers.
    petHeader.initialConfigFunction = function(child)
        local dd = SkinDims()
        child:SetWidth(dd.w)
        child:SetHeight(dd.h)
    end
    petHeader:SetPoint("TOPLEFT", tailAnchor, "TOPLEFT", 0, 0)
    petHeader:Hide()

    targetBtn = CreateFrame("Button", "HealBot_SecurePanelTargetBtn", UIParent, "SecureUnitButtonTemplate")
    targetBtn:SetFrameStrata("LOW")
    targetBtn:SetFrameLevel(25)
    targetBtn:SetAttribute("unit", "target")
    -- Start at the real skin size so a reload doesn't leave a thin cell: the
    -- per-tick resize in UpdateTargetCell only runs on safe ticks, so a target
    -- shown on an unsafe first tick would otherwise keep this creation size.
    local initDims = SkinDims()
    targetBtn:SetWidth(initDims.w)
    targetBtn:SetHeight(initDims.h)
    -- Anchor below the pet header so the target always sits under the pets column
    -- and follows it as the pet header grows/shrinks in combat (live anchor).
    targetBtn:SetPoint("TOPLEFT", petHeader, "BOTTOMLEFT", 0, 0)
    -- Label above the target cell, shown only when a target cell is visible.
    targetLabel = CreateFrame("Frame", "HealBot_SecurePanelTargetLabel", UIParent)
    targetLabel:SetFrameStrata("LOW")
    targetLabel:SetFrameLevel(25)
    targetLabel:SetHeight(14)
    targetLabel:SetWidth(120)
    targetLabel:Hide()
    local tls = targetLabel:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    tls:SetPoint("BOTTOMLEFT", targetLabel, "BOTTOMLEFT", 0, 0)
    tls:SetTextColor(0.8, 0.8, 0.8)
    tls:SetText(HEALBOT_OPTIONS_MYTARGET or "Моя цель")
    targetLabel.label = tls
    -- Kept shown permanently; the SecureUnitButtonTemplate is transparent, and
    -- an empty (no-target) button is inert. Only the tainted visual layer is
    -- toggled per tick, so target-cell visibility works even in combat.
    targetBtn:Show()

    petsLabel = CreateFrame("Frame", "HealBot_SecurePanelPetsLabel", UIParent)
    petsLabel:SetFrameStrata("LOW")
    petsLabel:SetFrameLevel(25)
    petsLabel:SetHeight(14)
    petsLabel:SetWidth(120)
    petsLabel:Hide()
    local pls = petsLabel:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    pls:SetPoint("BOTTOMLEFT", petsLabel, "BOTTOMLEFT", 0, 0)
    pls:SetTextColor(0.8, 0.8, 0.8)
    pls:SetText(HEALBOT_OPTIONS_PETHEALS or "Питомцы")
    petsLabel.label = pls
end

-- Tooltip driven by watching the mouse focus (the secure button under the
-- cursor), so we never attach a tainted OnEnter to the secure button itself.
local lastFocusUnit = nil
local lastFocusName = "nil"
local tooltipEnterCount = 0   -- how many times OnEnter was actually fired
local lastTipInfo = "never"
local pendingUnit = nil
local pendingFrames = 0
-- Resolve the unit under the mouse by walking up the focus's parent chain and
-- reading the "unit" attribute (SecureButton_GetUnit) directly. This is how
-- Blizzard itself resolves a hovered secure unit button, and it works whether
-- the focus is the button itself or a child highlight of it. (Comparing the
-- focus against header:GetAttribute("childN") objects failed to match here.)
-- Resolve the unit under the mouse, but ONLY for our secure buttons. Our
-- SecureGroupHeader names its children "<headerName>UnitButton<N>", e.g.
-- "HealBot_SecurePanelHeaderUnitButton1" (flat) or
-- "HealBot_SecurePanelHeader3UnitButton2" (subgroup header 3). So a frame whose
-- name starts with our header prefix AND contains "UnitButton" is one of ours.
-- This is the most reliable check: the mouse focus is the named button itself
-- (confirmed by diag), and it avoids false positives from Blizzard's
-- CompactRaidFrame.
local OUR_HDR_PREFIX = "HealBot_SecurePanelHeader"
local TARGET_BTN_NAME = "HealBot_SecurePanelTargetBtn"
-- The trusted pet header names its children "HealBot_SecurePanelPetHeaderUnitButton<N>".
local PET_BTN_PREFIX = "HealBot_SecurePanelPetHeader"
local function IsOurButton(f)
    if not (f and f.GetName) then return false end
    if f.hbsp_overlay then return true end   -- tainted Plan A overlay click button
    local n = f:GetName()
    if not n then return false end
    if n == TARGET_BTN_NAME then return true end
    if strsub(n, 1, #PET_BTN_PREFIX) == PET_BTN_PREFIX
        and string.find(n, "UnitButton", 1, true) ~= nil then return true end
    return strsub(n, 1, #OUR_HDR_PREFIX) == OUR_HDR_PREFIX
        and string.find(n, "UnitButton", 1, true) ~= nil
end
local function ResolveFocusUnit(mf)
    local f = mf
    while f do
        if IsOurButton(f) then
            local ok, u = pcall(SecureButton_GetUnit, f)
            if ok and u then return u, f end
            return nil, nil
        end
        f = f:GetParent()
    end
    return nil, nil
end

-- HealBot_Tooltip is a plain Frame normally anchored to HealBot_Action, which we
-- force-hide (so its geometry collapses off-screen). Override HealBot's own
-- positioning function so it anchors to OUR secure button under the cursor
-- instead. spTipBtn is set by UpdateTooltip each tick to that button.
local spTipBtn = nil
local spGameTipShown = false
-- Override HealBot's tooltip-hide so it doesn't hide the tooltip while we are
-- hovering one of our bars. HealBot's own OnUpdate calls this periodically;
-- without this override the tooltip blinks off for one frame each time.
local origHideTooltipFrame = HealBot_Action_HideTooltipFrame
function HealBot_Action_HideTooltipFrame()
    if enabled and lastFocusUnit then return end   -- keep it up while hovering
    if origHideTooltipFrame then origHideTooltipFrame() end
end
local origSetTooltipPos = HealBot_ToolTip_SetTooltipPos
function HealBot_ToolTip_SetTooltipPos()
    if enabled and spTipBtn and spTipBtn:GetCenter() and HealBot_Tooltip then
        HealBot_Tooltip:ClearAllPoints()
        HealBot_Tooltip:SetPoint("BOTTOMLEFT", spTipBtn, "TOPRIGHT", 4, 0)
        HealBot_Tooltip:SetFrameLevel(30)
    elseif origSetTooltipPos then
        origSetTooltipPos()
    end
end

-- Preferred tooltip anchor per HealBot_Config.TooltipPos, expressed relative to
-- OUR bar (the classic anchors to the hidden HealBot_Action, so we re-derive the
-- same side against the visible button). 1=default corner, 2=left, 3=right,
-- 4=above, 5=below, 6=under cursor.
local function tipAnchorFor(pos, btn)
    if pos == 2 then return { "TOPRIGHT", btn, "TOPLEFT", -4, 0 }
    elseif pos == 3 then return { "TOPLEFT", btn, "TOPRIGHT", 4, 0 }
    elseif pos == 4 then return { "BOTTOM", btn, "TOP", 0, 2 }
    elseif pos == 5 then return { "TOP", btn, "BOTTOM", 0, -2 }
    else return nil end   -- 1 (screen corner) and 6 (cursor) handled by caller
end

-- Fallback flip order if the configured side does not fit on screen.
local TIP_FLIPS = {
    { "TOPRIGHT", "TOPLEFT",   -4, 0 },   -- left
    { "TOPLEFT",  "TOPRIGHT",   4, 0 },   -- right
    { "BOTTOM",   "TOP",        0, 2 },   -- above
    { "TOP",      "BOTTOM",     0, -2 },  -- below
}

-- Bounding box of the WHOLE panel (handle + group headers + tail column). The
-- classic tooltip anchors pos 2..5 to the entire HealBot_Action frame, not the
-- hovered bar, so "above/left/right/below HealBot" means the panel edges. Reading
-- geometry is allowed in combat. Returns left,right,top,bottom or nils.
local function PanelRect()
    local l, r, t, b
    local function add(f)
        if not (f and f.IsShown and f:IsShown()) then return end
        local fl, fr, ft, fb = f:GetLeft(), f:GetRight(), f:GetTop(), f:GetBottom()
        if not (fl and fr and ft and fb) then return end
        if not l or fl < l then l = fl end
        if not r or fr > r then r = fr end
        if not t or ft > t then t = ft end
        if not b or fb < b then b = fb end
    end
    add(handle)
    for _, a in ipairs(activeHeaders) do add(a.h) end
    add(petHeader)
    add(targetBtn)
    return l, r, t, b
end

-- Anchor a tooltip frame to the PANEL edges for the side modes (2=left, 3=right,
-- 4=above, 5=below), matching classic HealBot. Left/right track the cursor
-- vertically (like classic's cursor-follow offset); above/below center on the
-- panel. Clamps back on-screen. Returns true if it applied an anchor; false for
-- pos 1 (corner) / pos 6 (cursor) / when the panel rect isn't available yet, so
-- the caller falls back to its own logic.
local function AnchorTipPanel(tip, pos)
    if not (tip and pos and pos >= 2 and pos <= 5) then return false end
    local l, r, t, b = PanelRect()
    if not (l and r and t and b) then return false end
    local sw, sh = UIParent:GetWidth(), UIParent:GetHeight()
    local point, x, y
    if pos == 2 then
        local _, cy = GetCursorPosition(); local s = UIParent:GetScale()
        point = "TOPRIGHT"; x = l - 4; y = (cy / s) + 35
    elseif pos == 3 then
        local _, cy = GetCursorPosition(); local s = UIParent:GetScale()
        point = "TOPLEFT"; x = r + 4; y = (cy / s) + 35
    elseif pos == 4 then
        point = "BOTTOM"; x = (l + r) / 2; y = t + 2
    else -- pos == 5
        point = "TOP"; x = (l + r) / 2; y = b - 2
    end
    tip:ClearAllPoints()
    tip:SetPoint(point, "WorldFrame", "BOTTOMLEFT", x, y)
    local tl, tr = tip:GetLeft(), tip:GetRight()
    local tb, tt = tip:GetBottom(), tip:GetTop()
    local dx, dy = 0, 0
    if tl and tr then
        if tl < 0 then dx = -tl elseif tr > sw then dx = sw - tr end
    end
    if tb and tt then
        if tb < 0 then dy = -tb elseif tt > sh then dy = sh - tt end
    end
    if dx ~= 0 or dy ~= 0 then
        tip:SetPoint(point, "WorldFrame", "BOTTOMLEFT", x + dx, y + dy)
    end
    return true
end

local function RepositionTooltip(btn)
    if not (HealBot_Tooltip and btn and btn:GetCenter()) then return end
    -- HealBot_Tooltip is a plain Frame (mouse-enabled by default). If it ever
    -- becomes the mouse focus, our header-only ResolveFocusUnit returns nil and
    -- we fire OnLeave -> hide -> focus snaps back -> show = flicker. Keep the
    -- tooltip mouse-transparent so focus stays on the secure button.
    if HealBot_Tooltip.EnableMouse then
        HealBot_Tooltip:EnableMouse(false)
        HealBot_Tooltip:EnableMouseWheel(false)
    end
    HealBot_Tooltip:SetFrameLevel(30)

    local pos = (HealBot_Config and HealBot_Config.TooltipPos) or 1
    local sw, sh = UIParent:GetWidth(), UIParent:GetHeight()

    -- Screen-corner default (TooltipPos==1): fixed bottom-right corner.
    if pos == 1 then
        HealBot_Tooltip:ClearAllPoints()
        HealBot_Tooltip:SetPoint("BOTTOMRIGHT", "WorldFrame", "BOTTOMRIGHT", -105, 105)
        return
    end
    -- Under-cursor (TooltipPos==6): follow the mouse, then clamp on-screen.
    if pos == 6 then
        local cx, cy = GetCursorPosition()
        local s = UIParent:GetScale()
        local ox, oy = (cx/s)+25, (cy/s)-20
        HealBot_Tooltip:ClearAllPoints()
        HealBot_Tooltip:SetPoint("TOPLEFT", "WorldFrame", "BOTTOMLEFT", ox, oy)
        local l, r = HealBot_Tooltip:GetLeft(), HealBot_Tooltip:GetRight()
        local b, t = HealBot_Tooltip:GetBottom(), HealBot_Tooltip:GetTop()
        local dx, dy = 0, 0
        if l and r then
            if l < 0 then dx = -l elseif r > sw then dx = sw - r end
        end
        if b and t then
            if b < 0 then dy = -b elseif t > sh then dy = sh - t end
        end
        if dx ~= 0 or dy ~= 0 then
            HealBot_Tooltip:ClearAllPoints()
            HealBot_Tooltip:SetPoint("TOPLEFT", "WorldFrame", "BOTTOMLEFT", ox+dx, oy+dy)
        end
        return
    end

    -- Side positions (2..5): anchor to the PANEL edges like classic HealBot
    -- (the tooltip sits above/left/right/below the whole panel, not the hovered
    -- bar). Falls through to per-bar logic only if the panel rect is unavailable.
    if AnchorTipPanel(HealBot_Tooltip, pos) then return end
    local function fits()
        local l, r = HealBot_Tooltip:GetLeft(), HealBot_Tooltip:GetRight()
        local b, t = HealBot_Tooltip:GetBottom(), HealBot_Tooltip:GetTop()
        return l and r and b and t and l >= 0 and r <= sw and b >= 0 and t <= sh
    end
    local pref = tipAnchorFor(pos, btn)
    if pref then
        HealBot_Tooltip:ClearAllPoints()
        HealBot_Tooltip:SetPoint(pref[1], pref[2], pref[3], pref[4], pref[5])
        if fits() then return end
    end
    for _, a in ipairs(TIP_FLIPS) do
        HealBot_Tooltip:ClearAllPoints()
        HealBot_Tooltip:SetPoint(a[1], btn, a[2], a[3], a[4])
        if fits() then return end
    end
    -- Nothing fits cleanly: keep the configured side and clamp back inside.
    if pref then
        HealBot_Tooltip:ClearAllPoints()
        HealBot_Tooltip:SetPoint(pref[1], pref[2], pref[3], pref[4], pref[5])
    end
    local l, b = HealBot_Tooltip:GetLeft(), HealBot_Tooltip:GetBottom()
    local w, h = HealBot_Tooltip:GetWidth(), HealBot_Tooltip:GetHeight()
    if l and w and b and h then
        local dx, dy = 0, 0
        if l < 0 then dx = -l elseif (l + w) > sw then dx = sw - (l + w) end
        if b < 0 then dy = -b elseif (b + h) > sh then dy = sh - (b + h) end
        if dx ~= 0 or dy ~= 0 then
            HealBot_Tooltip:SetPoint(pref[1], pref[2], pref[3], pref[4] + dx, pref[5] + dy)
        end
    end
end
local function UpdateTooltip()
    local mf = MouseFocus_GetMouseFocus and MouseFocus_GetMouseFocus() or GetMouseFocus()
    lastFocusName = "nil"
    if mf then
        local n = mf.GetName and mf:GetName()
        lastFocusName = (n and n ~= "" and n) or (mf:GetParent() and (mf:GetParent():GetName() or "?")) or "?"
    end
    local unit, btn = ResolveFocusUnit(mf)
    -- If the mouse is over our own tooltip, keep the last unit: otherwise the
    -- tooltip appearing under the cursor makes ResolveFocusUnit return nil, we
    -- hide it, focus snaps back to the button, we show it again -> flicker.
    if (not unit) and lastFocusUnit and mf and HealBot_Tooltip then
        local f = mf
        while f do
            if f == HealBot_Tooltip then unit = lastFocusUnit; btn = spTipBtn; break end
            f = f:GetParent()
        end
    end
    -- Keep the anchor button sticky across focus blips so the tooltip is never
    -- re-anchored to nil (which would fall back to the hidden HealBot_Action).
    if btn then spTipBtn = btn end
    -- The mouse focus blips off our button for a frame whenever the header
    -- relayouts or the overlay redraws, so the raw resolved unit flickers
    -- between the unit and nil. Commit a change only after the resolved unit is
    -- stable for a few consecutive frames; this stops both the tooltip blanking
    -- and the OnEnter/OnLeave storm (which caused the flicker).
    if unit ~= pendingUnit then
        pendingUnit = unit
        pendingFrames = 0
    else
        pendingFrames = pendingFrames + 1
    end
    if pendingFrames >= 2 and unit ~= lastFocusUnit then
        local prev = lastFocusUnit
        lastFocusUnit = unit   -- commit BEFORE OnLeave so the HideTooltipFrame
                               -- override (which keeps the tip up while
                               -- lastFocusUnit is set) correctly allows hiding.
        if prev and HealBot_Action_HealUnit_OnLeave then
            pcall(HealBot_Action_HealUnit_OnLeave, { unit = prev })
        end
        if unit and HealBot_Action_HealUnit_OnEnter then
            local ok, err = pcall(HealBot_Action_HealUnit_OnEnter, { unit = unit })
            tooltipEnterCount = tooltipEnterCount + 1
            if not ok then
                tooltipEnterCount = tooltipEnterCount - 1
                DEFAULT_CHAT_FRAME:AddMessage("|cffff4444[HBSP] OnEnter error: " .. tostring(err) .. "|r")
            end
        end
    end
    -- Explicit visibility management each frame, driven by the STABLE
    -- lastFocusUnit (not the flickering raw unit): show + anchor while a unit is
    -- hovered, hide directly otherwise (bypassing the HideTooltipFrame override).
    if HealBot_Tooltip then
        if lastFocusUnit and spTipBtn then
            if not HealBot_Tooltip:IsShown() then
                pcall(function() HealBot_Action_ShowTooltip(lastFocusUnit) end)
            end
            if HealBot_Tooltip:IsShown() then
                RepositionTooltip(spTipBtn)
                local tcx, tcy = HealBot_Tooltip:GetCenter()
                lastTipInfo = string.format("shown=%s center=(%s,%s) lvl=%s",
                    tostring(HealBot_Tooltip:IsShown()),
                    tostring(tcx and math.floor(tcx)), tostring(tcy and math.floor(tcy)),
                    tostring(HealBot_Tooltip:GetFrameLevel()))
            end
        elseif HealBot_Tooltip:IsShown() then
            HealBot_Tooltip:Hide()
            lastTipInfo = "hidden (no unit)"
        end
    end
    -- Standard game tooltip (guild / item level / PvP) on OUR bars, mirroring
    -- Blizzard's UnitFrame_UpdateTooltip. Without it, hovering a HealBot bar
    -- shows only HealBot's own tooltip; the user wants the vanilla unit tooltip
    -- too (e.g. when the Sirus raid frame is turned off).
    if GameTooltip then
        if lastFocusUnit and spTipBtn then
            pcall(function()
                if GameTooltip_SetDefaultAnchor then
                    GameTooltip_SetDefaultAnchor(GameTooltip, spTipBtn)
                else
                    GameTooltip:SetOwner(spTipBtn, "ANCHOR_RIGHT")
                end
                GameTooltip:SetUnit(lastFocusUnit)
                if GameTooltip_UnitColor and GameTooltipTextLeft1 then
                    local r, g, b = GameTooltip_UnitColor(lastFocusUnit)
                    if r then GameTooltipTextLeft1:SetTextColor(r, g, b) end
                end
                GameTooltip:Show()
            end)
        elseif spGameTipShown then
            GameTooltip:Hide()
        end
        spGameTipShown = (lastFocusUnit ~= nil)
    end
end

local updater = CreateFrame("Frame")
updater.t = 0
local tickCount = 0
local lastUpdErr = nil

-- Cache of the pet tokens currently shown in the grid (set by CollectPetUnits
-- each tick). Declared here (before UpdateTargetCell) so the target cell can
-- check whether its unit is already a visible pet bar and hide itself if so.
local currentPetUnits = {}

-- Keep the standalone target cell in sync. The secure button is kept shown
-- permanently (Show/Hide/SetWidth/SetHeight/SetPoint are all PROTECTED on a
-- secure unit button in combat); only the tainted visual layer is shown/hidden
-- each tick, so the cell appears/disappears with the target even in combat.
-- When there is no target the secure button is transparent and inert.
-- Returns true if the target occupies a grid slot this tick.
local function UpdateTargetCell(dims, safe)
    if not targetBtn then return false end
    local vb = visual.targetVB
    if not vb then vb = MakeVisualButton(visual); visual.targetVB = vb end
    local hasTarget = UnitExists and UnitExists("target")
    -- Skip a dead/grey target: no point showing a heal cell for someone you
    -- can't heal (matches the user's request to hide dead targets).
    if hasTarget and UnitIsDeadOrGhost and UnitIsDeadOrGhost("target") then
        hasTarget = false
    end
    -- Skip when the target is yourself or a raid/party member: those units are
    -- already bars in the panel, so a duplicate "target" cell is redundant.
    if hasTarget then
        if UnitIsUnit and UnitIsUnit("target", "player") then
            hasTarget = false
        elseif UnitInRaid and UnitInRaid("target") then
            hasTarget = false
        elseif UnitInParty and UnitInParty("target") then
            hasTarget = false
        else
            -- A pet/NPC that is already shown as a bar in the pets grid: the
            -- target cell would duplicate it, so hide it (mirrors the raid/party
            -- dedup above). UnitIsUnit compares two unit tokens to the same
            -- underlying unit regardless of which token names them (target vs a
            -- partypetN/raidpetN token), so a targeted party pet doesn't get a
            -- duplicate cell. Fall back to a GUID match if UnitIsUnit is absent.
            local dup = false
            if UnitIsUnit then
                for i = 1, #currentPetUnits do
                    if UnitIsUnit("target", currentPetUnits[i]) then dup = true; break end
                end
            elseif HealBot_UnitGUID and UnitExists("target") then
                local tguid = HealBot_UnitGUID("target")
                if tguid then
                    for i = 1, #currentPetUnits do
                        local pg = HealBot_UnitGUID(currentPetUnits[i])
                        if pg and pg == tguid then dup = true; break end
                    end
                end
            end
            if dup then hasTarget = false end
        end
    end
    if not hasTarget then
        vb:Hide()
        if targetLabel then targetLabel:Hide() end
        return false
    end
    if safe and (targetBtn:GetWidth() ~= dims.w or targetBtn:GetHeight() ~= dims.h) then
        SafeSizeChild(targetBtn, dims.w, dims.h)
    end
    if safe then BindClicks(targetBtn, 60); ApplyResBind(targetBtn) end
    -- Honor the skin's ShowHeader mode: no labels when headers are off.
    if targetLabel then
        if dims.showHeader == 1 then targetLabel:Show() else targetLabel:Hide() end
    end
    SyncVisual(vb, targetBtn)
    return true
end

-- Collect the pet unit tokens to show: own pet, then party pets, then raid pets.
-- Only tokens that currently exist are returned.
-- Also caches the returned list in currentPetUnits so UpdateTargetCell can tell
-- whether the current target is already shown as a pet bar (and hide the
-- redundant standalone target cell in that case).
local function CollectPetUnits()
    local out = {}
    -- Respect the skin's "Питомцев" (PetHeals) option, like the classic panel.
    -- EXCEPT during a possession mini-game, where these tokens are the only
    -- controllable units, so always collect them regardless of the option.
    local cfg = Healbot_Config_Skins
    local petHeals = cfg and cfg.PetHeals and cfg.PetHeals[cfg.Current_Skin] == 1
    if not (petHeals or HBSD_IsPossessing()) then
        currentPetUnits = out
        return out
    end
    -- Dedup by GUID: during a possession mini-game BOTH partypetN and raidpetN
    -- resolve to the same NPC, so without this each NPC appears twice.
    local seen = {}
    local function add(u)
        if not (UnitExists and UnitExists(u)) then return end
        local key
        if HealBot_UnitGUID then key = HealBot_UnitGUID(u) end
        key = key or (UnitName and UnitName(u)) or u
        if seen[key] then return end
        seen[key] = true
        out[#out + 1] = u
    end
    add("pet")
    local nr = GetNumRaidMembers and GetNumRaidMembers() or 0
    local np = GetNumPartyMembers and GetNumPartyMembers() or 0
    if nr > 0 then
        for i = 1, nr do add("raidpet" .. i) end
    else
        for i = 1, np do add("partypet" .. i) end
    end
    currentPetUnits = out
    return out
end

-- Sync the pet header. The trusted pet header lists the existing pet tokens and
-- shows a child per token (reflowing in combat on its own); we only draw the
-- tainted visual layer over each shown child and (out of combat) bind its clicks.
-- Returns the number of pet bars shown this tick.
local function UpdatePets(dims, safe, groupGUIDs)
    if not petHeader then return 0 end
    -- Refresh the pet-token cache the target cell consults to hide a redundant
    -- target that's already shown as a pet bar (the header itself decides which
    -- children to show; this list is only for that dedup).
    CollectPetUnits()
    -- Gate the header on the PetHeals option / possession, like the classic panel.
    -- The header is a secure frame, so Show/Hide is protected in combat; we only
    -- toggle it out of combat. When gated off, the per-tick visual loop below
    -- hides every pet visual so no stale bars linger during combat.
    local cfg = Healbot_Config_Skins
    local petHeals = cfg and cfg.PetHeals and cfg.PetHeals[cfg.Current_Skin] == 1
    local want = (petHeals or HBSD_IsPossessing()) and not possessSwap
    if safe then
        if want and not petHeader:IsShown() then petHeader:Show()
        elseif not want and petHeader:IsShown() then petHeader:Hide() end
    end
    local shown = want and petHeader:IsShown()
    local n = 0
    for i = 1, MAX do
        local b = shown and petHeader:GetAttribute("child" .. i) or nil
            local pu = b and b:IsShown() and SecureButton_GetUnit(b) or nil
            -- With the vehicle swap, a possessing member's NPC already appears as
            -- a swapped bar in the group grid. Skip a pet bar that shows the same
            -- NPC so it isn't drawn twice. Match by the NPC's display token (the
            -- group grid records HBSD_DisplayUnit, e.g. raidpet3) rather than a
            -- GUID, which HealBot builds by concatenating names and is unreliable
            -- for pet tokens -- a missed match duplicated every NPC.
            local dup = false
            if pu and groupGUIDs and groupGUIDs[pu] then dup = true end
            if b and b:IsShown() and not dup then
            n = n + 1
            if safe and (b:GetWidth() ~= dims.w or b:GetHeight() ~= dims.h) then
                SafeSizeChild(b, dims.w, dims.h)
            end
            if USE_OVERLAY then
                SyncOverlay(GetOverlayButton(overlayPet, i), b, 5200 + i)
            elseif safe then
                BindClicks(b, 200 + i); ApplyResBind(b)
            end
            SyncVisual(GetPetVisualButton(i), b)
        else
            if visual.petvb and visual.petvb[i] then visual.petvb[i]:Hide() end
            if overlayPet[i] then overlayPet[i]:Hide() end
        end
    end
    if petsLabel then
        if not want or dims.showHeader ~= 1 or n == 0 then petsLabel:Hide()
        else
            petsLabel:Show()
            petsLabel:ClearAllPoints()
            petsLabel:SetPoint("BOTTOMLEFT", petHeader, "TOPLEFT", 0, 1)
        end
    end
    return n
end

-- Anchor the full grid: group headers, then the target cell (if shown), then the
-- pet block (if any). Runs out of combat only.
-- During a possession mini-game (possessSwap) the group headers are hidden and
-- the NPC/pet buttons ARE the main grid, so no group blocks are passed and the
-- tail lays out below the handle.
-- Anchor the group headers into the grid. The pets column (trusted pet header)
-- and the target cell ride their own live anchors to the grid's right edge,
-- positioned by PositionTailAnchor every tick -- so this only lays out the group
-- blocks and re-places the group labels. Runs out of combat only.
local function AnchorFullGrid(showTarget, petCount)
    local groups = {}
    if not possessSwap then
        for _, a in ipairs(activeHeaders) do groups[#groups + 1] = a.h end
    end
    AnchorGrid(groups)
    if not possessSwap then
        for _, a in ipairs(activeHeaders) do
            a.label:ClearAllPoints()
            a.label:SetPoint("BOTTOMLEFT", a.h, "TOPLEFT", 0, 1)
        end
    end
    if showTarget and targetLabel then
        targetLabel:ClearAllPoints()
        targetLabel:SetPoint("BOTTOMLEFT", targetBtn, "TOPLEFT", 0, 1)
    end
end

local function UpdaterTick(self, elapsed)
    if not enabled or not header then return end
    -- The updater keeps running even while possessing (group headers hidden):
    -- gate on the visual layer being shown rather than header visibility.
    if not visual:IsVisible() then return end
    self.t = self.t + elapsed
    if self.t < 0.1 then return end
    self.t = 0
    tickCount = tickCount + 1
    -- HealBot's own logic re-shows the classic panel (on group join, refresh,
    -- AutoClose, load). Since both panels occupy the same spot, a visible
    -- classic button intercepts the first click. Force it hidden every tick so
    -- only our secure buttons are interactive here. (Tooltip positioning no
    -- longer depends on HealBot_Action: we override HealBot_ToolTip_SetTooltipPos
    -- below to anchor to our own secure button.)
    if HealBot_Action and HealBot_Action:IsShown() then HealBot_Action:Hide() end
    local safe = (not InCombatLockdown) or (not InCombatLockdown())
    -- Cache the real player's name whenever we're NOT possessing an NPC, so the
    -- self-bar can keep showing the player's name during a possession mini-game.
    if not HBSD_IsPossessing() then
        local pn = UnitName and UnitName("player")
        if pn and pn ~= "" then realPlayerName = pn end
    end
    local needRelayout = false
    -- Possession mini-game swap: DISABLED. A global swap (hide the whole group
    -- when the PLAYER is possessing) is wrong whenever only some members
    -- control an NPC -- it would hide the bars of ordinary players you still
    -- need to heal/target. A correct swap needs a per-unit "is this member in a
    -- vehicle" check, which the 3.3.5 API may not expose for raidN/partyN (see
    -- the /hbsecdbg veh= probe). Until that's confirmed, leave the group header
    -- visible and just show the NPC tokens in the pets column (GUID-deduped).
    local wantSwap = false
    if safe and wantSwap ~= possessSwap then
        possessSwap = wantSwap
        lastGridSig = nil   -- force a re-anchor with the new layout
        if possessSwap then
            for _, a in ipairs(activeHeaders) do a.h:Hide(); if a.label then a.label:Hide() end end
        else
            for _, a in ipairs(activeHeaders) do a.h:Show() end
        end
    end
    -- Detect a talent-spec switch: HealBot rebuilds binds from CurrentSpec, so
    -- force our buttons to rebind over the next few ticks (after the classic
    -- updater clears the shared attribute cache).
    local curSpec = HealBot_Config and HealBot_Config.CurrentSpec
    if lastSpec and curSpec and curSpec ~= lastSpec then
        rebindCountdown = 5
        rebindEpoch = rebindEpoch + 100   -- fresh id base -> fresh cache key
    end
    lastSpec = curSpec
    -- Detect a skin change: bar size / columns / spacing differ, so re-apply the
    -- header layout attributes (this also re-triggers the layout).
    local curSkin = Healbot_Config_Skins and Healbot_Config_Skins.Current_Skin
    if safe and lastSkin and curSkin and curSkin ~= lastSkin then
        RebuildHeaders(true)
        if not possessSwap then
            for _, a in ipairs(activeHeaders) do a.h:Hide(); a.h:Show() end
        end
        lastUpc = nil
    end
    lastSkin = curSkin
    local dims = SkinDims()
    -- Self-heal: if the plate lost its position (handle GetCenter nil), place
    -- the handle from the saved config (the header follows via its anchor).
    if safe and not possessSwap and not header:GetCenter() then
        PositionFromConfig()
    end
    -- Re-apply position when the user changes skin or moves the classic panel
    -- (PanelAnchorX/Y/Panel_Anchor change).
    local posKey = table.concat({ Healbot_Config_Skins and Healbot_Config_Skins.Current_Skin or 0,
        Healbot_Config_Skins and Healbot_Config_Skins.Panel_Anchor and Healbot_Config_Skins.Panel_Anchor[Healbot_Config_Skins.Current_Skin] or 0,
        Healbot_Config_Skins and Healbot_Config_Skins.PanelAnchorX and Healbot_Config_Skins.PanelAnchorX[Healbot_Config_Skins.Current_Skin] or 0,
        Healbot_Config_Skins and Healbot_Config_Skins.PanelAnchorY and Healbot_Config_Skins.PanelAnchorY[Healbot_Config_Skins.Current_Skin] or 0 }, ",")
    if safe and posKey ~= lastPosKey then
        lastPosKey = posKey
        PositionFromConfig()
    end
    -- Detect a group roster change (solo -> party -> raid, joins/leaves). The
    -- header may have initialized while solo (auto-enable at login), so it does
    -- not always re-run its secure layout when members arrive; nudge it with a
    -- relayout attribute whenever the group signature changes.
    local numRaid = GetNumRaidMembers and GetNumRaidMembers() or 0
    local numParty = GetNumPartyMembers and GetNumPartyMembers() or 0
    local inRaid = (UnitInRaid and UnitInRaid("player")) or 0
    local _cfg = Healbot_Config_Skins
    local _showHdr = (_cfg and _cfg.ShowHeader and _cfg.ShowHeader[_cfg.Current_Skin]) or 0
    -- Count the raid tokens that actually exist. In a pseudo-raid (BG / arena /
    -- minigame) GetNumRaidMembers() and UnitInRaid("player") can under-report --
    -- the player is a raidN token the Blizzard header shows, yet UnitInRaid
    -- returns 0 because it is not a real raid. Counting UnitExists("raidN")
    -- matches exactly the set the secure header iterates and lays out, so the
    -- flat grid's capacity (maxColumns x unitsPerColumn) is sized for every bar
    -- the header will actually display (otherwise the last token overflows the
    -- grid and silently drops off -- e.g. the player's own raid5 vanishing).
    local raidTokens = 0
    if GetNumRaidMembers and numRaid > 0 then
        for i = 1, MAX do
            if UnitExists and UnitExists("raid" .. i) then raidTokens = raidTokens + 1 end
        end
    end
    local groupSig = table.concat({ numRaid, raidTokens, numParty, inRaid, _showHdr }, "/")
    -- Actual number of units the header should display (raid members, or party
    -- members + self). Used for column balancing below; we must NOT derive it
    -- from shownCount, which is itself capped by unitsPerColumn (deadlock).
    local groupSize
    if raidTokens > 0 then groupSize = raidTokens
    elseif inRaid > 0 then groupSize = numRaid
    else groupSize = numParty + 1 end
    if groupSig ~= lastGroupSig then
        lastGroupSig = groupSig
        if safe then
            -- Roster changed: rebuild the header plan (subgroups may have
            -- appeared/disappeared) and force a FULL secure re-layout of every
            -- active header. header:Show() alone is a no-op on an already-shown
            -- header (Blizzard does not re-run the layout), so we do the same
            -- Hide->Show cycle /hbsec does for each, which re-initializes the
            -- group layout for the new roster (party/raid/LFG/BG/arena).
            lastUpc = nil
            RebuildHeaders(true)
            if not possessSwap then
                for _, a in ipairs(activeHeaders) do
                    a.h:Hide()
                    a.h:Show()
                end
            end
        end
    end
    local shownCount = 0
    -- Iterate every active header, assigning a running GLOBAL index into the
    -- visual.vb pool so each secure child maps to exactly one visual button.
    local gidx = 0
        -- GUIDs of the units currently shown as group-grid bars (using the DISPLAY
        -- unit, i.e. the NPC token for a swapped/possessing member). The pet column
        -- consults this so an NPC that already appears as a swapped group bar is not
        -- duplicated as a pet bar.
        local groupGUIDs = {}
    for _, a in ipairs(activeHeaders) do
        local cnt = 0
        for i = 1, MAX do
            local b = a.h:GetAttribute("child" .. i)
            if b and b:IsShown() then
                gidx = gidx + 1
                cnt = cnt + 1
                shownCount = shownCount + 1
                -- SecureUnitButtonTemplate has no intrinsic size; size it from
                -- the skin. SetWidth/SetHeight are PROTECTED on a secure button,
                -- so this must only run out of combat (guarded by `safe`).
                if safe and (b:GetWidth() ~= dims.w or b:GetHeight() ~= dims.h) then
                    if SafeSizeChild(b, dims.w, dims.h) then
                        needRelayout = true
                    end
                end
                -- Ensure the vehicle remap is set on children that existed before
                -- this feature (initialConfigFunction only fires for NEW children).
                if safe and b:GetAttribute("toggleForVehicle") ~= true then
                    b:SetAttribute("toggleForVehicle", true)
                end
                if USE_OVERLAY then
                    SyncOverlay(GetOverlayButton(overlayGroup, gidx), b, 5000 + gidx)
                elseif safe then
                    BindClicks(b, gidx); ApplyResBind(b)
                end
                SyncVisual(GetVisualButton(gidx), b)
                -- Record the DISPLAY token this group bar shows (the NPC token,
                -- e.g. raidpet3, for a swapped/possessing member) so the pet
                -- column can skip a duplicate of the same NPC. Match by token,
                -- not GUID: HealBot_UnitGUID concatenates names and is unreliable
                -- for pet tokens, so a GUID clash silently missed duplicates and
                -- the NPC showed twice (group grid + pet column).
                local dt = HBSD_DisplayUnit(SecureButton_GetUnit(b))
                if dt then groupGUIDs[dt] = true end
            elseif visual.vb[gidx + 1] then
                visual.vb[gidx + 1]:Hide()
            end
        end
        a.count = cnt
        -- The raid roster can report a subgroup as populated (e.g. an offline
        -- or just-removed member) while the secure header shows zero bars for
        -- it. Drop the group's label in that case so no stray "Группа N"
        -- heading floats over the grid. (Hiding the header itself is a
        -- protected call; the label is a tainted frame, so this is safe.)
        if a.label then
            if cnt == 0 then a.label:Hide() else a.label:Show() end
        end
    end
    -- Hide any leftover visual buttons beyond the ones we just used.
    for i = gidx + 1, MAX do if visual.vb[i] then visual.vb[i]:Hide() end end
    if USE_OVERLAY then
        for i = gidx + 1, MAX do if overlayGroup[i] then overlayGroup[i]:Hide() end end
    end
    -- Update pets BEFORE the target cell: UpdateTargetCell consults the pet
    -- cache (currentPetUnits) to hide a redundant target that's already a pet bar.
    local petCount = UpdatePets(dims, safe, groupGUIDs)
    local showTarget = UpdateTargetCell(dims, safe)
    -- Re-anchor the grid only when its shape changes (group count, target
    -- visibility, pet count, column count, or bar size) -- not every tick.
    -- Width/height are in the signature so dragging the skin's width/height
    -- sliders re-spaces the group BLOCKS live (the block-to-block offset is
    -- derived from the bar width), giving a true preview while the options
    -- window is still open instead of only after it closes.
    -- Include the first group bar's TOP in the signature. On the first layout
    -- pass the header hasn't laid out yet so child1:GetTop() is nil and the tail
    -- falls back to the header frame (mis-aligned a few px high). Once the header
    -- lays out, child1's top becomes available; folding it into the signature
    -- forces exactly ONE more re-anchor that top-aligns the pets/target with the
    -- real first bar. Rounded to whole pixels so it fires once, not every tick.
    local firstChildTop = 0
    local fh = activeHeaders[1] and activeHeaders[1].h
    local c1 = fh and fh:GetAttribute("child1")
    if c1 and c1.GetTop then firstChildTop = math.floor((c1:GetTop() or 0) + 0.5) end
    local gridSig = table.concat({ #activeHeaders, showTarget and 1 or 0, petCount, dims.cols, dims.w, dims.h, firstChildTop }, "/")
    if safe and gridSig ~= lastGridSig then
        lastGridSig = gridSig
        AnchorFullGrid(showTarget, petCount)
    end
    -- Move the tainted tail-anchor every tick (allowed in combat) so the
    -- pets/target column tracks the group grid's right edge even when the grid
    -- widens mid-fight, which the secure SetPoint above cannot do in combat.
    PositionTailAnchor(petCount, showTarget)
    -- Balance columns like HealBot (ceil(count/cols) per column), but ONLY for
    -- the flat header: group headers are single-column by design (the group
    -- blocks themselves form the grid). Compute the count from the ACTUAL group
    -- size, not shownCount (which is capped by unitsPerColumn and would deadlock
    -- the value at the initial size).
    for _, a in ipairs(activeHeaders) do
        if a.entry.kind == "all" then
            -- Use the ACTUAL roster size (groupSize), NEVER a.count (the number of
            -- bars currently shown). a.count is itself capped by unitsPerColumn, so
            -- feeding it back here deadlocks the capacity at whatever it started at
            -- (e.g. 2x2=4) and the last token -- often the player's own raidN --
            -- never gets a slot. This is exactly the deadlock the comment above
            -- warns against; groupSize counts existing raidN tokens (or party+1).
            local gs = groupSize
            local desiredUpc = math.max(1, math.ceil(gs / math.max(1, dims.cols)))
            if safe and a.h:GetAttribute("unitsPerColumn") ~= desiredUpc then
                a.h:SetAttribute("unitsPerColumn", desiredUpc)
                a.h:SetAttribute("hbspRelayout", GetTime())
            end
        end
    end
    -- The layout sliders (columns, row gap, column gap) change numcols/brspace/
    -- bcspace WITHOUT changing Current_Skin, so ConfigureHeader does not re-run.
    -- In group mode, numcols controls how many group blocks stack per column, so
    -- a change must RE-GRID the blocks (RebuildHeaders re-anchors them). In flat
    -- mode, refresh the header's own column attributes.
    local layoutKey = table.concat({ dims.cols, dims.rspace, dims.cspace }, ",")
    if safe and layoutKey ~= lastLayoutKey then
        lastLayoutKey = layoutKey
        local anyGroup = false
        for _, a in ipairs(activeHeaders) do
            if a.entry.kind == "all" then
                a.h:SetAttribute("maxColumns", dims.cols)
                a.h:SetAttribute("yOffset", dims.rspace)
                a.h:SetAttribute("columnSpacing", dims.cspace)
            else
                anyGroup = true
            end
        end
        if anyGroup then RebuildHeaders(true) end
    end
    -- The header computed its own height from child1 BEFORE we sized the
    -- children, so on the very first enable it collapsed to height 0 and the
    -- bars were invisible. Once the children have a real size, nudge the header
    -- to recompute its layout (Show on an already-shown frame re-runs the
    -- SecureGroupHeader update). One-shot: only right after first sizing.
    if needRelayout then
        for _, a in ipairs(activeHeaders) do
            a.h:SetAttribute("hbspRelayout", GetTime())
        end
    end
    -- Only tick the rebind countdown while it's actually safe to rebind (out of
    -- combat). If a spec switch happens during combat, the 5-tick window must
    -- stay OPEN until combat ends and BindClicks can run; otherwise the window
    -- closes while still locked down and the buttons never pick up the new spec's
    -- spells until a /reload.
    if rebindCountdown > 0 and safe then rebindCountdown = rebindCountdown - 1 end
    -- The @slotN token (see HealBot_Action_SetButtonAttrib) resolves to the NPC's
    -- BONUS action bar slot, whose absolute id depends on GetBonusBarOffset(). That
    -- offset changes when the player sits in (or exits) a vehicle/NPC. When it
    -- changes and it is safe to rebind, reopen the rebind window so the buttons
    -- recompute their abs slot ids for the new offset. Rebinding on a possession
    -- transition is desired anyway (the whole click target changes), and it is
    -- cheap/rare, so we do it unconditionally.
    if safe then
        local off = (GetBonusBarOffset and GetBonusBarOffset()) or 0
        if lastBonusOffset ~= off then
            lastBonusOffset = off
            rebindEpoch = rebindEpoch + 100
            rebindCountdown = 5
        end
    end
    -- NOTE: UpdateTooltip is driven every frame by the guard below, not here
    -- (the 0.1s sampling here caught the mouse-focus blip and blanked the tip).
end
updater:SetScript("OnUpdate", function(self, elapsed)
    local ok, err = pcall(UpdaterTick, self, elapsed)
    if not ok then
        lastUpdErr = tostring(err)
        if DEFAULT_CHAT_FRAME and (tickCount % 50) == 0 then
            DEFAULT_CHAT_FRAME:AddMessage("|cffff4444[HBSP] updater error: " .. lastUpdErr .. "|r")
        end
    end
end)

-- The classic panel keeps getting re-shown by HealBot on its own refresh timer.
-- Hiding it every frame is not enough: a fresh single click's mouse-DOWN lands
-- on the briefly-visible classic button (which swallows it), and the mouse-UP
-- lands on our secure button, which ignores the Up because it never saw the
-- Down. That is why only a double-click works (the 2nd press has both Down+Up
-- on the secure button). The real fix is to prevent the classic panel from EVER
-- being shown while the SecurePanel is active, so the Down always lands on the
-- secure button. Override Show to a no-op while enabled (installed in Toggle,
-- where HealBot_Action is guaranteed to exist).
function HealBot_SecurePanel_HookActionShow()
    if not (HealBot_Action and not HealBot_Action.hbspShowHooked) then return end
    HealBot_Action.hbspShowHooked = true
    local orig = HealBot_Action.Show
    HealBot_Action.Show = function(self)
        if enabled then return end
        if orig then orig(self) end
    end
    -- Live re-bind on config change. HealBot calls SetAllAttribs (its canonical
    -- "re-bind everything" signal, which sets HealBot_ResetAttribs so the classic
    -- panel rewrites its buttons) whenever the user edits a bind in the options.
    -- Our BindClicks caches per-unit and would otherwise skip, so the classic
    -- panel picked up new binds immediately while ours needed a /reload. Open the
    -- rebind window here so the next safe updater tick rewrites every button.
    if HealBot_Action_SetAllAttribs and not HealBot_SecurePanel._rebindHooked then
        HealBot_SecurePanel._rebindHooked = true
        hooksecurefunc("HealBot_Action_SetAllAttribs", function()
            if not enabled then return end
            rebindEpoch = rebindEpoch + 100   -- fresh id -> fresh HealBot cache key
            rebindCountdown = 5
        end)
    end
end
local guard = CreateFrame("Frame")
local classicHideCount = 0
-- Deferred enable/disable: secure-frame Show/Hide/SetAttribute are combat-
-- protected, so when the user toggles (or the login auto-enable fires) while in
-- combat we can't act immediately. Remember the desired state and apply it the
-- instant combat ends (PLAYER_REGEN_ENABLED, polled cheaply in the guard below).
local pendingEnable = nil   -- nil = nothing pending; true = want ON; false = want OFF

-- Bind every currently-shown secure child (group grid + pets + target) in one
-- synchronous pass. Used by EnablePanelNow so the login-in-combat path applies
-- its click attributes while the lockdown is still off (the updater's OnUpdate
-- does not fire during the loading screen, so on a combat-login it would bind
-- only after the lockdown is on -> SetAttribute blocked -> dead clicks).
-- Idempotent: BindClicks caches per-unit, so the updater re-running it is a
-- no-op. Safe to call whether or not the lockdown is on (SetAttribute just
-- fails silently if it is, and the updater retries when it clears).
local function BindAllVisible()
    local locked = (InCombatLockdown and InCombatLockdown())
    local n = 0
    local gidx = 0
    for _, a in ipairs(activeHeaders) do
        for i = 1, MAX do
            local b = a.h:GetAttribute("child" .. i)
            if b and b:IsShown() then
                gidx = gidx + 1
                if USE_OVERLAY then
                    -- Create + bind the TAINTED overlay now, while the lockdown is
                    -- (still) off. The overlay is tainted, so this works even if the
                    -- lockdown were on -- unlike binding the protected child below.
                    local ov = GetOverlayButton(overlayGroup, gidx)
                    local cu = SecureButton_GetUnit(b)
                    if ov:GetAttribute("unit") ~= cu then ov:SetAttribute("unit", cu) end
                    BindClicks(ov, 5000 + gidx); ApplyResBind(ov)
                elseif not locked then
                    BindClicks(b, gidx); ApplyResBind(b)
                end
                n = n + 1
            end
        end
    end
    if petHeader then
        for i = 1, MAX do
            local b = petHeader:GetAttribute("child" .. i)
            if b and b:IsShown() then
                if USE_OVERLAY then
                    local ov = GetOverlayButton(overlayPet, i)
                    local cu = SecureButton_GetUnit(b)
                    if ov:GetAttribute("unit") ~= cu then ov:SetAttribute("unit", cu) end
                    BindClicks(ov, 5200 + i); ApplyResBind(ov)
                elseif not locked then
                    BindClicks(b, 200 + i); ApplyResBind(b)
                end
                n = n + 1
            end
        end
    end
    -- targetBtn is itself a tainted standalone button (created by our code), so
    -- it can be rebound in combat directly -- no overlay needed for it.
    if targetBtn then BindClicks(targetBtn, 60); ApplyResBind(targetBtn) end
    return n, locked
end

local function EnablePanelNow()
    CreateFrames()
    if not header then
        DEFAULT_CHAT_FRAME:AddMessage("|cffff4444[HBSP] header creation failed|r")
        return
    end
    -- Hide the classic panel so its buttons don't intercept mouse input
    -- (same position = same area = z-order conflict).
    HealBot_SecurePanel_HookActionShow()
    if HealBot_Action then HealBot_Action:Hide() end
    -- Set attributes BEFORE Show. Show() triggers the layout, which creates
    -- the children using the template already set here.
    RebuildHeaders(true)
    -- Force the updater to recompute the dynamic layout attrs (maxColumns /
    -- unitsPerColumn / spacing) on the next tick; otherwise the cached
    -- lastUpc/lastLayoutKey from a previous session can leave everything in
    -- a single column after a re-enable.
    lastUpc = nil
    lastLayoutKey = nil
    for _, a in ipairs(activeHeaders) do a.h:Show() end
    visual:Show()
    if handle then handle:Show() end
    if targetBtn then targetBtn:Show() end
    if petHeader then petHeader:Show() end
    enabled = true
    -- Bind the secure children SYNCHRONOUSLY, right now. Show() ran Blizzard's
    -- OnShow -> SecureGroupHeader_Update, which created the children (if the
    -- roster is populated). SetAttribute on those protected children is only
    -- allowed while the lockdown is OFF, which is the case at VARIABLES_LOADED.
    -- The UpdaterTick binds them via OnUpdate, but OnUpdate does not fire during
    -- the loading screen, so on a login straight into combat the lockdown is
    -- already on by the first tick and the binds are silently blocked (bars
    -- appear but do nothing). Binding here closes that gap. Idempotent (BindClicks
    -- caches per-unit), so the normal updater path is unaffected.
    BindAllVisible()
    -- Position the tail column (pets + target) NOW, in the same lockdown-off
    -- window. The group grid is placed synchronously by RebuildHeaders/Show, but
    -- the tail is normally positioned by PositionTailAnchor in UpdaterTick -- and
    -- OnUpdate does not fire during the loading screen, so on a reload INTO
    -- combat the first tick already has the lockdown on and PositionTailAnchor
    -- returns early, leaving the target cell at its off-screen creation spot
    -- (the "target floating in the middle of the screen" bug). Positioning it
    -- here while the lockdown is still off fixes that; later ticks refine it.
    PositionTailAnchor(countVisiblePets(), targetBtn and targetBtn:IsShown())
    if Healbot_Config_Skins then Healbot_Config_Skins.SecurePanelEnabled = 1 end
    DEFAULT_CHAT_FRAME:AddMessage("|cff66bbffHealBot SecurePanel: ON|r (classic panel hidden)")
end

local function DisablePanelNow()
    for _, hd in ipairs(HEADERS) do hd.h:Hide(); hd.label:Hide() end
    for i = 1, MAX do
        if overlayGroup[i] then overlayGroup[i]:Hide() end
        if overlayPet[i] then overlayPet[i]:Hide() end
    end
    if petHeader then petHeader:Hide() end
    if visual and visual.petvb then for _, v in ipairs(visual.petvb) do v:Hide() end end
    if petsLabel then petsLabel:Hide() end
    visual:Hide()
    if handle then handle:Hide() end
    if targetBtn then targetBtn:Hide() end
    if targetLabel then targetLabel:Hide() end
    if visual and visual.targetVB then visual.targetVB:Hide() end
    enabled = false   -- clear BEFORE Show so the Show hook allows it
    if HealBot_Action then HealBot_Action:Show() end
    if Healbot_Config_Skins then Healbot_Config_Skins.SecurePanelEnabled = 0 end
    DEFAULT_CHAT_FRAME:AddMessage("|cff66bbffHealBot SecurePanel: OFF|r (classic panel restored)")
end

guard:SetScript("OnUpdate", function()
    if pendingEnable ~= nil and not (InCombatLockdown and InCombatLockdown()) then
        local want = pendingEnable
        pendingEnable = nil
        if want then EnablePanelNow() else DisablePanelNow() end
    end
    if enabled and HealBot_Action and HealBot_Action:IsShown() then
        HealBot_Action:Hide()
        classicHideCount = classicHideCount + 1
    end
    if enabled and visual and visual:IsVisible() then
        UpdateTooltip()
    end
end)

function HealBot_SecurePanel_Toggle()
    local inCombat = (InCombatLockdown and InCombatLockdown())
    local wantOn = not enabled
    if inCombat then
        pendingEnable = wantOn
        if Healbot_Config_Skins then Healbot_Config_Skins.SecurePanelEnabled = wantOn and 1 or 0 end
        DEFAULT_CHAT_FRAME:AddMessage(string.format(
            "|cffff8800[HBSP] в бою — SecurePanel включится%s сам, когда бой закончится|r",
            wantOn and "тся" or "ится"))
        return
    end
    pendingEnable = nil
    if wantOn then EnablePanelNow() else DisablePanelNow() end
end

function HealBot_SecurePanel_Diag()
    if not header then DEFAULT_CHAT_FRAME:AddMessage("[HBSP] no header (turn on with /hbsec)") return end
    -- Compact BIND diagnostic only. For every shown group/pet/target bar: the
    -- live unit Blizzard resolved, the unit our visual DISPLAYS, the bar's screen
    -- geometry, and the EFFECTIVE bind for every modifier x mouse-button combo
    -- that is actually set (following the help/heal path Blizzard uses on a
    -- friendly click). When a bind "goes to the wrong person", run /hbsecdbg and
    -- compare the bar's unit vs the spell it fires. The old possession/aura dump
    -- was removed -- it flooded chat and the icon issue it diagnosed is fixed.
    DEFAULT_CHAT_FRAME:AddMessage(string.format(
        "|cffff8800[HBSP swap]|r possess=%s combat=%s headers=%d hdrShown=%s pets=%d castTgt=%s",
        tostring(HBSD_IsPossessing()),
        tostring(InCombatLockdown and InCombatLockdown()),
        #activeHeaders, tostring(header:IsShown()),
        (function() local n = 0; if petHeader then for i = 1, MAX do local b = petHeader:GetAttribute("child" .. i); if b and b:IsShown() then n = n + 1 end end end return n end)(),
        tostring(castTargetName)))
    -- Roster ground-truth: each raid token's subgroup + vehicle flag. The flat
    -- header (headers OFF) filters by subgroup in 1..8; if a token's subgroup is
    -- 0 (common in pseudo-raids: BG/arena/minigame) the flat filter drops it even
    -- though subgroup headers (built from GroupsPresent) may still show it. This
    -- line is printed independently of what is shown, so a MISSING bar still has a
    -- roster entry we can read.
    do
        local n = GetNumRaidMembers and GetNumRaidMembers() or 0
        local parts = {}
        for i = 1, n do
            local name, _, grp = GetRaidRosterInfo(i)
            local veh = UnitHasVehicleUI and UnitHasVehicleUI("raid" .. i)
            parts[#parts + 1] = string.format("raid%d=%s(g%s%s)", i, tostring(name), tostring(grp), veh and "/V" or "")
        end
        DEFAULT_CHAT_FRAME:AddMessage("|cffff8800[HBSP roster]|r " .. (#parts > 0 and table.concat(parts, " ") or "(no raid)"))
    end
    -- Bonus action bar ground-truth: during possession the NPC's abilities live
    -- on the BONUS action bar (GetBonusBarOffset()>0), NOT in the player's spell
    -- book. A secure click with type="action" fires UseAction(<abs action>, unit)
    -- where abs = slotN + (5+offset)*12. Dump each bonus slot's absolute action id
    -- and its name (GetActionText/GetActionInfo are NOT protected, so tainted code
    -- can read them) so we can build a name->action map for possession casting.
    do
        local off = (GetBonusBarOffset and GetBonusBarOffset()) or 0
        local lines = { string.format("|cffff8800[HBSP bonusbar]|r offset=%d page=%d", off, (GetActionBarPage and GetActionBarPage()) or 0) }
        if off > 0 then
            for n = 1, 12 do
                local abs = n + (5 + off) * 12
                -- This Sirus client's GetActionInfo returns retail-style
                -- (actionType, id1, subType, spellID). For a spell, subType is the
                -- spell NAME and spellID/id1 the spell id; resolve the name from
                -- whichever is available (GetActionText is empty for bonus slots).
                local atype, id1, subtype, spellID = (GetActionInfo and GetActionInfo(abs))
                local nm = (GetActionText and GetActionText(abs))
                if (not nm or nm == "") and subtype and subtype ~= "" then nm = subtype end
                if (not nm or nm == "") and spellID then nm = (GetSpellInfo and GetSpellInfo(spellID)) end
                if (not nm or nm == "") and id1 and atype == "spell" then nm = (GetSpellInfo and GetSpellInfo(id1)) end
                -- Fallback name source: the slot's icon texture. HealBot knows the
                -- icon of each configured spell (GetSpellTexture), so a texture
                -- match maps a button to its bonus slot WITHOUT needing a name
                -- (this client's GetActionInfo returns nil name/id for bonus slots).
                local tex = (GetActionTexture and GetActionTexture(abs))
                -- And a tooltip probe: SetAction reads the real name even when
                -- GetActionInfo is empty. Only a diagnostic here; the shipped
                -- feature should prefer texture matching.
                local tipName = "?"
                local tipID = "nil"
                if GameTooltip and GameTooltip.SetAction then
                    if GameTooltip.SetOwner then GameTooltip:SetOwner(UIParent, "ANCHOR_NONE") end
                    GameTooltip:SetAction(abs)
                    if GameTooltip.GetSpell then
                        local sN, _, sID = GameTooltip:GetSpell()
                        if sN and sN ~= "" then tipName = sN end
                        if sID then tipID = tostring(sID) end
                    end
                    local l1 = _G["GameTooltipTextLeft1"]
                    if tipName == "?" then tipName = (l1 and l1.GetText and l1:GetText()) or "?" end
                    GameTooltip:Hide()
                end
                if atype then
                    lines[#lines + 1] = string.format("  slot%d abs=%d [%s] tex=%s tip=%s id=%s",
                        n, abs, tostring(atype), tostring(tex), tostring(tipName), tipID)
                end
            end
        end
        for _, l in ipairs(lines) do DEFAULT_CHAT_FRAME:AddMessage(l) end
    end
    DEFAULT_CHAT_FRAME:AddMessage("|cffff8800[HBSP bind probe]|r (hover the broken bar, then read its line)")
    local HB_PREFIXES = { "", "shift-", "ctrl-", "alt-", "alt-shift-", "ctrl-shift-" }
    local HB_BTNNAME = { "L", "R", "M", "B4", "B5", "B6", "B7", "B8", "B9", "B10", "B11", "B12", "B13", "B14", "B15" }
    local function dumpBar(tag, b, vb, mx, my)
        if not (b and b:IsShown()) then return end
        local u = SecureButton_GetUnit(b)
        local disp = vb and vb._unit or "?"
        local dispName = (u and UnitName and UnitName(u)) or "?"
        local over = ""
        if mx and b.GetLeft then
            local l, r, t, bo = b:GetLeft(), b:GetRight(), b:GetTop(), b:GetBottom()
            if l and mx >= l and mx <= r and my >= bo and my <= t then over = " <MOUSE-HERE>" end
        end
        local geo = "?"
        if b.GetLeft then
            local gl, gt, gw, gh = b:GetLeft(), b:GetTop(), b:GetWidth(), b:GetHeight()
            if gl then geo = string.format("L=%.0f T=%.0f W=%.0f H=%.0f", gl, gt, gw, gh) end
        end
        DEFAULT_CHAT_FRAME:AddMessage(string.format(
            "  %s unit=%s shown=%s%s | disp=%s | %s | bound=%s res=%s",
            tag, tostring(u), tostring(dispName), over, tostring(disp), geo,
            tostring(b.hbsp_bound), tostring(b.hbsp_resbound)))
        -- CAST TARGET: this is the EXACT unit UseAction/CastSpellByName receives
        -- for a click on this bar (SecureButton_GetModifiedUnit is what
        -- SecureActionButton_OnClick passes to the SECURE_ACTIONS handler). If a
        -- bind "casts on me instead of the bar", this line shows the truth: if it
        -- prints the bar's NPC, the bind is correct and the spell is simply
        -- self-targeted; if it prints player, the unit attribute is wrong.
        if SecureButton_GetModifiedUnit then
            local mu1 = SecureButton_GetModifiedUnit(b, 1)
            local mu2 = SecureButton_GetModifiedUnit(b, 2)
            DEFAULT_CHAT_FRAME:AddMessage(string.format(
                "      CAST-> LMB=%s(%s)  RMB=%s(%s)",
                tostring(mu1), tostring(mu1 and UnitName and UnitName(mu1) or "?"),
                tostring(mu2), tostring(mu2 and UnitName and UnitName(mu2) or "?")))
        end
        local function at(a) return b:GetAttribute(a) end
        for _, pre in ipairs(HB_PREFIXES) do
            for j = 1, 15 do
                local t, sp, mt, ac
                local hb = at(pre .. "helpbutton" .. j)
                if hb and hb ~= "" then
                    local hp = strsub(hb, 1, #hb - 1)
                    t = at(pre .. "type-" .. hp) or at(pre .. "type" .. j)
                    sp = at(pre .. "spell-" .. hp) or at(pre .. "spell" .. j)
                    mt = at(pre .. "macrotext-" .. hp) or at(pre .. "macrotext" .. j)
                    ac = at(pre .. "action-" .. hp) or at(pre .. "action" .. j)
                else
                    t = at(pre .. "type" .. j)
                    sp = at(pre .. "spell" .. j)
                    mt = at(pre .. "macrotext" .. j)
                    ac = at(pre .. "action" .. j)
                end
                if t and t ~= "" then
                    -- Show the value matching the type only (a stale action id left
                    -- by an old bind would otherwise print next to an item/spell and
                    -- read as "item #121"). For type=action show the abs action id.
                    local val
                    if t == "action" then val = ac and ("#" .. tostring(ac)) or ""
                    elseif t == "macro" then val = mt or ""
                    else val = sp or "" end
                    DEFAULT_CHAT_FRAME:AddMessage(string.format(
                        "      %s%s = %s %s", pre == "" and "" or pre, HB_BTNNAME[j], tostring(t), tostring(val)))
                end
            end
        end
    end
    do
        local mx, my = (GetCursorPosition and GetCursorPosition()) or 0, 0
        local s = UIParent and UIParent:GetEffectiveScale() or 1
        mx, my = mx / s, my / s
        local gidx = 0
        for _, a in ipairs(activeHeaders) do
            for i = 1, MAX do
                local b = a.h:GetAttribute("child" .. i)
                if b and b:IsShown() then
                    gidx = gidx + 1
                    dumpBar("g" .. gidx, b, visual and visual.vb[gidx], mx, my)
                end
            end
        end
        if petHeader then
            for i = 1, MAX do
                local b = petHeader:GetAttribute("child" .. i)
                if b and b:IsShown() then dumpBar("p" .. i, b, visual and visual.petvb and visual.petvb[i], mx, my) end
            end
        end
        if targetBtn and targetBtn:IsShown() then dumpBar("tgt", targetBtn, visual and visual.targetVB, mx, my) end
    end
end

-- Track resurrection casts for EVERY healer, not just us. The Sirus client's
-- combat log carries other players' casts too (that's how SirusPlateTweaks
-- shows everyone's instant casts), so we can highlight whoever is being
-- ressed. NOTE the Sirus CLEU signature: it keeps the retail event+hideCaster
-- prefix, so subevent is arg4, srcGUID arg5, destGUID arg8 and spellID arg11
-- (see SirusPlateTweaks/Main.lua). SPELL_CAST_START fires while the target is
-- still dead -- exactly the window we want to flag green.
local resLog = CreateFrame("Frame")
resLog:RegisterEvent("COMBAT_LOG_EVENT_UNFILTERED")
resLog:SetScript("OnEvent", function(self, event, hideCaster, subevent,
        srcGUID, srcName, srcFlags, destGUID, destName, destFlags, spellID, spellName)
    if subevent ~= "SPELL_CAST_START" then return end
    if not spellID then return end
    -- Diagnostic: remember the last res-ish cast we saw so /hbsecdbg can show
    -- the observed spellID and whether it came from another player.
    if RES_SPELL_IDS[spellID] or spellID == MASS_RES_SPELL_ID
        or (spellName and (spellName:lower():find("resur") or spellName:lower():find("rebirth")
            or spellName:lower():find("revive"))) then
        lastResCast = string.format("id=%s name=%s src=%s dest=%s mass=%s",
            tostring(spellID), tostring(spellName), tostring(srcName), tostring(destName),
            tostring(spellID == MASS_RES_SPELL_ID))
    end
    if spellID == MASS_RES_SPELL_ID then
        ownMassResExpiry = GetTime() + 6
        return
    end
    if not RES_SPELL_IDS[spellID] then return end
    if not destGUID then return end
    ownRes[destGUID] = GetTime() + 6
end)

-- Classic-style cast highlight: when I cast a spell on a unit, that unit's bar
-- gets slightly LIGHTER for the whole cast (from cast start until it lands),
-- exactly like the classic HealBot panel. Driven by UNIT_SPELLCAST_SENT (fires at
-- cast start; the 4th arg is the target's name) and cleared on STOP/FAILED/
-- INTERRUPTED. We match the target by NAME (the event gives it directly), which
-- avoids GUID ambiguity and also covers pets/NPCs. Instant heals fire SENT then
-- STOP back-to-back, so their flash is brief -- same as classic.
local castHLFrame = CreateFrame("Frame")
castHLFrame:RegisterEvent("UNIT_SPELLCAST_SENT")
castHLFrame:RegisterEvent("UNIT_SPELLCAST_START")
castHLFrame:RegisterEvent("UNIT_SPELLCAST_STOP")
castHLFrame:RegisterEvent("UNIT_SPELLCAST_FAILED")
castHLFrame:RegisterEvent("UNIT_SPELLCAST_INTERRUPTED")
castHLFrame:SetScript("OnEvent", function(self, event, unit, arg2, arg3, arg4)
    if not enabled then return end
    if unit ~= "player" then return end
    if event == "UNIT_SPELLCAST_SENT" then
        -- arg4 = target name ("Name" or "Name-Realm"); strip the realm.
        local name = arg4 and (arg4:gsub("^(.-)%-.*$", "%1")) or nil
        castTargetName = (name and name ~= "") and name or nil
        -- Instant casts never fire STOP, so default to a short expiry; START (a
        -- real cast bar) clears it so the highlight lasts until the cast lands.
        castTargetExpiry = castTargetName and (GetTime() + 0.5) or nil
    elseif event == "UNIT_SPELLCAST_START" then
        castTargetExpiry = nil
    else
        -- STOP/FAILED/INTERRUPTED: the cast ended, drop the highlight.
        castTargetName = nil
        castTargetExpiry = nil
    end
end)

-- Auto-enable on login. The SecurePanel is the default panel now; the classic
-- panel is used only when the user turns the SecurePanel off with /hbsec. The
-- choice persists in Healbot_Config_Skins.SecurePanelEnabled (1 = SecurePanel,
-- 0 = classic; default 1). We defer a couple seconds after VARIABLES_LOADED so
-- HealBot finishes its own init (it shows the classic panel during that event).
local spInit = CreateFrame("Frame")
spInit.wait = nil
spInit.boundOnce = nil
spInit:RegisterEvent("VARIABLES_LOADED")
spInit:RegisterEvent("PLAYER_ENTERING_WORLD")
spInit:RegisterEvent("RAID_ROSTER_UPDATE")
spInit:RegisterEvent("PARTY_MEMBERS_CHANGED")
local function spTryAutoEnable()
    -- Only auto-enable when the SecurePanel is wanted and HealBot is active.
    local wantOn = (Healbot_Config_Skins and Healbot_Config_Skins.SecurePanelEnabled ~= 0)
    local hbActive = not (HealBot_Config and HealBot_Config.DisableHealBot == 1)
    if wantOn and hbActive and not enabled and HealBot_SecurePanel_Toggle then
        HealBot_SecurePanel_Toggle()
    end
end
spInit:SetScript("OnEvent", function(self, event)
    if event == "VARIABLES_LOADED" then
        -- One-time cleanup of the removed /hbsecact test harness's persisted
        -- global so it doesn't linger in the saved-variables file.
        if HealBot_Globals then HealBot_Globals.HBSD_ACTIONTEST = nil end
        -- Enable SYNCHRONOUSLY, right now. At VARIABLES_LOADED the combat
        -- lockdown is not yet engaged (this is the same moment HealBot binds
        -- its own buttons), so our secure children can be created and given
        -- their click attributes before any lockdown. On this client combat
        -- persists across a relog, so if we wait (OnUpdate does not even fire
        -- during the loading screen) the lockdown is already on by the time we
        -- could act, and the enable would defer to end-of-combat -- which is
        -- why the classic panel used to show on a combat-login. Enabling here
        -- makes our panel appear immediately instead. HealBot_Loaded guards
        -- against running before HealBot has built its config (our file loads
        -- after HealBot.lua, and HealBot binds in this same event, so by the
        -- time our handler runs the config is ready).
        if HealBot_Loaded then
            spTryAutoEnable()
        else
            self.wait = 0.5   -- HealBot not ready yet; short fallback
        end
    elseif event == "PLAYER_ENTERING_WORLD" then
        -- Safety net: if VARIABLES_LOADED ran before HealBot was ready, retry.
        if not enabled then spTryAutoEnable() end
    end
    -- The raid/party roster is usually EMPTY at VARIABLES_LOADED, so the header
    -- has no children to bind yet -- they appear when the roster arrives (this
    -- event). Bind them here, synchronously, while the lockdown is still off.
    -- The updater's OnUpdate would do this too, but OnUpdate does not fire
    -- during the loading screen, so on a combat-login this event pass is the
    -- ONLY chance to bind before the lockdown engages. self.boundOnce latches
    -- the first successful (lockdown-off, children-found) pass so we stop
    -- rebinding on every later roster change.
    if enabled and not self.boundOnce then
        local n, locked = BindAllVisible()
        -- Place the tail column (pets + target) in this same lockdown-off pass.
        -- At VARIABLES_LOADED the roster is often still empty so the grid has no
        -- real geometry yet; here the children exist and the group grid is laid
        -- out, so the tail anchors to its true right edge. Without this, a reload
        -- INTO combat leaves the target cell floating (PositionTailAnchor in the
        -- updater is combat-guarded and never runs once the lockdown is on).
        if (not locked) and n and n > 0 then
            PositionTailAnchor(countVisiblePets(), targetBtn and targetBtn:IsShown())
        end
        if (not locked) and n and n > 0 then self.boundOnce = true end
    end
end)
spInit:SetScript("OnUpdate", function(self, elapsed)
    if not self.wait then return end
    self.wait = self.wait - elapsed
    if self.wait > 0 then return end
    self.wait = nil
    spTryAutoEnable()
end)

SLASH_HEALBOTSECPANEL1 = "/hbsec"
SlashCmdList["HEALBOTSECPANEL"] = HealBot_SecurePanel_Toggle
SLASH_HEALBOTSECPANELDBG1 = "/hbsecdbg"
SlashCmdList["HEALBOTSECPANELDBG"] = HealBot_SecurePanel_Diag
