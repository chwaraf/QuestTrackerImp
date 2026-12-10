--[[--------------------------------------------------------------------------
    QuestTrackerImp - Core.lua   v2.1.3

    Controls the Blizzard objective/quest tracker, permanently.

    ------------------------------------------------------------------------
    MODES  (Options > AddOns > QuestTrackerImp, or /qti c|u|m|h)
    ------------------------------------------------------------------------

    collapse  (DEFAULT - rolled up)
        Rolled up at login, on zoning and when the mode is (re)selected.
        Blizzard's own + always works natively -- click it and it stays open
        until you click it again (or zone). The addon never fights a click.

    expanded  (unrolled)
        Stays expanded (unrolled) across login/reload/zoning. Clicking the
        arrow to fold it is honored until the next login/zone.

    minimize
        A small square drawn around Blizzard's OWN + button. No extra button
        is added. The stock header keeps its normal look (v2.1.0 never
        restyles Blizzard's header -- that tainted the tracker); clicking +
        unrolls it natively and it stays unrolled until you click again.

    hide
        Never visible. The tracker's module feed is disconnected so no
        quests, scenario bar, widgets or achievements render, and the
        tracker chimes are muted (toggleable).

    ------------------------------------------------------------------------
    COMMANDS  (short forms)
    ------------------------------------------------------------------------
      /qti            status + help
      /qti c          collapse (rolled) - default
      /qti u          unroll (always expanded)
      /qti m          minimize to Blizzard's + button
      /qti h          hide completely
      /qti options    open the Settings panel
      /qti sound      toggle muting tracker chimes in hide mode
      /qti reset      restore the stock tracker + defaults
      /qti debug      print which client API path is in use
      /qtf  /questtrackerforever /questtrackerimp   also work (aliases)

    API for macros / other addons:
      QuestTrackerImp.SetMode("collapse"|"expanded"|"minimize"|"hide")
      QuestTrackerImp.OpenOptions()
--------------------------------------------------------------------------]]

local VALID_MODES = {
	collapse = true,
	expanded = true,
	minimize = true,
	hide     = true,
}

-- Short aliases -> mode
local MODE_ALIASES = {
	c        = "collapse", collapse = "collapse", collapsed = "collapse",
	roll     = "collapse", rolled = "collapse",
	u        = "expanded", expanded = "expanded", unroll = "expanded",
	unrolled = "expanded", open = "expanded", expand = "expanded",
	m        = "minimize", min = "minimize", minimize = "minimize",
	minimized = "minimize", show = "minimize",
	h        = "hide",     hide = "hide",     hidden = "hide",
}

local TEX_PLUS      = "Interface\\Buttons\\UI-PlusButton-UP"
local TEX_PLUS_DOWN = "Interface\\Buttons\\UI-PlusButton-DOWN"
local TEX_HIGHLIGHT = "Interface\\Buttons\\UI-PlusButton-Hilight"

local BLOCKED_CHAT_THROTTLE = 15 -- seconds between "tracker is hidden" chat notes
local HEADER_CLICK_WINDOW   = 0.5 -- window after an arrow press in which a state change counts as "manual"

local state = {
	hooked        = false, -- modern collapse hooks installed
	managerOff    = false, -- ObjectiveTrackerManager module feed switched off
	manualExpand  = false, -- the player asked to open the tracker; we don't fight it
	headerPressed = -10,   -- GetTime() of the last arrow press
	mawGuardInstalled = false, -- ShouldShowMawBuffs wrapped (12.1 aura-throw fix)
	lastHeaderStyleWanted = nil, -- last value we wrote to the header (nil = never)
	instanceHideNoticeShown = false, -- chat note for minimize-hidden-in-instance
	lastStateChangeAt = -100,  -- GetTime() of the last SetCollapsed (any source)
	blockedChatAt = 0,
	legacyButton  = nil,   -- fallback "+" for very old clients without a header
	-- options UI
	optionsBuilt    = false,
	optionsCategory = nil,
	optionsLegacy   = nil,
	optionRadios    = {},
	optionSound     = nil,
}

-- ############################################################################
-- # Saved variables
-- ############################################################################

QuestTrackerImpDB = QuestTrackerImpDB or {}

local defaults = {
	mode      = "collapse", -- "collapse" | "expanded" | "minimize" | "hide"
	hideSound = true,       -- mute the tracker's notification chimes in hide mode
}

-- IMPORTANT: never cache the SavedVariables table in a long-lived local.
-- On some clients the saved file is executed AFTER this addon's Lua (or is
-- re-executed later), which replaces the global with a brand-new table. A
-- captured local would keep writing into the detached old table, so every
-- logout would save the OLD values -- and the chosen mode would appear to
-- "reset to default" after each /reload. Always read/write through the global.
local function B()
	return QuestTrackerImpDB
end

-- Called at login and at VARIABLES_LOADED: whatever table is current becomes
-- authoritative, and missing defaults are filled in place.
local function EnsureDB()
	if type(QuestTrackerImpDB) ~= "table" then
		QuestTrackerImpDB = {}
	end
	local db = QuestTrackerImpDB

	-- Migrate settings from the addon's previous name (QuestTrackerForever).
	if type(QuestTrackerForeverDB) == "table" then
		for key, value in pairs(QuestTrackerForeverDB) do
			if db[key] == nil then
				db[key] = value
			end
		end
	end

	for key, value in pairs(defaults) do
		if db[key] == nil then
			db[key] = value
		end
	end
	if not VALID_MODES[B().mode] then
		B().mode = defaults.mode
	end
	return db
