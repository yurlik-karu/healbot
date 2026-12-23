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
HealBot_SecurePanel.VERSION = "v59-labelslayer"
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
local lastPosKey = nil
local lastSkin = nil
local lastUpc = nil
local lastLayoutKey = nil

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
    -- StatusBar is mouse-enabled by default; disable it so clicks/hover pass
    -- through to the secure button underneath (otherwise it steals focus).
    hb:EnableMouse(false)
    f.hb = hb

    -- Mana/power bar: hangs just below the HP bar (like HealBot's bar3), full
    -- width, height = bar2size. Hidden when bar2size is 0.
    local mb = CreateFrame("StatusBar", nil, f)
    mb:SetStatusBarTexture("Interface\\TargetingFrame\\UI-StatusBar")
    mb:SetMinMaxValues(0, 100)
    mb:SetValue(100)
    mb:SetHeight(0)
    mb:SetPoint("TOPLEFT", f, "BOTTOMLEFT", 0, 0)
    mb:SetPoint("TOPRIGHT", f, "BOTTOMRIGHT", 0, 0)
    mb:EnableMouse(false)
    mb:Hide()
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
    ic = { tex = tex, cnt = cnt }
    vb.icons[idx] = ic
    return ic
end

local function GetVisualButton(i)
    if not visual.vb[i] then visual.vb[i] = MakeVisualButton(visual) end
    return visual.vb[i]
end

-- Forward declaration: defined after SyncVisual, called from within it.
local SyncIcons
local lastIconDbg = "never"

-- Power-bar color by power type (mirrors HealBot_Action_GetManaBarCol).
-- Declared BEFORE SyncVisual (its only caller) so the local resolves.
local function PowerColor(unit)
    local z = UnitPowerType and UnitPowerType(unit) or 0
    if z == 0 then return 0.1, 0.1, 1 end       -- Mana
    if z == 1 then return 1, 0.1, 0.1 end        -- Rage
    if z == 3 then return 1, 0.9, 0.4 end        -- Focus
    if z == 4 then return 0, 1, 1 end            -- Happiness
    if z == 6 then return 0.1, 0.8, 1 end        -- Rune
    return 1, 1, 0                                -- Energy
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

    -- Text sits at the TOP of the bar; HoT/debuff icons occupy the bottom row,
    -- so keeping the labels up top prevents the icons from covering them.
    vb.nm:SetPoint("TOPLEFT", vb, "TOPLEFT", 4, -2)
    vb.pc:SetPoint("TOPRIGHT", vb, "TOPRIGHT", -4, -2)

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
        vb.ci:ClearAllPoints()
        vb.ci:SetPoint("TOPLEFT", vb, "TOPLEFT", 2, -2)
        vb.nm:ClearAllPoints()
        vb.nm:SetPoint("TOPLEFT", vb, "TOPLEFT", 22, -2)
    else
        vb.ci:Hide()
        vb.nm:ClearAllPoints()
        vb.nm:SetPoint("TOPLEFT", vb, "TOPLEFT", 4, -2)
    end

    -- Offline: greyed, no health.
    if UnitIsConnected and not UnitIsConnected(unit) then
        vb.nm:SetTextColor(0.5, 0.5, 0.5)
        vb.pc:SetTextColor(0.5, 0.5, 0.5)
        vb.pc:SetText("")
        vb.hb:SetMinMaxValues(0, 1)
        vb.hb:SetValue(1)
        vb.hb:SetStatusBarColor(0.3, 0.3, 0.3, 0.6)
        vb.mb:Hide()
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

    -- Mana/power bar (bar3): height from bar2size, value = power %, color by
    -- power type. Hidden when bar2size is 0 or the unit has no power.
    local cfg = Healbot_Config_Skins
    local manaH = (cfg and cfg.bar2size and cfg.bar2size[cfg.Current_Skin]) or 0
    local maxmp = UnitManaMax(unit)
    if manaH > 0 and maxmp > 0 then
        vb.mb:SetHeight(manaH)
        vb.mb:SetMinMaxValues(0, maxmp)
        vb.mb:SetValue(UnitMana(unit))
        local mr, mg, mb = PowerColor(unit)
        vb.mb:SetStatusBarColor(mr, mg, mb, 0.9)
        vb.mb:Show()
    else
        vb.mb:Hide()
    end

    SyncIcons(vb, unit)
end

-- Render HoT/debuff icons onto a visual button by REUSING HealBot's aura scan
-- engine. HealBot already populates GUID-keyed tables (icons slot map + expiry
-- times) regardless of which panel is visible, and exposes them via the global
-- accessors HealBot_retHoTdetails / HealBot_Icon_Texture / HealBot_HoT_AlphaValue.
-- We never touch the secure buttons here; this is pure display on the tainted
-- visual layer.
local MAX_ICONS = 15
SyncIcons = function(vb, unit)
    local cfg = Healbot_Config_Skins
    local sk = cfg and cfg.Current_Skin
    local show = cfg and cfg.ShowHoTicons and cfg.ShowHoTicons[sk] == 1
        and cfg.HoTonBar and cfg.HoTonBar[sk] ~= 0
    if not (show and HealBot_UnitGUID and HealBot_retHoTdetails) then
        lastIconDbg = string.format("gate: show=%s GUID=%s ret=%s",
            tostring(show), tostring(HealBot_UnitGUID ~= nil), tostring(HealBot_retHoTdetails ~= nil))
        for i = 1, MAX_ICONS do
            if vb.icons[i] then vb.icons[i].tex:Hide(); vb.icons[i].cnt:Hide() end
        end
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
            if vb.icons[i] then vb.icons[i].tex:Hide(); vb.icons[i].cnt:Hide() end
        end
        return
    end
    lastIconDbg = "icons ok"

    -- Icon size from the skin (same formula the classic panel uses).
    local bheight = (cfg.bheight and cfg.bheight[sk]) or 22
    local scale = (cfg.IconScale and cfg.IconScale[sk]) or 0.7
    local iScale = (bheight * scale) - 2
    if iScale < 6 then iScale = 6 end
    local x2 = cfg.HoTx2Bar and cfg.HoTx2Bar[sk] == 1

    -- Collect active icons into an ordered list. We do NOT reuse HealBot's
    -- internal slot numbers (15/16 are reserved for the debuff/raid-target icon
    -- and vary), we just take every active aura with a resolvable texture and
    -- lay them out sequentially ourselves.
    local now = GetTime()
    local list = {}
    local dbgNoTime, dbgNoTex = 0, 0
    for hotID, slot in pairs(icons) do
        if slot and slot > 0 then
            local t = times and times[hotID]
            if not t then
                dbgNoTime = dbgNoTime + 1
            else
                local secLeft = math.floor(t - now)
                local _, sName = strsplit("!", hotID)
                local tex = HealBot_Icon_Texture and HealBot_Icon_Texture(sName)
                if secLeft < 0 then
                    -- expired
                elseif not tex then
                    dbgNoTex = dbgNoTex + 1
                else
                    list[#list + 1] = { tex = tex, sec = secLeft }
                end
            end
        end
    end
    lastIconDbg = string.format("noTime=%d noTex=%d got=%d", dbgNoTime, dbgNoTex, #list)
    local dbgBase = lastIconDbg

    -- Lay out the icons along the bottom edge, honoring the skin's HoTposBar
    -- direction (==1 grows left-to-right, otherwise right-to-left like HealBot's
    -- default), wrapping to a 2nd row in double-row (x2) mode.
    local rtl = not (cfg.HoTposBar and cfg.HoTposBar[sk] == 1)
    local perRow = x2 and 7 or 14
    local durShow = (cfg.IconTextDurationShow and cfg.IconTextDurationShow[sk]) or 9
    local durWarn = (cfg.IconTextDurationWarn and cfg.IconTextDurationWarn[sk]) or 3
    local textScale = (cfg.IconTextScale and cfg.IconTextScale[sk]) or 0.75
    local placed = 0
    for i = 1, MAX_ICONS do
        local ic = GetVisualIcon(vb, i)
        local item = list[i]
        if item then
            ic.tex:SetTexture(item.tex)
            ic.tex:SetTexCoord(0, 1, 0, 1)
            ic.tex:SetWidth(iScale); ic.tex:SetHeight(iScale)
            ic.tex:SetAlpha((HealBot_HoT_AlphaValue and HealBot_HoT_AlphaValue(item.sec)) or 1)
            local col = ((i - 1) % perRow)          -- 0-based column
            local row = math.floor((i - 1) / perRow) -- 0-based row index
            ic.tex:ClearAllPoints()
            if rtl then
                ic.tex:SetPoint("BOTTOMRIGHT", vb, "BOTTOMRIGHT",
                    -1 - col * (iScale + 1), 1 + row * (iScale + 1))
            else
                ic.tex:SetPoint("BOTTOMLEFT", vb, "BOTTOMLEFT",
                    1 + col * (iScale + 1), 1 + row * (iScale + 1))
            end
            ic.tex:Show()
            -- Duration text below the icon, shown only within the configured
            -- window; red inside the warn window (mirrors HealBot).
            if item.sec >= 0 and item.sec <= durShow then
                ic.cnt:SetFont(ic.cnt:GetFont(), math.max(8, iScale * textScale))
                ic.cnt:SetText(item.sec)
                if item.sec <= durWarn then
                    ic.cnt:SetTextColor(1, 0, 0, 1)
                else
                    ic.cnt:SetTextColor(1, 1, 1, 1)
                end
                ic.cnt:ClearAllPoints()
                ic.cnt:SetPoint("BOTTOMRIGHT", ic.tex, "BOTTOMRIGHT", 1, 0)
                ic.cnt:Show()
            else
                ic.cnt:Hide()
            end
            placed = placed + 1
        else
            ic.tex:Hide(); ic.cnt:Hide()
        end
    end
    lastIconDbg = string.format("%s | placed=%d iScale=%s x2=%s", dbgBase, placed, tostring(iScale), tostring(x2))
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
local function SkinDims()
    local cfg = Healbot_Config_Skins
    local sk = cfg and cfg.Current_Skin
    local function get(k, dflt)
        if cfg and cfg[k] and cfg[k][sk] ~= nil then return cfg[k][sk] end
        return dflt
    end
    -- HealBot's row pitch is bheight + brspace + HealBot_AddHeight, where
    -- HealBot_AddHeight is the extra height of the secondary bar / aggro bar /
    -- HoT row (computed by HealBot_Action_SetAddHeight). Reading the global
    -- keeps our vertical spacing identical to the classic panel.
    local add = rawget(_G, "HealBot_AddHeight") or 0
    return {
        w = get("bwidth", 122),
        h = get("bheight", 22),
        cols = get("numcols", 2),
        cspace = get("bcspace", 3),
        rspace = get("brspace", 0),
        add = add,
        showHeader = get("ShowHeader", 0),
        manaH = get("bar2size", 0),
    }
end

local function ConfigureHeader(h)
    local d = SkinDims()
    h:SetAttribute("name", "HealBotSecureBar")
    h:SetAttribute("template", "SecureUnitButtonTemplate")
    h:SetAttribute("templateType", "Button")
    h:SetAttribute("xOffset", 0)
    -- For point TOP, configureChildren places the next bar at -yOffset below the
    -- previous, so yOffset is the positive row gap (brspace + extra bar height).
    h:SetAttribute("yOffset", d.rspace + d.add)
    h:SetAttribute("point", "TOP")
    h:SetAttribute("sortMethod", "INDEX")
    h:SetAttribute("maxColumns", d.cols)
    -- unitsPerColumn is set dynamically in the updater so columns stay balanced
    -- (HealBot fills ceil(count/cols) per column). This is a safe default.
    h:SetAttribute("unitsPerColumn", math.ceil(MAX / math.max(1, d.cols)))
    h:SetAttribute("columnSpacing", d.cspace)
    h:SetAttribute("columnAnchorPoint", "LEFT")
    h:SetAttribute("showRaid", true)
    h:SetAttribute("showParty", true)
    h:SetAttribute("showPlayer", true)
    h:SetAttribute("showSolo", true)
end

-- Mirror the classic panel's anchor exactly (see HealBot_Action_setPoint), so
-- the SecurePanel sits on top of the classic HealBot bars and follows the same
-- saved position. We must never anchor a secure frame to the movable
-- HealBot_Action frame (that silently fails), so we re-derive the same UIParent
-- anchor from the same config values instead.
local function ApplyPosition(h)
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
    h:ClearAllPoints()
    h:SetPoint(anchors[pt] or "TOPLEFT", "UIParent", "BOTTOMLEFT", x, y)
end

local function CreateFrames()
    if header then return end
    -- Header created by tainted code but with a Blizzard template. Never anchor
    -- a secure frame to a movable frame; anchor to UIParent (same as classic).
    header = CreateFrame("Frame", "HealBot_SecurePanelHeader", UIParent, "SecureRaidGroupHeaderTemplate")
    header:SetFrameStrata("TOOLTIP")
    -- The secure buttons must be ABOVE the visual layer so they reliably become
    -- the mouse focus (single-click cast + tooltip). They are transparent, so
    -- the visuals drawn below still show through.
    header:SetFrameLevel(25)
    header:SetWidth(320)
    header:SetHeight(440)
    ApplyPosition(header)

    -- Visual layer: a separate tainted frame, higher level so it draws over the
    -- secure buttons. Mouse disabled per-button so clicks pass through.
    -- Visual layer: same TOOLTIP strata as the header (worked in v17).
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
-- SecureGroupHeader names its children "HealBot_SecurePanelHeaderUnitButton<N>",
-- so a frame whose name starts with that prefix is one of ours. This is the
-- most reliable check: the mouse focus is the named button itself (confirmed by
-- diag), and it avoids false positives from Blizzard's CompactRaidFrame.
local OUR_BTN_PREFIX = "HealBot_SecurePanelHeaderUnitButton"
local function IsOurButton(f)
    if not (f and f.GetName) then return false end
    local n = f:GetName()
    return n ~= nil and strsub(n, 1, #OUR_BTN_PREFIX) == OUR_BTN_PREFIX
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
    HealBot_Tooltip:ClearAllPoints()
    HealBot_Tooltip:SetPoint("BOTTOMLEFT", btn, "TOPRIGHT", 4, 0)
    HealBot_Tooltip:SetFrameLevel(30)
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
local function UpdaterTick(self, elapsed)
    if not enabled or not header or not header:IsVisible() then return end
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
    local needRelayout = false
    -- Detect a talent-spec switch: HealBot rebuilds binds from CurrentSpec, so
    -- force our buttons to rebind over the next few ticks (after the classic
    -- updater clears the shared attribute cache).
    local curSpec = HealBot_Config and HealBot_Config.CurrentSpec
    if lastSpec and curSpec and curSpec ~= lastSpec then
        rebindCountdown = 5
    end
    lastSpec = curSpec
    -- Detect a skin change: bar size / columns / spacing differ, so re-apply the
    -- header layout attributes (this also re-triggers the layout).
    local curSkin = Healbot_Config_Skins and Healbot_Config_Skins.Current_Skin
    if safe and lastSkin and curSkin and curSkin ~= lastSkin then
        ConfigureHeader(header)
        lastUpc = nil
    end
    lastSkin = curSkin
    local dims = SkinDims()
    -- Self-heal: if the header lost its position (GetCenter nil), re-anchor it
    -- using the same config-derived anchor as the classic panel.
    if safe and not header:GetCenter() then
        ApplyPosition(header)
    end
    -- Re-apply position when the user changes skin or moves the classic panel
    -- (PanelAnchorX/Y/Panel_Anchor change).
    local posKey = table.concat({ Healbot_Config_Skins and Healbot_Config_Skins.Current_Skin or 0,
        Healbot_Config_Skins and Healbot_Config_Skins.Panel_Anchor and Healbot_Config_Skins.Panel_Anchor[Healbot_Config_Skins.Current_Skin] or 0,
        Healbot_Config_Skins and Healbot_Config_Skins.PanelAnchorX and Healbot_Config_Skins.PanelAnchorX[Healbot_Config_Skins.Current_Skin] or 0,
        Healbot_Config_Skins and Healbot_Config_Skins.PanelAnchorY and Healbot_Config_Skins.PanelAnchorY[Healbot_Config_Skins.Current_Skin] or 0 }, ",")
    if safe and posKey ~= lastPosKey then
        lastPosKey = posKey
        ApplyPosition(header)
    end
    local shownCount = 0
    for i = 1, MAX do
        local b = header:GetAttribute("child" .. i)
        if b and b:IsShown() then
            shownCount = shownCount + 1
            -- SecureUnitButtonTemplate has no intrinsic size; size it from the
            -- skin (SetWidth/SetHeight are not protected calls).
            if b:GetWidth() ~= dims.w or b:GetHeight() ~= dims.h then
                b:SetWidth(dims.w)
                b:SetHeight(dims.h)
                needRelayout = true
            end
            if safe then BindClicks(b, i) end
            SyncVisual(GetVisualButton(i), b)
        elseif visual.vb[i] then
            visual.vb[i]:Hide()
        end
    end
    -- Keep columns balanced like HealBot (ceil(count/cols) bars per column).
    -- maxColumns must follow the slider too: the "Колонок" slider changes
    -- numcols[skin] WITHOUT changing Current_Skin, so ConfigureHeader (which
    -- sets maxColumns once) does not re-run. Update both attributes here, each
    -- only when its value actually changes, to avoid re-triggering the layout
    -- every tick.
    local desiredUpc = math.max(1, math.ceil(shownCount / math.max(1, dims.cols)))
    if safe and desiredUpc ~= lastUpc then
        lastUpc = desiredUpc
        header:SetAttribute("unitsPerColumn", desiredUpc)
    end
    -- The layout sliders (columns, row gap, column gap) change numcols/brspace/
    -- bcspace WITHOUT changing Current_Skin, so ConfigureHeader does not re-run.
    -- Watch a combined key and refresh the layout attributes when any changes.
    local layoutKey = table.concat({ dims.cols, dims.rspace + dims.add, dims.cspace }, ",")
    if safe and layoutKey ~= lastLayoutKey then
        lastLayoutKey = layoutKey
        header:SetAttribute("maxColumns", dims.cols)
        header:SetAttribute("yOffset", dims.rspace + dims.add)
        header:SetAttribute("columnSpacing", dims.cspace)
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
end
local guard = CreateFrame("Frame")
local classicHideCount = 0
guard:SetScript("OnUpdate", function()
    if enabled and HealBot_Action and HealBot_Action:IsShown() then
        HealBot_Action:Hide()
        classicHideCount = classicHideCount + 1
    end
    if enabled and header and header:IsVisible() then
        UpdateTooltip()
    end
end)

function HealBot_SecurePanel_Toggle()
    if not enabled then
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
        ConfigureHeader(header)
        -- Force the updater to recompute the dynamic layout attrs (maxColumns /
        -- unitsPerColumn / spacing) on the next tick; otherwise the cached
        -- lastUpc/lastLayoutKey from a previous session can leave everything in
        -- a single column after a re-enable.
        lastUpc = nil
        lastLayoutKey = nil
        header:Show()
        visual:Show()
        enabled = true
        DEFAULT_CHAT_FRAME:AddMessage("|cff66bbffHealBot SecurePanel: ON|r (classic panel hidden)")
    else
        header:Hide()
        visual:Hide()
        enabled = false   -- clear BEFORE Show so the Show hook allows it
        if HealBot_Action then HealBot_Action:Show() end
        DEFAULT_CHAT_FRAME:AddMessage("|cff66bbffHealBot SecurePanel: OFF|r (classic panel restored)")
    end
end

function HealBot_SecurePanel_Diag()
    if not header then DEFAULT_CHAT_FRAME:AddMessage("[HBSP] no header (turn on with /hbsec)") return end
    -- Resolve the live focus NOW so lastFocusUnit/enterCount below reflect the
    -- exact frame under the cursor at diag time (not the last OnUpdate tick).
    UpdateTooltip()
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
    -- Exact computed layout + actual header attributes + measured pitch, so the
    -- spacing can be compared against HealBot's own values numerically.
    local d = SkinDims()
    DEFAULT_CHAT_FRAME:AddMessage(string.format(
        "  dims w=%s h=%s cols=%s cspace=%s rspace=%s add=%s (pitch=%s)",
        tostring(d.w), tostring(d.h), tostring(d.cols), tostring(d.cspace),
        tostring(d.rspace), tostring(d.add), tostring(d.h + d.rspace + d.add)))
    DEFAULT_CHAT_FRAME:AddMessage(string.format(
        "  attrs maxCols=%s upc=%s yOffset=%s colSpacing=%s",
        tostring(header:GetAttribute("maxColumns")),
        tostring(header:GetAttribute("unitsPerColumn")),
        tostring(header:GetAttribute("yOffset")),
        tostring(header:GetAttribute("columnSpacing"))))
    local c1 = header:GetAttribute("child1")
    local c2 = header:GetAttribute("child2")
    if c1 and c2 and c1:GetCenter() and c2:GetCenter() then
        local _, y1 = c1:GetCenter()
        local _, y2 = c2:GetCenter()
        DEFAULT_CHAT_FRAME:AddMessage("  measured row pitch (c1->c2) = " .. tostring(math.floor(math.abs(y1 - y2))))
    end
    if visual and visual.vb then
        local v = visual.vb[1]
        DEFAULT_CHAT_FRAME:AddMessage(string.format(
            "  vb1 exists=%s shown=%s strata=%s lvl=%s",
            tostring(v ~= nil), tostring(v and v:IsShown()),
            tostring(visual:GetFrameStrata()), tostring(visual:GetFrameLevel())))
    end
    local mf = MouseFocus_GetMouseFocus and MouseFocus_GetMouseFocus() or GetMouseFocus()
    local mfName = "nil"
    if mf then
        local n = mf.GetName and mf:GetName()
        mfName = (n and n ~= "" and n) or (mf:GetParent() and mf:GetParent():GetName()) or "?"
    end
    DEFAULT_CHAT_FRAME:AddMessage("  focus(now)=" .. tostring(mfName))
    DEFAULT_CHAT_FRAME:AddMessage("  lastFocus=" .. tostring(lastFocusName) .. "  lastFocusUnit=" .. tostring(lastFocusUnit) .. "  enterCount=" .. tostring(tooltipEnterCount))
    DEFAULT_CHAT_FRAME:AddMessage("  tickCount=" .. tostring(tickCount) .. "  lastUpdErr=" .. tostring(lastUpdErr) .. "  classicHideCount=" .. tostring(classicHideCount))
    DEFAULT_CHAT_FRAME:AddMessage("  tooltip: " .. tostring(lastTipInfo))
    -- HoT icon diagnostic: last SyncIcons state + a direct probe of the scan
    -- tables for the currently-focused unit.
    local dbgUnit = lastFocusUnit
    if not dbgUnit then
        local mfdiag = MouseFocus_GetMouseFocus and MouseFocus_GetMouseFocus() or GetMouseFocus()
        if mfdiag then dbgUnit = SecureButton_GetUnit and SecureButton_GetUnit(mfdiag) end
    end
    local probeIcons = "n/a"
    if dbgUnit and HealBot_UnitGUID and HealBot_retHoTdetails then
        local g = HealBot_UnitGUID(dbgUnit)
        local ic = g and HealBot_retHoTdetails(g)
        if ic then
            local n = 0
            for _, s in pairs(ic) do if s and s > 0 then n = n + 1 end end
            probeIcons = "unit=" .. tostring(dbgUnit) .. " guid=" .. tostring(g) .. " activeSlots=" .. n
        else
            probeIcons = "unit=" .. tostring(dbgUnit) .. " guid=" .. tostring(g) .. " icons=nil"
        end
    end
    DEFAULT_CHAT_FRAME:AddMessage("  icons: " .. tostring(lastIconDbg) .. " | " .. probeIcons)
    -- Live probe: does SecureButton_GetUnit resolve the current focus?
    if mf then
        local probe = "no-SBGU"
        if SecureButton_GetUnit then
            local ok, u = pcall(SecureButton_GetUnit, mf)
            probe = "ok=" .. tostring(ok) .. " u=" .. tostring(u)
            local p = mf:GetParent()
            if (not ok or not u) and p then
                local ok2, u2 = pcall(SecureButton_GetUnit, p)
                probe = probe .. " | parent ok=" .. tostring(ok2) .. " u=" .. tostring(u2)
            end
        end
        DEFAULT_CHAT_FRAME:AddMessage("  resolveProbe: " .. probe)
    end
end

SLASH_HEALBOTSECPANEL1 = "/hbsec"
SlashCmdList["HEALBOTSECPANEL"] = HealBot_SecurePanel_Toggle
SLASH_HEALBOTSECPANELDBG1 = "/hbsecdbg"
SlashCmdList["HEALBOTSECPANELDBG"] = HealBot_SecurePanel_Diag
