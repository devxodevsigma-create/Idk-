# NovaKit

A personal Roblox toolkit for simulator and incremental games. Phase 1 is the foundation every
game needs: saved player data, currencies, server-to-client state replication, validated
networking and a small module loader.

Strict-typed Luau, server-authoritative, works with Rojo or plain Studio, and each module can
be used on its own.

> **Status: Phase 1, not yet run in Roblox Studio.** Every module is covered by tests, but those
> tests run against an emulation of the Roblox engine with in-memory DataStores (see
> [Testing](#testing)). Play the example place in Studio before building on it.

## What's in it

| Module | Side | What it does |
|---|---|---|
| `DataService` | Server | Player data on ProfileStore: session lifecycle, template and migrations, validated path-based writes, change listeners, one-time claims |
| `CurrencyService` | Server | Any number of currencies: add, spend, afford checks, all-or-nothing multi-currency costs, caps, whole-number currencies, leaderstats |
| `StateReplicator` | Server | Mirrors chosen keys of a per-player table to that player only (snapshot, then batched changes) |
| `PlayerData` / `ReplicatedState` | Client | Read-only, frozen mirror: `Get`, `Observe`, `OnChanged`, `WaitForReady` |
| `CurrencyClient` | Client | Balances for UI |
| `Net` | Both | Remotes with per-player rate limits and argument checks |
| `Loader` | Both | Requires a folder of modules, runs every `Init`, then every `Start` |
| `Path`, `Storable` | Both | Path parsing; "can a DataStore save this value?" checks |

**NovaCoop** (`src/NovaCoop`, `src/NovaCoopServer`) builds multiplayer co-op games on NovaKit:
physical party lobbies with reserved-server teleports, game sessions with replay and return to
the lobby, chapters, objectives, stats and milestones, and press, hold, repeat and timing
interactions. It creates no maps, UI or effects: your assets connect to its APIs and events.
Guide and examples: [docs/NovaCoop.md](docs/NovaCoop.md) and [`examples/coop`](examples/coop)
(a lobby place and a game place).

- Full API: [docs/API.md](docs/API.md)
- Decisions, dependencies, known issues, next phase: [docs/PROJECT_STATE.md](docs/PROJECT_STATE.md)
- End-of-phase review: [docs/PHASE1_REVIEW.md](docs/PHASE1_REVIEW.md)

## Install

NovaKit is two folders. Their names and locations matter, because the modules find each other
through `ReplicatedStorage.NovaKit` and `script.Parent`:

| Folder | Goes to | Contains |
|---|---|---|
| `src/NovaKit` | `ReplicatedStorage.NovaKit` | shared and client modules, Signal, Trove |
| `src/NovaKitServer` | `ServerScriptService.NovaKitServer` | server modules, ProfileStore |

### With Rojo

Copy both folders into your project and map them in `default.project.json`:

```json
"ReplicatedStorage": {
  "NovaKit": { "$path": "src/NovaKit" }
},
"ServerScriptService": {
  "NovaKitServer": { "$path": "src/NovaKitServer" }
}
```

### Without Rojo in your project

Build the two folders as model files once (needs [Rojo](https://rojo.space) on any computer;
`rokit install` in this repo installs the pinned version):

```bash
rojo build novakit.project.json -o NovaKit.rbxm
```

```bash
rojo build novakit-server.project.json -o NovaKitServer.rbxm
```

In Studio, right-click **ReplicatedStorage** → *Insert from File…* → `NovaKit.rbxm`, then
right-click **ServerScriptService** → *Insert from File…* → `NovaKitServer.rbxm`.

### Saving in Studio

DataStores only work in Studio for a published place with *Game Settings → Security → Enable
Studio Access to API Services* turned on. Without it, ProfileStore switches to its offline mock
store and prints `[ProfileStore]: Roblox API services unavailable - data will not be saved`.
Everything still works, but nothing persists between play sessions.

## Quick start

Server modules in a folder, started by one script:

```lua
-- ServerScriptService/Game/Services/Data.luau
local DataService = require(game:GetService("ServerScriptService").NovaKitServer.DataService)

return DataService.new({
	StoreName = "PlayerData",
	Template = { Level = 1, Inventory = {}, Settings = { Music = true } },
	Replicate = { "Level", "Inventory", "Settings" }, -- everything else stays on the server
})
```

```lua
-- ServerScriptService/Game/Services/Currency.luau
local CurrencyService = require(game:GetService("ServerScriptService").NovaKitServer.CurrencyService)
local Data = require(script.Parent.Data)

return CurrencyService.new(Data, {
	Coins = { Leaderstat = true },
	Gems = { Integer = true, Max = 1e9 },
})
```

```lua
-- ServerScriptService/Game/Main.server.luau
local Loader = require(game:GetService("ReplicatedStorage").NovaKit.Loader)
Loader.Run(script.Parent.Services) -- requires every module, then Init, then Start (Data:Start)
```

Gameplay code validates client requests with `Net` and lets the services decide:

```lua
Net.OnServerInvoke("Buy", { Net.OneOf({ "Sword", "Shield" }) }, function(player, itemId)
	if not Currency:SpendMany(player, PRICES[itemId], `Buy:{itemId}`) then
		return false
	end
	Data:Insert(player, "Inventory", { Id = itemId, Level = 1 })
	return true
end, { RateLimit = 4 })
```

Client:

```lua
local NovaKit = game:GetService("ReplicatedStorage"):WaitForChild("NovaKit")
local CurrencyClient = require(NovaKit.Client.CurrencyClient)
local PlayerData = require(NovaKit.Client.PlayerData)

CurrencyClient.Observe("Coins", function(coins)
	coinsLabel.Text = tostring(coins)
end)
PlayerData:Observe("Settings.Music", function(enabled)
	music.Playing = enabled == true
end)
```

## Example place

[`examples/basic`](examples/basic) is a small working game: a click reward, one-time codes and
a shop, plus a migration for data saved by an "early build". Build and open it:

```bash
rojo build default.project.json -o NovaKit-Dev.rbxl
```

Or run `rojo serve` and connect the Rojo plugin to an empty baseplate. Press Play and watch the
Output window:
- `Replicated keys: Clicks, Currencies, Inventory, Level, Settings`. The server-only
  `LastLogin` never reaches the client.
- Coins go 0 → 500 (code `LAUNCH`) → 505 (five clicks) → 205 (bought a Sword).
- `Redeem LAUNCH: true (Redeemed)` and `Buy Sword: true (Bought)`.
- `Can afford a Shield: false`, because a Shield also costs 2 Gems.

With API access on, the second play session prints `Already redeemed` and starts with the
saved 205 coins.

## Testing

The tests run NovaKit's real source files against
[`tests/harness/Roblox.luau`](tests/harness/Roblox.luau), an emulation of the parts of the
engine NovaKit uses:

- task scheduler and signals
- Instances and Players
- RemoteEvents/RemoteFunctions that copy arguments the way Roblox does
- DataStores in two modes:
  - Most specs use DataStores that fail like Studio without API access, so ProfileStore runs
    in its offline mock mode.
  - `DataServiceLive.spec.luau` acts as a live server with in-memory DataStores, so ProfileStore
    runs its real DataStore code. That spec covers session locks, saves on leave, auto-save, a
    session taken by another server, and server shutdown.

They check NovaKit's behaviour. They do not prove the emulation matches Roblox exactly, so
Studio play-testing is still needed.

You need Python 3 and the Luau command-line tool `luau` (from the
[Luau releases](https://github.com/luau-lang/luau/releases); tested with Luau 0.749):

```bash
python3 tests/run.py --luau path/to/luau
```

Add a name to run only matching spec files, for example `python3 tests/run.py --luau path/to/luau Currency`,
or `-v` to print each spec's full output. `--deferred` runs engine events with Deferred signal
behavior, the default for new Roblox places. The suite passes in both modes.

Other checks used during development (tools pinned in `rokit.toml`):

```bash
selene src examples
```

```bash
stylua --check src examples tests/specs
```

```bash
rojo sourcemap default.project.json -o sourcemap.json
```

```bash
luau-lsp analyze --platform=roblox --definitions=@roblox=path/to/globalTypes.d.luau --sourcemap=sourcemap.json --base-luaurc=.luaurc --ignore="**/Packages/**" src examples
```

The last command type-checks in strict mode with the new Luau type solver. Add
`--flag:LuauSolverV2=false` to check with the old one; both report no errors. The
`globalTypes.d.luau` file is the Roblox definitions file luau-lsp uses. The VS Code extension
downloads it automatically.

## Layout

```
src/NovaKit/              → ReplicatedStorage.NovaKit
  Loader, Net, Path, Storable
  Client/                   PlayerData, ReplicatedState, CurrencyClient
  Packages/                 Signal, Trove (vendored, unmodified)
src/NovaKitServer/        → ServerScriptService.NovaKitServer
  DataService, CurrencyService, StateReplicator
  Packages/                 ProfileStore (vendored, unmodified)
src/NovaCoop/             → ReplicatedStorage.NovaCoop
  ProgressDefinition, TimingMath, World
  Client/                   LobbyClient, SessionClient, ProgressionClient, InteractionClient
src/NovaCoopServer/       → ServerScriptService.NovaCoopServer
  LobbyService, Session, Progression, Interaction, Teleport, SharedState
examples/basic/           example game (server + client)
examples/coop/            NovaCoop example: lobby place and game place (Rojo projects)
tests/                    harness, specs and runner
docs/                     API reference, project state, phase review, NovaCoop guide
```

## Dependencies

Vendored without changes, each with its license file next to it (Rojo turns `LICENSE.txt`
into a `LICENSE` StringValue inside the package, so the license travels with the model).

| Package | Version | Upstream | License |
|---|---|---|---|
| ProfileStore | 1.0.3 | [MadStudioRoblox/ProfileStore](https://github.com/MadStudioRoblox/ProfileStore) @ `45c9847cbcf1fc260369c50eb335aba7c35aecdd` | Apache-2.0 |
| Signal | 2.0.3 | [Sleitnick/RbxUtil](https://github.com/Sleitnick/RbxUtil) `modules/signal` @ `5437776752daaeb2f6e43b23c03be2ee5af71a56` | MIT |
| Trove | 1.8.0 | [Sleitnick/RbxUtil](https://github.com/Sleitnick/RbxUtil) `modules/trove` @ `5437776752daaeb2f6e43b23c03be2ee5af71a56` | MIT |