end

EnsureDB()

-- ############################################################################
-- # Constants & state
-- ############################################################################

local origPlaySoundFile = PlaySoundFile

-- forward declarations
local RefreshMinimize
local SetMode
local BuildOptionsUI
local SyncOptionsUI
local ResetToDefaults

-- Queue a RefreshMinimize() to run just after the current call stack finishes.
-- Running it directly inside Blizzard's SetCollapsed keeps addon code (alpha,
-- frame creation) inside the secure/tainted call chain, which is what blew up
-- in instanced content. Deferring keeps Blizzard's path pristine.
local pendingRefresh = false
local function QueueRefresh()
	if pendingRefresh then
		return
	end
	pendingRefresh = true
	C_Timer.After(0, function()
		pendingRefresh = false
		-- resolved at call time; RefreshMinimize is a local assigned later
		if RefreshMinimize then
			RefreshMinimize()
		end
	end)
end

-- ############################################################################
-- # Helpers
-- ############################################################################

local function SafeCall(fn, ...)
	local ok, err = pcall(fn, ...)
	if not ok then
		geterrorhandler()(err)
	end
end

local function PrintChat(fmt, ...)
	if select("#", ...) > 0 then
		fmt = string.format(fmt, ...)
	end
	DEFAULT_CHAT_FRAME:AddMessage("|cff9482c9QuestTrackerImp|r: " .. fmt)
end

-- Is an old/duplicate copy of this addon (from before the rename) installed?
-- Two copies fight over the tracker and make the mode look "reset".
local function FindDuplicateInstalls()
	local found = {}

	if type(C_AddOns) == "table" and type(C_AddOns.GetNumAddOns) == "function" and type(C_AddOns.GetAddOnInfo) == "function" then
		for i = 1, C_AddOns.GetNumAddOns() do
			local name = C_AddOns.GetAddOnInfo(i)
			if type(name) == "string" and name ~= "QuestTrackerImp" and string.find(string.lower(name), "questtracker", 1, true) then
				table.insert(found, name)
			end
		end
	elseif type(GetNumAddOns) == "function" and type(GetAddOnInfo) == "function" then
		for i = 1, GetNumAddOns() do
			local name = GetAddOnInfo(i)
			if type(name) == "string" and name ~= "QuestTrackerImp" and string.find(string.lower(name), "questtracker", 1, true) then
				table.insert(found, name)
			end
		end
	end

	-- The old build exposed this API table.
	if type(_G.QuestTrackerForever) == "table" then
		table.insert(found, "QuestTrackerForever (old build)")
	end

	return found
end

local function GetTracker()
	if type(ObjectiveTrackerFrame) == "table" then
		return ObjectiveTrackerFrame
	end
	if ObjectiveTrackerFrameRef and ObjectiveTrackerFrameRef.GetObject then
		return ObjectiveTrackerFrameRef:GetObject()
	end
	return nil
end

local function HasModernAPI(tracker)
	return type(tracker) == "table"
		and type(tracker.SetCollapsed) == "function"
		and type(tracker.IsCollapsed) == "function"
end

local function InEditMode()
	return type(C_EditMode) == "table" and C_EditMode.IsInEditMode and C_EditMode.IsInEditMode()
end

local function InCombat()
	return InCombatLockdown and InCombatLockdown() or false
end

