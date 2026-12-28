# QuestTrackerImp

A World of Warcraft addon that gives you full, permanent control over the Blizzard **objective / quest tracker**. Pick a behavior in **ESC → Options → AddOns → QuestTrackerImp** (or with short slash commands).

| Option | What you get |
|---|---|
| **Collapsed (rolled up)** — *default* | Tracker stays rolled up to Blizzard's collapse bar. Forever. Click the bar's arrow to open it; logging in, reloading, zoning or the game's own auto-expand always puts it back to collapsed. |
| **Unrolled (always expanded)** | Tracker stays open (unrolled) across login/reload/zoning. You can still fold it manually — it re-unrolls at the next login/zone. |
| **Minimized** | A small square around **Blizzard's own "+" button** on the right side. The header bar and title are hidden; the stock plus/arrow stays exactly where Blizzard puts it. No extra button. |
| **Hidden** | Tracker never visible; the quest modules (quests, scenario bar, widgets, achievements) are fully disconnected and the "new objective" chimes are muted (toggleable). |

Works on **Retail (Midnight 12.1.x)**, **WoW: Forever (1.6x)**, **Mists of Pandaria Classic**, **Cataclysm**, **Wrath / Titan Reforged**, **TBC Anniversary** and **Classic Era** (legacy fallback path included).

The TOC declares `## Interface: 120107, 120105, 16001, 50504, 40402, 38002, 30405, 20506, 11509`, so it loads as compatible on every current flavor. After a patch bumps a client's interface number, the addon may show as out-of-date until that number is added to the TOC (or tick "Load out of date AddOns"). Run `/dump select(4, GetBuildInfo())` in-game to see the exact number your client wants.

## Commands (short forms)

```
/qti                status + help
/qti c              collapsed (rolled up) - default
/qti u              unrolled (always expanded)
/qti m              minimized to Blizzard's + button
/qti h              hidden completely
/qti options        open the Settings panel
/qti sound          toggle muting tracker chimes in hide mode
/qti reset          restore defaults (collapsed)
/qti debug          print which client API path is in use
```

Word aliases also work: `collapse/collapsed/roll/rolled`, `expanded/unroll/unrolled/open/expand`, `minimize/min/minimized/show`, `hide/hidden`.

Legacy aliases from the addon's previous name still work: `/qtf`, `/questtrackerforever`, plus `/questtrackerimp`.

## Install

