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
HealBot_SecurePanel.VERSION = "v18-specswitch"
HealBot_SecurePanel.TESTMODE = false   -- Blizzard template proven click-safe; use the real engine
HealBot_SecurePanel.TESTSPELL = "Малая волна исцеления"
if DEFAULT_CHAT_FRAME then
    DEFAULT_CHAT_FRAME:AddMessage("|cffff8800[HBSP] loaded " .. HealBot_SecurePanel.VERSION .. "|r")
end

local header = nil        -- the SecureGroupHeader (owns the secure buttons)
local visual = nil        -- tainted container for the visual layer
local enabled = false
local MAX = 40
-- When the player's talent spec changes, HealBot rebuilds its binds from
-- HealBot_Config.CurrentSpec and clears the shared attribute cache. Our buttons
-- keep the same unit then, so we must force a rebind. We rebind over a few
-- ticks so we run AFTER the classic updater clears the shared cache.
local rebindCountdown = 0
local lastSpec = nil

local ClassIconCoord = {
    WARRIOR = {1,1}, MAGE = {1,2}, ROGUE = {1,3}, DRUID = {1,4},
    HUNTER = {2,1}, SHAMAN = {2,2}, PRIEST = {2,3}, WARLOCK = {2,4},
    PALADIN = {3,1}, DEATHKNIGHT = {3,2}, DEFAULT = {4,4},
}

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
    f.hb = hb

    local ci = f:CreateTexture(nil, "OVERLAY")
    ci:SetHeight(16); ci:SetWidth(16)
    ci:SetPoint("LEFT", f, "LEFT", 2, 0)
    ci:SetTexture("Interface\\AddOns\\HealBot\\Images\\icon_class.tga")
    ci:Hide()
    f.ci = ci

    local nm = f:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    nm:SetJustifyH("LEFT")
    nm:SetTextColor(1, 1, 1)
    f.nm = nm

    local pc = f:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    pc:SetJustifyH("RIGHT")
    pc:SetTextColor(1, 1, 1)
    f.pc = pc

    f:Hide()
    return f
end

local function GetVisualButton(i)
    if not visual.vb[i] then visual.vb[i] = MakeVisualButton(visual) end
    return visual.vb[i]
end