-- 12.1+: true in instanced content (BGs, arenas, dungeons, raids). There the
-- client treats auras as SECRET for tainted code, and ANY addon write on the
-- tracker's header/state taints the shared update path into the unguarded
-- ShouldShowMawBuffs aura read. Minimize mode therefore stands down there and
-- shows the ordinary header instead (Blizzard's + still works natively).
local function AurasAreSecret()
	local C_SecretsAPI = _G.C_Secrets
	if type(C_SecretsAPI) == "table" and type(C_SecretsAPI.ShouldAurasBeSecret) == "function" then
		local ok, secret = pcall(C_SecretsAPI.ShouldAurasBeSecret)
		return ok and secret and true or false
	end
	return false
end

-- ############################################################################
-- # Sound muting -- active only in hide mode with "sound" enabled
-- ############################################################################

local function IsSoundMutedNow()
	return B().mode == "hide" and B().hideSound and not InCombat()
end

local function IsTrackerSoundFile(file)
	if not file or file == "" then
		return true -- the tracker chimes pass an empty sound file
	end
	return string.find(file, "Objectives", 1, true)
		or string.find(file, "objective", 1, true)
		or string.find(file, "QuestTimer", 1, true)
end

-- The tracker plays its chimes via PlaySoundFile(CreateSoundFile(data), channel).
-- While hidden we swallow those calls; everything else passes through untouched.
PlaySoundFile = function(sound, channel, ...)
	if type(sound) == "table" and IsSoundMutedNow() then
		local file = sound.GetSoundFile and select(1, sound:GetSoundFile())
		if IsTrackerSoundFile(file) then
			if sound.SetSoundFile then
				sound:SetSoundFile("")
			end
			if sound.Stop then
				sound:Stop()
			end
			return
		end
	end
	return origPlaySoundFile(sound, channel, ...)
end

-- ############################################################################
-- # Collapse / expand primitives
-- #
-- # TAINT MODEL (v2.1.0), learned the hard way over three rounds of BG errors:
-- #   * There is NO addon-side way to collapse the tracker without tainting
-- #     the secure header path. Writing isCollapsed directly, calling
-- #     SetCollapsed, and Button:Click() (which runs OnClick with our addon
-- #     on the stack) all leave the same taint. The in-game stack proves it:
-- #     SetCollapsed -> Update -> ShouldShowMawBuffs -> GetAuraDataByIndex.
-- #   * Therefore we do two things instead:
-- #       1. state changes are rare and mode-owned (login, zone, mode switch)
-- #          and go through the same plain API Blizzard uses;
-- #       2. ShouldShowMawBuffs is guarded (see InstallShouldShowMawBuffsGuard)
-- #          so the 12.1 unguarded-aura-read throw cannot escape into the
-- #          tracker update -- the community-standard fix (Aurora, KkthnxUI,
-- #          RealUI) and what Blizzard themselves shipped in 12.1.7.
-- #   * Blizzard's header is never restyled or written to (that was the other
-- #     confirmed taint source, per KkthnxUI's tracker-taint write-up).
-- ############################################################################

local function IsCollapsed(tracker)
	if HasModernAPI(tracker) then
		return tracker:IsCollapsed()
	end
	if tracker and tracker.collapsed ~= nil then
		return tracker.collapsed
	end
	if questsAreCollapsed ~= nil then
		return questsAreCollapsed
	end
	return false
end

-- Legacy (pre-container) clients: the collapse functions are plain addon-visible
-- globals there; using them is the only way to control the tracker.
local function LegacyForceCollapse()
	local tracker = GetTracker()
	if type(ObjectiveTracker_Collapse) == "function" and not IsCollapsed(tracker) then
		if DBQuestLog and DBQuestLog.QuestLog and DBQuestLog.QuestLog.questsAreCollapsed ~= nil then
			DBQuestLog.QuestLog.questsAreCollapsed = true
		end
		SafeCall(ObjectiveTracker_Collapse)
	end
	QueueRefresh()
end

local function LegacyExpand()
	local tracker = GetTracker()
	if type(ObjectiveTracker_Expand) == "function" and IsCollapsed(tracker) then
		if DBQuestLog and DBQuestLog.QuestLog and DBQuestLog.QuestLog.questsAreCollapsed ~= nil then
			DBQuestLog.QuestLog.questsAreCollapsed = false
		end
		SafeCall(ObjectiveTracker_Expand)
	end
	QueueRefresh()
end

-- Change the tracker's collapse state ONLY when the mode itself needs it
-- (login, zone change, mode switch) -- never as a reaction to the player.
--
-- IMPORTANT (v2.1.0): Button:Click() does NOT create a secure context. It runs
-- Blizzard's OnClick with THIS addon on the call stack, so SetCollapsed wrote
-- isCollapsed "as QuestTrackerImp"; the field stayed tainted and Blizzard's
-- later collapse -> Update -> ShouldShowMawBuffs -> GetAuraDataByIndex path
-- threw in BGs ("Auras cannot be accessed when secret while tainted by ...").
-- There is no addon-side way to toggle the tracker without tainting it, so we
-- do the honest thing: use the plain API (identical taint), keep it rare and
-- mode-owned, and install ShouldShowMawBuffsGuard() below so the throw itself
-- can never happen. Everything that happens *after a player click* is left to
-- Blizzard -- we never re-collapse in response to the player.
local function ApplyCollapsedState(tracker, collapsed)
	if not HasModernAPI(tracker) then
		if collapsed then
			LegacyForceCollapse()
		else
			LegacyExpand()
		end
		return
	end
	if IsCollapsed(tracker) == collapsed then
		return
	end
	SafeCall(tracker.SetCollapsed, tracker, collapsed)
end

-- ############################################################################
-- # ShouldShowMawBuffs guard (the actual crash site)
-- #
-- # ScenarioObjectiveTracker:LayoutContents() -> ShouldShowMawBuffs() ->
-- # C_UnitAuras.GetAuraDataByIndex("player", 1, "MAW") is a Blizzard bug on
-- # 12.1: the aura read is unguarded and THROWS instead of returning nil when
-- # the call happens to be tainted while auras are secret (any addon code in
-- # the tracker's call path is enough -- even a /run macro reproduces it;
-- # WoWUIBugs #882). Blizzard only fixed it with 12.1.7, so on older 12.1
-- # clients we wrap the global exactly like Aurora/RealUI and KkthnxUI do:
-- # when C_Secrets says auras are secret to tainted code, answer false --
-- # the Maw/Torghast buff surface it gates is legacy content anyway.
-- #
-- # Cost, accepted knowingly: assigning this Blizzard global taints it for
-- # every later reader (Aurora documents the same trade-off). All of its
-- # readers (MawBuffsContainer update, scenario tracker layout) already sit
-- # inside the tainted tracker set, so nothing regresses; the alternative is
-- # an error that aborts the tracker update entirely.
-- ############################################################################

local MAW_GUARD_ERRS = {} -- signature -> count of unexpected errors already printed

local function ShouldShowMawBuffsGuard()
	local C_SecretsAPI = _G.C_Secrets
	if type(C_SecretsAPI) == "table" and type(C_SecretsAPI.ShouldAurasBeSecret) == "function" then
		-- true = auras are secret to tainted code right now (instanced play).
		local okSecret, secret = pcall(C_SecretsAPI.ShouldAurasBeSecret)
		if okSecret and secret then
			return false
		end
	end
	-- Also swallow the throw defensively (covers clients without C_Secrets,
	-- and races between the check and the aura read).
	local ok, result = pcall(origShouldShowMawBuffs)
	if ok then
		return result
	end
	local sig = tostring(result):sub(1, 96)
	if not MAW_GUARD_ERRS[sig] then
		MAW_GUARD_ERRS[sig] = 0
	end
	if MAW_GUARD_ERRS[sig] < 3 then
		MAW_GUARD_ERRS[sig] = MAW_GUARD_ERRS[sig] + 1
		PrintChat("|cffffd200Maw buffs check failed (Blizzard 12.1 bug, expected in instances):|r %s", sig)
	end
	return false
end

local function InstallShouldShowMawBuffsGuard()
	if state.mawGuardInstalled then
		return true
	end
	if type(_G.ShouldShowMawBuffs) ~= "function" or _G.ShouldShowMawBuffs == ShouldShowMawBuffsGuard then
		return false
	end
	origShouldShowMawBuffs = _G.ShouldShowMawBuffs
	_G.ShouldShowMawBuffs = ShouldShowMawBuffsGuard
	state.mawGuardInstalled = true
	return true
end

-- ############################################################################
-- # Watch Blizzard's collapse state -- read-only
-- ############################################################################

local function OnSetCollapsed(self, collapsed)
	if self ~= GetTracker() then
		return
	end
	-- Bookkeeping only (no writes to Blizzard state, no widget work here).
	state.lastRealCollapsed = collapsed
	state.lastStateChangeAt = GetTime() -- used to leave fresh player clicks alone
	state.manualExpand = not collapsed
	if collapsed then
		state.headerPressed = -10
	end
	QueueRefresh()
end

local function InstallHooks()
	local tracker = GetTracker()
	if not HasModernAPI(tracker) or state.hooked then
		return false
	end

	-- Post-hook: observes the state; changes nothing inside the secure call.
	hooksecurefunc(tracker, "SetCollapsed", OnSetCollapsed)

	state.hooked = true
	return true
end

-- ############################################################################
-- # Minimize visuals -- the REAL header minimize, edition-aware
-- #
-- # What "minimized" means: Blizzard's header bar + title hidden, only their
-- # native + left standing (no extra button, no cover frame -- by request).
-- #
-- # That requires writing alpha on Blizzard's header, which on 12.1 clients
-- # inside instances is exactly what taints the shared update path into the
-- # unguarded ShouldShowMawBuffs aura read. So the styling is:
-- #   * written ONLY when the wanted look changes (not on every refresh),
-- #   * SKIPPED in instanced content on clients where auras are secret --
-- #     there the stock header stays visible and the options panel explains it,
-- #   * paired with the ShouldShowMawBuffs guard, so even a late write cannot
-- #     surface as the BG aura error on this addon.
-- ############################################################################

local function SetHeaderMinimizedStyle(header, wanted)
	if not header then
		return
	end
	if state.lastHeaderStyleWanted == wanted then
		return -- already in this state; never rewrite on idle refreshes
	end
	state.lastHeaderStyleWanted = wanted

	if header.Text and header.Text.SetAlpha then
		SafeCall(header.Text.SetAlpha, header.Text, wanted and 0 or 1)
	end
	if header.Background and header.Background.SetAlpha then
		SafeCall(header.Background.SetAlpha, header.Background, wanted and 0 or 1)
	end
end

-- Forget the cached look (used when a write was skipped -- e.g. while the
-- tracker is hidden in an instance -- so the next refresh rewrites it).
local function InvalidateHeaderStyle()
	state.lastHeaderStyleWanted = nil
end

local DisableManagerFeed -- defined below (hide-mode section)

-- True when minimize mode must not style the header (instance on 12.1+).
local function MinimizeStandingDown()
	return AurasAreSecret()
end

-- Minimize mode inside instanced content, where the header can't be styled:
-- instead of showing the full bar, hide the tracker ENTIRELY (same proven
-- mechanism as hide mode -- feed disconnected + frame hidden), and restore the
-- minimized look when the player leaves the instance.
local function MinimizeHiddenHere()
	return B().mode == "minimize" and AurasAreSecret()
end

-- Hide the tracker the safe way: disconnect the module feed first, then hide.
local function HideTrackerNow(tracker)
	DisableManagerFeed()
	if state.legacyButton then
		state.legacyButton:Hide()
	end
	if tracker and tracker.IsShown and tracker:IsShown() and not InEditMode() then
		tracker:Hide()
	end
end

local function GetOrCreateLegacyButton(tracker)
	if state.legacyButton then
		return state.legacyButton
	end
	local icon = CreateFrame("Button", "QuestTrackerImpPlus", tracker)
	icon:SetSize(28, 28)
	icon:SetPoint("TOPRIGHT", tracker, "TOPRIGHT", -4, -4)
	icon:SetFrameStrata("TOOLTIP")
	icon:SetFrameLevel(tracker:GetFrameLevel() + 50)
	icon:SetNormalTexture(TEX_PLUS)
	icon:SetPushedTexture(TEX_PLUS_DOWN)
	icon:SetHighlightTexture(TEX_HIGHLIGHT, "ADD")
	icon:SetScript("OnClick", function()
		-- Legacy clients: expansion runs the game's own addon-visible function.
		LegacyExpand()
	end)
	icon:Hide()
	state.legacyButton = icon
	return icon
end

RefreshMinimize = function()
	local tracker = GetTracker()
	if not tracker then
		return
	end

	local header = tracker.Header
	local collapsed = IsCollapsed(tracker)

	-- Legacy clients: fallback "+" only.
	if not header then
		if B().mode ~= "minimize" or InEditMode() or not tracker:IsShown() then
			if state.legacyButton then
				state.legacyButton:Hide()
			end
			return
		end
		local icon = GetOrCreateLegacyButton(tracker)
		if collapsed then
			icon:Show()
		else
			icon:Hide()
		end
		return
	end

	-- In instances (secret auras) minimize mode hides the whole tracker and
	-- writes nothing on Blizzard's header at all.
	if MinimizeHiddenHere() then
		if state.legacyButton then
			state.legacyButton:Hide()
		end
		return
	end

	-- Minimized look: fade Blizzard's own bar/title, leave their + standing.
	local minimizeActive = (B().mode == "minimize") and not InEditMode() and tracker:IsShown()
	SetHeaderMinimizedStyle(header, minimizeActive and collapsed)
end

-- ############################################################################
-- # Hide mode: disconnect the tracker's module feed
-- ############################################################################

DisableManagerFeed = function()
	if type(ObjectiveTrackerManager) ~= "table" then
		return false
	end
	local manager = ObjectiveTrackerManager
	state.managerOff = true
	if manager.canAddModules == false then
		return true
	end
	SafeCall(function()
		manager:SetCanAddModules(false)
		manager:RemoveAllModules()
	end)
	return true
end

local function RestoreManagerFeed()
	if type(ObjectiveTrackerManager) ~= "table" or not state.managerOff then
		return
	end
	local manager = ObjectiveTrackerManager
	state.managerOff = false
	SafeCall(function()
		if manager.SetCanAddModules then
			manager:SetCanAddModules(true)
		end
		if manager.Init then
			manager:Init() -- re-registers the tracker container and all modules
		end
		if manager.UpdateAll then
			manager:UpdateAll()
		end
	end)
end

local function ShowBlockedChat()
	local now = GetTime()
	if now - state.blockedChatAt < BLOCKED_CHAT_THROTTLE then
		return
	end
	state.blockedChatAt = now
	PrintChat("The tracker is hidden. Use |cffffff00/qti m|r (or |cffffff00/qti reset|r) to get it back.")
end

-- ############################################################################
-- # Mode application
-- ############################################################################

local function ApplyMode()
	local tracker = GetTracker()
	if not tracker then
		return
	end

	InstallHooks()

	if InEditMode() then
		-- Let the player position the tracker freely while Edit Mode is active.
		QueueRefresh()
		return
	end

	if B().mode == "hide" then
		state.manualExpand = false
		HideTrackerNow(tracker)
		return
	end

	-- Minimize mode in an instance (auras secret): the header must not be
	-- styled, so show NOTHING instead of the full bar. The tracker reappears
	-- minimized as soon as the player is out of the instance.
	if MinimizeHiddenHere() then
		if not state.instanceHideNoticeShown then
			state.instanceHideNoticeShown = true
			PrintChat("Minimized mode hides the tracker in instanced content (the header can't be restyled there). It returns when you leave.")
		end
		InvalidateHeaderStyle()
		HideTrackerNow(tracker)
		return
	end
	state.instanceHideNoticeShown = false

	RestoreManagerFeed()

	if B().mode == "expanded" then
		-- Unrolled: open it once per session; after that, respect the
		-- player's manual folding until the next login.
		state.manualExpand = true
		if IsCollapsed(tracker) and not state.autoUnrolledThisSession then
			state.autoUnrolledThisSession = true
			if tracker.IsShown and not tracker:IsShown() then
				SafeCall(tracker.Show, tracker)
			end
			ApplyCollapsedState(tracker, false)
		end
		QueueRefresh()
		return
	end

	-- collapse / minimize: roll it up. Applied ONLY at login, zone changes and
	-- mode switches -- never in response to the player's own click (that fight
	-- was the "press + and it rolls back up" bug and the source of the taint).
	state.manualExpand = false
	-- Coming back from minimize-in-instance (or hide) the frame may still be
	-- hidden; collapse/minimize modes always show the tracker itself.
	if tracker.IsShown and not tracker:IsShown() then
		SafeCall(tracker.Show, tracker)
	end
	-- If the tracker was toggled within the last few seconds (the player just
	-- pressed + right after login/zoning, or a scenario folded it), leave it
	-- be: the scheduled apply must never undo a click the player can see.
	local justToggled = state.lastStateChangeAt and (GetTime() - state.lastStateChangeAt) < 2.5
	if not justToggled then
		ApplyCollapsedState(tracker, true)
	end
	QueueRefresh()
