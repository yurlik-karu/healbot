# HealBot SecurePanel - handoff / context for new sessions

> Document for continuing work in other sessions or with another model.
> Current state: **v208-instant-cast-0.5s-expiry** (instant casts fire SENT but no STOP, so the highlight now carries a 0.5s expiry that a cast bar's START cancels — cast-time heals lighten until they land, instant heals flash ~0.5s). v207 fixed the cast-lighten never showing (shadowed `local castTargetName`). v206 added raid target markers (метки) — same size as the class icon, replaces it when shown, sits before the name when it's off — and the classic cast highlight: the target's bar LIGHTENS for the whole cast, driven by UNIT_SPELLCAST_SENT (fires at cast start), matched by target NAME. v205 fixed the protected-call `Header4UnitButton5:SetWidth()` error via `SafeSizeChild` pcall. @slotN is **CONFIRMED WORKING on shaman** (v200, `84d138b`): resolves the bonus slot to its real spellID via `GameTooltip:SetAction`+`GetSpell()` and casts via numeric `spell=<ID>` -> `CastSpellByID(id,unit)` — NPC's exact spell on the hovered bar, no target change, works on ALL classes.) Overlay disabled (v177); possession layout + buff/debuff split fixed (v179/v180); tail column placed synchronously (v181); `/hbsecdbg` trimmed to a compact bind probe (v182) + `[HBSP roster]` line (v183); spec-switch stale-bind fix (`abfa0ce`); flat-mode (headers OFF) pseudo-raid token drop fixed (v184, real fix v187); **@slotN possession-cast** -- back to plain `type=action` (v194; the v192/v193 /target+/click macro was reverted -- sticky-target chaos; v191 spell-name path only worked for player-known spells); target cell init-size fix (v188); `/hbsecdbg` `CAST->` line (v189) + action-id dump (v190). The mid-combat bind desync is still open -- awaiting a raid log from the bind probe.
> User communicates in **Russian**.

---

## 1. Project goal

Migrate the **HealBot** addon panel (WoW 3.3.5, custom **Sirus** client) from the
classic *tainted* frame to a panel based on **Blizzard `SecureGroupHeader` +
`SecureUnitButtonTemplate`**, so that **clicks cast spells during combat**
(class-safe click-casting).

### Key architecture (the only one that survives Secure UI)
- **Secure layer**: a Blizzard `SecureGroupHeader` creates the secure unit
  buttons. They are NOT touched by tainted code: no tainted scripts, no tainted
  children. They carry only `unit` (set by the header) + click attributes
  (`type1/spell1/...` via `SetAttribute` - allowed, does not taint). OnClick is
  Blizzard's own `SecureUnitButton_OnClick` from the XML template (trusted) ->
  a click casts in combat.
- **Tainted visual layer**: a separate layer of ordinary (tainted) frames drawn
  OVER the secure buttons: name, health bar, border, icons, mana bar, tooltip.
  Mouse is disabled on visuals -> clicks/hover fall through to the secure button
  underneath.
- The panel runs ALONGSIDE the classic one and is OFF by default.
  Toggle: `/hbsec`. Diagnostics: `/hbsecdbg`.

---

## 2. Files and load order

| File | Role |
|---|---|
| `HealBot/HealBot_SecurePanel.lua` | Whole panel implementation (~2742 lines). VERSION on line 21. |
| `HealBot/HealBot_SecurePanel_Util.lua` | Self-contained helpers with no access to mutable panel state. Global table `HBSD`. |
| `HealBot/HealBot_Action.xml` | `<Script>` load order lives here. `HealBot_SecurePanel_Util.lua` loads BEFORE `HealBot_SecurePanel.lua`. Also declares `HealBot_SecureBarTemplate` (inherits `SecureUnitButtonTemplate`). |
| `HealBot/HealBot_Action.lua` | Reference: `HealBot_Action_SetAllButtonAttribs`, `SetButtonAttrib`, `hbAttribsMinReset`, `SmartCast`. |
| `HealBot/Locale/HealBot_Localization.ru.lua` | Spell localization constants (`HEALBOT_REVIVE`=50769, `HEALBOT_REBIRTH`=20484, `HEALBOT_RESURRECTION`=2006, etc.). |

### 3.3.5 FILE LIMITATION (critical)
All TOC/XML `<Script>` files load into ONE global namespace, but `local` is
FILE-SCOPED only. So shared code is exposed via a global table `HBSD`, then
re-aliased as same-named locals in the main file so call sites don't change:
```lua
local HBSD_InHealRange = HBSD.InHealRange
```

### What is in `HBSD` (Util)
`AuraStacks`, `RangeSpell`, `InHealRange`, `TargetInRange`, `ResSpell`, `InResRange`,
`PowerColor`, `BuildDispelSpellMap`, `DispelableTypes`, `ScanDispellables`,
`ScanStealables`, `LiveAuraTex`, `IsPetToken`, `IsVehicleUnit`,
`ShouldShowBarIcons`, `ScanHarmfulAuras`, `ScanAllAuras`, `DispelBarColor`,
`FormatHealth`, `FitName`.

### What CANNOT be extracted (depends on shared state, stays in main file)
`HBSD_BeingRessd` (reads `ownRes`/`RES_SPELL_IDS` written by the combat-log
frame), `RenderDispellables` (calls `GetVisualDispelIcon`), `SyncVisual`,
`SyncIcons`, all layout/anchor/updater functions.

---

## 3. Working process (established convention)