-- Position a visual button exactly over its secure button and refresh its look.
-- Anchoring a tainted frame to a secure frame with SetPoint only READS the
-- secure frame's geometry; it does not modify or taint it. This is simpler and
-- more robust than recomputing GetCenter coordinates.
local function SyncVisual(vb, secureBtn)
    if not secureBtn:IsShown() then vb:Hide(); return end
    vb:ClearAllPoints()
    vb:SetPoint("TOPLEFT", secureBtn, "TOPLEFT", 0, 0)
    vb:SetPoint("BOTTOMRIGHT", secureBtn, "BOTTOMRIGHT", 0, 0)

    local unit = SecureButton_GetUnit(secureBtn)
    if not unit or not UnitExists(unit) then vb:Hide(); return end
    vb:Show()

    vb.nm:SetPoint("LEFT", vb, "LEFT", 4, 0)
    vb.pc:SetPoint("RIGHT", vb, "RIGHT", -4, 0)

    local name = UnitName(unit) or "???"
    vb.nm:SetText(name)

    -- Border: focus (gold) / target (yellow) / none (black).
    if UnitExists("focus") and UnitIsUnit(unit, "focus") then
        vb:SetBackdropBorderColor(1, 0.82, 0)
    elseif UnitExists("target") and UnitIsUnit(unit, "target") then
        vb:SetBackdropBorderColor(1, 1, 0)
    else
        vb:SetBackdropBorderColor(0, 0, 0, 1)
    end

    -- Class icon, gated by the same skin option as the classic bar.
    local showClass = Healbot_Config_Skins
        and Healbot_Config_Skins.ShowClassOnBar[Healbot_Config_Skins.Current_Skin] == 1
        and Healbot_Config_Skins.ShowClassType[Healbot_Config_Skins.Current_Skin] == 1
    local _, cls = UnitClass(unit)
    if showClass and cls then
        local coord = ClassIconCoord[cls] or ClassIconCoord.DEFAULT
        local col, row = coord[1], coord[2]
        vb.ci:SetTexCoord((row-1)*0.25, row*0.25, (col-1)*0.25, col*0.25)
        vb.ci:Show()
        vb.nm:ClearAllPoints()
        vb.nm:SetPoint("LEFT", vb, "LEFT", 22, 0)
    else
        vb.ci:Hide()
        vb.nm:ClearAllPoints()
        vb.nm:SetPoint("LEFT", vb, "LEFT", 4, 0)
    end

    -- Offline: greyed, no health.
    if UnitIsConnected and not UnitIsConnected(unit) then
        vb.nm:SetTextColor(0.5, 0.5, 0.5)
        vb.pc:SetTextColor(0.5, 0.5, 0.5)
        vb.pc:SetText("")
        vb.hb:SetMinMaxValues(0, 1)
        vb.hb:SetValue(1)
        vb.hb:SetStatusBarColor(0.3, 0.3, 0.3, 0.6)
        return
    end

    local hp, maxhp = UnitHealth(unit), UnitHealthMax(unit)
    local pct = (maxhp > 0) and math.floor(hp / maxhp * 100 + 0.5) or 100
    vb.nm:SetTextColor(1, 1, 1)
    vb.pc:SetTextColor(1, 1, 1)
    vb.pc:SetText(pct .. "%")
    vb.hb:SetMinMaxValues(0, maxhp)
    vb.hb:SetValue(hp)
    local c = RAID_CLASS_COLORS and RAID_CLASS_COLORS[cls]
    if c then vb.hb:SetStatusBarColor(c.r, c.g, c.b, 0.7) end
end

-- Set click attributes on a secure button. SetAttribute is allowed from tainted
-- code and does NOT taint the frame. Only safe out of combat for protected
-- attributes, so we (re)bind when out of combat and the unit changed.
local function BindClicks(secureBtn, index)
    local unit = SecureButton_GetUnit(secureBtn)
    if secureBtn.hbsp_bound == unit and rebindCountdown <= 0 then return end
    secureBtn.hbsp_bound = unit
    if not unit then return end

    -- High id base so HealBot's shared attribute-reset cache (keyed by button.id)
    -- never collides with the classic panel's buttons (ids 1..56).
    secureBtn.id = 1000 + index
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

    if HealBot_Config and HealBot_Config.ButtonCastMethod == 1 then
        secureBtn:RegisterForClicks("LeftButtonDown", "RightButtonDown", "MiddleButtonDown",
            "Button4Down", "Button5Down", "Button6Down", "Button7Down", "Button8Down",
            "Button9Down", "Button10Down", "Button11Down", "Button12Down", "Button13Down",
            "Button14Down", "Button15Down")
    else
        secureBtn:RegisterForClicks("LeftButtonUp", "RightButtonUp", "MiddleButtonUp",
            "Button4Up", "Button5Up", "Button6Up", "Button7Up", "Button8Up",
            "Button9Up", "Button10Up", "Button11Up", "Button12Up", "Button13Up",
            "Button14Up", "Button15Up")
    end

    if HealBot_Action_SetAllButtonAttribs then
        HealBot_Action_SetAllButtonAttribs(secureBtn, "Enabled")
    end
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
local function ConfigureHeader(h)
    h:SetAttribute("name", "HealBotSecureBar")
    h:SetAttribute("template", "SecureUnitButtonTemplate")
    h:SetAttribute("templateType", "Button")
    h:SetAttribute("xOffset", 0)
    h:SetAttribute("yOffset", -2)
    h:SetAttribute("point", "TOP")
    h:SetAttribute("sortMethod", "INDEX")
    h:SetAttribute("maxColumns", 2)
    h:SetAttribute("unitsPerColumn", 25)
    h:SetAttribute("columnSpacing", 8)
    h:SetAttribute("columnAnchorPoint", "LEFT")
    h:SetAttribute("showRaid", true)
    h:SetAttribute("showParty", true)
    h:SetAttribute("showPlayer", true)
    h:SetAttribute("showSolo", true)