end

-- ############################################################################
-- # Login notice: one short green line telling the active mode
-- ############################################################################

local MODE_LABELS = {
	collapse = "Collapsed (rolled up)",
	expanded = "Unrolled (always expanded)",
	minimize = "Minimized to Blizzard's + button",
	hide     = "Hidden",
}

local noticeShown = false

local function PrintLoginNotice()
	if noticeShown then
		return
	end
	noticeShown = true
	local label = MODE_LABELS[B().mode] or B().mode
	DEFAULT_CHAT_FRAME:AddMessage("|cff33ff33QuestTrackerImp|r: |cff33ff33" .. label .. " mode active|r")
end

-- ############################################################################
-- # Events & watchdogs
-- ############################################################################

local eventFrame = CreateFrame("Frame", "QuestTrackerImpEventFrame")

local function ScheduleApply(delay, fn)
	local function run()
		(fn or ApplyMode)()
	end
	if C_Timer and C_Timer.After then
		C_Timer.After(delay, run)
	else
		run()
	end
end

eventFrame:SetScript("OnEvent", function(_, event, arg1)
	if event == "VARIABLES_LOADED" then
		-- On clients that execute SavedVariables late, the global table may
		-- have just been replaced; adopt whatever is current and re-apply.
		EnsureDB()
		ApplyMode()
		if SyncOptionsUI then
			SyncOptionsUI()
		end
		return
	end

	if event == "PLAYER_LOGIN" then
		InstallHooks()
		InstallShouldShowMawBuffsGuard()

		-- Make sure the mode we saved is the mode we run with.
		EnsureDB()

		ApplyMode()
		if BuildOptionsUI then
			BuildOptionsUI()
		end

		local duplicates = FindDuplicateInstalls()
		if #duplicates > 0 then
			PrintChat("|cffffd200Another copy of this addon is installed:|r %s", table.concat(duplicates, ", "))
			PrintChat("Two copies fight over the tracker and can reset your chosen mode. Delete the old folder from Interface\\AddOns.")
		end
	elseif event == "PLAYER_ENTERING_WORLD" then
		-- This also fires on zoning. Exactly ONE mode application per world
		-- entry (v2.1.0): the old 0.1s + 1s + 3s retries kept re-collapsing
		-- the tracker seconds after the player clicked + at login/zoning --
		-- the "press + and it auto-rolls again" bug.
		state.autoUnrolledThisSession = false -- each login/zone may re-unroll once
		ScheduleApply(0.5)
		ScheduleApply(0.6, PrintLoginNotice)
		if not state.optionsBuilt and BuildOptionsUI then
			ScheduleApply(2, BuildOptionsUI)
		end
	elseif event == "ADDON_LOADED" then
		if arg1 == "Blizzard_ObjectiveTracker" then
			ScheduleApply(0.2)
		elseif arg1 == "Blizzard_MawBuffs" then
			-- The guard must exist before the first scenario layout in an
			-- instance; install the moment the file is loaded.
			InstallShouldShowMawBuffsGuard()
		end
	elseif event == "EDIT_MODE_LAYOUTS_UPDATED" then
		ScheduleApply(0.2)
	elseif event == "PLAYER_REGEN_ENABLED" then
		if B().mode == "hide" then
			ScheduleApply(0.5)
		end
	end
end)

