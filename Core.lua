--[[--------------------------------------------------------------------------
    QuestTrackerImp - Core.lua   v2.2.9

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
        Blizzard's header bar and title fade out; only their OWN + remains.
        No extra button, no cover frame. Clicking + unrolls the tracker
        natively and it stays unrolled until you click again.
        In Battlegrounds/arenas/dungeons on 12.1 clients the header must not
        be restyled (it is the confirmed secret-aura taint path), so minimize
        hides the tracker there instead; it returns when you leave.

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
      /qti reset      restore the stock tracker + defaults
      /qti debug      extended state dump (use when something looks wrong)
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


local state = {
	hooked        = false, -- modern collapse hooks installed
	managerOff    = false, -- ObjectiveTrackerManager module feed switched off
	mawGuardInstalled = false, -- ShouldShowMawBuffs wrapped (12.1 aura-throw fix)
	mawGuardChecked = false, -- secret-aura probe reached a conclusion?
	mawGuardDemonstrated = false, -- probe: the original really throws when secret
	mawGuardViaDelegate = false, -- guard installed as a secure delegate, not a closure
	secureMechanism = nil, -- delegate | securecallfunction | direct (last SecureClientCall)
	driverHidden = false, -- visibility state driver currently hides the tracker
	alphaCovered = false, -- we forced tracker alpha to 0 (driver-pending cover)
	nativeAlpha = 1, -- tracker alpha to restore when un-covering
	pendingCollapse = nil, -- collapse state deferred until combat ends (secure click)
	lastHeaderStyleWanted = nil, -- last value we wrote to the header (nil = never)
	instanceHideNoticeShown = false, -- chat note for minimize-hidden-in-instance
	moduleList = nil, -- cached Blizzard tracker module list for feed restore
	headerDriftFixes = 0, -- times the minimized look had to be restored
	hiddenTicks = 0, -- consecutive watchdog ticks with the tracker hidden
	showRetries = 0, -- times we had to insist the tracker is shown
	hookedFuncs = nil, -- tracker methods at hook time (replacement detection)
	hideCulpritLogged = false, -- already named the addon that hides it
	weSetCollapsed = false, -- inside our own deliberate SetCollapsed call
	wantedCollapsed = nil, -- the value we asked for (conflict detection)
	conflictLogged = false, -- already warned about a fighting addon
	playerToggledAt = -100, -- GetTime() of the last PLAYER arrow click
	lastMouseDownAt = nil, -- GetTime() of the last mouse press (anywhere)
	applyRetries = 0,      -- retries until the chosen mode sticks
	playerWantsVisible = false, -- player unrolled it by hand: keep it visible
	legacyButton  = nil,   -- fallback "+" for very old clients without a header
	-- options UI
	optionsBuilt    = false,
	optionsCategory = nil,
	optionsLegacy   = nil,
	optionRadios    = {},
}

-- ############################################################################
-- # Saved variables
-- ############################################################################

-- This file's version, so we can prove which build is running and spot a
-- stray/second copy of this addon (the one remaining way the same symptoms
-- can appear: an old folder still loaded from another addons directory).
local ADDON_VERSION = "2.2.9"

-- Snapshot of Blizzard's own sound function. /qti debug reports whether it is
-- still that exact function, which proves this addon is not sitting on a
-- Blizzard global (that is the classic way an unrelated protected-function
-- block gets blamed on an addon).
local origPlaySoundFileSnapshot = PlaySoundFile

QuestTrackerImpDB = QuestTrackerImpDB or {}

local defaults = {
	mode      = "collapse", -- "collapse" | "expanded" | "minimize" | "hide"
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

	-- Migrate settings from the addon's previous name (QuestTrackerForever)
	-- exactly ONCE. Reading it on every login let a stale legacy file keep
	-- resurrecting old values on accounts that still had one (the mode then
	-- looked like it "didn't persist" on that account only).
	if type(QuestTrackerForeverDB) == "table" and not db.migratedFromForever then
		for key, value in pairs(QuestTrackerForeverDB) do
			if db[key] == nil then
				db[key] = value
			end
		end
		db.migratedFromForever = true
		db.migratedLegacyMode = type(QuestTrackerForeverDB.mode) == "string" and QuestTrackerForeverDB.mode or nil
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


-- ############################################################################
-- # Secure delegation of BLIZZARD functions (the 12.1.5 fix)
-- #
-- # Our collapse/expand/hide calls land on Blizzard's own code:
-- #   tracker:SetCollapsed()  ->  self:Update()  ->  ManageFramePositions()
-- #   manager:RemoveAllModules() -> UpdateAll()  ->  same tail
-- # and ManageFramePositions writes the SHARED secure delegate:
-- #   FramePositionDelegate:SetAttribute("manage-frame-positions", true)
-- # ShowUIPanel writes that same delegate for "panel-show". Writing it from
-- # addon code taints it; the taint lies dormant until the handler next runs
-- # in combat, which is exactly "ADDON_ACTION_BLOCKED: SetPassThroughButtons
-- # blamed on us" when the world map opens. (Blizzard fora, long-standing;
-- # and forever-core #362.)
-- #
-- # The fix is the one the same-client addons converged on: run the CLIENT's
-- # function through the client's secure delegate. Passing Blizzard's own
-- # function (not a closure we wrote) means the body starts secure and the
-- # writes it makes stay secure -- forever-core #585 had to switch from a Lua
-- # closure to the client function for exactly this reason.
-- #
-- # v2.2.7: the delegate alone was not enough. Forever's EnvironmentCleanup
-- # nils CreateSecureDelegate before gameplay code runs, so v2.2.6 silently
-- # degraded to a direct call there. SecureClientCall now has a second tier,
-- # securecallfunction(fn, ...) -- documented to execute fn in its own
-- # security context -- and only uses a direct call when neither facility
-- # exists. /qti debug reports which tier actually ran.
-- ############################################################################

local secureDelegates = {} -- Blizzard fn -> its secure delegate (built once)

-- CreateSecureDelegate cannot be trusted to still exist when gameplay code
-- runs: Blizzard's EnvironmentCleanup nils it at runtime on the Forever
-- client (builds 70862/70888 -- forever-core #480/#485/#592; the same report
-- family as adventure-guide-forever#592, where calling it threw nil).
-- v2.2.6 checked the global, found nil, and SILENTLY fell back to a direct
-- tainted call -- so on those clients the delegate fix never ran at all and
-- SetCollapsed at login kept poisoning FramePositionDelegate, which then
-- surfaced as ADDON_ACTION_BLOCKED (PerformEmote / SetPassThroughButtons)
-- when the world map opened in combat. Capture the factory at load time (it
-- may still exist then, before cleanup) and always re-check the global.
local capturedDelegateFactory = nil
if type(CreateSecureDelegate) == "function" then
	capturedDelegateFactory = CreateSecureDelegate
end

local function GetSecureDelegateFactory()
	if type(CreateSecureDelegate) == "function" then
		return CreateSecureDelegate
	end
	return capturedDelegateFactory
end

local function SecureClientCall(fn, ...)
	if type(fn) ~= "function" then
		return false, "attempt to call a non-function"
	end
	-- Tier 1: a secure delegate wrapping Blizzard's own function.
	local factory = GetSecureDelegateFactory()
	local delegate = nil
	if factory then
		delegate = secureDelegates[fn]
		if not delegate then
			local ok, made = pcall(factory, fn)
			if ok and type(made) == "function" then
				delegate = made
				secureDelegates[fn] = made
			end
		end
	end
	if delegate then
		local ok, err = pcall(delegate, ...)
		state.secureMechanism = "delegate"
		if ok then
			return true
		end
		-- The function ran securely and errored. Do NOT retry it directly
		-- (that is exactly the tainted call this exists to avoid, and its
		-- side effects may be half-done).
		return false, err
	end
	-- Tier 2: securecallfunction. Runs Blizzard's function in its OWN
	-- security context, so caller taint never enters it and its writes stay
	-- secure; a secure caller would also be restored afterwards. This is
	-- the path forever-core verified in game on Forever builds without
	-- CreateSecureDelegate (their OpenSettings/OpenMap helpers). Errors
	-- inside fn are reported by the client error handler instead of
	-- propagating, so success is judged by callers verifying the result
	-- (ApplyCollapsedState re-reads IsCollapsed; the watchdog re-reads
	-- IsShown) -- hence `true` here means "ran securely", not "no error".
	if type(securecallfunction) == "function" then
		state.secureMechanism = "securecallfunction"
		securecallfunction(fn, ...)
		return true
	end
	-- Tier 3 (last resort, ancient clients only): no secure-call facility
	-- exists, so call directly. Those clients predate the protected
	-- SetPassThroughButtons/PerformEmote regime this guards against.
	state.secureMechanism = "direct (no secure call available)"
	return (pcall(fn, ...))
end

-- forward declarations
local RefreshMinimize
local SetMode
local BuildOptionsUI
local SyncOptionsUI
local ResetToDefaults
local TrackerHasContent -- content check used by visibility enforcement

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

local strayBuild -- set when another copy of this addon also ran this session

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
		table.insert(found, "QuestTrackerForever (old build, LOADED and fighting us)")
	end

	-- A second QuestTrackerImp loaded from another addons directory would have
	-- written its own build version into this global. Different value => two
	-- copies are running right now. Remember it so /qti version can repeat it.
	if _G.QuestTrackerImpBuildVersion and _G.QuestTrackerImpBuildVersion ~= ADDON_VERSION then
		strayBuild = tostring(_G.QuestTrackerImpBuildVersion)
		table.insert(found, "QuestTrackerImp (another copy, build " .. strayBuild .. ")")
	end
	_G.QuestTrackerImpBuildVersion = ADDON_VERSION -- last loader wins

	-- Enabled/loaded check (a copy that is installed but disabled is harmless;
	-- one that is loaded actively fights over the same tracker).
	if type(C_AddOns) == "table" and type(C_AddOns.IsAddOnLoaded) == "function" then
		for _, name in ipairs({ "QuestTrackerForever", "QuestTrackerImpOld", "QuestTrackerImp_Old" }) do
			local ok, loaded = pcall(C_AddOns.IsAddOnLoaded, name)
			if ok and loaded and not string.find(table.concat(found, ","), name, 1, true) then
				table.insert(found, name .. " (loaded)")
			end
		end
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
	local ok, inEdit = pcall(function()
		if type(C_EditMode) == "table" and type(C_EditMode.IsInEditMode) == "function" then
			return C_EditMode.IsInEditMode()
		end
		if type(EditModeManagerFrame) == "table" and EditModeManagerFrame.IsEditModeActive then
			return EditModeManagerFrame:IsEditModeActive()
		end
		return false
	end)
	return ok and inEdit and true or false
end

local function InCombat()
	return InCombatLockdown and InCombatLockdown() or false
end

-- Are we inside instanced content (BG, arena, dungeon, raid, scenario)?
-- This -- not C_Secrets -- is the trigger for minimize's in-instance handling:
-- ShouldAurasBeSecret() reports true in ordinary open-world play on some 12.1
-- builds, and using it here made minimize hide the tracker everywhere
-- ("/qti m behaves like /qti hide").
local function InInstance()
	-- Primary: the instance TYPE. Open world is "none"; anything else is real
	-- instanced content. This cannot mis-report "instance" in the open world.
	if type(GetInstanceInfo) == "function" then
		local ok, _, itype = pcall(GetInstanceInfo)
		if ok and type(itype) == "string" then
			return itype ~= "none" and itype ~= ""
		end
	end
	if type(IsInInstance) == "function" then
		local ok, inside = pcall(IsInInstance)
		return ok and inside and true or false
	end
	return false
end

-- Does this client have the 12.1 secret-aura rules at all? On older clients
-- header styling is safe even in instances, so minimize can stay minimized.
local function HasSecretAuraSystem()
	local s = _G.C_Secrets
	return type(s) == "table" and type(s.ShouldAurasBeSecret) == "function"
end

-- Diagnostics only (/qti debug): are auras secret for tainted code right now?
-- NEVER used to decide layout -- that mistake made /qti m behave like /qti h.
local function AurasAreSecret()
	local C_SecretsAPI = _G.C_Secrets
	if type(C_SecretsAPI) == "table" and type(C_SecretsAPI.ShouldAurasBeSecret) == "function" then
		local ok, secret = pcall(C_SecretsAPI.ShouldAurasBeSecret)
		return ok and secret and true or false
	end
	return false
end

-- ############################################################################
-- ############################################################################
-- # Collapse / expand primitives
-- #
-- # TAINT MODEL, learned over four rounds of battleground reports:
-- #   * There is NO addon-side way to change the tracker's collapsed state
-- #     without tainting it. Writing isCollapsed, calling SetCollapsed, and
-- #     Button:Click() all run with addon code on the call stack, and 12.1's
-- #     ShouldShowMawBuffs reads a player aura UNGUARDED -- any taint there
-- #     throws "Auras cannot be accessed when secret". That is a Blizzard bug
-- #     (WoWUIBugs #882), fixed upstream only in 12.1.7.
-- #   * What this addon does instead:
-- #       1. changes state rarely and only for the mode (login, zone change,
-- #          explicit /qti command) -- never in reaction to a click;
-- #       2. guards ShouldShowMawBuffs (InstallShouldShowMawBuffsGuard) so
-- #          the throw can never escape, the same fix Aurora/RealUI and
-- #          KkthnxUI shipped;
-- #       3. never restyles Blizzard's header except the minimize fade, which
-- #          is written only when its value changes, and never inside an
-- #          instance on clients with secret auras.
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
		SecureClientCall(ObjectiveTracker_Collapse)
	end
	QueueRefresh()
end

-- The post-hook itself must not run addon code inside Blizzard's call:
-- SetCollapsed is called from container:Update(), whose tail is
-- ManageFramePositions() -- a write to the shared FramePositionDelegate that
-- ShowUIPanel also uses. Addon frames executing in that range taint the rest
-- of it, which surfaces later as "ADDON_ACTION_BLOCKED: SetPassThroughButtons"
-- when the world map opens in combat. Carrot hit this on the same client and
-- removed its tracker hooks over it; we keep the bookkeeping but run it one
-- frame later, outside Blizzard's stack.
local OnSetCollapsedBody -- defined below; called one frame later
local IsPlayerArrowClick -- defined below; needed to snapshot the click at call time

local function OnSetCollapsed(self, collapsed)
	if self ~= GetTracker() then
		return
	end
	-- Snapshot NOW: these flags describe the call that just happened, and the
	-- deferred body would otherwise read them after the caller reset them.
	local weSet = state.weSetCollapsed
	local wanted = state.wantedCollapsed
	local arrowClick = IsPlayerArrowClick()
	C_Timer.After(0, function()
		if self == GetTracker() and OnSetCollapsedBody then
			OnSetCollapsedBody(self, collapsed, weSet, wanted, arrowClick)
		end
	end)
end

local function LegacyExpand()
	local tracker = GetTracker()
	if type(ObjectiveTracker_Expand) == "function" and IsCollapsed(tracker) then
		if DBQuestLog and DBQuestLog.QuestLog and DBQuestLog.QuestLog.questsAreCollapsed ~= nil then
			DBQuestLog.QuestLog.questsAreCollapsed = false
		end
		SecureClientCall(ObjectiveTracker_Expand)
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
-- Preferred collapse path (v2.2.8): click Blizzard's OWN header toggle
-- button through a SecureActionButtonTemplate clicker. The secure button's
-- handler runs in the restricted environment and clicks the client button,
-- whose OnToggle then calls SetCollapsed entirely inside client execution
-- -- no addon code, securecallfunction or otherwise, ever sits on the call
-- stack, so the isCollapsed field and the managed-frame slots the Update()
-- tail writes stay secure on every client (this is the route PetBattle/quest
-- addons are told to use for watch-list changes on Forever too). The button
-- toggles, so it is only clicked when the wanted state differs, and the
-- result is verified; on any mismatch (button missing, different template
-- field names, in combat) we fall back to the secure-tier SetCollapsed.
local collapseClicker -- our SecureActionButtonTemplate clicker (lazy)

local function GetCollapseClicker()
	if collapseClicker then
		return collapseClicker
	end
	if type(CreateFrame) ~= "function" or InCombat() then
		return nil -- secure frames must be configured out of combat
	end
	local ok, btn = pcall(CreateFrame, "Button", nil, nil, "SecureActionButtonTemplate")
	if not ok or not btn then
		return nil
	end
	pcall(function()
		btn:SetSize(2, 2)
		btn:SetAlpha(0)
		btn:EnableMouse(false)
	end)
	collapseClicker = btn
	return btn
end

local function FindHeaderToggleButton(tracker)
	local header = tracker and tracker.Header
	if not header then
		return nil
	end
	local named = header.MinimizeButton or header.ExpandButton
		or header.CollapseButton or header.ToggleButton
	if named then
		return named
	end
	-- Template variants may not parent-key the button: the header template's
	-- only Button child is the +/- toggle (its other children are the title
	-- FontString and background Texture).
	if type(header.GetChildren) == "function" then
		local results = { pcall(header.GetChildren, header) }
		if results[1] then
			for i = 2, #results do
				local child = results[i]
				if type(child) == "table" and type(child.GetObjectType) == "function" then
					local okType, objType = pcall(child.GetObjectType, child)
					if okType and objType == "Button" then
						return child
					end
				end
			end
		end
	end
	return nil
end

local function ApplyCollapsedState(tracker, collapsed)
	if not HasModernAPI(tracker) then
		if collapsed then
			LegacyForceCollapse()
		else
			LegacyExpand()
		end
		return true
	end
	if IsCollapsed(tracker) == collapsed then
		return true
	end
	if InCombat() then
		-- The secure-button click (and any SetCollapsed) must not run from
		-- addon code in combat: on Forever securecallfunction does not
		-- sanitize Lua calls from a tainted caller (v2.2.9 stack evidence:
		-- UpdateAll via securecallfunction(manager.Init) threw the secret
		-- aura error blamed on us). Defer to PLAYER_REGEN_ENABLED instead.
		state.pendingCollapse = collapsed
		state.lastApplyResult = collapsed and "collapse" or "expand"
		state.lastApplyOk = false
		state.lastApplyErr = "deferred until combat ends"
		return false
	end
	state.wantedCollapsed = collapsed
	state.weSetCollapsed = true
	if collapsed then
		state.playerWantsVisible = false
		state.forceVisibleUntil = nil
	end
	-- Tier 0: secure-button click on Blizzard's own toggle (see above).
	if not InCombat() then
		local target = FindHeaderToggleButton(tracker)
		local clicker = target and GetCollapseClicker() or nil
		if clicker and target then
			local okCfg = pcall(function()
				clicker:SetAttribute("type", "click")
				clicker:SetAttribute("clickbutton", target)
			end)
			local okClick = okCfg and pcall(clicker.Click, clicker) or false
			if okClick and IsCollapsed(tracker) == collapsed then
				state.weSetCollapsed = false
				state.secureMechanism = "secure-button-click"
				state.lastApplyResult = collapsed and "collapse" or "expand"
				state.lastApplyOk = true
				state.lastApplyErr = nil
				return true
			end
		end
	end
	-- SetCollapsed runs Update() -> ManageFramePositions() -> the shared
	-- FramePositionDelegate. Run it as the client so that write stays secure.
	local ok, err = SecureClientCall(tracker.SetCollapsed, tracker, collapsed)
	state.weSetCollapsed = false
	state.lastApplyResult = collapsed and "collapse" or "expand"
	state.lastApplyOk = ok
	state.lastApplyErr = ok and nil or tostring(err):sub(1, 80)
	if ok and IsCollapsed(tracker) ~= collapsed and not state.conflictLogged then
		-- SetCollapsed succeeded but the state did not change: somebody else
		-- overrode it. The SetCollapsed hook reports this too; this is the
		-- backstop for clients where the hook cannot see it.
		state.lastApplyOk = false
		state.lastApplyErr = "state did not change (overridden)"
	end
	return state.lastApplyOk
end

local function FlushPendingCollapse()
	local want = state.pendingCollapse
	state.pendingCollapse = nil
	if want == nil then
		return
	end
	local tracker = GetTracker()
	if tracker and HasModernAPI(tracker) and IsCollapsed(tracker) ~= want then
		ApplyCollapsedState(tracker, want)
	end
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
-- # Cost, NOT accepted blindly any more (v2.2.7): client probes of the taint
-- # model show a tainted closure called plainly from secure code taints the
-- # REST of that secure call -- here the tracker Update() tail that writes
-- # FramePositionDelegate -- so an always-on replacement global can itself be
-- # the thing blamed for ADDON_ACTION_BLOCKED on the next combat map open.
-- # Two defences: (1) PROBE first -- install only on a client where the
-- # original demonstrably throws while auras are secret (fixed builds such as
-- # 12.1.7 never get the replacement at all; with every other taint source in
-- # this addon gone, secure tracker updates cannot hit the bug there anyway);
-- # (2) install only CreateSecureDelegate(original) -- Blizzard code then
-- # calls a client-made secure function, no addon closure ever runs in the
-- # tracker path -- and install nothing at all when no delegate factory
-- # exists: a plain closure would re-poison the delegate tail, whereas the
-- # now-secure tracker path means Blizzard calls the original securely and
-- # its aura read cannot throw.
-- ############################################################################

local MAW_GUARD_ERRS = {} -- signature -> count of unexpected errors already printed
local origShouldShowMawBuffs -- Blizzard's original, captured before any wrap

-- Retained for detection (another copy/addon may have installed it); this
-- addon itself no longer installs a plain closure -- see Install below.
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

-- Does this build actually need the guard? Only a conclusive probe counts:
-- while auras are secret to tainted code, call the original from here (this
-- event handler runs tainted, exactly like a tainted tracker update). If it
-- returns, the build is fixed (12.1.7+) and the guard must NEVER be
-- installed -- on such a build it would be pure taint with zero benefit.
-- If auras are not secret right now the probe proves nothing either way, so
-- stay uninstalled and unprobed; PLAYER_ENTERING_WORLD retries it in
-- instanced content, where the secret rules are active.
local function MawBuffsThrowIsDemonstrated()
	if state.mawGuardChecked then
		return state.mawGuardDemonstrated
	end
	local current = _G.ShouldShowMawBuffs
	if type(current) ~= "function" or current == ShouldShowMawBuffsGuard then
		return state.mawGuardInstalled
	end
	origShouldShowMawBuffs = origShouldShowMawBuffs or current
	if not HasSecretAuraSystem() then
		-- No secret-aura regime on this client: the throw cannot happen.
		state.mawGuardChecked = true
		state.mawGuardDemonstrated = false
		return false
	end
	if not AurasAreSecret() then
		return false -- inconclusive for now; do not latch a verdict
	end
	local ok = pcall(origShouldShowMawBuffs)
	state.mawGuardChecked = true
	state.mawGuardDemonstrated = not ok
	return not ok
end

-- Preferred wrap for a demonstrably buggy build: store a secure delegate of
-- the ORIGINAL in the global slot. Blizzard's own code then calls a
-- client-made secure function (the original runs in its own secure context,
-- so its aura read cannot throw and no addon closure runs in the tracker
-- path to taint the Update() tail). The slot write itself goes through
-- securecallfunction(rawset, ...) so the slot stays secure for its readers.
-- Returns false (restoring the original) if anything about it misbehaves.
local function TryInstallDelegateMawGuard(orig)
	local factory = GetSecureDelegateFactory()
	if not factory then
		return false
	end
	local okMade, delegate = pcall(factory, orig)
	if not okMade or type(delegate) ~= "function" then
		return false
	end
	local function WriteSlot(value)
		if type(securecallfunction) == "function" and type(rawset) == "function" then
			securecallfunction(rawset, _G, "ShouldShowMawBuffs", value)
		else
			_G.ShouldShowMawBuffs = value
		end
	end
	WriteSlot(delegate)
	if _G.ShouldShowMawBuffs ~= delegate then
		WriteSlot(orig)
		return false
	end
	local okCall = pcall(_G.ShouldShowMawBuffs)
	if not okCall then
		WriteSlot(orig)
		return false
	end
	-- Self-check: if the slot write ended up tainted anyway (client-specific
	-- rawset/securecall semantics), every later secure reader of this global
	-- taints itself -- uninstall rather than poison the tracker path.
	if type(issecurevariable) == "function" then
		local okSecure, secure = pcall(issecurevariable, "ShouldShowMawBuffs")
		if okSecure and not secure then
			WriteSlot(orig)
			return false
		end
	end
	return true
end

local function InstallShouldShowMawBuffsGuard()
	if state.mawGuardInstalled then
		return true
	end
	if type(_G.ShouldShowMawBuffs) ~= "function" then
		return false
	end
	origShouldShowMawBuffs = origShouldShowMawBuffs or _G.ShouldShowMawBuffs
	if _G.ShouldShowMawBuffs == ShouldShowMawBuffsGuard then
		state.mawGuardInstalled = true
		return true
	end
	if not MawBuffsThrowIsDemonstrated() then
		return false
	end
	-- Demonstrably buggy build: wrap it ONLY as a secure delegate. There is
	-- deliberately no plain-closure fallback: a tainted closure called
	-- plainly from LayoutContents taints the rest of that secure call,
	-- including the FramePositionDelegate write in the Update() tail -- the
	-- exact PerformEmote block this build fixes. With no delegate factory
	-- available we leave the original in place instead: every other write
	-- in this addon now runs through the secure tier, so Blizzard's own
	-- tracker updates stay secure and the original's aura read cannot throw
	-- on our account. (It can still throw if some OTHER addon taints the
	-- tracker path -- upstream bug WoWUIBugs #882, fixed in 12.1.7.)
	if TryInstallDelegateMawGuard(origShouldShowMawBuffs) then
		state.mawGuardInstalled = true
		state.mawGuardViaDelegate = true
		return true
	end
	return false
end

-- ############################################################################
-- # Watch Blizzard's collapse state -- read-only
-- ############################################################################

-- Detect a post-hook that instantly undoes our toggle: if SetCollapsed was
-- called with a different value *while we were inside SetCollapsed*, another
-- addon's hook re-collapsed it. That is what makes one account (with an old
-- copy of this addon, or another tracker addon) behave differently.
local function RecordCollapseConflict(wanted, got)
	if wanted == got then
		return
	end
	local sig = tostring(wanted) .. "->" .. tostring(got)
	if state.conflictLogged then
		return
	end
	state.conflictLogged = true
	PrintChat("|cffffd200Another addon is forcing the tracker's collapsed state|r (%s). It will fight this addon on this account. Disable your other quest-tracker addon (or an old QuestTrackerForever copy).", sig)
end

-- Was this SetCollapsed call triggered by the PLAYER clicking the arrow?
-- Blizzard's arrow handler is ObjectiveTrackerContainerHeaderMixin:OnToggle,
-- which runs from a Button's OnClick. Blizzard's own logic (scenario modules,
-- login state) calls SetCollapsed straight from the container. Only a player
-- click deserves the "don't undo a fresh toggle" protection -- treating
-- Blizzard's login collapse the same way made the scheduled login apply skip
-- itself silently, which was the "nothing happens until I type /qti m" bug.
IsPlayerArrowClick = function()
	-- 1) How much real time has passed since the last mouse-click frame?
	--    If the mouse was released right before this call, it is a click.
	if state.lastMouseDownAt and (GetTime() - state.lastMouseDownAt) < 0.35 then
		return true
	end
	-- 2) Stack inspection (works even without the mouse watcher).
	if type(debugstack) == "function" then
		local ok, stack = pcall(debugstack, 2, 12, 0)
		if ok and type(stack) == "string" then
			if string.find(stack, "OnToggle", 1, true) then
				return true
			end
			if string.find(stack, "MinimizeButton", 1, true)
				or string.find(stack, "ObjectiveTrackerContainerHeaderTemplate", 1, true) then
				return true
			end
		end
	end
	return false
end

OnSetCollapsedBody = function(self, collapsed, weSet, wanted, arrowClick)
	-- Bookkeeping only (no writes to Blizzard state, no widget work here).
	if weSet and collapsed ~= wanted then
		RecordCollapseConflict(wanted, collapsed)
	end
	-- Only a player's own arrow click arms the "leave it alone" window.
	if not weSet and arrowClick then
		state.playerToggledAt = GetTime()
		-- The player unrolled it: they want to SEE it. Until they fold it
		-- again, no content check may keep it hidden ("pressing + hides the
		-- tracker instead of unrolling" was exactly that).
		state.playerWantsVisible = not collapsed
		state.forceVisibleUntil = not collapsed and GetTime() or nil
	end
	state.manualExpand = not collapsed
	if not collapsed then
		-- The player just unrolled it. If it still ends up hidden a moment
		-- later, say so in chat with the facts -- that report pins the cause.
		C_Timer.After(0.6, function()
			local t = GetTracker()
			if not t or not t.IsShown then
				return
			end
			if not t:IsShown() then
				PrintChat("|cffffd200The tracker stayed hidden after you expanded it.|r shown=false collapsed=%s hasContent=%s showRetries=%s -- send this to the addon author.",
					tostring(IsCollapsed(t)), tostring(TrackerHasContent(t)), tostring(state.showRetries or 0))
			end
		end)
	end
	-- The split between collapsed/expanded just changed: the fade state must
	-- be recomputed (lastWanted alone cannot express "fade only when folded").
	state.lastHeaderStyleWanted = nil
	QueueRefresh()
end

-- Track real mouse clicks without touching Blizzard's frames: our own frame
-- listens to the client-wide mouse event. Used to tell a player's arrow click
-- from Blizzard's own SetCollapsed calls.
-- Track real mouse clicks without touching Blizzard's frames: our own frame
-- listens to the client-wide mouse event. Used to tell a player's arrow click
-- from Blizzard's own SetCollapsed calls.
local mouseWatcher = CreateFrame("Frame")
mouseWatcher:RegisterEvent("GLOBAL_MOUSE_DOWN")
mouseWatcher:SetScript("OnEvent", function()
	state.lastMouseDownAt = GetTime()
end)

local function InstallHooks()
	local tracker = GetTracker()
	if not HasModernAPI(tracker) or state.hooked then
		return false
	end

	-- Post-hook: observes the state; changes nothing inside the secure call.
	hooksecurefunc(tracker, "SetCollapsed", OnSetCollapsed)

	-- Alpha cover for driver-pending hides (see SetTrackerShown): Blizzard
	-- may natively Show() the tracker between state-driver ticks; if we have
	-- it alpha-hidden, keep it invisible immediately. HookScript (chained,
	-- after the original handler) like ForeverCore's tracker hide.
	if type(tracker.HookScript) == "function" then
		tracker:HookScript("OnShow", function()
			if state.alphaCovered and tracker.SetAlpha then
				SecureClientCall(tracker.SetAlpha, tracker, 0)
			end
		end)
	end

	state.hooked = true
	-- snapshot the hooked functions so /qti debug can tell if another addon
	-- replaced them afterwards (post-hooks/monkey-patches are per-character)
	state.hookedFuncs = {}
	for _, key in ipairs({ "SetCollapsed", "Update", "Show", "Hide", "IsCollapsed" }) do
		state.hookedFuncs[key] = tracker[key]
	end
	return true
end

-- ############################################################################
-- # Minimize visuals -- the REAL header minimize, edition-aware
-- #
-- # What "minimized" means: Blizzard's header bar + title hidden, only their
-- # native + left standing (no extra button, no cover frame -- by request).
-- #
-- # That requires writing alpha on Blizzard's header. On 12.1 clients inside
-- # instances that write is exactly what taints the shared update path into
-- # the unguarded ShouldShowMawBuffs aura read, so:
-- #   * the alpha is written ONLY when the wanted look changes,
-- #   * in instanced content on secret-aura clients minimize hides the whole
-- #     tracker instead (MinimizeHiddenHere) and writes NOTHING on the header,
-- #   * the ShouldShowMawBuffs guard backs all of it up, so even a late write
-- #     cannot surface as the BG aura error from this addon.
-- ############################################################################

local function SetHeaderMinimizedStyle(header, wanted)
	if not header then
		return
	end
	if state.lastHeaderStyleWanted == wanted then
		return -- already in this state; never rewrite on idle refreshes
	end
	state.lastHeaderStyleWanted = wanted

	-- Written through SecureClientCall like every other Blizzard write: a
	-- direct SetAlpha from addon execution taints the header objects (and,
	-- via the tracker layout that follows, the shared panel delegate).
	if header.Text and header.Text.SetAlpha then
		SecureClientCall(header.Text.SetAlpha, header.Text, wanted and 0 or 1)
	end
	if header.Background and header.Background.SetAlpha then
		SecureClientCall(header.Background.SetAlpha, header.Background, wanted and 0 or 1)
	end
end

local DisableManagerFeed -- defined below (hide-mode section)

-- Protected-frame hygiene (v2.2.8): the tracker is a MANAGED frame. Its
-- OnShow/OnHide scripts maintain the shared managed-layout slots
-- (RightManagedFrameContainer.showingFrames/.dirty) and write the shared
-- FramePositionDelegate. ForeverCore proved on this client that running
-- those scripts from addon code -- even out of combat, even via
-- securecallfunction around the C Show/Hide -- writes those slots under
-- the addon's taint, and the next secure layout/panel pass (world map in
-- combat) is then blamed on that addon (#608/#749: "ForeverCore no longer
-- calls the tracker's Show or Hide"). So visibility is now driven exactly
-- like ForeverCore does it:
--   * hide: alpha-cover immediately (safe even in combat; HookScript OnShow
--     re-covers native Shows between driver ticks), then register the
--     secure visibility state driver ("hide") once combat ends -- the
--     driver runs the native Hide securely, including in combat.
--   * show: restore alpha, register driver "show" (applies securely), then
--     unregister it.
-- Clients without RegisterStateDriver fall back to the secure-tier
-- Show/Hide (legacy behaviour, pre-managed-frame clients).
local pendingVisibility

local visibilityBusy = false -- re-entry guard: driver tick inside Show recursion

local function CoverTrackerAlpha(tracker)
	if state.alphaCovered or not tracker.SetAlpha then
		return
	end
	local ok, alpha = pcall(tracker.GetAlpha, tracker)
	if ok and type(alpha) == "number" then
		state.nativeAlpha = alpha
	end
	if SecureClientCall(tracker.SetAlpha, tracker, 0) then
		state.alphaCovered = true
	end
end

local function UncoverTrackerAlpha(tracker)
	if not state.alphaCovered then
		return
	end
	state.alphaCovered = false
	if tracker.SetAlpha then
		SecureClientCall(tracker.SetAlpha, tracker, state.nativeAlpha or 1)
	end
end

local function DriveTrackerVisibility(tracker, shown)
	-- Returns true if the state driver handled it.
	if type(RegisterStateDriver) ~= "function" then
		return false
	end
	if shown then
		pcall(RegisterStateDriver, tracker, "visibility", "show")
		if type(UnregisterStateDriver) == "function" then
			pcall(UnregisterStateDriver, tracker, "visibility")
		end
		state.driverHidden = false
		state.secureMechanism = "state-driver-show"
	else
		if not state.driverHidden then
			pcall(RegisterStateDriver, tracker, "visibility", "hide")
			state.driverHidden = true
		end
		state.secureMechanism = "state-driver-hide"
	end
	return true
end

local function SetTrackerShown(tracker, shown)
	if not tracker or not tracker.IsShown then
		return
	end
	if InCombat() then
		pendingVisibility = shown -- driver changes wait for combat end
		if not shown then
			-- Alpha cover is safe in combat and hides it right now.
			CoverTrackerAlpha(tracker)
		end
		return
	end
	if visibilityBusy then
		return
	end
	visibilityBusy = true
	if shown then
		local needsShow = not tracker:IsShown()
		UncoverTrackerAlpha(tracker)
		if state.driverHidden or needsShow then
			if not DriveTrackerVisibility(tracker, true) and needsShow then
				SecureClientCall(tracker.Show, tracker)
			end
		end
	else
		if state.driverHidden and state.alphaCovered then
			-- Already driver-hidden and covered; the driver re-hides any
			-- native Show securely on its next tick.
			visibilityBusy = false
			return
		end
		CoverTrackerAlpha(tracker)
		if not DriveTrackerVisibility(tracker, false) and tracker:IsShown() then
			SecureClientCall(tracker.Hide, tracker)
		end
	end
	visibilityBusy = false
end

local function FlushPendingVisibility()
	local want = pendingVisibility
	pendingVisibility = nil
	if want ~= nil then
		SetTrackerShown(GetTracker(), want)
	end
end

-- Does the tracker have anything to draw right now? Blizzard's Update() HIDES
-- the container when every module is empty ("if prevModule then Show else
-- Hide"), so forcing a Show on an empty tracker would create a phantom empty
-- box. All visibility enforcement is gated on this.
TrackerHasContent = function(tracker)
	if not tracker then
		return false
	end
	local answered = false   -- at least one module could tell us
	local found = false
	if type(tracker.ForEachModule) == "function" then
		pcall(tracker.ForEachModule, tracker, function(module)
			if module and type(module.HasContents) == "function" then
				local ok, has = pcall(module.HasContents, module)
				if ok then
					answered = true
					if has then
						found = true
					end
				end
			end
		end)
	end
	if found then
		return true
	end
	if answered then
		return false -- modules answered, and all said "empty"
	end
	-- Modules could not answer on this client. Use the frame HEIGHT as
	-- evidence instead: Blizzard sizes the container from its modules, so a
	-- tracker barely taller than its header (~32px) is genuinely empty, while
	-- anything taller has rows to draw. This keeps "empty tracker stays
	-- hidden" (no phantom box) without ever guessing "has content".
	if tracker.GetHeight then
		local ok, height = pcall(tracker.GetHeight, tracker)
		if ok and type(height) == "number" and height > 0 then
			return height > 44 -- header template is 32px tall
		end
	end
	return false
end

-- Minimize mode inside instanced content on a secret-aura client: the header
-- must not be styled there, so show NOTHING rather than the full bar. The
-- tracker comes back minimized as soon as the player leaves the instance.
local function MinimizeHiddenHere()
	return B().mode == "minimize" and InInstance() and HasSecretAuraSystem()
end

-- Hide the tracker the safe way: disconnect the module feed first, then hide.
local function HideTrackerNow(tracker)
	DisableManagerFeed()
	if state.legacyButton then
		state.legacyButton:Hide()
	end
	-- Not gated on IsShown(): the driver must be registered even if Blizzard
	-- currently has it hidden, so future native Shows stay hidden too.
	if tracker and tracker.IsShown and not InEditMode() then
		SetTrackerShown(tracker, false)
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
		if B().mode ~= "minimize" or InEditMode() then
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
	-- NOTE (v2.1.5): do not require tracker:IsShown() here. Blizzard hides the
	-- tracker during loading screens and re-shows it later from its own code;
	-- an early refresh (before the show) used to cache "no fade" and the
	-- minimized look then never came back for the whole session -- which is why
	-- some characters logged in looking wrong and others right. Fade state is
	-- independent of visibility anyway; the cache prevents rewrite storms.
	local minimizeActive = (B().mode == "minimize") and not InEditMode()
	SetHeaderMinimizedStyle(header, minimizeActive and collapsed)
end

-- ############################################################################
-- # Hide mode: disconnect the tracker's module feed
-- ############################################################################

DisableManagerFeed = function()
	-- v2.2.9: on state-driver clients the feed is NEVER disconnected. Proof
	-- from the field stack: ApplyMode -> RestoreManagerFeed ->
	-- securecallfunction(manager.Init) -> UpdateAll -> LayoutContents ->
	-- ShouldShowMawBuffs threw "Auras cannot be accessed when secret while
	-- tainted by 'QuestTrackerImp'" -- i.e. securecallfunction did not
	-- sanitize the Lua manager call from addon code on this client at all.
	-- RemoveAllModules lands on the same UpdateAll tail, so disconnecting
	-- the feed is equally poisonous. Visibility driver + alpha cover
	-- (SetTrackerShown) hide the tracker without touching the manager;
	-- the feed disconnect below remains only for legacy clients without
	-- RegisterStateDriver. Trade-off on modern clients: modules keep
	-- updating while hidden, so objective chimes are no longer silenced
	-- structurally by an empty module list.
	if type(RegisterStateDriver) == "function" then
		state.managerOff = false
		return true
	end
	if type(ObjectiveTrackerManager) ~= "table" then
		return false
	end
	local manager = ObjectiveTrackerManager
	state.managerOff = true
	if manager.canAddModules == false then
		return true
	end
	if manager.SetCanAddModules then
		SecureClientCall(manager.SetCanAddModules, manager, false)
	end
	-- RemoveAllModules -> UpdateAll -> container Update -> ManageFramePositions
	SecureClientCall(manager.RemoveAllModules, manager)
	return true
end

local function RestoreManagerFeed()
	if type(ObjectiveTrackerManager) ~= "table" or not state.managerOff then
		return
	end
	local manager = ObjectiveTrackerManager
	state.managerOff = false
	-- Legacy/no-driver clients only (see DisableManagerFeed: on driver
	-- clients managerOff never becomes true, so this is unreachable there).
	-- Each step is Blizzard's own function run through the secure tier:
	-- Init()/UpdateAll() land on the same ManageFramePositions tail as
	-- SetCollapsed, so a direct call here tainted the shared delegate on
	-- every mode switch out of hide/instance-minimize.
	if manager.SetCanAddModules then
		SecureClientCall(manager.SetCanAddModules, manager, true)
	end
	if manager.Init then
		SecureClientCall(manager.Init, manager) -- re-adds the container + every module
	end
	if manager.UpdateAll then
		SecureClientCall(manager.UpdateAll, manager)
	end

	-- Verify the modules really came back; if a client's Init() doesn't do it,
	-- re-add them ourselves through Blizzard's own module list.
	local tracker = GetTracker()
	local gotModules = false
	if tracker and tracker.HasAnyModules then
		local ok, has = pcall(tracker.HasAnyModules, tracker)
		gotModules = ok and has
	end
	if not gotModules and type(manager.SetModuleContainer) == "function" then
		-- Build the (rarely needed) module list with plain reads, then hand
		-- it to Blizzard's own manager methods through the secure tier.
		local list = state.moduleList
		if not list then
			list = {}
			for _, name in ipairs({
				"ScenarioObjectiveTracker", "UIWidgetObjectiveTracker",
				"CampaignQuestObjectiveTracker", "QuestObjectiveTracker",
				"AdventureObjectiveTracker", "AchievementObjectiveTracker",
				"MonthlyActivitiesObjectiveTracker", "InitiativeTasksObjectiveTracker",
				"ProfessionsRecipeTracker", "BonusObjectiveTracker", "WorldQuestObjectiveTracker",
			}) do
				local mod = _G[name]
				if mod then
					table.insert(list, mod)
				end
			end
			state.moduleList = list
		end
		if manager.AssignModulesOrder then
			SecureClientCall(manager.AssignModulesOrder, manager, list)
		end
		for _, mod in ipairs(list) do
			SecureClientCall(manager.SetModuleContainer, manager, mod, tracker)
		end
		if manager.UpdateAll then
			SecureClientCall(manager.UpdateAll, manager)
		end
	end
end

-- ############################################################################
-- # Mode application
-- ############################################################################

local function ApplyMode(explicit)
	local tracker = GetTracker()
	if not tracker then
		return
	end

	InstallHooks()

	if InEditMode() then
		-- Let the player position the tracker freely while Edit Mode is
		-- active: release any driver hide / alpha cover we imposed.
		if state.driverHidden or state.alphaCovered then
			SetTrackerShown(tracker, true)
		end
		QueueRefresh()
		return
	end

	if B().mode == "hide" then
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
		state.lastHeaderStyleWanted = nil -- force a rewrite after the instance
		HideTrackerNow(tracker)
		return
	end
	state.instanceHideNoticeShown = false

	RestoreManagerFeed()

	if B().mode == "expanded" then
		-- Unrolled: open it once per session; after that, respect the
		-- player's manual folding until the next login.
		if IsCollapsed(tracker) and (explicit or not state.autoUnrolledThisSession) then
			state.autoUnrolledThisSession = true
			if tracker.IsShown and not tracker:IsShown() then
				SetTrackerShown(tracker, true)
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
	-- The frame may still be hidden (returning from an instance, from hide
	-- mode, or Blizzard's own Update() hid it because it had nothing to draw).
	-- A hidden frame never re-shows itself, so collapse/minimize always Show().
	if tracker.IsShown and not tracker:IsShown() then
		SetTrackerShown(tracker, true)
		-- Blizzard's Update() decides visibility again right after a collapse
		-- change; give it one frame, then insist if we still want it visible.
		C_Timer.After(0.2, function()
			if (B().mode == "collapse" or B().mode == "minimize")
				and not InEditMode() and not MinimizeHiddenHere() and GetTracker() then
				local t = GetTracker()
				if t.IsShown and not t:IsShown() then
					state.showRetries = (state.showRetries or 0) + 1
					SetTrackerShown(t, true)
					QueueRefresh()
				end
			end
		end)
	end
	-- If the PLAYER just clicked the arrow (within ~1.2s), a scheduled apply
	-- must not undo it. Blizzard's own login/zoning collapse is NOT a player
	-- toggle, so it must not block us (that silent skip is what left the
	-- tracker expanded-but-hidden until a manual /qti m).
	local playerJustClicked = (not explicit) and state.playerToggledAt
		and (GetTime() - state.playerToggledAt) < 1.2
	if not playerJustClicked then
		local ok = ApplyCollapsedState(tracker, true)
		-- Verify it stuck; Blizzard or another addon can override right after.
		-- Retry a few times so the chosen mode actually survives login.
		if not ok and not explicit then
			state.applyRetries = (state.applyRetries or 0) + 1
			if state.applyRetries <= 3 then
				C_Timer.After(0.5, function()
					if (B().mode == "collapse" or B().mode == "minimize")
						and not InEditMode() and not MinimizeHiddenHere() then
						ApplyMode(false)
					end
				end)
			end
		else
			state.applyRetries = 0
		end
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
	DEFAULT_CHAT_FRAME:AddMessage("|cff33ff33QuestTrackerImp|r v" .. ADDON_VERSION .. ": |cff33ff33" .. label .. " mode active|r")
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

		-- SavedVariables health check. lastModeSetByBuild is written whenever
		-- the player picks a mode with this build. If a later session sees a
		-- mode that differs from what was last set, the file did not
		-- round-trip on this account -- say it out loud instead of silently
		-- resetting to the default mode every login.
		if B().lastModeSetByBuild and B().lastMode ~= nil and B().mode ~= B().lastMode then
			PrintChat("|cffffd200Your saved settings are not surviving on this account.|r Check that the folder is Interface\\AddOns\\QuestTrackerImp and that no addon-manager preset rewrites your AddOns list.")
		end
	elseif event == "PLAYER_ENTERING_WORLD" then
		-- This also fires on zoning. Exactly ONE mode application per world
		-- entry (v2.1.0): the old 0.1s + 1s + 3s retries kept re-collapsing
		-- the tracker seconds after the player clicked + at login/zoning --
		-- the "press + and it auto-rolls again" bug.
		state.autoUnrolledThisSession = false -- each login/zone may re-unroll once
		-- Secret auras are only active in instanced content, so this is where
		-- the Maw-guard probe can reach its verdict (and install on buggy
		-- builds before the first scenario layout there).
		InstallShouldShowMawBuffsGuard()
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
		FlushPendingVisibility()
		FlushPendingCollapse()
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

	local tracker = GetTracker()

	-- (a) hide / minimize-in-instance: keep the frame hidden. Nothing else.
	-- Not gated on IsShown(): SetTrackerShown registers/keeps the secure
	-- visibility driver even while Blizzard currently has it hidden, and
	-- early-outs once driver-hidden + alpha-covered.
	if B().mode == "hide" or MinimizeHiddenHere() then
		state.hiddenTicks = 0
		if tracker and tracker.IsShown and not InEditMode() then
			SetTrackerShown(tracker, false)
		end
		return
	end

	if InEditMode() or not tracker or not tracker.IsShown then
		return
	end

	local collapsed = IsCollapsed(tracker)
	local visible = tracker:IsShown()

	-- (b) minimize: fade the header (self-heal if another addon restored it).
	if B().mode == "minimize" and collapsed and tracker.Header and tracker.Header.Text then
		local alpha = tracker.Header.Text.GetAlpha and tracker.Header.Text:GetAlpha() or 0
		if alpha > 0.01 then
			state.headerDriftFixes = (state.headerDriftFixes or 0) + 1
			if state.headerDriftFixes <= 3 then
				PrintChat("Minimized look was overwritten by other code; restoring it (this is normal once after login).")
			end
			state.lastHeaderStyleWanted = nil
			QueueRefresh()
		end
	end

	-- (c) VISIBILITY ENFORCEMENT. Blizzard's Update() hides the container when
	-- it has nothing to draw; a hidden frame never re-shows itself. When our
	-- mode wants a visible tracker, has content, and it stays hidden, insist
	-- (and name whoever is fighting us). An empty tracker stays hidden: that
	-- is Blizzard's intended behaviour, not a bug.
	if visible then
		state.hiddenTicks = 0
		return
	end
	if not TrackerHasContent(tracker) and not state.playerWantsVisible then
		-- Nothing tracked right now: Blizzard hides the tracker itself and
		-- that is correct. Don't nag about it.
		state.hiddenTicks = 0
		return
	end
	state.hiddenTicks = (state.hiddenTicks or 0) + 1
	local patience = state.playerWantsVisible and 1 or 3
	if state.hiddenTicks == patience and not state.hideCulpritLogged then
		state.hideCulpritLogged = true
		local culprit = nil
		if type(debugstack) == "function" then
			local ok, stack = pcall(debugstack, 1, 10, 0)
			if ok and type(stack) == "string" then
				for addonName in stack:gmatch("AddOns[\\/]([%w_%-]+)[\\/]") do
					if addonName ~= "QuestTrackerImp" and addonName ~= "Blizzard_ObjectiveTracker" then
						culprit = addonName
						break
					end
				end
			end
		end
		if culprit then
			PrintChat("|cffffd200%s is hiding the quest tracker on this character.|r It beats this addon's %s mode. Disable it (or its tracker-hiding option).", culprit, B().mode)
		else
			PrintChat("The tracker keeps getting hidden although it has content. If this persists, run /qti debug and report the last two lines.")
		end
	end
	if state.hiddenTicks >= patience then
		state.showRetries = (state.showRetries or 0) + 1
		SetTrackerShown(tracker, true)
		state.lastHeaderStyleWanted = nil
		QueueRefresh()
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
	B().lastModeSetByBuild = ADDON_VERSION -- proves SavedVariables round-trip on this account
	B().lastMode = mode
	-- An explicit mode choice always applies now. (autoUnrolledThisSession
	-- exists so expanded mode re-unrolls only once per login/zone when the
	-- player folds it by hand -- it must never block a direct /qti u.)
	state.autoUnrolledThisSession = false
	if mode == "expanded" then
		-- Explicit /qti u: expand once right here, without consuming the
		-- per-login budget a second time (that double-spend made the login
		-- re-unroll silently fail when you asked for it manually).
		local tracker = GetTracker()
		if tracker and IsCollapsed(tracker) and not InEditMode() then
			if tracker.IsShown and not tracker:IsShown() then
				SetTrackerShown(tracker, true)
			end
			ApplyCollapsedState(tracker, false)
			state.autoUnrolledThisSession = true
		end
	end
	ApplyMode(true)
	if SyncOptionsUI then
		SyncOptionsUI()
	end
	PrintChat("Mode set to |cffffd200%s|r.", mode)
end

ResetToDefaults = function()
	B().mode = defaults.mode
	state.manualExpand = false
	RestoreManagerFeed()
	local tracker = GetTracker()
	if tracker then
		-- Through SetTrackerShown: secure-tier Show and combat deferral,
		-- instead of a raw tracker:Show() that bypassed both.
		SetTrackerShown(tracker, true)
	end
	ApplyMode(true)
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
	-- Kept for macro compatibility with older builds.
	ExpandTemporarily = function()
		SetMode("expanded")
	end,
	CollapseNow = function()
		SetMode("collapse")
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

-- Taint slot probe for /qti debug (v2.2.8): reports, per key slot, whether
-- the slot is secure or carries an addon's taint -- issecurevariable()
-- answers (isSecure, taintSource). Run this in a battleground after the map
-- error: any "TAINTED-BY-QuestTrackerImp" slot names the exact write that
-- poisoned the shared managed-frame/panel machinery. Read-only.
local function TaintProbeLine()
	if type(issecurevariable) ~= "function" then
		return "taintProbe: issecurevariable unavailable on this client"
	end
	local parts = {}
	local function slot(label, ...)
		local ok, secure, source = pcall(issecurevariable, ...)
		if not ok then
			table.insert(parts, label .. "=error")
		elseif secure then
			table.insert(parts, label .. "=secure")
		else
			table.insert(parts, label .. "=TAINTED-BY-" .. tostring(source))
		end
	end
	slot("MawGlobal", "ShouldShowMawBuffs")
	slot("FramePosDelegate", "FramePositionDelegate")
	local tracker = GetTracker()
	if tracker then
		slot("trk.isCollapsed", tracker, "isCollapsed")
		slot("trk.collapsed", tracker, "collapsed")
		slot("trk.dirty", tracker, "dirty")
		slot("trk.isDirty", tracker, "isDirty")
		slot("trk.SetCollapsed", tracker, "SetCollapsed")
	end
	local managed = _G.RightManagedFrameContainer
	if type(managed) == "table" then
		slot("RMFC.showingFrames", managed, "showingFrames")
		slot("RMFC.dirty", managed, "dirty")
	end
	return "taintProbe: " .. table.concat(parts, " ")
end

local function PrintStatus()
	PrintChat("mode = |cffffd200%s|r |cff808080(API: %s)|r",
		B().mode,
		state.hooked and "modern container" or (type(ObjectiveTracker_Collapse) == "function" and "legacy" or "unknown"))
	PrintChat("|cffffff00/qti c|r collapse  |cffffff00/qti u|r unroll  |cffffff00/qti m|r minimize  |cffffff00/qti h|r hide")
	PrintChat("|cffffff00/qti options|r settings  |cffffff00/qti reset|r  |cffffff00/qti debug|r")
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
	elseif command == "reset" then
		ResetToDefaults()
	elseif command == "version" then
		PrintChat("running build |cffffd200v%s|r  (global PlaySoundFile untouched: %s)", ADDON_VERSION,
		tostring(PlaySoundFile == origPlaySoundFileSnapshot))
		FindDuplicateInstalls() -- refresh strayBuild
		if strayBuild then
			PrintChat("|cffffd200A second copy of this addon is also loaded (build %s).|r Delete the extra folder.", strayBuild)
		end
		PrintChat("Not this version? You are running an older folder -- delete every other QuestTrackerImp/QuestTrackerForever folder, then /reload.")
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
		-- Minimize diagnostics: what does the header look like right now and
		-- why? (this is the character-specific troubleshooting line)
		if tracker and tracker.Header then
			local h = tracker.Header
			local alpha = h.Text and h.Text.GetAlpha and h.Text:GetAlpha() or "?"
			PrintChat("minimize: headerAlpha=%s shown=%s instance=%s secretAuras=%s driftFixes=%s",
				tostring(alpha),
				tostring(tracker.IsShown and tracker:IsShown()),
				tostring(InInstance()),
				tostring(AurasAreSecret()),
				tostring(state.headerDriftFixes or 0))
			PrintChat("styles: lastWanted=%s (false=faded, true=normal, nil=not written yet)",
				tostring(state.lastHeaderStyleWanted))
			PrintChat("lastApply=%s ok=%s err=%s showRetries=%s hiddenTicks=%s",
				tostring(state.lastApplyResult), tostring(state.lastApplyOk), tostring(state.lastApplyErr),
				tostring(state.showRetries), tostring(state.hiddenTicks))
		end
		PrintChat("secureCall=%s mawGuard=%s checked=%s buggy=%s viaDelegate=%s driverHidden=%s alphaCovered=%s",
			tostring(state.secureMechanism), tostring(state.mawGuardInstalled),
			tostring(state.mawGuardChecked), tostring(state.mawGuardDemonstrated),
			tostring(state.mawGuardViaDelegate), tostring(state.driverHidden),
			tostring(state.alphaCovered))
		PrintChat("%s", TaintProbeLine())
		-- Account-specific troubleshooting: which character/account is this,
		-- and is there a leftover legacy file on it?
		local char = (UnitName and UnitName("player")) or "?"
		local realm = GetRealmName and GetRealmName() or "?"
		PrintChat("char=%s-%s legacyDB=%s migrated=%s",
			tostring(char), tostring(realm),
			type(QuestTrackerForeverDB) == "table" and "present" or "none",
			tostring(B().migratedFromForever))
		PrintChat("legacyModeWas=%s conflictWarned=%s (if 'another addon is forcing' appeared, disable the other tracker addon)",
			tostring(B().migratedLegacyMode), tostring(state.conflictLogged))
		-- Which addons are actually LOADED on this character? That is what can
		-- differ between two accounts on the same PC.
		local loaded = {}
		if type(C_AddOns) == "table" and type(C_AddOns.GetNumAddOns) == "function" and type(C_AddOns.IsAddOnLoaded) == "function" then
			for i = 1, C_AddOns.GetNumAddOns() do
				local name = C_AddOns.GetAddOnInfo(i)
				if type(name) == "string" then
					local ok, isLoaded = pcall(C_AddOns.IsAddOnLoaded, name)
					if ok and isLoaded then
						table.insert(loaded, name)
					end
				end
			end
		end
		PrintChat("loaded addons on this character (%d): %s", #loaded, table.concat(loaded, ", "))
		-- Has anything replaced the tracker's methods since we hooked them?
		local tr = GetTracker()
		if tr then
			local replaced = {}
			for _, key in ipairs({ "SetCollapsed", "Update", "Show", "Hide", "IsCollapsed" }) do
				local fn = tr[key]
				if type(fn) == "function" and type(state.hookedFuncs) == "table" and state.hookedFuncs[key] and fn ~= state.hookedFuncs[key] then
					table.insert(replaced, key)
				end
			end
			if #replaced > 0 then
				PrintChat("|cffffd200Also modified by other addons:|r %s (likely culprit)", table.concat(replaced, ", "))
			end
		end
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
