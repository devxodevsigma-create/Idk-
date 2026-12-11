# NovaKit API (Phase 1)

Every module also documents itself in a comment at the top of its file.

**Conventions**

- **Paths** address values inside data. Either a dot string, `"Settings.Music"` (every segment
  is a string key), or an array, `{ "Inventory", 3, "Level" }` (needed for array indices). See
  [Path](#path).
- **Errors vs. return values.** A *programming mistake* raises an error at the caller's line.
  Examples: unknown path, a value DataStores can't save, a negative amount, an unknown currency.
  A *normal runtime condition* returns `false`/`nil`. Examples: the player's data isn't loaded
  (still joining, leaving, or the session ended), or a player can't afford something.
- **Nothing a client sends is trusted.** Clients only read replicated copies and send requests,
  which the server checks with `Net`.

Contents: [DataService](#dataservice) · [CurrencyService](#currencyservice) ·
[StateReplicator](#statereplicator) · [ReplicatedState / PlayerData](#replicatedstate--playerdata) ·
[CurrencyClient](#currencyclient) · [Net](#net) · [Loader](#loader) · [Path](#path) ·
[Storable](#storable)

---

## DataService

`ServerScriptService.NovaKitServer.DataService` · server

Player data on top of [ProfileStore](https://github.com/MadStudioRoblox/ProfileStore).

ProfileStore provides:
- session locking, so the same data can't be open on two servers
- auto-save and saving on shutdown

DataService adds:
- the player lifecycle
- migrations
- validated writes
- change listeners
- replication to the owning client

### `DataService.new(config) -> DataService<T>`

| Field | Type | Default | Meaning |
|---|---|---|---|
| `StoreName` | `string` | required | DataStore name |
| `Template` | `T` (table) | required | Data for new players; missing keys are added to existing data on load (ProfileStore `Reconcile`) |
| `Replicate` | `{ string }?` | `{}` | Top-level keys sent to the owning client. Everything else stays on the server |
| `Migrations` | `{ (data) -> ...any }?` | `{}` | `Migrations[n]` upgrades data from version n-1 to n. It may change `data` in place or return a new table |
| `KeyPrefix` | `string?` | `"Player_"` | Profile key is `KeyPrefix .. UserId` |
| `Mock` | `boolean?` | `false` | Use ProfileStore's in-memory mock (nothing saved) |
| `KickMessage` | `string?` | "Your data could not be loaded. Please rejoin." | Shown when loading fails |
| `ReplicationRate` | `number?` | `20` | Max replication messages per second per player |

`_Version` and `_Claims` are reserved top-level keys; the template must not use them.

Only one DataService can be started at a time, because it replicates on the `"Data"` channel.

```lua
local Data = DataService.new({
	StoreName = "PlayerData",
	Template = { Level = 1, Inventory = {}, Settings = { Music = true }, LastLogin = 0 },
	Replicate = { "Level", "Inventory", "Settings" }, -- LastLogin stays private
	Migrations = {
		function(data) -- v1: Music used to be "on"/"off"
			if type(data.Settings) == "table" and type(data.Settings.Music) == "string" then
				data.Settings.Music = data.Settings.Music == "on"
			end
		end,
	},
})
Data:Start()
```

### Lifecycle

**`Data:RegisterKey(key, default, { Replicate: boolean? }?)`**
- Lets a module own a top-level key; CurrencyService registers `"Currencies"`.
- Must be called before `Start`.
- Errors after `Start`, on a reserved key, on a key that already exists, or on a default that
  can't be saved.

**`Data:Start()`**
- Opens the store and loads every player, including those already in the game.
- Call it once, after every module has registered its keys. `Loader.Run` does this when the
  module returns the DataService object.

What happens to each player:

1. **On join.** The session starts.
   - If another server still has it open, ProfileStore asks that server to save and let go,
     then retries.
   - If DataStores are failing, loading keeps retrying (with backoff) for as long as the player
     stays. The player is not kicked, but has no data meanwhile, so show a loading state until
     it arrives.
2. **Migration.** Migrations run on a copy of the data, then the result is checked with
   `Storable.check`.
3. **Reconcile and replicate.** Missing template keys are filled in, then the replicated keys
   are sent to the client.
4. **Load failure.** The player is kicked with `KickMessage` if:
   - ProfileStore returns no session (for example, another server took it during loading),
   - a migration errors, or
   - migrated data can't be saved.
5. **Newer data.** If the saved data's version is newer than this server's migrations, the
   player is kicked with "This server is running an older version of the game. Please rejoin."
   The data is not touched, so a rollback can't wipe it.
6. **Unload.** A session ends when the player leaves, when another server takes it, or when the
   server shuts down. Every time, in this order:
   1. `ObservePlayers` cleanups run. They can still write, and their writes are in the final save.
   2. Replication stops.
   3. The session ends with its final save.
7. **Session taken.** If another server takes the session, the player is kicked with "Your data
   was opened on another server. Please rejoin." Nobody is kicked when the server shuts down.

**`Data:Destroy()`**
- Stops handling players and ends every loaded session (they are saved).
- Mainly for tests.

### Reading

| Method | Returns |
|---|---|
| `Data:IsLoaded(player)` | `boolean` |
| `Data:WaitForData(player, timeout?)` | the data table, or `nil` if the player leaves or the timeout passes first |
| `Data:GetData(player)` | the live data table or `nil`. Treat it as read-only: direct changes are saved but not validated, replicated or reported |
| `Data:Get(player, path)` | value at `path`, or `nil` (missing or not loaded). Tables are the live tables; change them through the write methods |
| `Data:GetProfile(player)` | the ProfileStore profile, for features DataService doesn't wrap (`Save`, `MessageHandler`, `AddUserId`…). Writes through it bypass validation and replication |
| `Data:HasClaimed(player, key)` | `boolean` |

### Writing

All writes:
- validate the path and value;
- notify `OnChanged` listeners;
- mark the path for replication if its top-level key is replicated.

They return `false`/`nil` when the data isn't loaded.

| Method | Effect | Returns |
|---|---|---|
| `Data:Set(player, path, value)` | Sets a value (`nil` removes a dictionary key). Every table on the way must exist | `boolean` |
| `Data:Increment(player, path, delta)` | Adds a finite `delta` to a number | new value or `nil` |
| `Data:Update(player, path, fn)` | Stores `fn(current)`. For tables, `fn` may change the table in place and return it. `fn` must not yield | `boolean` |
| `Data:Insert(player, path, value, index?)` | Inserts into the array at `path` (at the end by default) | `boolean` |
| `Data:Remove(player, path, index?)` | Removes from the array at `path` (the last element by default) | removed value or `nil` |
| `Data:ClaimOnce(player, key)` | Records `key` as claimed in the saved data | `true` the first time, then `false` |

```lua
Data:Increment(player, "Level", 1)
Data:Set(player, "Settings.Music", false)
Data:Insert(player, "Inventory", { Id = "Sword", Level = 1 })
Data:Update(player, { "Inventory", 1, "Level" }, function(level) return level + 1 end)

if Data:ClaimOnce(player, "Code:LAUNCH") then -- can't be granted twice, even across servers
	Currency:Add(player, "Coins", 500, "Code")
end
```

These raise errors:
- a path through a missing table, or a path into the reserved keys;
- a value with NaN/inf, invalid UTF-8, Instances, functions or cycles;
- a numeric key on a dictionary, or a string key on an array;
- a write that would leave a hole in an array.

Values are stored as passed (not copied), so don't keep changing a table after handing it over.

`ClaimOnce` keeps every claimed key forever. Use it for one-time things such as codes, quests
and first-time rewards, not for ids that grow without limit.

### Listening

**`Data:OnChanged(path, callback(player, value)) -> Connection`**
- Runs after any DataService write that touches `path`: the path itself, a table above it, or
  something inside it.
- `value` is the current value at `path`.
- Direct changes to the data table are not seen.

**`Data:ObservePlayers(callback(player, data) -> cleanup?) -> Connection`**
- Runs for every loaded player, now and in the future.
- A returned function runs when that player's data unloads, before the final save.
- Neither the callback nor the cleanup should yield.

```lua
Data:ObservePlayers(function(player, data)
	Data:Set(player, "LastLogin", os.time())
	local trove = Trove.new()
	trove:Connect(player.CharacterAdded, onCharacter)
	return function()
		trove:Destroy()
	end
end)
```

---

## CurrencyService

`ServerScriptService.NovaKitServer.CurrencyService` · server

Server-authoritative balances stored in player data under one key (default `"Currencies"`),
saved by DataService and replicated to the owner.

### `CurrencyService.new(data, definitions, options?) -> CurrencyService`

Create it before `data:Start()`, because it registers its key.

| Definition field | Default | Meaning |
|---|---|---|
| `Default` | `0` | Starting balance |
| `Max` | `1e308` | Balances are capped here instead of overflowing |
| `Integer` | `false` | Only whole amounts |
| `Leaderstat` | `false` | Show in the player list (a NumberValue in `leaderstats`) |

| Option | Default | Meaning |
|---|---|---|
| `Key` | `"Currencies"` | Data key for the balances table |
| `LeaderstatInterval` | `0.5` | Seconds between player-list refreshes |

```lua
local Currency = CurrencyService.new(Data, {
	Coins = { Leaderstat = true },
	Gems = { Integer = true, Max = 1e9 },
})
```

### Methods

| Method | Returns |
|---|---|
| `Currency:Get(player, name)` | balance, or `nil` if not loaded |
| `Currency:CanAfford(player, name, amount)` | `boolean` |
| `Currency:CanAffordAll(player, { [name]: amount })` | `boolean` |
| `Currency:Add(player, name, amount, reason?)` | new balance (capped at `Max`), or `nil` if not loaded |
| `Currency:AddMany(player, { [name]: amount }, reason?)` | `boolean`. Validates everything before changing anything |
| `Currency:Spend(player, name, amount, reason?)` | `true` if paid; `false` (no change) if it can't be afforded or isn't loaded |
| `Currency:SpendMany(player, { [name]: amount }, reason?)` | `boolean`, all or nothing |
| `Currency:Set(player, name, balance, reason?)` | `boolean`. For admin tools and resets; `balance` must be between 0 and `Max` |
| `Currency:Destroy()` | removes the leaderstats it created |

**`Currency.Changed`**
- A Signal firing `(player, name, newBalance, delta, reason?)` after every actual change. A
  write that changes nothing fires nothing.
- `reason` is whatever string the caller passed; it is meant for analytics later.

```lua
Currency:Add(player, "Coins", 25, "Click")
if Currency:SpendMany(player, { Coins = 1000, Gems = 5 }, "Pet") then
	-- grant the pet
end
Currency.Changed:Connect(function(player, name, balance, delta, reason) end)
```

### Guarantees

- **No double-spending.**
  - Every check-and-write runs without yielding.
  - Concurrent purchases can't spend the same coins.
  - Balances never go below zero.
- **Safe batches.** `AddMany`/`SpendMany` write all balances in one step before any listener
  runs, so a listener's own change can't be overwritten by the rest of the batch.
- **Invalid amounts raise errors.** This covers NaN, inf, negative amounts, fractions in
  `Integer` currencies and unknown currency names.
- **Saved data is repaired on load.**
  - A balance that isn't a finite number goes back to `Default`.
  - A negative balance becomes 0.
  - A balance above `Max` is capped at `Max`.
  - A fraction in an `Integer` currency is rounded down.
  - If the balances table itself is missing or broken, it is reset to the defaults.
  - Each repair prints a warning.
- **Number precision.** Balances are doubles: exact for whole numbers up to 2^53 (about 9e15),
  then about 15 significant digits.

---

## StateReplicator

`ServerScriptService.NovaKitServer.StateReplicator` · server

Mirrors one table per player to that player's client only. DataService uses the `"Data"`
channel. Create other channels for state that isn't saved, such as rates or active boosts.

**`StateReplicator.new(channel, { Rate: number? }?)`**
- `Rate` is the max messages per second per player (default 20).
- Channel names must be unique until the replicator is destroyed.
- The remote is `ReplicatedStorage.NovaKitNet.NovaKitState_<channel>`.

| Method | Effect |
|---|---|
| `:Track(player, state, keys?)` | Starts mirroring `state`. Only the top-level `keys` are sent (all keys when omitted). Calling it again replaces the state and resends a snapshot |
| `:Changed(player, path)` | Marks `path` as changed. Paths outside `keys` are ignored. Nothing is sent until the next flush |
| `:Untrack(player)` | Stops mirroring and tells the client to clear |
| `:IsTracking(player)` | `boolean` |
| `:Destroy()` | Frees the channel |

```lua
local Session = StateReplicator.new("Session")
local state = { Boosts = { Speed = 1 }, Secret = 42 }
Session:Track(player, state, { "Boosts" }) -- Secret is never sent
state.Boosts.Speed = 2
Session:Changed(player, "Boosts.Speed")
```

How data is sent:
1. **Snapshot first.** The client asks for a snapshot once it is listening, so a late-starting
   client loses nothing.
2. **Batched changes.** After that, changed paths are collected and sent at most `Rate` times a
   second. Each send has the latest value of every changed path.
   - Marking a path many times sends it once.
   - Marking a table replaces the pending changes inside it.
   - More than 64 pending paths collapse to their top-level keys.
3. **Client requests are limited.** Clients may only send `"ready"`; it is rate limited, and a
   new full snapshot is sent at most once per 5 seconds.

---

## ReplicatedState / PlayerData

`ReplicatedStorage.NovaKit.Client.ReplicatedState` and `.PlayerData` · client

**`ReplicatedState.get(channel)`**
- Returns the read-only mirror of a StateReplicator channel, one object per channel.
- Doesn't yield.
- `PlayerData` is `ReplicatedState.get("Data")`, the keys DataService replicates.

Values are deep-frozen. Every update copies only the tables along the changed path, so
unchanged tables keep their identity and change detection is exact.

| Method | Returns / does |
|---|---|
| `:IsReady()` | `true` once the first snapshot arrived |
| `:WaitForReady(timeout?)` | yields until ready. Returns `false` if the timeout passes first |
| `:OnReady(callback)` | runs once when ready, or right away if already ready |
| `:Get(path?)` | current value (the whole state without a path), or `nil` before ready |
| `:OnChanged(path, callback(value, old))` | fires when the value at `path` is no longer the same value. That includes the first snapshot, a replaced parent table, and a changed child of a listened table |
| `:Observe(path, callback(value, old))` | calls now (or once ready) with the current value, then like `OnChanged`. The usual way to bind UI |

```lua
local PlayerData = require(ReplicatedStorage:WaitForChild("NovaKit").Client.PlayerData)
PlayerData:Observe("Inventory", function(inventory)
	renderInventory(inventory or {})
end)
```

When the player's data unloads, the mirror is cleared: values become `nil` and listeners fire.

---

## CurrencyClient

`ReplicatedStorage.NovaKit.Client.CurrencyClient` · client

Read-only balances for UI. Its `CanAfford` is only a hint, for example to grey out a button;
the server decides.

| Function | Returns |
|---|---|
| `CurrencyClient.Get(name)` | balance or `nil` before data arrives |
| `CurrencyClient.Observe(name, callback(balance, old?))` | Connection. A missing balance is reported as `0` |
| `CurrencyClient.CanAfford(name, amount)` | `boolean` |
| `CurrencyClient.CanAffordAll({ [name]: amount })` | `boolean` |
| `CurrencyClient.Key` | `"Currencies"`. Change it if CurrencyService uses another `Key` |

---

## Net

`ReplicatedStorage.NovaKit.Net` · both

Remotes live in `ReplicatedStorage.NovaKitNet`. The server creates them on first use; clients
wait for them.

| Function | Side | Returns |
|---|---|---|
| `Net.Event(name)` | both | `RemoteEvent` |
| `Net.Function(name)` | both | `RemoteFunction` |
| `Net.OnServerEvent(name, checks, handler(player, ...), options?)` | server | `RBXScriptConnection` |
| `Net.OnServerInvoke(name, checks, handler(player, ...) -> ...any, options?)` | server | — |
| `Net.Rejected` | server | Signal `(player, name, reason)`; `reason` is `"rate"` or `"arguments"` |

Options:
- `RateLimit`: calls per second per player (default 20).
- `Burst`: calls allowed back to back (default `RateLimit`).

What `OnServerEvent`/`OnServerInvoke` do with each call:
1. The rate limit runs first, then the argument checks.
2. A rejected call is dropped. A RemoteFunction returns `nil`.
3. Extra arguments beyond the checks also get the call rejected.
4. If an invoke handler errors, the client gets `nil` and the error is only logged on the server.
5. Rejections fire `Net.Rejected`. In Studio, the first rejection per player is also printed.

| Check | Accepts |
|---|---|
| `"string"` | valid UTF-8 string, at most 256 bytes |
| `"number"` | finite number (no NaN or inf) |
| `"integer"` | finite whole number |
| `"boolean"`, `"Instance"`, `"table"`, `"any"` | that type |
| `"<check>?"` | also `nil`, for example `"integer?"` |
| `Net.String(maxBytes)` | valid UTF-8 string up to `maxBytes` |
| `Net.Number(min?, max?)`, `Net.Integer(min?, max?)` | in range |
| `Net.OneOf({ ... })` | one of the listed values |
| `Net.InstanceOf(className)` | an Instance that `IsA(className)` |
| `Net.Optional(check)` | `nil` or the check |
| any `(value) -> boolean` | your own predicate |

```lua
Net.OnServerEvent("Upgrade", { Net.OneOf({ "Speed", "Luck" }), Net.Integer(1, 10) }, function(player, id, levels)
	...
end, { RateLimit = 5 })

-- client
Net.Event("Upgrade"):FireServer("Speed", 1)
```

---

## Loader

`ReplicatedStorage.NovaKit.Loader` · both

**`Loader.Run(source, deep?) -> { [name]: module }`**
- `source` is a folder (or a `{ [name]: module }` table).
- Requires every ModuleScript in it (`deep = true` includes descendants).
- Calls every `Init` in name order, then spawns every `Start`.
- Returns the modules by name.

| Rule | Detail |
|---|---|
| `Init` | Optional; `M.Init()` or `M:Init()`. Sets up the module's own state and must not yield; a warning is printed if it takes over 5 seconds |
| `Start` | Optional. Runs after every `Init`, each in its own thread; may yield |
| Errors | A module that fails to require, init or start is reported by name; the others keep going |
| Dependencies | Plain `require`. No dependency injection |

---

## Path

`ReplicatedStorage.NovaKit.Path` · both

| Function | Does |
|---|---|
| `Path.parse(path)` | String or array → frozen segment array. String paths are cached |
| `Path.get(root, segments)` | Value at the path, or `nil` |
| `Path.own(segments)` | A frozen copy the caller can keep |
| `Path.isPrefix(a, b)` | `a` is `b` or above it |
| `Path.overlaps(a, b)` | One is a prefix of the other |
| `Path.key(segments)` | Collision-free string key (`{"A", 1}` and `"A.1"` differ) |
| `Path.toString(segments)` | Readable form for messages |

## Storable

`ReplicatedStorage.NovaKit.Storable` · both

**`Storable.check(value) -> (ok, problem?)`**
- Tells you whether DataStores (and so ProfileStore) can save `value`.
- If not, `problem` names where the problem is.
- Rejects:
  - NaN and inf;
  - invalid UTF-8;
  - Instances, userdata, vectors, functions and threads;
  - mixed or holey tables, invalid keys, metatables and cycles.

**`Storable.isFiniteNumber(value)`**
- `true` only for finite numbers.