eventFrame:RegisterEvent("VARIABLES_LOADED")
eventFrame:RegisterEvent("PLAYER_LOGIN")
eventFrame:RegisterEvent("PLAYER_ENTERING_WORLD")
eventFrame:RegisterEvent("ADDON_LOADED")
eventFrame:RegisterEvent("EDIT_MODE_LAYOUTS_UPDATED")
-- ZONE_CHANGED_NEW_AREA fires alongside PLAYER_ENTERING_WORLD on every
-- zoning. The extra apply here used to land ~1s after you clicked Blizzard's +
-- (second part of the auto-roll bug), so it's dropped on modern clients; the
-- legacy handler below still uses it as its only zoning signal.
if not (type(ObjectiveTrackerFrame) == "table" and type(ObjectiveTrackerFrame.SetCollapsed) == "function") then
	eventFrame:RegisterEvent("ZONE_CHANGED_NEW_AREA")
end
eventFrame:RegisterEvent("PLAYER_REGEN_ENABLED")

-- Hide-mode guard: nothing may re-show the tracker behind our back.
local watchdog = CreateFrame("Frame", "QuestTrackerImpWatchdog")
local watchdogElapsed = 0
watchdog:SetScript("OnUpdate", function(_, delta)
	watchdogElapsed = watchdogElapsed + delta
	if watchdogElapsed < 0.25 then
		return
	end
	watchdogElapsed = 0
	if not (B().mode == "hide" or MinimizeHiddenHere()) then
		return
	end
	local tracker = GetTracker()
	if tracker and tracker.IsShown and tracker:IsShown() and not InEditMode() then
		tracker:Hide()
	end
end)

