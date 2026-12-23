-- HealBot Spike: proves that SecureGroupHeader binds units and re-groups
-- them even during combat, because the SetAttribute("unit", ...) is performed
-- by Blizzard's trusted SecureGroupHeader code, not by our (tainted) addon Lua.
--
-- This is a standalone proof-of-concept. It does NOT touch HealBot.
-- Toggle with /hbsp

HBSPike = {}

local headerCreated = false

-- Called by the bar template. Purely visual updates (health/name text) are NOT
-- protected, so they run fine from tainted code even in combat.
function HBSPike_Bar_OnLoad(self)
    self:RegisterEvent("UNIT_HEALTH")
    self:RegisterEvent("UNIT_NAME_UPDATE")
    self:RegisterEvent("UNIT_MAXHEALTH")
    HBSPike_BuildVisual(self)
end

-- Build the bar's visuals programmatically. SecureGroupHeader clones the
-- template's <Frames> unreliably, so we create the StatusBar/FontStrings here.
function HBSPike_BuildVisual(self)
    if self.healthBar then return end
    self:SetBackdrop({bgFile = "Interface\\Buttons\\WHITE8X8",
                      edgeFile = "Interface\\Buttons\\WHITE8X8", edgeSize = 1,
                      insets = {left = 0, right = 0, top = 0, bottom = 0}})
    self:SetBackdropColor(0.1, 0.1, 0.1, 1)
    self:SetBackdropBorderColor(0, 0, 0, 1)

    local hb = CreateFrame("StatusBar", nil, self)
    hb:SetAllPoints(self)
    hb:SetStatusBarTexture("Interface\\TargetingFrame\\UI-StatusBar")
    hb:SetMinMaxValues(0, 1)
    hb:SetValue(1)
    hb:SetStatusBarColor(0, 1, 0, 0.7)
    self.healthBar = hb

    -- FontStrings are parented to the StatusBar so they always draw ON TOP of
    -- the (opaque) health fill.
    local nm = hb:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    nm:SetJustifyH("LEFT")
    nm:SetPoint("LEFT", hb, "LEFT", 4, 0)
    nm:SetTextColor(1, 1, 1)
    self.nameStr = nm

    local pc = hb:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    pc:SetJustifyH("RIGHT")
    pc:SetPoint("RIGHT", hb, "RIGHT", -4, 0)
    pc:SetTextColor(1, 1, 1)
    self.pctStr = pc
end

function HBSPike_Bar_OnEvent(self, event)
    HBSPike_UpdateBar(self)
end

function HBSPike_Bar_OnAttributeChanged(self, name, value)
    if name == "unit" then
        HBSPike_UpdateBar(self)
    end
end

function HBSPike_UpdateBar(self)
    local unit = SecureButton_GetUnit(self)
    if not unit or not UnitExists(unit) then
        self:Hide()
        return
    end
    local name = UnitName(unit) or "???"
    local hp, maxhp = UnitHealth(unit), UnitHealthMax(unit)
    local pct = (maxhp > 0) and math.floor(hp / maxhp * 100 + 0.5) or 100
    self.nameStr:SetText(name)
    self.pctStr:SetText(pct.."%")
    self.healthBar:SetMinMaxValues(0, maxhp)
    self.healthBar:SetValue(hp)
    -- class color
    local _, cls = UnitClass(unit)
    local c = HBSPike_ClassColors and HBSPike_ClassColors[cls]
    if c then
        self.healthBar:SetStatusBarColor(c.r, c.g, c.b, 0.8)
    end
end

-- A plain (non-secure) driver frame refreshes all visible bars 5x/sec.
-- Visual-only updates are never blocked, even in combat.
local updater = CreateFrame("Frame")
updater.t = 0
updater:SetScript("OnUpdate", function(self, elapsed)
    self.t = self.t + elapsed
    if self.t < 0.2 then return end
    self.t = 0
    local h = HBSPike.header
    if not h or not h:IsVisible() then return end
    for i = 1, 40 do
        local b = h:GetAttribute("child"..i)
        if b then HBSPike_UpdateBar(b) else break end
    end
end)

HBSPike_ClassColors = {
    WARRIOR   = {r=0.78,g=0.61,b=0.43},
    MAGE      = {r=0.41,g=0.64,b=0.94},
    ROGUE     = {r=1.00,g=0.96,b=0.41},
    DRUID     = {r=0.40,g=0.78,b=0.51},
    HUNTER    = {r=0.67,g=0.83,b=0.45},
    SHAMAN    = {r=0.00,g=0.44,b=0.87},
    PRIEST    = {r=1.00,g=1.00,b=1.00},
    DEATHKNIGHT={r=0.77,g=0.12,b=0.23},
    PALADIN   = {r=0.90,g=0.83,b=0.71},
    WARLOCK   = {r=0.53,g=0.53,b=0.93},
}

