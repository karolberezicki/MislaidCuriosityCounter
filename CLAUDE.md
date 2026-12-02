# MislaidCuriosityCounter - WoW Addon

## Overview
Counts the Mislaid Curiosities collected during a delve run. The counter frame is visible only inside delves, resets on every delve entry (a `/reload` or relog inside the delve restores the count — that is not an entry), and counts both normal click-to-loot pickups and walk-over pickups made with the Dundun's Favor curio (Midnight Season 2), which consumes curiosities on contact without a loot window.

## Architecture
Single-file Lua addon (`MislaidCuriosityCounter.lua`) with no external dependencies. Target: WoW 12.1.7 (Interface 120107).

### Delve detection
`GetDelveStatus()` predicate: `instanceType == "scenario"` AND (`difficultyID == 208` OR (`C_PartyInfo.IsPartyWalkIn()` AND NOT `C_DelvesUI.HasActiveTale()`)). The scenario gate is mandatory — `IsPartyWalkIn()` is also true in follower dungeons. The Tale guard (`IsInTale()`, 12.1.7) is only consulted on the walk-in branch: Tales run on the delve framework (tiered entrance, delve difficulty picker) but the scenario maps added in 12.1.7 use difficulty 12, and Blizzard's scenario tracker uses `HasActiveTale()` to tell a Tale from a delve. A real delve returns on 208 first, so the guard can never hide one. Transitions are evaluated on a delay: `PLAYER_MAP_CHANGED`/`WALK_IN_DATA_UPDATE` go through a 0.5s latest-wins token debounce (`ScheduleEvaluate`) because `IsPartyWalkIn()` still returns true momentarily after leaving a delve (pattern taken from Plumber's delve module); `PLAYER_ENTERING_WORLD` evaluates immediately plus direct re-checks at 0.5/1/3s (bypassing the token so event bursts can't cancel them) because map data lags loading screens.

### Counting pipeline — three signals, one sink (`AddCuriosity`)
Counting modes are mutually exclusive (`db.countMode`): **loot** (default, S1+S2) or **currency** (S3 escape hatch, `/mcc currency`). No cross-source dedup is needed because of the exclusivity.

- **S1 — manual loot:** on BOTH `LOOT_READY` and `LOOT_OPENED` (READY can double-fire; fast-loot addons can clear slots before OPENED — scanning both idempotently makes ordering irrelevant), scan `GetLootSourceInfo(slot)` (alternating `<guid, quantity>` pairs), parse GameObject GUIDs, match objectID against `MISLAID_OBJECT_IDS`, dedup via the per-run `seen` GUID set. The set is **persisted in SavedVariables** so a reopened half-looted curiosity can't double-count even across `/reload`.
- **S2 — Dundun's Favor contact pickup:** self `CHAT_MSG_LOOT` (arg 12 == player GUID) → itemID from `item:(%d+)` → count if in `CHUNK_ITEM_IDS` (Chunk of Companion Experience — what a contact-consumed curiosity grants; 254757 is the Midnight item, 22807x the TWW ones) **or** the link's display name contains `CHUNK_NAME_SUBSTRING` ("Companion Experience" — catches unknown quality/patch variants on English clients). Suppressed while a loot window is open (flag trusted max 15s without loot events) or within 2.5s of the last loot-window activity (`LOOT_READY/OPENED/SLOT_CLEARED/CLOSED` all stamp it) — this keeps window-looted chunks (curiosities counted by S1, Sturdy Chests) out. Also suppressed 5s after `SCENARIO_COMPLETED` (end-of-run ceremony guard) and within 3s of a tracker-fallback count (cross-signal dedup). Deliberately NO S2-vs-S2 dedup: every qualifying message is one pickup.
- **S3 — hidden tracker currency 3253** ("EVERGREEN Delves - Tracker - Mislaid Curiosity - Weekly Cap"): in loot mode it is a **self-healing fallback** — a positive delta with no S1/S2 count in the last `CROSS_SIGNAL_DEDUP_SECONDS` (3s) is counted itself (covers unknown object/item IDs and pickups that emit no client loot event); a delta right after an S1/S2 count is ignored as the same pickup, and S2 symmetrically ignores chunk messages within 3s of a tracker count. Order-independent: whichever signal lands first wins. In currency mode it is the ONLY counter (weekly-capped and possibly bountiful-only, hence not the default). Residual risk either way: a tracker tick delayed >3s past its loot event counts twice; caps/bountiful gating can silence the fallback — debug logs every tick and every suppression.

### Run lifecycle
`EvaluateDelveState()` diffs the predicate against `state.inDelve` and dispatches `OnDelveEntered`/`OnDelveLeft` on transitions only (idempotent). On entry: restore `db.currentRun` ONLY when the last `PLAYER_ENTERING_WORLD` (<10s ago) had `isReloadingUi` or `isInitialLogin` AND `currentRun.instanceMapID` matches — i.e. reload/relog inside this delve. Every other entry resets (user-chosen literal rule: stepping out and straight back in resets too). On exit: hide frame; `currentRun` stays in SV (enables the relog restore; next entry overwrites).

### Counter frame
Plain `CreateFrame`, icon (chunk item icon with static fallback) + count text, drag-to-move with position in `db.pos` (`SetDontSavePosition(true)` + `SetUserPlaced(false)` keep layout-local.txt from fighting the SV restore), `/mcc lock` = `EnableMouse(false)` (click-through), `/mcc scale 0.5-3` = `SetScale` via `db.scale` (multiplies with global UI scale; users on heavily scaled-down UIs bump it up). Show/Hide driven exclusively by the run lifecycle — never visible outside delves.

## Event flow
1. `ADDON_LOADED` → `InitDB()`, `CreateUI()`, register game events (`WALK_IN_DATA_UPDATE`/`SCENARIO_COMPLETED` gated by `C_EventUtils.IsEventValid` + pcall)
2. `PLAYER_LOGIN` → cache player GUID, `RegisterSlashCommands()`
3. `PLAYER_ENTERING_WORLD` → store PEW flags in `state.pewContext`, evaluate + 0.5/1/3s direct re-checks
4. `PLAYER_MAP_CHANGED` / `WALK_IN_DATA_UPDATE` → `ScheduleEvaluate(0.5)`
5. `LOOT_READY`/`LOOT_OPENED` → window flag on, stamp time, `ScanLootWindow()` (S1); `LOOT_SLOT_CLEARED` → stamp; `LOOT_CLOSED` → flag off, stamp (double-fires, harmless)
6. `CHAT_MSG_LOOT` → S2; `CURRENCY_DISPLAY_UPDATE` → S3; `SCENARIO_COMPLETED` → completion blackout stamp

## WoW API notes
- **GameObject GUID layout:** `GameObject-0-serverID-instanceID-zoneUID-objectID-spawnUID` — objectID is the 6th hyphen field. The `GameObject` type-prefix check is mandatory (Creature GUIDs share the shape; npcIDs must not be matched against the object table).
- **`GetLootSourceInfo(slot)`** returns alternating `<guid, quantity>` pairs (multiple pairs when AoE loot merges sources).
- **`CHAT_MSG_LOOT` retail payload:** text(1), playerName(2), languageName(3), channelName(4), playerName2(5), specialFlags(6), zoneChannelID(7), channelIndex(8), channelBaseName(9), languageID(10), lineID(11), **guid(12)**. Covers both "You receive loot:" (window) and "You receive item:" (pushed — the Dundun's Favor grant).
- **Midnight secret values:** `issecretvalue`/`canaccessvalue` shimmed at the top; every externally-supplied payload we compare (chat text/guid, loot GUIDs, currency args) goes through `CanAccess()` first.
- **`C_PartyInfo.IsPartyWalkIn()` quirks:** true in follower dungeons (hence the scenario gate); still true momentarily after leaving a delve (hence the 0.5s debounce). `C_DelvesUI.HasActiveDelve` was rejected by Plumber for failing on relog inside a delve — same reasoning here.
- **`CURRENCY_DISPLAY_UPDATE`** payload: `currencyID, quantity, quantityChange, quantityGainSource, quantityLostSource`; also fires payloadless as a full refresh — guard nils.
- **Delve difficultyID** is 208 (Difficulty DB2, TWW through 12.1.7). The code reads `DifficultyUtil.ID.Delves or 208`, but `DifficultyUtil.ID` has no `Delves` key (checked 12.1.0–12.1.7), so the literal 208 is what applies; `/mcc` prints the live values for verification.

## Critical Lua pattern
**Declare all shared `local` variables at the top of the file.** Lua closures capture locals in scope at function definition time. A function defined on line 100 cannot see a `local` declared on line 200 — it silently reads a global (nil) instead. (Same rule as LastMount; runtime flags live in the single top-level `state` table.)

## Data tables & calibration
12.1 game data (Midnight) is partly unverifiable outside the game; the addon ships with known IDs and a calibration mode:
- `MISLAID_OBJECT_IDS` — known: 455914. New Midnight variants: `/mcc debug`, loot one, read the "loot source" line, add the 6th GUID field.
- `CHUNK_ITEM_IDS` — known: 228071/228072/228073 (TWW), 254757 (Midnight). New variants: debug prints every self-loot itemID+name in delves, and `CHUNK_NAME_SUBSTRING` catches them by name anyway on English clients. Nonexistent IDs in the table are harmless.
- Unknown IDs no longer lose counts — the tracker fallback (S3) counts them and debug prints "counted via tracker fallback"; use the surrounding debug lines to fold the real IDs into the tables.
- Debug also taps `CHAT_MSG_CURRENCY` and player `UNIT_SPELLCAST_SUCCEEDED` (delve+debug only) plus ALL currency deltas in delves — for discovering how a pickup announces itself if both loot chat and tracker stay silent.
- Tunables at the top: `LOOT_WINDOW_SUPPRESS_SECONDS` (2.5), `COMPLETION_SUPPRESS_SECONDS` (5), `CROSS_SIGNAL_DEDUP_SECONDS` (3), `PEW_CONTEXT_SECONDS` (10).

## Slash commands
- `/mcc` (or `/mislaidcuriositycounter`) — status + live detection diagnostic (instanceType, difficultyID, instanceMapID, IsPartyWalkIn, HasActiveTale, mode/scale/debug/lock)
- `/mcc reset` — reset the current run (outside a delve: clear the stored run)
- `/mcc debug` — toggle calibration logging
- `/mcc lock` / `unlock` — click-through toggle
- `/mcc scale <0.5-3>` — resize the counter frame (persisted)
- `/mcc resetpos` — restore default frame position
- `/mcc currency` — toggle experimental tracker-currency counting mode

## Files
- `MislaidCuriosityCounter/MislaidCuriosityCounter.toc` — addon metadata, Interface: 120107 (12.1.7)
- `MislaidCuriosityCounter/MislaidCuriosityCounter.lua` — all logic in one file
- `assets/CHANGELOG.md` — full release history, newest first, `## <version> (<date>)` headings with user-facing bullets; add an entry with every `## Version` bump
- `release.ps1` — zips the inner folder as `MislaidCuriosityCounter_<## Version>.zip` (requires the inner folder to keep the outer folder's name)