-- ############################################################################
-- # SetMode
-- ############################################################################

SetMode = function(raw)
	local key = string.lower(tostring(raw or ""))
	local mode = MODE_ALIASES[key] or (VALID_MODES[key] and key) or nil
	if not mode then
		PrintChat("Unknown mode |cffffd200%s|r. Use |cffffff00collapsed|r, |cffffff00unrolled|r, |cffffff00minimized|r or |cffffff00hidden|r.", key)
		return
	end
	if B().mode == mode and key ~= mode then
		-- still re-apply; cheap and fixes drift
	end
	B().mode = mode
	ApplyMode()
	if SyncOptionsUI then
		SyncOptionsUI()
	end
	PrintChat("Mode set to |cffffd200%s|r.", mode)
end

ResetToDefaults = function()
	B().mode = defaults.mode
	B().hideSound = defaults.hideSound
	state.manualExpand = false
	RestoreManagerFeed()
	local tracker = GetTracker()
	if tracker and tracker.Show then
		tracker:Show()
	end
	ApplyMode()
	if SyncOptionsUI then
		SyncOptionsUI()
	end
	PrintChat("Restored to defaults (collapsed).")
end

-- ############################################################################
-- # Options panel (Game Menu > Options > AddOns)
-- ############################################################################

local function OptionsLabel(container, text, y, small)
	local fs = container:CreateFontString(nil, "ARTWORK", small and "GameFontNormalSmall" or "GameFontHighlight")
	fs:SetPoint("TOPLEFT", 20, y)
	fs:SetWidth(540)
	fs:SetJustifyH("LEFT")
	fs:SetText(text)
	return fs