function HBSPike_ConfigureHeader(header)
    -- template must be set before any attribute that triggers an update,
    -- otherwise child buttons get created without our bar template.
    header:SetAttribute("template", "HBSPikeBarTemplate")
    header:SetAttribute("templateType", "Button")
    header:SetAttribute("xOffset", 0)
    header:SetAttribute("yOffset", -2)
    header:SetAttribute("point", "TOP")
    header:SetAttribute("sortMethod", "INDEX")
    header:SetAttribute("maxColumns", 2)
    header:SetAttribute("unitsPerColumn", 25)
    header:SetAttribute("columnSpacing", 8)
    header:SetAttribute("columnAnchorPoint", "LEFT")
    header:SetAttribute("showRaid", true)
    header:SetAttribute("showParty", true)
    header:SetAttribute("showPlayer", true)
    header:SetAttribute("showSolo", true)
    -- Each SetAttribute triggers a synchronous header update, so attributes
    -- the updater reads must be set BEFORE the attribute that triggers it.
    if HBSPike.groupByGroup then
        header:SetAttribute("groupingOrder", "1,2,3,4,5,6,7,8")
        header:SetAttribute("groupBy", "GROUP")
    else
        header:SetAttribute("groupBy", nil)
    end
end

function HBSPike_CreateHeader()
    if headerCreated then return end
    -- IMPORTANT: a SecureGroupHeader must NOT be parented to an insecure
    -- (toplevel/movable) frame, or it becomes tainted and every SetAttribute
    -- is blocked by the security interface. Parent it to UIParent (secure)
    -- and anchor it visually to the panel.
    local header = CreateFrame("Frame", "HBSPikeHeader", UIParent, "SecureRaidGroupHeaderTemplate")
    header:SetWidth(320)
    header:SetHeight(440)
    header:ClearAllPoints()
    header:SetPoint("TOP", HBSPikeMain, "TOP", 0, -64)
    -- Header is on UIParent (secure), panel is toplevel (DIALOG strata with a
    -- high auto-assigned frame level). Put the header ABOVE that so its child
    -- bars aren't hidden behind the panel backdrop.
    header:SetFrameStrata("TOOLTIP")

    -- initialConfigFunction runs for each child button when it is created.
    -- SecureGroupHeader sizes children from initial-width/initial-height, so
    -- set the size here (the XML <Size> is not applied on the dynamic path).
    header.initialConfigFunction = function(child)
        child:SetWidth(150)
        child:SetHeight(22)
        HBSPike_BuildVisual(child)
        HBSPike_UpdateBar(child)
    end

    HBSPike.header = header
    headerCreated = true
end

function HBSPike_Main_OnLoad(self)
    self:RegisterForDrag("LeftButton")
    HBSPike.groupByGroup = false
    HBSPike.pets = false
    HBSPike_CreateHeader()
end

function HBSPike_Main_OnMouseDown(self, button)
    if button == "LeftButton" and not self.isMoving then
        self:StartMoving()
        self.isMoving = true
    end
end

function HBSPike_Main_OnMouseUp(self)
    if self.isMoving then
        self:StopMovingOrSizing()
        self.isMoving = nil
    end
end

-- Re-applying header attributes can be blocked during combat, so re-apply
-- whenever we leave combat to be safe.
local function HBSPike_Refresh()
    if HBSPike.header then
        HBSPike_ConfigureHeader(HBSPike.header)
    end
end

function HBSPike_ToggleGrouping(self)
    HBSPike.groupByGroup = self:GetChecked() and true or false
    HBSPike_Refresh()
end

function HBSPike_Toggle()
    local main = HBSPikeMain
    if main:IsShown() then
        main:Hide()
        if HBSPike.header then HBSPike.header:Hide() end
    else
        HBSPike_CreateHeader()
        main:Show()
        HBSPike.header:Show()
        -- Configure AFTER showing: SecureGroupHeader only updates while visible.
        HBSPike_Refresh()
    end
end

SLASH_HBPIKE1 = "/hbsp"
SlashCmdList["HBPIKE"] = HBSPike_Toggle

SLASH_HBPIKEDIAG1 = "/hbspdiag"
SlashCmdList["HBPIKEDIAG"] = function()
    local h = HBSPike.header
    if not h then print("HBSPike: header not created") return end
    local c = 0
    for i = 1, 40 do if h:GetAttribute("child"..i) then c = c + 1 end end
    local b = h:GetAttribute("child1")
    print("headerShown="..tostring(h:IsShown()).." children="..c)
    if b then
        print("unit1="..tostring(b:GetAttribute("unit"))
            .." shown="..tostring(b:IsShown())
            .." w="..tostring(b:GetWidth())
            .." h="..tostring(b:GetHeight())
            .." visible="..tostring(b:IsVisible())
            .." alpha="..tostring(b:GetAlpha())
            .." strata="..tostring(b:GetFrameStrata())
            .." level="..tostring(b:GetFrameLevel()))
        local n = 0
        for _ in pairs({b:GetChildren()}) do n = n + 1 end
        print("children="..n.." name="..tostring(b:GetName()))
        local nf = b:GetName() and _G[b:GetName().."Name"]
        print("nameFont="..tostring(nf).." nfShown="..tostring(nf and nf:IsShown()))
        -- Force-paint child1 with a white backdrop: if a white rectangle
        -- appears on screen, the button renders and subframes are the issue.
        b:SetBackdrop({bgFile = "Interface\\Buttons\\WHITE8X8",
                       edgeFile = "Interface\\Buttons\\WHITE8X8", edgeSize = 1,
                       insets = {left = 0, right = 0, top = 0, bottom = 0}})
        b:SetBackdropColor(1, 1, 0, 1)
        b:SetBackdropBorderColor(1, 0, 0, 1)
        print("painted child1 yellow (red border)")
    else
        print("no child1")
    end
end