end

local function CreateFrames()
    if header then return end
    -- Header created by tainted code but with a Blizzard template. Never anchor
    -- a secure frame to a movable frame; anchor to UIParent with an offset.
    header = CreateFrame("Frame", "HealBot_SecurePanelHeader", UIParent, "SecureRaidGroupHeaderTemplate")
    header:SetFrameStrata("TOOLTIP")
    header:SetFrameLevel(20)
    header:SetWidth(320)
    header:SetHeight(440)
    header:ClearAllPoints()
    header:SetPoint("TOPLEFT", UIParent, "CENTER", 200, 100)

    -- Visual layer: a separate tainted frame, higher level so it draws over the
    -- secure buttons. Mouse disabled per-button so clicks pass through.
    visual = CreateFrame("Frame", "HealBot_SecurePanelVisual", UIParent)
    visual:SetFrameStrata("TOOLTIP")
    visual:SetFrameLevel(21)
    visual:SetAllPoints(UIParent)
    visual:SetBackdrop(nil)
    visual.vb = {}
end

-- Tooltip driven by watching the mouse focus (the secure button under the
-- cursor), so we never attach a tainted OnEnter to the secure button itself.
local lastFocusUnit = nil
local function UpdateTooltip()
    local mf = MouseFocus_GetMouseFocus and MouseFocus_GetMouseFocus() or GetMouseFocus()
    local unit = nil
    if mf and header then
        for i = 1, MAX do
            local b = header:GetAttribute("child" .. i)
            if b == mf then unit = SecureButton_GetUnit(b); break end
        end
    end
    if unit ~= lastFocusUnit then
        if lastFocusUnit and HealBot_Action_HealUnit_OnLeave then
            HealBot_Action_HealUnit_OnLeave({ unit = lastFocusUnit })
        end
        if unit and HealBot_Action_HealUnit_OnEnter then
            HealBot_Action_HealUnit_OnEnter({ unit = unit })
        end
        lastFocusUnit = unit
    end
end

local updater = CreateFrame("Frame")
updater.t = 0
updater:SetScript("OnUpdate", function(self, elapsed)
    if not enabled or not header or not header:IsVisible() then return end
    self.t = self.t + elapsed
    if self.t < 0.1 then return end
    self.t = 0
    local safe = (not InCombatLockdown) or (not InCombatLockdown())
    local needRelayout = false
    -- Detect a talent-spec switch: HealBot rebuilds binds from CurrentSpec, so
    -- force our buttons to rebind over the next few ticks (after the classic
    -- updater clears the shared attribute cache).
    local curSpec = HealBot_Config and HealBot_Config.CurrentSpec
    if lastSpec and curSpec and curSpec ~= lastSpec then
        rebindCountdown = 5
    end
    lastSpec = curSpec
    -- Self-heal: if the header lost its position (GetCenter nil), re-anchor it.
    -- SecureGroupHeader's layout can collapse the header; without a resolved
    -- position its children never get placed (their center stays nil).
    if safe and not header:GetCenter() then
        header:ClearAllPoints()
        header:SetPoint("TOPLEFT", UIParent, "CENTER", 200, 100)
    end
    for i = 1, MAX do
        local b = header:GetAttribute("child" .. i)
        if b and b:IsShown() then
            -- SecureUnitButtonTemplate has no intrinsic size; size it once from
            -- the tainted side (SetWidth/SetHeight are not protected calls).
            if b:GetWidth() == 0 then
                b:SetWidth(150)
                b:SetHeight(22)
                needRelayout = true
            end
            if safe then BindClicks(b, i) end
            SyncVisual(GetVisualButton(i), b)
        elseif visual.vb[i] then
            visual.vb[i]:Hide()
        end
    end
    -- The header computed its own height from child1 BEFORE we sized the
    -- children, so on the very first enable it collapsed to height 0 and the
    -- bars were invisible. Once the children have a real size, nudge the header
    -- to recompute its layout (Show on an already-shown frame re-runs the
    -- SecureGroupHeader update). One-shot: only right after first sizing.
    if needRelayout then
        header:SetAttribute("hbspRelayout", GetTime())
    end
    if rebindCountdown > 0 then rebindCountdown = rebindCountdown - 1 end
    UpdateTooltip()
end)