end

local function OptionsCheck(container, label, y, mode)
	local cb = CreateFrame("CheckButton", nil, container, "UICheckButtonTemplate")
	cb:SetPoint("TOPLEFT", 20, y)
	cb:SetSize(26, 26)
	local fs = cb.Text
	if not fs then
		fs = cb:CreateFontString(nil, "ARTWORK", "GameFontHighlight")
		fs:SetPoint("LEFT", cb, "RIGHT", 4, 0)
	end
	fs:SetText(label)
	if mode then
		cb.mode = mode
		cb:SetScript("OnClick", function()
			SetMode(mode)
		end)
		state.optionRadios[mode] = cb
	end
	return cb
end

local function BuildWidgets(container)
	local title = container:CreateFontString(nil, "ARTWORK", "GameFontNormalLarge")
	title:SetPoint("TOPLEFT", 16, -16)
	title:SetText("QuestTrackerImp")

	OptionsLabel(container,
		"How should the Blizzard objective/quest tracker behave?\nDefault: Collapsed (rolled up). Changes apply immediately.",
		-44)

	local y = -96
	OptionsCheck(container, "Collapsed (rolled up) - default", y, "collapse")
	y = y - 30
	OptionsCheck(container, "Unrolled (always expanded)", y, "expanded")
	y = y - 30
	OptionsCheck(container, "Minimized to Blizzard's + button", y, "minimize")
	y = y - 22
	local minimizeNote = OptionsLabel(container,
		"In battlegrounds, arenas, dungeons and raids, minimized hides the tracker entirely for now:\n"
		.. "12.1 doesn't allow restyling the header there (secret-aura taint bug). It comes back minimized",
		y, true)
	local minimizeNote2 = OptionsLabel(container,
		"when you leave the instance. /qti c or /qti u also work inside instances.",
		y - 11, true)
	if minimizeNote2.SetTextColor then
		minimizeNote2:SetTextColor(0.75, 0.75, 0.75)
	end
	if minimizeNote.SetTextColor then
		minimizeNote:SetTextColor(0.75, 0.75, 0.75)
	end
	y = y - 52
	OptionsCheck(container, "Hidden completely", y, "hide")

	y = y - 40
	state.optionSound = OptionsCheck(container, "Mute tracker chimes while hidden", y)
	state.optionSound:SetScript("OnClick", function(selfb)
		B().hideSound = selfb:GetChecked() and true or false
	end)

	local reset = CreateFrame("Button", nil, container, "UIPanelButtonTemplate")
	reset:SetSize(170, 22)
	reset:SetPoint("TOPLEFT", 20, y - 44)
	reset:SetText("Reset to defaults")
	reset:SetScript("OnClick", function()
		ResetToDefaults()
	end)

	OptionsLabel(container,
		"Slash: /qti c (collapse)  |  /qti u (unroll)  |  /qti m (minimize)  |  /qti h (hide)  |  /qti options",
		y - 80, true)

	container:SetScript("OnShow", function()
		if SyncOptionsUI then
			SyncOptionsUI()
		end
	end)
end

SyncOptionsUI = function()
	for mode, cb in pairs(state.optionRadios) do
		cb:SetChecked(B().mode == mode)
	end
	if state.optionSound then
		state.optionSound:SetChecked(B().hideSound and true or false)
	end
end