1. Copy the `QuestTrackerImp` folder into:
   - `World of Warcraft\_retail_\Interface\AddOns\` (retail / Forever)
   - `World of Warcraft\_classic_\Interface\AddOns\` (Classic / Mists)
   - ...or the matching `_classic_era_` / `_anniversary_` folder
2. Make sure the folder contains `QuestTrackerImp.toc` directly inside it (not nested twice).
3. Restart the client or `/reload`.

## How it works

- **Collapsed / Minimized**: a post-hook on `ObjectiveTrackerFrame:SetCollapsed` re-collapses the tracker whenever something that isn't *you* tries to expand it (scenario `ForceExpand`, another addon, module updates). Only a click on Blizzard's own arrow — or the minimize square — authorizes one expansion.
- **Unrolled**: the same hook works in reverse — anything that tries to fold the tracker is unfolded again, except your own arrow clicks.
- **Hidden**: `ObjectiveTrackerManager:SetCanAddModules(false)` + `RemoveAllModules()`, plus a 4×/second watchdog that re-hides the frame if anything shows it. Switching to any other mode (or `/qti reset`) re-registers everything via `ObjectiveTrackerManager:Init()`.
- **Edit Mode** is respected: while Edit Mode is active the tracker is left alone so you can position it.
- **Minimized** uses Blizzard's existing expand button — the addon only hides the header bar/title and draws a small square *behind* that button. Nothing new is inserted next to it.
- **Legacy clients** without the container API use `ObjectiveTracker_Collapse` / `ObjectiveTracker_Expand` and a single fallback "+" button in minimized mode.
- **Taint safety (2.1.0, learned over three rounds of BG reports):** the stack Blizzard shows in battlegrounds is `SetCollapsed -> Update -> ShouldShowMawBuffs -> GetAuraDataByIndex`. There is **no** addon-side way to toggle the tracker without tainting that path -- writing `isCollapsed`, calling `SetCollapsed`, and even `button:Click()` all run with addon code on the stack (12.1's `ShouldShowMawBuffs` reads a player aura unguarded and throws instead of returning `nil` whenever auras are secret; it is a known Blizzard bug, WoWUIBugs #882, fixed only in 12.1.7). So 2.1.0 does two things:
  1. **Guards `ShouldShowMawBuffs`:** when `C_Secrets.ShouldAurasBeSecret()` reports secret auras it answers `false`, and it `pcall`s the original as a backstop. This is the same fix Aurora/RealUI and KkthnxUI shipped, and it makes the throw impossible regardless of what tainted the tracker.
  2. **Rare, mode-owned state changes:** collapse/expand happens only at login, zone change and mode selection -- never in reaction to a click -- and the addon **never restyles Blizzard's header** anymore (touching its textures/alpha was the other confirmed taint source, per KkthnxUI's tracker-taint write-up).
  In `minimize` mode, pressing the `+` unrolls the tracker and it **stays unrolled** -- the old "rolls itself back up a split second later" fight is gone, because no scheduled apply is allowed to undo a toggle from the last ~2.5 s.
- **Minimize look (2.1.3):** the real header minimize is back -- Blizzard's bar/title fade out and only **their** `+` remains. No cover frame, no extra button. The fade is written only when the look actually changes (not on every refresh).
- **Why 2.2.6 still got blamed for `PerformEmote()` on the world map (fixed in 2.2.7):** the 2.2.6 delegate fix checked `CreateSecureDelegate` at call time — but on the Forever client Blizzard's `EnvironmentCleanup` **nils that global before gameplay code runs** (builds 70862/70888; forever-core #480/#485/#592), so the check found nothing and silently fell back to a *direct* tainted `SetCollapsed` at login. That poisoned the shared `FramePositionDelegate` exactly as before; the next combat world-map open ran `WorldMapFrame`'s OnShow map-reading emote (`PerformEmote()`, protected in combat) on the tainted delegate and blamed this addon. 2.2.7 adds the missing tier: `SecureClientCall` now tries (1) a secure delegate of Blizzard's own function (factory also captured at load, in case cleanup nils the global later), then (2) **`securecallfunction(fn, ...)`**, which runs the client function in its own security context — the fallback forever-core verified in-game on delegate-less Forever builds — and only calls directly when neither facility exists (ancient clients). It also routes **every remaining Blizzard write** through that tier, not just `SetCollapsed`/`RemoveAllModules`/`UpdateAll`: tracker `Show()`/`Hide()` (whose `OnShow` writes the same delegate — the out-of-combat defer alone never prevented the persistent taint), the minimized header `SetAlpha`s, `SetCanAddModules`/`Init`/`AssignModulesOrder`/`SetModuleContainer` in the feed disconnect/restore paths, the `/qti reset` show, and the legacy collapse/expand globals. `/qti debug` now prints `secureCall=delegate|securecallfunction|direct…` so the active tier is visible in the field. Finally, the `ShouldShowMawBuffs` guard is **probe-gated**: it is only installed when the original demonstrably throws while auras are secret (checked on entering instanced content), so fixed builds (12.1.7+) never carry its replacement-global taint at all; on a demonstrably buggy build it prefers installing a secure delegate of the original over an addon closure.
- **The real ACTION_BLOCKED cause (2.2.6):** `tracker:SetCollapsed()` runs `self:Update()`, whose **last statement is `ManageFramePositions()` -> `FramePositionDelegate:SetAttribute(...)`** -- the same shared secure delegate `ShowUIPanel` uses for `panel-show`. Writing it from addon code taints it, and the taint lies dormant until that handler next runs **in combat**, which is exactly when the world map opens and `SetPassThroughButtons` gets refused. So one collapse at login was poisoning every later combat map open. Three fixes: (1) every addon-initiated call that lands on that tail -- `SetCollapsed`, `RemoveAllModules`, `UpdateAll` -- now runs through `CreateSecureDelegate` **wrapping Blizzard's own function** (forever-core #362/#585: a delegate around an addon *closure* re-taints the body, so the client function itself must be passed); (2) the `SetCollapsed` post-hook no longer runs addon code inside Blizzard's call -- it snapshots what it needs and does its bookkeeping one frame later, outside that stack (Carrot, the same client's tracker addon, hit this identically); (3) `Update()` also touches SmartNavigation/gamepad state via the same call, so all of it benefits from (1).
- **The sound hook is gone entirely (2.2.5):** for several versions the addon replaced the global `PlaySoundFile` (to mute tracker chimes in hide mode) -- but the tracker chimes with `PlaySound(SOUNDKIT.UI_QUEST_ROLLING_FORWARD_01)`, so that hook **never muted anything**; it only ever put addon code on a Blizzard global for the whole session. It is now deleted, along with the "Mute tracker chimes while hidden" option and `/qti sound`, which existed only to feed it. Hide mode still kills the chimes, structurally: it empties the container's module list, and every chime in the tracker fires from `LayoutContents()`, which only runs for modules in that list. `/qti debug` now reports whether the sound global is still Blizzard's own.
- **Quiet while the world map is open (2.2.5):** the `SetCollapsed` post-hook no longer schedules any addon work if `WorldMapFrame:IsShown()`. Blizzard re-runs `container:SetCollapsed()` from its own `Update()` inside the map's `RefreshAllDataProviders`, and since 12.1.5 `SetPassThroughButtons` is protected -- addon frames on that stack get an `ADDON_ACTION_BLOCKED` blamed on the addon.
- **No ACTION_BLOCKED from combat Show/Hide (2.2.4):** the tracker is never shown or hidden from addon code while in combat lockdown any more (the change is deferred to `PLAYER_REGEN_ENABLED`). The tracker's `OnShow` drives the managed-frame/panel state that Blizzard walks when the world map opens, and since 12.1.5 `SetPassThroughButtons` is protected -- tainted panel state there surfaces as "ADDON_ACTION_BLOCKED ... protected function" blamed on whichever addon touched it last.
- **No permanent global sound hook (2.2.4):** the addon used to replace the global `PlaySoundFile` for the whole session (for hide-mode chime muting). That means every later Blizzard call ran on top of addon code -- including the UI panel manager, which plays sounds while opening the world map. The global is now only replaced while hide mode is actually active, and restored exactly afterwards.
- **Cleanup pass (2.2.3):** removed the dead first-generation machinery (`ShowBlockedChat` and its throttle, `headerPressed`, `lastRealCollapsed`, `manualExpand`, `HEADER_CLICK_WINDOW`), rewrote the comment blocks that still described abandoned designs (the old "Click() is secure" model, the old "stock header stays visible in instances"), and fixed `QuestTrackerImp.CollapseNow()` / `ExpandTemporarily()` -- they called the legacy globals even on modern clients; they now simply set the mode. No behaviour change: all 109 behavioural + 6 persistence tests pass before and after.
- **Empty tracker (2.2.2):** with **no tracked quests** Blizzard's own `Update()` hides the tracker (`if prevModule then Show() else Hide()`) -- so pressing `+` on an empty tracker legitimately shows nothing. That is Blizzard's behaviour, not this addon's. The content check now uses the frame height as evidence when modules cannot answer (a tracker barely taller than its 32px header is empty), so an empty tracker is never force-shown into a phantom box, and a tracker with rows is never left invisible.
- **Pressing + always unrolls and stays visible (2.2.1):** a player's arrow click now records the intent "I want to see this" and overrides the content check that decides whether the tracker may stay hidden. Modules that cannot report content on some clients no longer cause the tracker to be treated as empty (the addon falls back to counting registered modules). If the tracker somehow still stays hidden after an expand, the addon says so in chat with the exact state (`shown`, `collapsed`, `hasContent`, `showRetries`).
- **Login actually applies the mode (2.2.0):** the scheduled login apply used to skip itself whenever a collapse change had just happened -- but Blizzard's *own* login sequence collapses the tracker, and that was being mistaken for a player click. The result was the exact field state `collapsed=false / shown=false / headerAlpha=1` until a manual `/qti m`. Now only a **real player arrow click** arms the "leave it alone" window (detected from the client-wide mouse event plus the call stack), and the scheduled apply **verifies its result and retries up to 3 times** if something overrides it. The minimized fade is also recomputed after every collapse change, so it can never be left in a half-applied state.
- **Tracker stays visible (2.1.9):** Blizzard's own `Update()` hides the container when it has nothing to draw, and a hidden frame never re-shows itself -- that was "I see nothing until I type /qti m". Collapse/minimize modes now enforce visibility whenever the tracker has content, recover from the exact `collapsed=false + shown=false` state seen in the field, and keep an *empty* tracker hidden (no phantom box). `/qti debug` now also reports `lastApply`, `showRetries` and `hiddenTicks`, and `InEditMode()` always returns a real boolean (it printed `nil` before).
- **Interference detector (2.1.8):** if another addon hides the tracker (a UI-hider, another tracker addon -- and addons can be enabled per character), the addon now re-shows it and **names the culprit** from the call stack. `/qti debug` additionally lists the addons loaded on that character and flags tracker functions that other addons replaced after load. Hide mode is exempt (it must stay hidden).
- **Verify the running build (2.1.7):** the green login line now includes the build version (`QuestTrackerImp v2.1.7: ... mode active`), `/qti version` prints it on demand, and a second copy of the addon loaded from another folder is detected and named. If this character shows old-style behaviour (no settings surviving, `+` hiding the tracker), the login line will prove which build is actually running there.
- **Per-account differences (2.1.6):** save data is per WoW account, and accounts often live on different PCs with different addons. Three hardening changes: the legacy `QuestTrackerForeverDB` migration now runs **once** (a stale file on one account used to keep resurrecting the old mode at every login); installed *and loaded* old copies are reported; and if another addon instantly re-collapses/re-expands the tracker after us, the addon detects it and prints one warning naming the conflict instead of appearing broken. `/qti debug` now also prints character, legacy-DB presence and the conflict flag. Also fixed: an explicit `/qti u` no longer consumes the once-per-login unroll budget twice, and explicit mode commands always apply immediately.
- **Per-character reliability (2.1.5):** minimize no longer trusts an early "tracker not shown yet" refresh (Blizzard hides the tracker during loading screens; that used to cache the wrong look and the title stayed visible for the whole session on some characters). A watchdog also self-heals the faded header if another addon restores it, and `/qti debug` prints the exact header state plus a drift counter for troubleshooting per character.
- **Minimize in instances (2.1.4):** in battlegrounds, arenas, dungeons and raids on 12.1 clients the header must not be restyled (that is the confirmed secret-aura taint path), so minimize mode **hides the tracker entirely** there instead of showing a full header. It reappears in its minimized form when you leave the instance. The trigger is **`IsInInstance()`** -- *not* `C_Secrets.ShouldAurasBeSecret()`, which reports true in ordinary open-world play on some 12.1 builds (that mistake made `/qti m` behave like `/qti hide` after every reload).

## Notes

- The addon only touches the *display* of the Blizzard tracker; it never tracks/untracks quests or changes game data.
- Don't run it alongside ElvUI or another tracker replacement — two addons controlling the same frame is never fun.
- Your choice is saved account-wide in `QuestTrackerImpDB` (SavedVariables) and is restored on login/reload. Settings are read through the live global on every access (never a cached copy), so the mode also persists on clients that load SavedVariables **after** the addon code — this was the "mode resets to default every reload" bug, fixed in 1.3.0. Settings from the previous name (`QuestTrackerForeverDB`) are migrated automatically.
- If you upgraded from an older copy, **delete the old `QuestTrackerForever` folder** — two copies fight over the tracker and can make your chosen mode look reset. The addon now detects such leftovers at login and tells you in chat (`/qti debug` lists them).

## Files

```
QuestTrackerImp/
  QuestTrackerImp.toc   -- addon manifest (multi-client interface list)
  Core.lua              -- everything: modes, hooks, options panel, slash commands
  icon.tga              -- addon list icon
  README.md
```
