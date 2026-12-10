# Phase 1: end-of-phase engineering review

Phase 1 is complete, and I am stopping here for your feedback. Phase 2 has not been started.

One limit applies to everything below: **none of this has run in Roblox Studio yet.** All
testing used an emulation of the engine. See section 5 and the Studio checklist at the end.

## 1. What was implemented and how it fits together

Two folders, each usable on its own:

- **`ReplicatedStorage.NovaKit`**: shared and client code.
  - `Net`: validated, rate-limited remotes
  - `Loader`: Init/Start
  - `Path`, `Storable`
  - client `ReplicatedState`/`PlayerData` and `CurrencyClient`
  - vendored Signal and Trove
- **`ServerScriptService.NovaKitServer`**: server code.
  - `DataService` on ProfileStore
  - `CurrencyService` on DataService
  - `StateReplicator`
  - vendored ProfileStore

A request flows like this:

1. **Request.** A client calls a remote. `Net` drops it if it is over the rate limit or has the
   wrong arguments.
2. **Change.** Game code asks `CurrencyService`/`DataService` to change data.
   - Every write is validated (`Storable`).
   - The write updates the ProfileStore profile, and ProfileStore saves it.
   - The write notifies `OnChanged` listeners.
   - The write marks the path for `StateReplicator`.
3. **Replicate.** At most 20 times a second per player, the replicator sends the latest values of
   the changed paths to the owner only.
4. **Display.** On the client, `ReplicatedState` applies them copy-on-write to frozen tables and
   fires `Observe`/`OnChanged` for the paths whose values changed. UI reads from there.
   `CurrencyClient` is a thin view over the `"Currencies"` key.

## 2. Decisions and rationale