function HealBot_SecurePanel_Toggle()
    if not enabled then
        CreateFrames()
        if not header then
            DEFAULT_CHAT_FRAME:AddMessage("|cffff4444[HBSP] header creation failed|r")
            return
        end
        -- Set attributes BEFORE Show. Show() triggers the layout, which creates
        -- the children using the template already set here.
        ConfigureHeader(header)
        header:Show()
        visual:Show()
        enabled = true
        DEFAULT_CHAT_FRAME:AddMessage("|cff66bbffHealBot SecurePanel: ON|r (combat-safe; group sort)")
    else
        header:Hide()
        visual:Hide()
        enabled = false
        DEFAULT_CHAT_FRAME:AddMessage("|cff66bbffHealBot SecurePanel: OFF|r")
    end
end

function HealBot_SecurePanel_Diag()
    if not header then DEFAULT_CHAT_FRAME:AddMessage("[HBSP] no header (turn on with /hbsec)") return end
    local hx, hy = header:GetCenter()
    local p1 = header:GetPoint()
    DEFAULT_CHAT_FRAME:AddMessage(string.format(
        "|cffff8800[HBSP diag]|r hdr vis=%s lvl=%s center=(%s,%s) size=(%sx%s) point=%s",
        tostring(header:IsVisible()), tostring(header:GetFrameLevel()),
        tostring(hx and math.floor(hx)), tostring(hy and math.floor(hy)),
        tostring(math.floor(header:GetWidth())), tostring(math.floor(header:GetHeight())),
        tostring(p1)))
    local found = 0
    for i = 1, MAX do
        local b = header:GetAttribute("child" .. i)
        if b then
            found = found + 1
            if i <= 3 then
                local cx, cy = b:GetCenter()
                DEFAULT_CHAT_FRAME:AddMessage(string.format(
                    "  child%d shown=%s unit=%s center=(%s,%s) size=(%sx%s)",
                    i, tostring(b:IsShown()), tostring(SecureButton_GetUnit(b)),
                    tostring(cx and math.floor(cx)), tostring(cy and math.floor(cy)),
                    tostring(math.floor(b:GetWidth())), tostring(math.floor(b:GetHeight()))))
            end
        end
    end
    DEFAULT_CHAT_FRAME:AddMessage("  children found = " .. found)
    if visual and visual.vb then
        local v = visual.vb[1]
        DEFAULT_CHAT_FRAME:AddMessage(string.format(
            "  vb1 exists=%s shown=%s strata=%s lvl=%s",
            tostring(v ~= nil), tostring(v and v:IsShown()),
            tostring(visual:GetFrameStrata()), tostring(visual:GetFrameLevel())))
    end
    local mf = MouseFocus_GetMouseFocus and MouseFocus_GetMouseFocus() or GetMouseFocus()
    local mfName = mf and (mf:GetName() ~= "" and mf:GetName() or (mf:GetParent() and mf:GetParent():GetName())) or "nil"
    DEFAULT_CHAT_FRAME:AddMessage("  focus=" .. tostring(mfName))
end

SLASH_HEALBOTSECPANEL1 = "/hbsec"
SlashCmdList["HEALBOTSECPANEL"] = HealBot_SecurePanel_Toggle
SLASH_HEALBOTSECPANELDBG1 = "/hbsecdbg"
SlashCmdList["HEALBOTSECPANELDBG"] = HealBot_SecurePanel_Diag