BuildOptionsUI = function()
	if state.optionsBuilt then
		return
	end

	local hasSettings = type(Settings) == "table"
		and type(Settings.RegisterCanvasLayoutCategory) == "function"
		and type(Settings.RegisterAddOnCategory) == "function"
	local hasLegacy = type(InterfaceOptions_AddCategory) == "function"

	if not hasSettings and not hasLegacy then
		return
	end

	state.optionsBuilt = true

	local canvas = CreateFrame("Frame")
	if canvas.SetSize then
		canvas:SetSize(640, 440)
	end
	BuildWidgets(canvas)

	if hasSettings then
		local ok, category = pcall(Settings.RegisterCanvasLayoutCategory, canvas, "QuestTrackerImp")
		if ok and category then
			pcall(Settings.RegisterAddOnCategory, category)
			state.optionsCategory = category
			SyncOptionsUI()
			return
		end
	end

	if hasLegacy then
		canvas.name = "QuestTrackerImp"
		pcall(InterfaceOptions_AddCategory, canvas)
		state.optionsLegacy = canvas
		SyncOptionsUI()
	end
end

local function OpenOptions()
	if state.optionsCategory and type(Settings) == "table" and Settings.OpenToCategory then
		local category = state.optionsCategory
		local id = category.GetID and category:GetID() or category.ID
		local ok = pcall(Settings.OpenToCategory, id or category)
		if ok then
			return
		end
	end
	if state.optionsLegacy and type(InterfaceOptionsFrame_OpenToCategory) == "function" then
		InterfaceOptionsFrame_OpenToCategory(state.optionsLegacy)
		InterfaceOptionsFrame_OpenToCategory(state.optionsLegacy)
		return
	end
	if not state.optionsBuilt and BuildOptionsUI then
		BuildOptionsUI()
		if state.optionsCategory or state.optionsLegacy then
			OpenOptions()
			return
		end
	end
	PrintChat("This client has no addon options panel; use |cffffff00/qti c|r, |cffffff00/qti u|r, |cffffff00/qti m|r, |cffffff00/qti h|r.")
end

-- ############################################################################
-- # Public API
-- ############################################################################

_G.QuestTrackerImp = {
	SetMode = function(m)
		SetMode(m)
	end,
	GetMode = function()
		return B().mode
	end,
	-- Taint-free: shown state is controlled by Blizzard's own arrow; these
	-- only refresh our visuals. (Kept for macro compatibility.)
	ExpandTemporarily = function()
		QueueRefresh()
	end,
	CollapseNow = function()
		LegacyForceCollapse()
	end,
	OpenOptions = function()
		OpenOptions()
	end,
	Collapse = function()
		SetMode("collapse")
	end,
	Unroll = function()
		SetMode("expanded")
	end,
	Minimize = function()
		SetMode("minimize")
	end,
	Hide = function()
		SetMode("hide")
	end,
}

-- ############################################################################
-- # Slash commands
-- ############################################################################

local function PrintStatus()
	PrintChat("mode = |cffffd200%s|r |cff808080(API: %s)|r",
		B().mode,
		state.hooked and "modern container" or (type(ObjectiveTracker_Collapse) == "function" and "legacy" or "unknown"))
	PrintChat("|cffffff00/qti c|r collapse  |cffffff00/qti u|r unroll  |cffffff00/qti m|r minimize  |cffffff00/qti h|r hide")
	PrintChat("|cffffff00/qti options|r settings  |cffffff00/qti sound|r %s  |cffffff00/qti reset|r  |cffffff00/qti debug|r",
		B().hideSound and "(chimes muted when hidden)" or "(chimes kept when hidden)")
end

local function OnSlashCommand(msg)
	msg = string.lower((msg or ""):match("^%s*(.-)%s*$") or "")
	local command, rest = msg:match("^(%S*)%s*(.*)$")

	if command == "" or command == "status" then
		PrintStatus()
	elseif command == "mode" then
		if rest == "" then
			PrintChat("Current mode: |cffffd200%s|r.", B().mode)
		else
			SetMode(rest)
		end
	elseif MODE_ALIASES[command] then
		SetMode(command)
	elseif command == "options" or command == "config" or command == "settings" then
		OpenOptions()
	elseif command == "sound" then
		B().hideSound = not B().hideSound
		if SyncOptionsUI then
			SyncOptionsUI()
		end
		PrintChat("Tracker chimes when hidden: |cffffd200%s|r.", B().hideSound and "muted" or "kept")
	elseif command == "reset" then
		ResetToDefaults()
	elseif command == "debug" then
		local tracker = GetTracker()
		local duplicates = FindDuplicateInstalls()
		PrintChat("mode=%s saved=%s hooked=%s managerOff=%s collapsed=%s editMode=%s",
			B().mode,
			tostring(QuestTrackerImpDB.mode),
			tostring(state.hooked),
			tostring(state.managerOff),
			tracker and tostring(IsCollapsed(tracker)) or "?",
			tostring(InEditMode()))
		PrintChat("duplicates=%s optionsBuilt=%s dbLive=%s",
			#duplicates > 0 and table.concat(duplicates, ", ") or "none",
			tostring(state.optionsBuilt),
			tostring(B() == _G.QuestTrackerImpDB))
	else
		PrintChat("Unknown command. Try |cffffff00/qti|r for status and help.")
	end
end

SLASH_QUESTTRACKERIMP1 = "/qti"
SLASH_QUESTTRACKERIMP2 = "/questtrackerimp"
SlashCmdList["QUESTTRACKERIMP"] = OnSlashCommand

-- Aliases from the addon's previous name (old macros keep working).
SLASH_QUESTTRACKERIMP3 = "/qtf"
SLASH_QUESTTRACKERIMP4 = "/questtrackerforever"