1. **Edit** in `C:\Git\Healbot\HealBot\...`
2. **Syntax check**: `node -e "require('luaparse').parse(fs.readFileSync(f,'utf8'),{luaVersion:'5.1'})"`
3. **Deploy** by copying to the live folder:
   `C:\Games\World of Warcraft Sirus\Interface\AddOns\HealBot\`
   (copy the Util file too if it changed).
4. **Commit** via `.git\HB_COMMIT_MSG.txt` + `git commit -F`, then delete the
   message file. The message MUST include the trailer:
   `Co-authored-by: Copilot <223556219+Copilot@users.noreply.github.com>`
   WARNING: Cyrillic in the commit message breaks encoding - write commit text
   in Latin, or write the file as UTF-8 without BOM:
   `[System.IO.File]::WriteAllText($path,$msg,(New-Object System.Text.UTF8Encoding $false))`
5. **User tests in game** and sends a screenshot / `/hbsecdbg` log.

### CRITICAL for testing
A new `.lua` is picked up ONLY by a FULL re-login (return to character select and
re-enter), NOT `/reload`. Otherwise the user tests the old version. On load the
chat prints `[HBSP] loaded <VERSION>` - use it to confirm the running version.

### DEPLOY GOTCHA (cost real debugging time)
The game loads the addon from `C:\Games\World of Warcraft Sirus\Interface\AddOns\HealBot\`,
which is a SEPARATE copy from the repo `C:\Git\Healbot\HealBot\`. Edits land in the
repo; if you forget to copy, the game runs STALE code and every symptom looks like a
real bug. ALWAYS copy the edited file(s) to the live folder before asking the user to
test, and confirm the live folder's `VERSION` matches. Quick check:
`Select-String -Path <live>\HealBot_SecurePanel.lua -Pattern 'VERSION ='`.

### User config
`Current_Skin` "10"/"111", `bwidth` ~110-120, `bheight` ~30, `numcols` 2-3,
`PetHeals`=1. The user plays a druid (heal spec: Rejuvenation/Regrowth).

---

## 4. Technical findings (non-obvious - preserve!)

### Click-cast and HELP-path (3.3.5)
`SecureUnitButton_OnClick` for FRIENDLY units uses the HELP-path
(`helpbutton1` -> `type-heal1`/`spell-heal1`), NOT `type1`/`spell1`. So the
resurrection bind (`ApplyResBind`) must override the WHOLE help-path.
Snapshot attrs for restore: `RES_ATTRS` = type1,spell1,macro1,item1,
helpbutton1,type-heal1,spell-heal1,macro-heal1,item-heal1. Restore DIRECTLY
(bypassing the `hbAttribsMinReset[button.id..prefix..status..x]` cache, else the
res spell sticks).
`RES_SPELL_IDS` = {2006, 50769, 7328, 2008, 20484}; `MASS_RES_SPELL_ID`=21204.

### Combat lockdown (3.3.5)
`Show`/`Hide`/`SetAttribute`/`SetWidth`/`SetHeight`/`SetPoint` on secure frames
are PROTECTED in combat. XML-declared frames (`hidden="false"`) appear even when
relogging into combat because XML visibility is not a protected call; Lua
`CreateFrame`+`Show()` IS protected. Hence classic/Blizzard frames show in combat
but our Lua panel cannot. FIX for full replacement = declare secure headers in
XML with `hidden="false"`, defer all attribute config to out-of-combat.

### Possession mini-game ("Morozhenka: Trial")
Ground truth from the `/hbsecdbg` possession probe:
- `raidN`/`partyN` = PLAYERS (real HP, `veh=true` if possessing);
- `raidpetN`/`partypetN` = controllable NPCs (HP 15000/30000/45000, `veh=false`);
- `partypetN` and `raidpetN` resolve to the SAME NPC -> GUID-DEDUP required;
- `UnitHasVehicleUI("raidN")` WORKS per-unit -> reliable possession flag
  (veh=true);
- the mini-game's custom debuffs are applied to the PLAYERS (`raidN`, veh=true),
  NOT the NPC (`raidpetN` -> harmful=0). Some markers are `HELPFUL` (e.g.
  "care of the kindly heart"), some `HARMFUL`. Standard frames show both -> we
  scan both (`ScanAllAuras`) for pet tokens and veh=true players.
- v138: HealBot's HoT engine keys off real player GUIDs and is left with STALE
  entries for possessing members -> orphan/timer-only/floating icons on the GROUP
  bars. Fix: `HBSD.ShouldShowBarIcons(unit)` returns false for player bars while
  `UnitHasVehicleUI("player")` is true; `SyncIcons`/`RenderDispellables` hide the
  icon rows on player bars during a possession. Icons stay ONLY on the NPC/pet
  tokens (which scan auras directly). `SyncVisual` stashes `vb._unit` so
  `RenderDispellables` can call the same gate.
- v142: a NORMAL pet's own HELPFUL buffs are noise -> pet tokens scan HARMFUL
  only (`ScanHarmfulAuras`) UNLESS possessing, where the NPC's helpful markers
  matter -> `ScanAllAuras`. Branch:
  `HBSD_IsPossessing() and ScanAllAuras(unit) or ScanHarmfulAuras(unit)`.

### Frame strata / world map (v141)
All panel frames use `SetFrameStrata("LOW")` (was MEDIUM). The world map frame
inherits MEDIUM from UIParent, so LOW sits UNDER the map -> the map covers the
panel like the classic HealBot (which is `frameStrata="LOW"` in HealBot.xml).
Do NOT hide the panel on map-open (tried in v140, user rejected - bars vanish
entirely; they want them merely UNDER the map). Tooltip stays a separate
GameTooltip at TOOLTIP strata (above the map).

### Spec-switch rebind during combat (v143)
On a talent-spec switch, `rebindCountdown=5` opens a window during which
`BindClicks` re-reads HealBot's rebuilt binds. The countdown MUST only tick while
`safe` (out of combat): if the switch happens in combat, the window has to stay
open until combat ends, else it closes while locked-down and the buttons keep the
OLD spec's spells until /reload. Line: `if rebindCountdown > 0 and safe then ...`.

### Pets/target alignment (v144/v145)
- v144: `UpdateTargetCell` also hides the standalone target cell when the target
  GUID matches an already-shown pet token (mirrors the raid/party dedup).
  `CollectPetUnits` caches the shown list in `currentPetUnits`; the updater calls
  `UpdatePets` BEFORE `UpdateTargetCell` so the cache is fresh.
- v144/v145: the tail (pets/target) top-aligns with the FIRST GROUP BAR
  (`header:GetAttribute("child1")`), not the header FRAME - Blizzard draws child1
  a few px below the header top, so anchoring to the frame made pets sit too HIGH.
  v145 folds the rounded `child1:GetTop()` into `gridSig` so the grid re-anchors
  exactly once after the header lays out (child1 geometry is nil on the first pass).

### Why the in-cell "merge" is impossible in combat
Group cells are secure children whose `unit` (`raidN`) is set by the secure
header, and Blizzard casts on that `unit`. To make a click hit the NPC we'd need
`SetAttribute("unit","raidpetN")` - PROTECTED in combat, and possession starts in
combat -> it would look like the NPC but still cast on the player. So we did NOT
do an in-cell merge; instead a separate NPC/pets column (buttons we create and
bind out of combat -> click honestly casts on the NPC) + direct aura scan on
veh=true players.

### Icons / auras
- Icons are drawn by `SyncIcons` -> `LayoutIcons`. HealBot's engine
  (`HealBot_retHoTdetails` by GUID) knows only its own curated HoT list - the
  mini-game's custom auras are unknown to it -> for pet/vehicle tokens we scan
  `UnitAura` directly.
- `LayoutIcons` computes stack counts itself via `AuraStacks` (direct `UnitAura`).
- `MAX_ICONS`=15, `MAX_DISPEL_ICONS`=6.

---

## 5. Version history this session (all committed)

| Commit | Ver | What |
|---|---|---|
| (this) | v208 | **CONFIRMED WORKING.** **Instant-cast highlight no longer sticks.** Instant casts fire UNIT_SPELLCAST_SENT but NO STOP (STOP only fires for spells with a cast bar), so the lightened bar never reverted. Now SENT sets a short `castTargetExpiry` (0.5s); a real cast bar fires UNIT_SPELLCAST_START which clears the expiry so the highlight lasts until STOP; SyncVisual drops the highlight once the expiry lapses. Net: cast-time heals lighten until they land, instant heals flash ~0.5s. |
| `1b86f0a` | v207 | **Fix: cast-lighten never showed.** The `UNIT_SPELLCAST_SENT` handler declared its OWN `local castTargetName` (line ~3205), shadowing the top-level upvalue that `SyncVisual` reads — so the handler wrote one variable while the render read another (always nil). Removed the shadowed declaration so both use the single top-level local. Added `castTgt=<name>` to the `/hbsecdbg` swap line to confirm the event fires and the name matches a bar. |
| `c4b35de` | v206 | **Two features.** (1) **Raid target markers (метки) in the panel.** New `RaidTargetTexFor(iconID)` mirrors `HealBot_RaidTargetChecked` (respects `ShowRaidIcon` + per-marker toggles) using the classic `Images\Star/Circle/...tga`. In `SyncVisual`, a marker takes the class-icon slot (`vb.ci`) — same position and size — so it replaces the class icon when shown, or sits just before the name when the class icon is off. Refreshed by the 10Hz updater (RAID_TARGET_UPDATE reflected within 0.1s). (2) **Cast highlight now matches classic: bar LIGHTENS for the whole cast, from cast start.** Replaced the combat-log green-border flash with a `UNIT_SPELLCAST_SENT`-driven `castTargetName` (4th arg = target name, stripped of realm), cleared on STOP/FAILED/INTERRUPTED. SyncVisual blends the matching bar's HP fill 45% toward white. Matched by NAME so it also works for pets/NPCs; instant heals flash briefly (SENT→STOP back-to-back), same as classic. Removed the old castHL/castHLSub/CAST_HL locals and the green-border OnUpdate painter. |
| `c7c46bd` | v205 | **Fix protected-call error `Header4UnitButton5:SetWidth()` while running.** The per-tick tainted sizing of secure header children was guarded only by `safe` (not InCombatLockdown), but on this client a freshly (re)configured header child can still be PROTECTED even when InCombatLockdown() reports false — right after a roster/zone transition. Added `SafeSizeChild(b,w,h)` wrapping SetWidth/SetHeight in `pcall` and used it at all three tainted sizing sites (group loop, pets, target). A rare protected call now fails silently; the child is already sized by the secure initialConfigFunction at creation, so a skipped resize is cosmetic and retried next safe tick. |
| (prev) | v204 | **Highlight now fires at cast start + solid 0.5s flash (no blink).** Two fixes: (1) Source check switched from `srcFlags & MINE` to `srcGUID == UnitGUID("player")`. On this client `srcFlags` is EMPTY at SPELL_CAST_START (only populated by SUCCESS/HEAL), so the v202/v203 MINE-bit check silently rejected every start event -> the border only appeared at cast END. srcGUID is always populated (and equals the NPC's GUID while possessing). (2) Duration 1.6s -> 0.5s, and SyncVisual now leaves the border to the OnUpdate painter while a highlight is active, so the two no longer fight (that alternation was the visible flicker). |
| `4efb87a` | v203 | **Cast highlight now fires at SPELL_CAST_START.** v202's handler also required `bit.band(destFlags, MINE|PARTY|RAID)`, but at SPELL_CAST_START the destination's flags are empty on this client, so the start event was rejected and the green border only appeared at cast END (SUCCESS/HEAL, where flags are populated). Dropped the destFlags gate — a hostile destGUID never matches a friendly bar anyway, so the friendly-only bar lookup is the real filter. Kept the `srcFlags & MINE` source check (superseded by v204's srcGUID check — that bit was ALSO empty at start, the real cause). |
| `9cd7777` | v202 | **Green "heal landed here" highlight.** New `castHLFrame` watches `COMBAT_LOG_EVENT_UNFILTERED` (client signature: `event,hideCaster,subevent,srcGUID,srcName,srcFlags,destGUID,...`). When a cast whose SOURCE carries the MINE affiliation flag (player, or possessed NPC) has a friendly destination, it records `castHL[destGUID]=now+1.6s`. `SyncVisual` stores each bar's `_guid` (native `UnitGUID`). The visual OnUpdate paints a solid green border on any shown bar whose `_guid` is in `castHL`, and restores the normal border when it expires. Because it reads the log's DESTINATION, it shows who the heal REALLY hit (not the mouseover) — exposing a mis-aimed cast. Subevents: CAST_START/SUCCESS + HEAL/PERIODIC_HEAL/RANGE_HEAL. |
| `eaa57bd` | v201 | **Target-cell offset regression fix (from v197).** v197 anchored the target to `petHeader:BOTTOMLEFT` whenever the header was *shown*, but the header is shown whenever the PetHeals option is on even with ZERO visible pets — and a shown-but-empty header keeps a residual height, so the target hung slightly too low. Now anchor to the header only when it has real visible pet children (`petCount > 0`); otherwise anchor to `tailAnchor` TOP. Added `countVisiblePets()` for the two init/reload call sites that previously passed a fake `1`. |
| `84d138b` | v200 | **CONFIRMED WORKING on shaman (the class that broke every name-based attempt).** @slotN resolves the bonus slot to its real spellID via `GameTooltip:SetAction(abs)`+`GetSpell()` (3rd return) and casts via numeric `spell=<ID>` -> `CastSpellByID(id,unit)`: casts the NPC's EXACT spell on the hovered bar, no target change. Because it casts by ID (not name), the player's own same-named spells (shaman Earth Shield / Lesser Healing Wave / Chain Heal, and even the 7 same-name ranks of Spirit Walk etc.) can no longer hijack the cast. This is the first approach that works on ALL classes with hover-cast + no target change. |
| `971a58f` | v199 | **@slotN back to the SPELL-NAME path (hover cast, no target change) per user.** Restored the `BonusSlotSpell` resolver. MECHANISM (now understood): during a possession minigame the game GRANTS the NPC's spells to the player (the player IS the NPC), so `CastSpellByName(name, unit)` finds the NPC spell on the player's castable set and casts it on the HOVERED bar's unit, no target needed, target untouched. WHY it fails on a SHAMAN: the shaman ALSO natively knows same-named spells (Lesser Healing Wave / Chain Heal / Earth Shield), so `CastSpellByName` resolves the PLAYER's own version (player's ranks/talents) instead of the NPC's -> wrong/failed cast. On a DRUID there is no native same-name spell, so the NPC's granted spell is the unique match -> works for all slots. So spell-name path = correct on classes WITHOUT name overlap (druid etc.), broken on shaman. type=action (v198) = correct on ALL classes but casts on the CURRENT target, not hover. User chose spell-name (hover, no target change). Both kept in git. |
| `e185f72` | v198 | **@slotN FINAL = `type=action` (the correct approach).** Shaman possession test proved the spell-name path (v191/v195) is WRONG: `CastSpellByName(name, unit)` resolves the name to the PLAYER's own spell, so it cast the shaman's Earth Shield (and failed once that spell was talented / name-conflicted) -- it NEVER used the NPC's version. It only "worked" on the druid because the NPC's spell names had no player-side clash. `type=action` -> `UseAction(abs)` fires the ACTUAL bonus-bar slot = the NPC's ability, for every slot regardless of the player's spellbook. Cost: casts on the CURRENT target (no hover-only; client has no SetMouseoverUnit) but never changes the target. Removed the now-dead `BonusSlotSpell` resolver + `bonusSlotName` cache + `InvalidateBonusSlotNames`. This SUPERSEDES the v195 "CONFIRMED WORKING on druid" note -- that was a false positive (no name clash on a druid). Function-only -- /reload. |
| `af27be4` | v197 | **Flat-mode (headers OFF): target cell no longer overlapped by a pet that appears mid-combat.** Root cause: targetBtn is a SECURE button so its SetPoint is frozen during combat; the old code anchored it to tailAnchor with a manual `down = petCount*height` offset computed OUT of combat (PositionTailAnchor is combat-guarded). In flat mode the pet column reflows in combat (Blizzard resizes the secure pet header itself) but the target stayed at its pre-combat Y -> a pet that spawned in climbed over it. FIX: when the pet header is shown, anchor the target to `petHeader:BOTTOMLEFT` so it rides the header's own live reflow (no SetPoint needed in combat); when the pet header is hidden, anchor to tailAnchor TOP (a hidden header keeps its last height, so BOTTOMLEFT would float the target far down -- the v185 bug). Group-header mode was already fine. Function-only -- /reload. |
| `6dd6b10` | v196 | **Removed the `/hbsecact` test harness** (the pre-`@slotN` action-cast experiment): the command, `HealBot_SecurePanel.ACTIONTEST`, the ALT-bind override in `BindClicks`, the VARIABLES_LOADED restore, and the persisted `HealBot_Globals.HBSD_ACTIONTEST` (one-time nil). The stale `alt-* = item #121..124` attrs it left are now dead and simply not re-written. `/hbsecdbg` bind dump now prints the value MATCHING the type (was `sp or mt or #action`, which read as a confusing "item #121" when a stale action id lingered on an item bind). Function-only -- /reload. |
| `840ad2a` | v195 | **@slotN back to the SPELL-NAME path (v191 behavior).** User: in the v191 test, @slot4 (Earth Shield / Щит земли) cast on the TARGET on hover, while the two cast-time heals (Lesser Healing Wave / Chain Heal) errored. (My "player must know the spell" theory was WRONG -- the shaman has all 3 heals with the same names; the real difference is likely instant vs cast-time, unconfirmed.) User wants the shield-working version back, so @slotN resolves the bonus slot's spell NAME and writes type=spell+spell=<name> (CastSpellByName(name, unit) -> casts on the hovered bar's unit, no target needed, doesn't touch the real target); falls back to type=action if no name. The type=action version (v194, `d9880b0`) casts on the CURRENT target and is kept in git to return to. (Later: the shaman test showed this spell-name path casts the PLAYER's same-name spell, not the NPC's -- the druid "worked" only because there was no name clash. SUPERSEDED by v198.) |
| `d9880b0` | v194 | **REVERT @slotN to plain `type=action` (v192/v193 /target+/click macro removed).** The `/target <NPC>` + `/click BonusActionButtonN` (+ `/targetlasttarget`) approach caused sticky-target chaos: the user's real target kept getting stuck on the last-clicked NPC, and clicking to self-cast re-applied that target. User asked to drop the target logic. @slotN is back to `type=action`+`action=abs` on plain+help paths -- UseAction casts on mouseover/self but NEVER touches the real target. Known limitation: this cannot aim the NPC's own (player-unknown) spells at the bar's unit without a target op; a clean aim would need a mouseover-cast API the client lacks. NOTE: HealBot binds are PER-SPEC -- @slot in the shaman heal spec does not apply in a balance-druid spec (there M4/M5 are the player's own Starfall etc.). |
| `14b0346` | v192 | **@slotN casts the NPC's bonus-slot spell via a `/target`+`/click` macro (the real fix).** v191's spell-name path (`CastSpellByName(name, unit)`) only worked for spells the PLAYER knows -- Earth Shield (@slot4) cast fine, but the NPC's own Lesser Healing Wave / Chain Heal / Hex are NOT in the player's spellbook -> "Вы пока не можете этого сделать". And `UseAction` can't be aimed (2nd arg = boolean mouseover flag; this client has NO `SetMouseoverUnit`, confirmed by grepping all of _Sirus). FIX: `@slotN` now writes `type=macro` + `macrotext = "/target <unit>\n/click BonusActionButtonN"`. Both `/target` (SLASH_TARGET1) and `/click` (SLASH_CLICK1, SecureCmdList["CLICK"]) are secure commands here, and an action button casts on the CURRENT target -- so targeting the NPC then clicking its bonus button casts slot N on that NPC, for EVERY slot regardless of the player's spellbook. `<unit>` = `button.unit` mapped through `HBSD.DisplayUnit` (raidN->raidpetN during possession). Downside: the click changes your real target to the NPC (inherent to this approach). Function-only -- /reload. |
| `8322194` | v191 | **@slotN now casts on the clicked bar's unit (spell path).** Root cause of "casts land on me": a `type=action` secure click calls `UseAction(abs, unit, button)`, but this client's `UseAction` signature is `(action, ismouseover, checkbutton)` -- the 2nd arg is a BOOLEAN mouseover flag, NOT a unit token, so the unit string is read as `ismouseover=true` and the cast goes to the mouseover (nothing under a HealBot bar) -> self-cast. The NPC's own L/R/M heals DO hit the bar's unit because they use `type=spell` -> `CastSpellByName(name, unit)` which honors the unit. FIX: `@slotN` now resolves the bonus slot's SPELL NAME (new `HealBot_SecurePanel.BonusSlotSpell(slotNo)`: GetActionInfo if it ever fills, else the action tooltip `GameTooltip:SetAction`->TextLeft1; cached per offset, cleared on offset change) and writes `type=spell`+`spell=<name>` on plain+help paths; falls back to the old `type=action` only if no name resolves. CONFIRMED via /hbsecdbg: `B4 = spell Малая волна исцеления`, `B5 = spell Цепное исцеление`, `ctrl-shift-B5 = spell Щит земли` (was `= action` blank). Function-only -- /reload. LEFTOVER: stale `alt-* = item #121..124` attrs from the old /hbsecact harness still linger (dead, type=item) -- harness now redundant, to be removed. |
| `5672b48` | v190 | `/hbsecdbg` bind probe prints the resolved absolute action id for `type=action` binds (the `@slotN` token) as `#<abs>`. Settles whether a `@slotN` bind actually wrote `actionN`/`action-helpN` -- the v189 log showed `B4/B5 = action` with a BLANK id, so either the token didn't resolve to an action id or the dump just wasn't reading it. Function-only -- /reload. |
| (v189) | v189 | `/hbsecdbg` bind probe prints a `CAST->` line per bar: `SecureButton_GetModifiedUnit(b,1)` / `(b,2)` = the EXACT unit `UseAction`/`CastSpellByName` receives for an LMB/RMB click on that bar. CONFIRMED in a minigame log: every group/pet/target bar resolves `CAST->` to its OWN NPC token (`raidpetN`), NOT `player` -- so the bind targeting is CORRECT; a cast that "lands on me" is a self-targeted spell or a click on your own bar (g5=Xaru=you). NOTE: the probe also lists the transparent secure pet children (`p1..p5`) even when their VISUAL is hidden by the possession dedup (`disp=?`) -- that is NOT a visible duplicate. Function-only -- /reload. |
| `63d295c` | v188 | **Target cell was thin after a reload.** `targetBtn` was created with a hardcoded `SetWidth(122)/SetHeight(22)`; the real skin size (`dims.h` ~50 incl. mana strip) is only applied in `UpdateTargetCell`, and only on `safe` ticks -- so a target shown on an unsafe first tick kept the thin creation size. Now initialized from `SkinDims()` at creation (like group headers' `initialConfigFunction`). Function-only -- /reload. |
| `f88c094` | v118 | Resurrection-by-click fix (HELP-path) + orange "dead but can't res from here" marker |
| `014eb8a` | v119 | Name truncation with "..." (UTF-8-aware) |
| `0078bac` | v120 | Hide empty subgroup label |
| `75b009d` | v121 | Druid Rebirth (20484) in res highlight |
| `c774793`->`b4c9e7f` | v122-123 | GUID dedup of pet tokens (reverted wrong name-dedup) + possession probe |
| `87b8dd4`..`f07f050` | v124-127 | (Experiment) possession swap + diagnostics |
| `209303d` | v128 | Swap DISABLED (global swap wrong), GUID dedup kept |
| `55c307c` | v129 | Target cell always last |
| `84ec355` | v130 | Combat-safe panel-enable queue (`pendingEnable`) |
| `63c8752` | v131 | REFACTOR: Util file `HBSD` (2748 -> ~2446 lines) |
| `eda87a3` | v132 | Live-preview on width/height sliders (`dims.w/h` in `gridSig`) |
| `7c372b4` | v133 | Tail (pets/target) past the grid's real right edge (`GetRight`) |
| `38d0ac4` | v134 | Pets/Target labels honor `ShowHeader` |
| `ecaf34e` | v135 | Auras on pet/NPC bars (`IsPetToken`/`ScanHarmfulAuras`) |
| `bd74d31` | v136 | Direct scan for veh=true players (`IsVehicleUnit`) |
| `4a13974` | v137 | Scan harmful AND helpful (`ScanAllAuras`) - confirmed in combat |
| `8bd7a54` | v138-145 | (one commit) possession icons NPC-only; panel strata LOW (under map); pet harmful-only; spec rebind window stays open through combat; target cell dedup vs pets; pets/target align to first group bar (child1) |
| `4aeda71` | v146 | Adaptive icon fit: pick largest icon size that fits the bar box, up to 2 rows, hide overflow |
| `f130e9f` | v147 | HoT row reserves the left dispellable zone (skip debuff area) |
| `28a0d32` | v148 | Split-zones: shared `FitIconGrid`+`DispelZoneWidth`; HoT and debuff rows each adaptive in their own zone; HoT uses full width when no debuffs |
| `512775d` | v149 | (partial) first tail-anchor attempt (superseded by v154) |
| `141603c` | v150 | Stack counts on dispellable debuff icons (bottom-left yellow, like HoT) |
| `7519610` | v151 | Side tooltips (pos 2..5) anchor to the whole PANEL, not the hovered bar |
| `0b32f56` | v152 | Revert: leave vanilla GameTooltip bar-anchored (only HealBot tip uses panel anchor) |
| `2520cc4` | v153 | Hide target cell for dead/grey targets (`UnitIsDeadOrGhost`) |
| `7ded072` | v154 | Per-slot tail anchors (`petAnchors[i]`+`targetAnchor`) so pets/target re-stack in combat |
| `c9c1beb` | v155 | Dim far units (`-1` from `HealBot_UnitInRange` = out of range); cache aura textures so HoT icons survive player death |
| `4c66c54` | v156 | Advance tail slots by bar HEIGHT + gap (v154 forgot bar height -> overlap) |
| `271ceab` | v157 | Anchor tail frames to the first HEADER (rides the panel when dragged; was absolute UIParent) |
| `89ef8d4` | v158 | Dedup target vs pet cell with `UnitIsUnit` (GUID match missed for pet tokens) |
| `c451e87` | v159 | (partial) restrict dim to group/pet units (superseded by v160) |
| `c67e1cd` | v160 | Strict `HBSD.TargetInRange` (`IsSpellInRange` direct): dim only when castable-but-too-far (==0); nil (non-healable NPC) stays bright |
| `fda58a8` | v161 | `HBSD.AuraSnapshot(unit)`: one `UnitAura` scan per unit per 0.1s; `AuraStacks`/`LiveAuraTex` read the cached name→{tex,count} lookup (was O(icons×auras)/tick) |
| `728aa75` | v162 | Pet-column gap uses `d.rspace` (not `d.rspace+2`) to match group pitch; `AuraSnapshot` carries harmful/dispelType/expTime and the aura *scanners* read it too; `SyncVisual` caches secure-button geometry and re-anchors only on change |
| `f05453e` | v163 | `HBSD.ShouldDimUnit`: dim far GROUP members (3.3.5 `IsSpellInRange` returns `nil` for an unloaded/off-screen raid member, not `0`); nil dims only for `UnitInRaid`/`UnitInParty` units, non-group NPC targets stay bright |
| `a9e64e8` | v164 | Possession debuffs: `ShouldShowBarIcons` now also allows vehicle/possessing-player units. Mini-game BUFFS are on the NPC token but DEBUFFS are on the player token; suppressing all player bars hid the debuffs. `SyncIcons` reads vehicle units via direct `ScanAllAuras`, so no stale-engine garbage **(REVERTED in v165 — wrong hypothesis: it added player-aura noise and still didn't show the debuff)** |
| `9c51301` | v165 | Revert v164 (player-token icons were noise, debuff is NOT on the player token). Extend `/hbsecdbg` possession probe to dump each token's HELPFUL+HARMFUL auras by name → find the real token carrying the mini-game debuff before fixing |
| `10402fe` | v166 | Guard `PositionTailAnchor` with `InCombatLockdown()`. The `/hbsecdbg` log proved the Secure UI error names our OWN frame (`...PetAnchor1:ClearAllPoints()`): a secure button anchored to a frame makes that frame protected, so per-tick ClearAllPoints errors in combat. The tail was already frozen in combat (secure button position is locked), so this only removes the error spam |
| `18983a2` | v167 | (Superseded by v168 as the real fix; harmless to keep) `HBSD_IconTex` falls back to `HealBot_Icon_Texture` for blank pet/NPC icons. The aura dump showed `hb=-` for ALL custom auras (HealBot knows none of them), so this fallback never fires for the mini-game auras -- kept only as a general safety net |
| `dedaec3` | v168 | **Real fix for blank pet/NPC debuff icons.** `LayoutIcons` set icon alpha via `HealBot_HoT_AlphaValue(item.sec)`, which returns 0 for `sec<0`. HealBot uses `sec<0` = "expired HoT", but OUR direct scan uses it for "no expiration time" = a PERMANENT aura (the mini-game freeze `Примерзание`). So permanent debuffs rendered at alpha 0 (invisible icon, correctly no timer). Now apply the fade only in the 0..6s window; permanent auras stay full alpha |
| `2658b32` | v182 | **Trim `/hbsecdbg` to a compact bind probe + fix the VERSION string.** The diag still printed the full possession/aura dump (per-token HELPFUL/HARMFUL auras, added in v165/v166 for the icon-token investigation) plus focus/tooltip/icons/dims/resolveProbe blocks -- it flooded the chat so it couldn't be read. All removed; `/hbsecdbg` now prints only the swap-state line + the per-bar bind probe (unit, displayed unit, geometry, effective bind per modifier x button). Also: the `VERSION` string still said `v176-tainted-overlay-pool` on load -- it was never bumped after the overlay experiment, so the load banner was stale for 6 versions. Now `v182-compact-diag`; bump it in the code from now on. Function-only -- /reload. |
| `54e3a49` | v186.x | **@slotN token -- cast the NPC's bonus-bar ability while possessing (PROVEN WORKING).** User types `@slot1`..`@slot12` in any HealBot bind field (e.g. Кнопка5). `HealBot_Action_SetButtonAttrib` (HealBot_Action.lua ~2012) writes `type=action` + `action = N + (5+GetBonusBarOffset())*12` on BOTH the plain and the help path (Blizzard prefers helpbuttonN on friendly units). Because the token lives INSIDE HealBot's own attribute writer, its periodic re-binds rewrite the action too -- no conflict (the old external `/hbsecact` override kept getting wiped, which is why it never fired). The SecurePanel updater reopens the rebind window whenever `GetBonusBarOffset()` changes (sit/exit an NPC) so the abs slot id recomputes for the new offset. Applies at login with the normal binds -- no command, no reload. CONFIRMED: in Dalaran (offset=0) `@slot3`->abs 63 cast the player's own Chain Heal via UseAction; in the minigame (offset=5) the same token resolves to abs 123 = the NPC's Chain Heal. NOTE: bonus slot1 = Lightning Bolt (DAMAGE) -- for NPC heals use @slot2/@slot3. `/hbsecact` (the earlier ALT+btn test harness) is now redundant but left in place. Function-only -- /reload. |
| `230946b` | v186.x | `/hbsecdbg` bonusbar dump adds each slot's icon texture (`GetActionTexture`) + tooltip name (`GameTooltip:SetAction`). This Sirus client's `GetActionInfo(abs)` returns ONLY the type `spell` for bonus slots (id/name nil), so a name match is impossible -- the shipped possession-cast feature should map button->bonus-slot by ICON TEXTURE (HealBot knows each configured spell's `GetSpellTexture`; match it to the slot's `GetActionTexture`). Confirmed: minigame possession bonus offset=5, 12 filled slots, abs = slotN + 120. Function-only. |
| `e2de835` | -- | **Removed the `HB_Spike/` test addon** (the `/hbsp` leftover spike panel: `SecureRaidGroupHeaderTemplate` prototype with a "Group by raid group" toggle, `/hbsp` + `/hbspdiag`). It was the earliest standalone spike, NOT part of HealBot (own .toc, referenced by nothing). Deleted from repo + live AddOns. |
| `4434ded` | v185 | **Target cell floated down the screen when no pets were shown.** `targetBtn` was anchored to `petHeader:BOTTOMLEFT`. When pets are hidden (minigame has no pets), a HIDDEN `petHeader` keeps its LAST height (e.g. tall from pets that existed before the minigame), so `BOTTOMLEFT` stays far below and the target drifted down. Now anchor the target to `tailAnchor` TOPLEFT, shifted DOWN by the real pets-column height (`petCount * h + (petCount-1)*rspace + labelgap`) only when pets are actually shown; with no pets it sits at the tail top. Function-only -- /reload. |
| `fb7109f` | v187 | **REAL fix for the flat-mode raid5 drop (v184 was incomplete -- a capacity DEADLOCK).** v184 corrected `groupSize` but the flat-header capacity line still read `local gs = (a.count > 0) and a.count or groupSize`. `a.count` is the number of bars CURRENTLY shown, which is itself capped by `unitsPerColumn`, so feeding it back deadlocked the capacity at its initial value (2x2=4): 4 shown -> ceil(4/2)=2 -> 4 shown -> ... and the last token (the player's own raid5) never got a slot. Now `gs = groupSize` unconditionally (existing raidN tokens / party+1) -- exactly what the code comment warned about. Function-only -- /reload. |
| `178a6aa` | v184 | **Flat mode (headers OFF) dropped the player's own raid token in pseudo-raids (minigame/BG/arena).** (PARTIAL -- superseded by v187.) Root cause found: `configureChildren` caps the grid at `maxColumns x unitsPerColumn`; `unitsPerColumn = ceil(groupSize/cols)`. In a pseudo-raid `UnitInRaid("player")=0` so the old `groupSize = (inRaid>0) and numRaid or (numParty+1)` fell through to `numParty+1`=4 while 5 `raidN` tokens existed. Fixed `groupSize` to count existing `UnitExists("raidN")` tokens, but MISSED that the capacity line still preferred `a.count` (see v187). |
| `48c452c` | v183 | `/hbsecdbg` prints a `[HBSP roster]` line: each `raidN` = name + subgroup (g#) + vehicle flag (/V), independent of what is shown, so a MISSING bar still has a roster entry. Kept -- cheap and pinpoints flat/subgroup filter issues. Function-only. |
| `abfa0ce` | (v182.x) | **Stale binds after a talent-spec switch.** On a spec change the tooltip showed the new spec's spells but clicking M5 fired the OLD spec's macro (assign main-assist -> "you are not the leader"). `HealBot_Action_SetAllButtonAttribs` skips rewriting when its file-local `hbAttribsMinReset[button.id..prefix..status..x]` cache entry is still `true` from the previous spec; the cache is unreachable (file-local) and HealBot only wipes it via `HealBot_Action_SetAllAttribs`. Lever = the id: added `rebindEpoch` (bumped +100 per spec change) to every `secureBtn.id` -> fresh cache key -> forced full rewrite. Function-only -- /reload. |
| `a484ce3` | v181 | **Position the tail column (pets + target) synchronously at enable + roster event.** On a `/reload` INTO combat the target cell floated at the screen centre: `PositionTailAnchor` runs from `UpdaterTick` (OnUpdate, which does not fire during the loading screen) and is combat-guarded, so once the lockdown was on it never placed the tail. The group grid was fine because it's placed synchronously at `EnablePanelNow` while the lockdown is still off. Now the tail is positioned in that same lockdown-off window (`EnablePanelNow` + the `boundOnce` roster-event pass). Function-only -- /reload. |
| `4dd4624` | v180 | **Fix possession NPC duplication (the "bars spread out" report).** The `/hbsecdbg` geometry proved the secure children were laid out TIGHT and correct (group grid 2x2 at L=272/364, pet column single-file at L=456, rows 50px apart) -- so it wasn't a layout bug, it was DUPLICATION. During a FULL possession every member is `veh=true`, so the group grid shows `raidN` remapped to the NPC (`raidpetN`) AND the pet column re-shows the same `raidpetN` -- each NPC appeared twice, reading as a mis-spread panel. The dedup compared `HealBot_UnitGUID` values (built by concatenating the owner GUID + pet NAME, unreliable for pet tokens) so it never matched. Now the group grid records the NPC's DISPLAY token (`HBSD_DisplayUnit`, e.g. `raidpet3`) into `groupGUIDs`, and `UpdatePets` hides a pet whose own token is already in that set. Function-only -- /reload. |
| `de7dea0` | v179 | **Possession: split NPC auras into buff/debuff rows.** In possession mode the NPC's auras were ALL dumped into the single buff (right) icon row via `LayoutIcons(vb, auras, unit)`, so a debuff (e.g. Frostbite/Примерзание) looked like a buff. Now `SyncIcons`'s pet/vehicle branch tags each aura (via `ScanAllAuras` returning `harmful`), routes harmful auras to `vb.dispellables` (LEFT debuff row, `RenderDispellables`) and helpful buffs to the RIGHT HoT row -- matching the non-possession layout the user expects. Function-only -- /reload. |
| `6e44fab` | v178 | `/hbsecdbg` probe: add per-bar geometry `L/T/W/H` so a mis-spread layout (pet/possession bars) can be diagnosed against the secure children's actual placement. Function-only. |
| `90e2d48` | v177.2 | `/hbsecdbg` bind probe: dump the EFFECTIVE resolved bind (following the help/heal path Blizzard actually uses on friendly clicks) for all 6 modifiers x 15 mouse buttons, only printing set ones -- catches desync on any bind, not just LMB. Function-only. |
| `c5fdde1` | v177.1 | `/hbsecdbg` BIND-DESYNC PROBE: dump each shown bar's live unit, displayed name, mouse-over flag, and raw click attributes so the wrong-person bind can be diagnosed with ground truth. Function-only. |
| `6f8482e` | v177 | **Disable the tainted overlay (USE_OVERLAY=false).** The v176/v176.1 overlay ("Plan A") is fundamentally impossible: `SecureFrameTemplate` is declared `protected="true"` in `_Sirus/Interface/FrameXML/SecureTemplates.xml:4`, and `SecureUnitButtonTemplate` inherits it -- so EVERY `SecureUnitButtonTemplate` frame is PROTECTED regardless of who creates it. There is no "tainted SecureUnitButtonTemplate" to rebind in combat; the overlay triggered the lockdown dialog. Live reverted to the safe v175-equivalent (protected-child binding). The overlay code stays in-file behind the flag (inert). The mid-combat bind desync is UNFIXED -- needs the v177.1+ ground-truth log to find the real mechanism. |
| `52e6286` | v176.1 | Fix the lockdown ("HealBot blocked") the overlay triggered in combat: `SyncOverlay` anchored the overlay **to the protected secure child**, and anchoring a `SecureUnitButtonTemplate` frame to a protected frame makes the overlay itself protected -- so the next tick's `ClearAllPoints`/`SetPoint` on it fired the secure lockdown. Now the overlay is anchored to **UIParent with absolute coords** read from the child's rect (`GetLeft/Right/Top/Bottom`, always allowed) -- the same safe pattern as `PositionTailAnchor`. The overlay stays a plain tainted frame. **(Superseded by v177 -- overlay disabled.)** |
| `db2d77e` | v176 | **Tainted overlay click layer (Plan A) -- fixes mid-combat bind desync.** When the raid roster reflows in combat (death/leave/join), Blizzard's `SecureGroupHeader_Update` re-points a protected child to a different token (`raid10`→`raid15`) and updates its protected `unit`, but our click bind stays on the old slot -- and `SetAttribute` on a PROTECTED child is blocked in combat, so the bind can't be refreshed until `/reload` or combat ends. Symptom: a bar visually shows Котлета but the click casts at Теренор; a recreated bar has no bind at all (can't heal self with LMB). Classic HealBot never breaks because its buttons are TAINTED and rebound every frame. Fix: for every shown secure child we place a TAINTED click button (`HealBot_SecureBarTemplate`, Blizzard's trusted `SecureUnitButton_OnClick`) exactly over it, copy the child's current `unit` onto it, and rebind it EVERY tick -- allowed in combat because the overlay is tainted. The protected child becomes a pure layout/roster oracle (still drives positions + the unit list); the overlay (level 26, parented to UIParent above the header's children) is the frame the mouse actually hits and casts from. Overlays use a distinct id range (5000+/5200+) so their `hbAttribsMinReset` cache never collides with the protected children bound by `BindAllVisible` at login. `USE_OVERLAY=true` is the flag; set it false to fall back to the old protected-child binding. Target cell needs no overlay -- `targetBtn` is already a tainted standalone button. New frames = FULL re-login to test. Repo only, NOT deployed to live. |
| `6d51ae0` | v175 | Remove the temporary login diagnostics (`TESTDIAG`) added in v174. The combat-login fix is confirmed working in-game: on a relog INTO an active raid fight the panel appears immediately and all children bind (login log showed `PLAYER_ENTERING_WORLD lockdown=nil raid=5 party=4 bound=10` -- lockdown still OFF at that event, roster already populated, 10 buttons bound synchronously). Function-only -- /reload. |
| `f72dfae` | v174 | **Bind the secure children synchronously at enable + on roster events (fixes dead clicks on a combat-login).** v173 made the panel APPEAR on a combat-login, but the clicks did nothing: the click attributes (`SetAttribute("type1"/"spell1")`) were only applied in `UpdaterTick` via OnUpdate, and OnUpdate does not fire during the loading screen -- by the first tick the lockdown is on and `SetAttribute` on the protected header children is silently blocked. Added `BindAllVisible()` (binds every shown group/pet/target child in one pass, idempotent via BindClicks' per-unit cache): called synchronously in `EnablePanelNow` after Show, AND on `RAID_ROSTER_UPDATE`/`PARTY_MEMBERS_CHANGED` while `not boundOnce` (the roster is usually EMPTY at VARIABLES_LOADED, so the children only exist once the roster arrives -- this event pass binds them while the lockdown is still off). Events DO fire during login (unlike OnUpdate), so this is the only pre-lockdown chance to bind. |
| `a5bf51d` | v173 | **Enable the panel synchronously at `VARIABLES_LOADED` (fixes the combat-login showing the classic panel).** The old auto-enable waited 2.0s in an OnUpdate timer. OnUpdate does not fire during the loading screen, so the wait only started counting AFTER login finished -- by which time the combat lockdown (this client persists combat across a relog) was already on, `Toggle` deferred to `pendingEnable`, and the classic panel showed until combat ended. Now we call `HealBot_SecurePanel_Toggle()` SYNCHRONOUSLY inside our `VARIABLES_LOADED` handler (the same moment HealBot binds its own buttons, before any lockdown), gated on `HealBot_Loaded` (set synchronously in HealBot's own VARIABLES_LOADED handler, which runs first because our file loads after HealBot.xml). A `PLAYER_ENTERING_WORLD` retry + short OnUpdate are kept as safety nets; if lockdown somehow IS on, `Toggle` still queues via `pendingEnable`. **Why this (not XML migration):** the Sirus client ships the full modern secure framework, but every attribute-setting path from tainted code is combat-blocked (`SecureHandlers.lua` `API_OnAttributeChanged` hard-errors on `InCombatLockdown()`; state drivers route through a Blizzard secure frame; the restricted env has no `_G`). So bind attributes can ONLY be set before lockdown -- enabling at VARIABLES_LOADED is the earliest possible moment. Function-only -- /reload. |
| `ffe767e` | v172 | **Dead friendlies dim by RESURRECTION range, not heal range.** v171 made dead friendlies always bright, but a far-away corpse should still fade. Now a dead friendly is judged by `HBSD.InResRange`: bright when the res spell reaches them (or range is unknown), dimmed only when confirmed too far to res. So a body next to you reads as "ress me", a distant corpse fades. Function-only -- /reload. |
| `11f0e42` | v171 | **Don't dim dead friendlies.** A dead group member was faded as "out of reach" because a heal spell can't land on a corpse (`IsSpellInRange` 0/nil) -- but a dead friendly is a valid RESURRECTION target, not an unreachable one. `SyncVisual` now clears the dim flag when `UnitIsDeadOrGhost(unit)` and not enemy, so bodies stay bright (with the existing red/green res name) so you can see who to res. Function-only change -- /reload is enough. |
| `fa125c4` | v170 | **Vehicle swap via `toggleForVehicle` (the user's original "replace in-place" idea).** A possessing member's bar was DROPPED from the group grid (the secure template hides a vehicle member's plain button), leaving 4 of 5 bars. Fix uses the client's native mechanism: set `toggleForVehicle=true` on each group child (in `initialConfigFunction` for new children + a guarded per-tick pass for existing ones). When `UnitHasVehicleUI(raidN)` is true, the client's own `SecureButton_GetModifiedUnit` remaps the secure click to `raidpetN` (player->pet), so the bar heals the NPC. `HBSD.DisplayUnit` mirrors the same remap for the tainted visual layer (name/HP/auras read from the NPC token), so the bar shows the NPC and never drops out. The pet column now GUID-dedups against the group grid (`UpdatePets` receives `groupGUIDs`), so an NPC already shown as a swapped bar is not drawn twice; during a full possession this leaves only the player's own pet. Self-bar keeps the real player's name (`rawUnit=="player"` check). |
| `6cffe79` | v169 | **Pet column migrated to a trusted `SecureRaidPetHeaderTemplate` (the agreed XML/secure migration).** The old pets column was a pool of standalone `SecureUnitButtonTemplate` buttons each anchored to its own tainted frame; in combat you cannot move those frames or `SetAttribute("unit")` the buttons, so when possession NPCs appeared/died mid-fight the slots froze -> holes + missing bars. Replaced with Blizzard's own `SecureGroupPetHeader` (`SecureRaidPetHeaderTemplate`), whose secure update lists every existing `raidpetN`/`partypetN` token and reflows on `PARTY_MEMBERS_CHANGED` EVEN IN COMBAT. The header is anchored to a single tainted `tailAnchor` (set once out of combat) and the target to the header's BOTTOM via live anchors, so the whole tail tracks the grid with no protected calls. Removed `petBtns`/`petAnchors`/`PETPOOL`/`BindPetUnit`/`AnchorGridWithTail`/`AnchorAfterGrid`; `UpdatePets` now enumerates `petHeader:GetAttribute("childN")` and draws visuals from a separate `visual.petvb` pool. **Requires a full re-login (new frames), not just /reload.** |

> NOTE: v138..v145 were each bumped/deployed/tested incrementally but committed
> together as `8bd7a54` (the live game folder had been running stale code until
> this session - see the deploy gotcha below).

---

### Tail (pets/target) combat anchoring saga (v149 -> v157) - RESOLVED
The tail (pets column + target cell) sits to the RIGHT of the group grid. Its
position must track the grid's right edge, but `SetPoint` on the secure tail
buttons is PROTECTED in combat, and the grid widens mid-fight as members appear.
Failed attempts:
- v149: one movable `tailAnchor` for the FIRST block only; the rest chained via
  `SetPoint` (still blocked in combat) -> re-shown buttons kept stale anchors.
- v154: give EVERY tail slot its own tainted positioning frame; `PositionTailAnchor`
  moves every frame each tick (moving a non-secure frame is never protected).
- v156: the per-tick layout stepped each slot by only the GAP, forgetting the bar
  HEIGHT -> overlap. Fix: advance by `d.h + gap`.
- v157 (FINAL): anchor each tail frame to the FIRST HEADER (`fh`) with a
  per-tick-recomputed `tailX`/`yOff` (reads secure geometry, SetPoint on the
  non-secure frame). Because they're anchored to the header, the tail RIDES the
  panel when dragged - absolute UIParent coords (v154-156) did not.
Key rule: read secure geometry freely; move/anchor NON-secure frames any time;
never `SetPoint` the secure buttons in combat.

### Tooltip anchoring (v151/v152)
`HealBot_Config.TooltipPos`: 1=corner, 2=left, 3=right, 4=above, 5=below,
6=cursor. For 2..5, `AnchorTipPanel` anchors HealBot's tooltip to the whole-panel
bounding box (`PanelRect` = handle+headers+tail), matching classic. The vanilla
`GameTooltip` stays bar-anchored (v152) - panel-anchoring both made them overlap.

### Out-of-range dimming (v155 -> v160 -> v163) - RESOLVED
`HealBot_UnitInRange` returns 1/0/-1 but COLLAPSES `IsSpellInRange==nil` (spell
can't target this unit) into "out of range". For a non-healable NPC that's always
"out of range" -> false dim. v160: `HBSD.TargetInRange` uses `IsSpellInRange`
directly and dims ONLY on 0 (castable but too far); nil -> unknown -> bright.
Also `-1` (far AND not visible) is treated as out-of-range for group members.
v163 (regression fix): on 3.3.5 `IsSpellInRange` returns **nil** (not 0) for a
RAID/PARTY member who is too far to be loaded on the client (off-screen / across
the map). v160's "nil -> bright" made those distant group members look healable.
`HBSD.ShouldDimUnit(unit)` = dim when `IsSpellInRange==0` (any friendly) OR when
it's nil AND `UnitInRaid(unit)`/`UnitInParty(unit)` (a real group member who's
unreachable). A non-group friendly NPC (also nil) still stays bright, so the v160
NPC-target fix is preserved. `SyncVisual` calls `ShouldDimUnit`.

### Secure UI taint / ClearAllPoints error (OPEN -> Priority 1)
In a 25-man raid the chat showed "Ошибка интерфейсной операции, вызванная
модификацией: HealBot. HealBot_SecurePanel ... ClearAllPoints()". All OUR secure
anchoring paths (PositionFromConfig, AnchorHeaderToHandle/Stack, AnchorFullGrid,
RebuildHeaders, the roster-change relayout) ARE `safe`-guarded by
`InCombatLockdown()`, and `PositionTailAnchor` only moves NON-secure tainted
frames (never protected). `HealBot_Tooltip` is a plain Frame, so tooltip
anchoring is not the source. The error is HealBot's own tainted code calling
`ClearAllPoints` on a secure frame in a protected context -- the same root as the
deferred **Priority 1** (secure headers not XML-declared, so the panel isn't
trusted). Not yet fixed; needs the XML-declaration work.

### Secure UI taint / ClearAllPoints error (v166) - RESOLVED (for our frame)
The `/hbsecdbg` aura-dump log captured the error verbatim:
`Ошибка интерфейсной операции... HealBot, HealBot_SecurePanelPetAnchor1:ClearAllPoints()`.
It names OUR tainted-looking anchor frame. Root cause: a secure pet/target
button (`SecureUnitButtonTemplate`) is anchored to `petAnchors[i]`, and
**anchoring a secure frame to a frame makes that frame protected too**. So
`PositionTailAnchor`'s per-tick `ClearAllPoints`/`SetPoint` on the anchors errors
in combat. The tail could never move in combat anyway (secure button position is
locked), so it had been silently frozen at its last out-of-combat position -- the
per-tick calls only produced error spam. v166 guards `PositionTailAnchor` with
`InCombatLockdown()`. NOTE: this is a DIFFERENT, now-fixed taint than the still-
open Priority 1 (HealBot's own code touching the un-XML-declared headers).

### Possession aura ground truth (from the /hbsecdbg aura dump) - CONFIRMED
The mini-game debuff **`Примерзание`** (freeze, -30% move speed) and the
`Снежное вдохновение` buff live on the **NPC/pet tokens** (`pet`, `partypetN`,
`raidpetN`), NOT on the player tokens (`raidN`/`player`). Player tokens carry
only their own class buffs + server auras (VIP/Премиум/Орда/Созвездие...). So
icons-on-pet-tokens-only is the CORRECT design; v164's player-token icons were
pure noise (reverted). `ScanAllAuras`/`ScanHarmfulAuras` DO read `Примерзание`
from the pet token (it appears in the dump), so the debuff should render on the
pet bar -- if it shows as timer/stack-only with no icon, the issue is the
TEXTURE for that aura on the pet token, not the scan.

### Blank pet/NPC aura icons = permanent-aura alpha bug (v168) - RESOLVED
The `/hbsecdbg` aura dump (which now prints `tex=`/`hb=` per aura) settled it:
`Примерзание` returns a REAL texture from `UnitAura` (`Spell_Frost_ArcticWinds`),
so it was NOT a missing-texture problem (v167's guess was wrong; `hb=-` shows
HealBot knows none of these custom auras, so its cache is no help). The actual
bug: `LayoutIcons` did `SetAlpha(HealBot_HoT_AlphaValue(item.sec))`, and that
HealBot helper returns **0 for `sec<0`**. In HealBot `sec<0` means an expired
HoT, but our direct aura scan uses `sec = -1` for auras with **no expiration
time** = permanent auras. So permanent debuffs (the freeze) drew at alpha 0:
invisible icon AND (correctly) no timer. Fix: only fade in the 0..6s window;
`sec<0` (permanent) renders at full alpha. NOTE: the Sirus client's own raid
frames (`_Sirus/Interface/FrameXML/CompactUnitFrame.lua`) read the icon the same
way we do (`UnitAura` 3rd return -> `SetTexture(icon)`), confirming the texture
was always available.

### Pet count < alive NPCs (OPEN)
`/hbsecdbg` showed `pets=3` while 5 NPCs were alive. `UpdatePets` only
`Show()`/`BindPetUnit` (SetAttribute) pet buttons when `safe and sig ~= lastPetSig`
-- both Show and SetAttribute are PROTECTED in combat, so pet tokens that appear
mid-fight (possession starts in combat, NPCs respawn) can't be shown until the
next out-of-combat window. Needs a design that pre-binds/pre-shows the pet pool
out of combat (bind all PETPOOL slots to their tokens once, toggle only the
tainted visual per tick) so new tokens appear without a protected call.

### HoT icons on player death (v155)
On 3.3.5 a DEAD player stops receiving other units' aura data, so `UnitAura`
returns nothing and the live texture lookup fails -> timer/stack render but the
icon blanks. `HBSD.LiveAuraTex` now caches each aura's texture by name while
readable and reuses it when the live query fails.

### FPS drop in raids / possession (v161 -> v162) - ADDRESSED
The updater is throttled to 10Hz (`self.t < 0.1`), but per bar per tick the
visual layer asked for *each icon's* texture AND stack count, and each lookup
rescanned the unit's full aura list -> O(icons x auras) `UnitAura` calls/sec
(100k+ in a raid). Fix: `HBSD.AuraSnapshot(unit)` does ONE `UnitAura` scan per
unit per 0.1s and builds a name→{tex,count,harmful,dispelType,expTime} lookup.
v161 pointed `AuraStacks`/`LiveAuraTex` at it; v162 also pointed the aura
*scanners* (`ScanDispellables`/`ScanHarmfulAuras`/`ScanAllAuras`) at it, which
removes the extra full scans (biggest win in the possession fight where many
NPC tokens each get scanned). v162 also caches the secure button's geometry in
`SyncVisual` and only re-anchors the visual frame when it actually moved, so
the bar's visual subtree isn't re-laid-out 10x/sec.
**If FPS still drops:** next candidates are the `guard` OnUpdate which calls
`UpdateTooltip()` EVERY frame (unthrottled), `FitName`/`GetStringWidth` cost,
and lowering the updater below 10Hz in large raids.

---

## 6. Remaining work

### Priority 1 - XML-declare the secure headers (BLOCKS deleting the classic panel)
Declare the secure headers in XML with `hidden="false"` so the panel appears even
on a login directly into combat. Defer all attribute config to out-of-combat.
WITHOUT this, the classic panel cannot be deleted - on a combat login the new
panel cannot `Show()`.

**NOT STARTED - do a safe spike first (one header only), do NOT do the full move
in one shot. Nuances learned from the Sirus client (_Sirus/FrameXML, verified):**
- Blizzard's own `SecureRaidGroupHeaderTemplate` / `SecureGroupHeaderTemplate` are
  declared `hidden="true"` (see `_Sirus/Interface/FrameXML/SecureGroupHeaders.xml`).
  Blizzard does NOT show them from XML - its trusted secure code shows/positions
  them. So "declare in XML" alone is NOT enough; the frame must also be SHOWN and
  have its layout attributes present at OnShow.
- The XML trick works for the classic HealBot because its bars are ORDINARY
  (non-secure) XML frames with `hidden="false"` - XML visibility is not a protected
  call. A secure header is different: it needs attributes (`showRaid`, `template`,
  `groupFilter`, `initialConfigFunction`, `unitsPerColumn`, spacing) present so its
  `OnShow` -> `SecureGroupHeader_Update` lays out children.
- Our layout attrs are DYNAMIC (set from Lua, differ for flat vs subgroup mode, and
  `initialConfigFunction` is a Lua closure). To show from XML in combat you must give
  the header enough static attrs in the XML `<Attributes>` block to self-layout, then
  refine out-of-combat. The `template` attr must point at a TRUSTED template
  (`SecureUnitButtonTemplate`) or a template declared in OUR XML that inherits it -
  a tainted template taints OnClick and breaks combat casting (this was the whole
  v13-v16 saga; do not regress it).
- Risk: this touches the click-cast path that took many sessions to get right. Test
  ONLY with a FULL re-login (XML is not picked up by /reload). Keep the spike behind
  the existing `enabled` flag so a failure can't brick the working panel.
- Suggested spike: declare ONE named secure header in HealBot_Action.xml with
  `hidden="false"` + minimal attrs (`showRaid=true`, `template="SecureUnitButtonTemplate"`,
  `namePrefix`), relogin INTO combat, and confirm its children appear and cast. Only
  then extend to the pool + pet/target buttons.

### Priority 2 - per-unit possession swap
`veh=` is confirmed, but blocked by combat-lock (see section 4). Possible path:
secure hooks / pre-setting `unit` out of combat. Needs a separate design.

### Backlog / polish
- Tank/MA exclusive marker split.
- Wire font size to skin settings (the class icon currently scales from the name
  font size).
- Tune aura icon size/position in dense layouts (don't cover the HP text).
- Remove `/hbsecdbg` and the possession probe once everything is stable.

---

## 7. Function map in `HealBot_SecurePanel.lua` (approx line landmarks)

- `21` VERSION; `28-59` module state (`header`,`headers`,`HEADERS` pool POOL=9,
  `labels`,`handle`,`targetBtn`,`PETPOOL=20`,`petBtns`,`MAX=40`,`possessSwap`)
- `67` `HBSD_IsPossessing`
- `~206-266` `HBSD.*` aliases (after the refactor)
- `285-307` `ownRes`/`RES_SPELL_IDS`; `HBSD_BeingRessd`
- `322` `SyncVisual` (dead-name coloring ~715-730; `FitName` calls ~700,765)
- `635` `SyncIcons`; `~510-634` `LayoutIcons`; `RenderDispellables`
- `763` `BindClicks`; `ApplyResBind`; `RES_ATTRS`
- `873` `SkinDims`; `898` `ConfigureHeader`; `999` `RebuildHeaders`
- `1146` `AnchorGridWithTail` (tail past real right edge - v133)
- `1722` `UpdateTargetCell`; `1755` `CollectPetUnits` (GUID dedup);
  `1801` `UpdatePets`; `1847` `AnchorFullGrid` (pets first, target LAST)
- `~1892` `UpdaterTick` (`gridSig` includes dims.w/h - v132; `wantSwap=false`)
- `2432` `EnablePanelNow`; `2460` `DisablePanelNow`; `guard` OnUpdate
  (`pendingEnable`); `HealBot_SecurePanel_Toggle` (combat queue);
  `HealBot_SecurePanel_Diag` (`/hbsecdbg`, possession probe + `[HBSP swap]`)

> Line numbers are approximate and shift after edits - search by function name.