The full list is in [PROJECT_STATE.md](PROJECT_STATE.md#decisions). The consequential ones:

- **ProfileStore, wrapped rather than hidden.** Session locking and shutdown saves are the hard
  part of player data, and ProfileStore does them well. DataService adds:
  - lifecycle, migrations, validation, listeners and replication;
  - `GetProfile` as the escape hatch.
- **Validate on write.** A NaN or an Instance in player data otherwise fails the *whole* save
  later, far from the bug. DataService raises an error at the line that wrote it.
- **Own replicator, not Replica.**
  - What we gain:
    - owner-only state;
    - path patches merged at a fixed rate;
    - frozen client state, so change detection is exact;
    - DataService writes are the only write API.
  - What it costs: about 600 lines we maintain.
- **Own Net, not Zap/Comm.** Validation and rate limits at the boundary, with no build step. It
  is thin enough to swap the transport later.
- **Composition through `RegisterKey`.** CurrencyService owns `"Currencies"` inside
  DataService. Phase 2 systems can own their keys the same way.
- **Errors for bugs, `false`/`nil` for normal conditions.** Nothing silently ignores a
  negative amount. A player who isn't loaded can't crash gameplay code.
- **Doubles capped at `Max`.** This is simple and fast. Whether it is enough for an incremental
  game is the first Phase 2 decision.

## 3. APIs with examples

Full reference: [API.md](API.md). One purchase, end to end:

```lua
-- server
local Data = DataService.new({
	StoreName = "PlayerData",
	Template = { Pets = {} },
	Replicate = { "Pets" },
})
local Currency = CurrencyService.new(Data, { Coins = { Leaderstat = true }, Gems = { Integer = true } })
Data:Start()

Net.OnServerInvoke("BuyPet", { Net.OneOf({ "Cat", "Dog" }) }, function(player, petId)
	if not Currency:SpendMany(player, PET_PRICES[petId], `Pet:{petId}`) then
		return false
	end
	Data:Insert(player, "Pets", { Id = petId, Level = 1 })
	return true
end, { RateLimit = 4 })

-- client
CurrencyClient.Observe("Coins", function(coins)
	coinsLabel.Text = tostring(coins)
end)
PlayerData:Observe("Pets", function(pets)
	renderPets(pets or {})
end)
buyButton.Activated:Connect(function()
	Net.Function("BuyPet"):InvokeServer("Cat")
end)
```

## 4. Edge cases handled

- **Player lifecycle**
  - A player leaving while their data loads.
  - A migration that yields.
  - Another server taking the session: the player is kicked with a clear message, and cleanup
    writes are saved first.
  - Server shutdown: cleanup writes are saved, and nobody is kicked.
  - Players already in the game when `Start` runs.
  - Leaving and rejoining: the session is released and loads again.
- **Saved data**
  - A failing migration: the player is kicked and the saved data is left untouched.
  - Migrated data that can't be saved.
  - Data from a newer game version: refused, so a rollback can't overwrite it.
  - Keys added to the template later.
  - Values of the wrong type compared with the template: a warning.
  - Reserved keys.
- **Writes**
  - NaN and inf, invalid UTF-8, Instances, functions and cycles.
  - Mixed or holey tables.
  - Writes that would create array holes.
  - Paths through missing tables.
- **Currencies**
  - Concurrent purchases.
  - Negative or fractional amounts.
  - Overflow, which is capped at `Max`.
  - Saved balances that are corrupt or out of range, and a balances table that was overwritten:
    these are repaired on load with a warning.
  - Duplicate rewards across servers: `ClaimOnce`.
  - A listener changing balances in the middle of a batch.
  - Very frequent transactions.
- **Network**
  - Spam: per-player token buckets.
  - Wrong types or extra arguments.
  - Oversized or invalid strings, NaN numbers.
  - Values not in an allowed list.
  - Handler errors: nothing leaks to the client.
  - Clients asking for repeated snapshots.
- **Replication**
  - Clients that start late: the snapshot is sent on request.
  - Thousands of writes in one frame: at most one message.
  - More than 64 dirty paths: they collapse to their top-level keys.
  - Listeners on parents and children of a path.
  - Path key collisions on the client.
  - Private keys are never sent.

## 5. What was tested, and the results

**Tests:** 133 tests, all passing, in both Immediate and Deferred signal modes.

| Spec | Tests |
|---|---|
| DataService | 36 |
| DataServiceLive | 6 |
| CurrencyService | 21 |
| Replication | 21 |
| Net | 14 |
| Path | 9 |
| Loader | 8 |
| Storable | 7 |
| Example | 3 |
| Harness (checks the emulator itself) | 8 |

**How they run:** `python3 tests/run.py` runs the real source files under the Luau CLI. Each
spec runs against `tests/harness/Roblox.luau`, an emulation of the engine. It provides:
- a virtual clock, the task scheduler, Instances and Players;
- remotes with Roblox-style argument copying;
- DataStores in two modes:
  - **"Studio without API access":** ProfileStore runs its offline mock.
  - **"Live server" (new):** in-memory DataStores, so ProfileStore runs its real DataStore code.

**Planted bugs:** to check that the tests can fail, I planted 47 bugs one at a time. All 47
were caught.

| Area | Planted | Caught |
|---|---|---|
| DataService | 17 | 17 |
| CurrencyService | 12 | 12 |
| Replication | 11 | 11 |
| Net and Loader | 7 | 7 |

**Static checks:**
- strict type check with luau-lsp, new and old solver: 0 errors
- selene: 0 warnings
- StyLua: clean
- Rojo builds the models and the example place

**Bugs the tests found and I fixed:**
- **Earlier in the phase:**
  - `WaitForReady` resumed before that snapshot's `Observe` callbacks had run.
  - Client listener keys collided (`{"A", 1}` and `"A.1"`).
  - Loader keyed modules by full path.
  - A Loader watchdog cancel error.
  - A corrupt balances table was not repaired.
  - DataService had an unreachable defensive branch.
- **During this review:**
  - **`AddMany`/`SpendMany` race.** A listener reacting to the first currency in a batch could
    have its change overwritten by the rest of the batch. The batch now writes everything in one
    step before notifying.
  - **Wrong behavior on shutdown and session takeover.**
    - At server shutdown, players were kicked with "Your data was opened on another server".
    - `ObservePlayers` cleanup writes were lost at shutdown and on session takeover, because they
      ran after the final save.
    - Fixed by hooking ProfileStore's `OnLastSave`. This was found and verified with the new live
      DataStore tests.
  - **Type errors for users.**
    - `DataService.new({...})` did not type-check in user code under the new solver, because
      ProfileStore's `Profile<T>` broke inference of `T`.
    - Under the old solver, the library itself had type errors.
    - Both are fixed. My earlier "type check passes" covered only the new solver.
  - **Tests that assumed Immediate signals.** Three tests depended on handlers running
    immediately. They now pass in Deferred mode too.

**What this does *not* prove:**
- that the emulation matches Roblox;
- behavior against real DataStores: throttling, the per-key write cooldown and size limits are
  not emulated;
- real MessagingService and real multi-server behavior: "another server" was simulated by
  sending ProfileStore's own message;
- real network conditions;
- performance on phones. The only performance number is about 65 ms of CPU for 25,000 currency
  transactions in the Luau CLI.

## 6. Weaknesses and possible bugs

Most important first:

1. **Never run on Roblox.** The emulator could differ in timing (deferred events, remote
   queuing) or in how remotes copy values. These would show up in Studio first.
2. **Live tables on the server.** `Get`/`GetData` return the real tables. Code that changes them
   directly skips validation, replication and listeners. The values passed to `Set`/`Insert` are
   not copied either.
3. **Whole arrays are resent** on `Insert`/`Remove`. Fine for small inventories; costly for
   hundreds of items changing often.
4. **No load timeout.** During a DataStore outage the player waits with no data and no kick, for
   as long as they stay. The UI needs a loading state.
5. **Number range.** Doubles are exact to about 9e15 and capped at 1e308. Late-game incremental
   numbers may need more.
6. **Server `OnChanged` is coarse.** It fires for overlapping writes even when the value didn't
   change.
7. **Up to 5 minutes of progress can be lost if a server crashes.** That is ProfileStore's
   auto-save period. Normal leaves and shutdowns save; a crash loses changes since the last
   auto-save. Robux purchases in Phase 6 must save explicitly.
8. **Smaller items.**
   - Repairs made on load don't fire `Changed`.
   - Batch `Changed` events can report an already-outdated `newBalance`.
   - Leaderstats show large numbers in scientific notation.
   - `ClaimOnce` keys grow forever.
   - Only one DataService per server.

## 7. What could be simplified

- **DataService write methods.** `Increment`, `Insert` and `Remove` could all be expressed with
  `Update`. I kept them because they check types and array bounds for you, but they are about
  120 of DataService's 1000 lines.
- **`Path`'s parse cache.** It is an optimization I didn't measure. It could go until profiling
  shows a need.
- **`StateReplicator`'s general channel API.** Phase 1 itself only uses the `"Data"` channel.
  It stays because Phase 2 needs unsaved replicated state.
- **The emulator** (about 1,850 lines) is the largest file in the repo. It is test-only, but
  every Roblox behavior it copies is something to keep in sync.

## 8. Would I change the architecture?

Not the shape. Server-authoritative services, owner-only replication and composition through
`RegisterKey` hold up. Three changes I would consider, in order:

1. **`Data:Batch(player, fn)`.** Several writes, then one round of notifications. CurrencyService
   needed this internally for `SpendMany`. Phase 2 purchases need it too: spending currency and
   adding a generator should look like one change to listeners.
2. **Copy-on-read or frozen results from `Get`.** This removes the live-table foot-gun, at the
   cost of allocations. Alternatively, keep `Get` fast and add a debug mode that detects direct
   edits.
3. **Array operations in replication** (insert/remove patches instead of whole arrays), only if
   measurements show inventories are a bandwidth problem.

## 9. How it supports Phase 2

- **Generator and upgrade state:** `DataService:RegisterKey`, validated writes, migrations.
- **Costs:** `CurrencyService` with all-or-nothing `SpendMany`, caps, and reasons for analytics.
- **Unsaved replicated state:** a second `StateReplicator` channel for rates and multipliers.
- **Purchase requests:** `Net` checks and rate limits.
- **Ordered startup:** `Loader` `Init`/`Start`.

## 10. Recommendations

1. **Play-test the example place in Studio before Phase 2.** The checklist is below.
2. **Decide the number representation first.** Plain doubles up to 1e308, or a big-number type.
   It changes how CurrencyService stores balances, and changing it later needs a migration.
3. **Add `Data:Batch` at the start of Phase 2** (see section 8).
4. **Compute production from timestamps** rather than per-tick writes. It costs less CPU and
   bandwidth, and Phase 6 offline progress gets it for free.
5. **Connect `Net.Rejected` and `CurrencyService.Changed` to analytics** when Phase 6 arrives.
   They are the hooks for exploit detection and economy tracking.

### Studio checklist

1. **Build and open the example place.** Build `NovaKit-Dev.rbxl` with
   `rojo build default.project.json -o NovaKit-Dev.rbxl`, or open the prebuilt one, and press
   Play.
   - Server Output: `[ProfileStore]: Roblox API services unavailable - data will not be saved`.
   - Client Output (the order of these lines can vary slightly):
     - `Replicated keys: Clicks, Currencies, Inventory, Level, Settings`. This proves
       `LastLogin`, `_Version` and `_Claims` stayed on the server.
     - Coins going 0 → 500 → 505 → 205
     - `Redeem LAUNCH: true (Redeemed)`
     - `Buy Sword: true (Bought)`
     - `Can afford a Shield: false`
   - The player list shows Coins = 205.
2. **Test real saving.**
   1. Publish the place and turn on *Game Settings → Security → Enable Studio Access to API
      Services*.
   2. Play, stop, and play again.
   3. The second session should show:
      - `Redeem LAUNCH: false (Already redeemed)`
      - Coins starting at 205, then 210 after the clicks
      - `Buy Sword: false (Not enough currency)`
      - `Inventory has 1 item(s)`
3. **Test with two players.** Use *Test → Clients and Servers → 2 players*. Each client should
   print only its own Coins and Inventory, and both players should appear in the player list.
4. **Check the rate limit.** Clicking is limited to 10 a second. In the example, the 5 clicks
   fired 0.2 s apart all count.

If any of these doesn't match, send me the Output text and I'll fix it before Phase 2.
