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
- **Minimize in instances (2.1.3):** in battlegrounds, arenas, dungeons and raids on 12.1 clients the header must not be restyled (that is the confirmed secret-aura taint path), so minimize mode **hides the tracker entirely** there instead of showing a full header. It reappears in its minimized form when you leave the instance (or when you switch to `/qti c`/`/qti u`). The options panel explains this under the Minimize choice.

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
