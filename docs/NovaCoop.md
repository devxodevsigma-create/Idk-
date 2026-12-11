# NovaCoop

Multiplayer building blocks for co-op, story-driven and objective-based Roblox games, built on NovaKit.
NovaCoop provides behaviour and data. You provide the maps, UI, models, animations and sounds, and connect them through the APIs and events described here.

| System | Server | Client | Shared |
|---|---|---|---|
| Lobbies: physical party pads, leaders, countdowns, departure | `LobbyService` | `LobbyClient` | |
| Sessions: the party in the game server, run lifecycle, replay, return | `Session` | `SessionClient` | |
| Progression: stats, chapters, objectives, milestones, flags | `Progression` | `ProgressionClient` | `ProgressDefinition` |
| Interactions: press, hold, repeat, timing | `Interaction` | `InteractionClient` | `TimingMath` |
| Helpers | `Teleport`, `SharedState` | | `World` |

Server modules live in `ServerScriptService.NovaCoopServer`; shared and client modules live in `ReplicatedStorage.NovaCoop`.
Every module is strictly typed (`--!strict`), and its header comment documents it in full.
This guide shows how the modules fit together.

- [Installing](#installing)
- [Lobby place](#lobby-place)
- [Game place: Session](#game-place-session)
- [Progression](#progression)
- [Interactions](#interactions)
- [Testing](#testing)
- [Reference: remotes and replicated state](#reference-remotes-and-replicated-state)

## Installing

NovaCoop needs NovaKit, which provides `Net`, `Path`, `Signal`, `ReplicatedState` and `StateReplicator`.
With Rojo, map all four folders into every place that uses them:

```json
"ReplicatedStorage": {
  "NovaKit": { "$path": "src/NovaKit" },
  "NovaCoop": { "$path": "src/NovaCoop" }
},
"ServerScriptService": {
  "NovaKitServer": { "$path": "src/NovaKitServer" },
  "NovaCoopServer": { "$path": "src/NovaCoopServer" }
}
```

To work without Rojo, build model files and insert them into Studio:

```
rojo build novacoop.project.json -o NovaCoop.rbxm
rojo build novacoop-server.project.json -o NovaCoopServer.rbxm
```

Build NovaKit the same way with `novakit.project.json` and `novakit-server.project.json`.

**Places.** A typical game has a lobby place, which is the experience's start place, and a game place in the same experience.
Both places need the modules.
Publish both places, then put each place's id in the other's config:

- `LobbyService` `PlaceId` is the game place's id.
- `Session` `LobbyPlaceId` is the lobby place's id.

No API or teleport settings need changing for places in the same experience.

`examples/coop` contains both places' scripts, wired together. Use `examples/coop/lobby.project.json` and `examples/coop/game.project.json` to serve them into your own place files with `rojo serve`.

## Lobby place

### Map setup

Tag a Model `NovaLobby` using the Tag editor. It contains:

| Child | Required | Purpose |
|---|---|---|
| `Zone` (BasePart) | yes | Walking into it joins. Make it invisible, with CanCollide off, and tall enough to hold a character. |
| `Inside` (BasePart) | no | Players who join are moved on top of it. |
| `Exit` (BasePart) | no | Players who leave, are refused, or whose teleport fails are moved on top of it. |

You can also tag the zone part itself.
Attributes on the tagged instance override the config for that lobby: `LobbyId`, `PlaceId`, `MinCapacity`, `MaxCapacity` and `Countdown`.
For example, a 2-player pad and a 6-player pad can share one service.

### Server

```lua
local LobbyService = require(ServerScriptService.NovaCoopServer.LobbyService)

local lobbies = LobbyService.new({
    PlaceId = GAME_PLACE_ID,
    -- optional:
    CanJoin = function(player, lobby)
        return true -- or false, "NeedsLevel5"
    end,
    TeleportData = function(party)
        return { Difficulty = "Normal" } -- arrives as session:GetParty().Custom
    end,
})
lobbies:Start()
```

The default flow:

1. The first player into an empty zone becomes the leader, and an 18-second countdown starts.
2. The leader picks a size from 1 to 6 and confirms it. Nobody else can join before that.
3. Others walk in.
4. A full, confirmed party leaves after `FullDepartureDelay` (3 s). Otherwise the party leaves when the countdown ends.

Members can leave in four ways: through `LobbyClient.Leave`, by walking out, by dying or by disconnecting.
If the leader leaves, leadership passes to the member who has waited longest.
A lobby that empties resets.
The whole party is teleported into one new reserved server.
If the teleport fails, members are released to `Exit` and told why.

| Config | Default | |
|---|---|---|
| `PlaceId` | required | Where parties go, unless every lobby has a `PlaceId` attribute. |
| `Tag` | `"NovaLobby"` | |
| `MinCapacity`, `MaxCapacity` | 1, 6 | The party sizes the leader may pick. |
| `RequireConfirmation` | true | When false, the lobby opens immediately at `MaxCapacity`. |
| `Countdown` | 18 | Seconds until departure. |
| `CountdownStart` | `"FirstPlayer"` | `"Confirmed"` starts the countdown when the size is confirmed. |
| `FullDepartureDelay` | 3 | 0 departs immediately. |
| `AllowLeaderStart` | false | Lets the leader depart early (`LobbyClient.Start`). |
| `LeaveWhenOutsideZone` | true | Set false when `Inside` is a separate waiting room. |
| `EjectRejected` | false | Moves refused players to `Exit`. |
| `CanJoin`, `TeleportData` | | Your rules and extra data. |

Signals: `PlayerJoined(lobby, player)`, `PlayerLeft(lobby, player, reason)`, `LeaderChanged(lobby, leader?)`, `StateChanged(lobby, state)`, `PartyDeparting(lobby, party)`, `PartyDeparted(lobby, party, result)` and `DepartureFailed(lobby, party, message)`.
You can also drive lobbies from code with `Join`, `Leave`, `Confirm`, `TransferLeader` and `Depart`.

### Client

`LobbyClient` gives your UI every lobby's state and sends the player's commands.

```lua
local LobbyClient = require(ReplicatedStorage.NovaCoop.Client.LobbyClient)

LobbyClient.ObserveMyLobby(function(lobby)
    partyPanel.Visible = lobby ~= nil
    if lobby then
        sizePicker.Visible = LobbyClient.IsLeader() and lobby.State == "Configuring"
        countLabel.Text = `{#lobby.Members}/{lobby.Capacity or "?"}`
    end
end)
confirmButton.Activated:Connect(function() LobbyClient.Confirm(selectedSize) end)
leaveButton.Activated:Connect(LobbyClient.Leave)

-- In a render loop: LobbyClient.TimeLeft(lobby) gives seconds until departure.
LobbyClient.Notice:Connect(function(kind, detail)
    -- "Rejected" (detail "Configuring" | "Full" | "Departing" | your CanJoin reason),
    -- "Left", "Departing", "TeleportFailed", "Simulated" (Studio)
end)
```

To show a display above each pad, `LobbyClient.ObserveLobby(id, callback)` works for any lobby, not only the player's own.

## Game place: Session

One `Session` per game server.
It manages the arriving party, the run's lifecycle and what happens afterwards.

```lua
local Session = require(ServerScriptService.NovaCoopServer.Session)

local session = Session.new({ LobbyPlaceId = LOBBY_PLACE_ID })
session.Began:Connect(function(round)
    -- set the run up (round 1, then 2, 3... after each replay)
end)
session.Ended:Connect(function(state, result) end)
session:Start()

-- when the run is over:
session:Complete({ Ending = "Warm" })   -- or session:Fail("Froze")
```

States:

- `Waiting`: the session waits for everyone the lobby sent. After `ArrivalTimeout` (30 s) it begins with whoever has arrived.
- `Running`: the run is in progress.
- `Completed` or `Failed`: the run has ended. Players can vote to replay, or return to the lobby, alone or together.

`ReplayRule` decides whose vote counts: `"Leader"` (the default) or `"Everyone"`.
`AutoReturnAfter` sends everyone back automatically after the given number of seconds.

Membership:

- Party members who haven't arrived yet are `Expected`, and players in the server are `Present`.
- Disconnected players are `Left`, and become `Present` again if they rejoin.
- The leader is the party's leader while present, otherwise the longest-present member.
- Use `session:ObserveMembers(function(player) ... return cleanup end)` for per-player setup.

When there is no party data (Studio, or joining the place directly), the session waits for `TestPartySize` players (default 1), so you can test the game place on its own.

Client (`SessionClient`):

- `Observe("State", ...)`, `ObserveMembers(...)` and `Get("Result")`
- `IsLeader()` and `HasVoted()`
- `TimeUntil("ReturnAt")`
- `VoteReplay()` and `ReturnToLobby()`

## Progression

### Definition (shared)

A run's structure is a `ProgressDefinition` in a ModuleScript that both sides require: the server runs it, and your UI reads its texts.
Mistakes such as an unknown stat or a duplicate id raise an error that names the entry as soon as the module loads.

```lua
return ProgressDefinition.new({
    Stats = {
        Heat = { Max = 100 },              -- Team stat: one value for the party
        Sparks = { Scope = "Player" },      -- Player stat: one value per player
    },
    Chapters = {
        {
            Id = "Darkness",
            Name = "The power is out",
            Sequential = true,              -- required objectives one at a time
            Objectives = {
                { Id = "FindRocks", Text = "Find two rocks", Target = 2 },
                { Id = "FirstSparks", Text = "Strike sparks", Stat = "Sparks", Mode = "Gain", Target = 10, Scope = "Each" },
            },
        },
        { Id = "Fire", AutoAdvance = false, Objectives = { { Id = "Blaze", Stat = "Heat", Target = 100 } } },
    },
    Milestones = { { Id = "Smoke", Stat = "Heat", At = 10 } },
})
```

| Objective field | Meaning |
|---|---|
| `Target` | The amount needed (default 1). |
| `Stat` | Ties progress to a stat. Without it, progress comes from `Progression:Progress`. |
| `Mode` | `"Reach"` (the default) counts the stat's current value. `"Gain"` counts only what is added after the objective starts. Spending never takes Gain progress away. |
| `Scope` | `"Team"` (the default) has one shared progress; with a Player stat, that is the party's total. `"Each"` requires every present player to reach `Target` on their own. |
| `Optional` | Never blocks its chapter, and is active from the start, even in Sequential chapters. |
| `Text`, `Data` | Yours. `Text` is replicated to clients. |

Chapters run in order:

- `AutoAdvance = false` keeps a completed chapter waiting until you call `Advance()`, for example to play a cutscene first.
- A chapter with no objectives completes as soon as it starts.

Milestones fire once per run when a stat first reaches `At`. For a Player stat they fire once per player.

### Server

```lua
local progression = Progression.new(Story, { Session = session })

progression.Started:Connect(function(run)
    progression:SetStat("Heat", 5)          -- per-run setup goes here, not in session.Began
end)
progression.ChapterStarted:Connect(function(chapter) end)
progression.ObjectiveCompleted:Connect(function(objective) end)
progression.MilestoneReached:Connect(function(milestone, player) end)
progression.Finished:Connect(function() end)
progression:Start()

progression:AddStat("Sparks", 1, player)    -- Player stats need the player
progression:AddStat("Heat", 3, player)      -- Team stats credit the player (GetContributions)
progression:Progress("FindRocks", 1)        -- objectives without a stat
if progression:SpendStat("Sparks", 25, player) then ... end
progression:SetFlag("ChoseLeftDoor", true)  -- free-form story values, team or per player
```

How runs work:

- With a `Session`, each round starts a fresh run, and changes are ignored while the session isn't running.
- Finishing the last chapter completes the session. Pass `CompleteSession = false` to call `session:Complete(result)` yourself.
- Without a session, `Start()` begins a run and `Restart()` begins another.
- Player stats are kept by user id, so a player who reconnects mid-run keeps theirs.
- Every signal fires after its change has been fully applied, and handlers may change progression themselves.

### Client

```lua
ProgressionClient.ObserveStat("Heat", function(heat) heatBar.Size = UDim2.fromScale(heat / 100, 1) end)
ProgressionClient.ObserveObjectives(function(objectives)
    -- sorted list: Text, Progress, Target, Done, Active, Optional, Mine (this player's, for "Each")
end)
ProgressionClient.ObjectiveCompleted:Connect(function(id) end)
ProgressionClient.ChapterStarted:Connect(function(chapter) showBanner(chapter.Name) end)
```

The client signals (`RunStarted`, `ChapterStarted`, `ChapterCompleted`, `ObjectiveCompleted`, `MilestoneReached` and `Finished`) don't replay history to players who join mid-run.

## Interactions

An `Interaction` is one way of using something, such as striking the rocks or cranking the generator.
You attach it to any number of instances, and the server validates every use.

```lua
local Interaction = require(ServerScriptService.NovaCoopServer.Interaction)

local crank = Interaction.new({ Id = "Crank", Kind = "Repeat", Presses = 10, ActionText = "Crank" })
crank:AttachTag("Generator")                 -- every tagged instance, now and later
crank.Triggered:Connect(function(player, target, result)
    progression:AddStat("Power", 5, player)
end)
```

| Kind | How it works | Options |
|---|---|---|
| `Press` | One press. | |
| `Hold` | Hold for `Duration` seconds. With a prompt, Roblox shows its own hold ring and the server checks how long the player held. With Remote input, the server times the hold. | `Duration` |
| `Repeat` | `Presses` presses, each within `ResetAfter` seconds of the previous one. With `Shared`, the whole party fills one counter. | `Presses`, `ResetAfter`, `MinInterval`, `Shared` |
| `Timing` | The first press starts a round, in which a marker sweeps a bar. The next press is judged `Perfect`, `Good` or a miss. | `Period`, `Motion`, `Window`, `Perfect`, `WindowCenter`, `Sweeps`, `MaxRewind` |

| Input | |
|---|---|
| `Prompt` (default) | Uses a ProximityPrompt child of the target named after the `Id`, so you can make and style your own. If there isn't one, it creates one. `ActionText`, `ObjectText` and `KeyCode` apply when given. |
| `Click` | Uses a ClickDetector, found or created the same way. Not available for Hold. |
| `Remote` | No engine object. Your client code calls `InteractionClient.Press`, `BeginHold` and `EndHold`, so you can drive it from custom buttons, keybinds or raycasts. |

Rules apply to every kind:

- `MaxDistance` is checked by the server. The default is the prompt's activation distance plus 4 studs, or 12 studs for Remote input.
- `Cooldown` applies per player and `TargetCooldown` applies per target. While a target cooldown runs, its prompt is disabled for everyone.
- `Exclusive` allows one player at a time per target.
- `CanInteract(player, target)` lets you add your own rules. Return `false, "Reason"` to refuse.
- Control availability with `SetEnabled`, `SetEnabledFor(player, bool)` and `SetTargetEnabled(target, bool)`.

Signals: `Triggered(player, target, result)`, `Started`, `Progressed` (Repeat), `Cancelled(player?, target, reason)` and `Rejected(player, target, reason)`.

`result` contents:

| Kind | Fields |
|---|---|
| Hold | `Duration` |
| Repeat | `Presses` and `Players` |
| Timing | `Grade` and `Accuracy` |

### Client

Require `InteractionClient` once from a LocalScript. It:

- forwards the events above to the player,
- hides prompts the player can't use (their own cooldown, or `SetEnabledFor` false),
- sends timing presses together with the time they happened.

Timing interactions need it.

```lua
InteractionClient.Progressed:Connect(function(id, target, fraction) mashBar.Size = UDim2.fromScale(fraction, 1) end)
InteractionClient.Completed:Connect(function(id, target, result) end)
InteractionClient.TimingStarted:Connect(function(round)
    -- draw the bar: round.WindowCenter, round.Window, round.Perfect
    -- every frame: marker.Position = UDim2.fromScale(round:GetPosition(), 0.5)
    -- until round.Active is false
end)
```

For Timing interactions with Prompt or Click input, pressing the prompt or clicking again sends the press for you.
For a custom input, call `round:Press()`.

## Testing

**In Studio.**
Teleports don't work in Studio, so `Teleport.Simulate` defaults to true there:

- A departing lobby party is released with a "Simulated" notice.
- `ReturnToLobby` does the same.

To test the game place by itself, play it directly. The session begins with `TestPartySize` players.
To try a client call without UI, switch the command bar to the client during a play test, for example:

```lua
require(game.ReplicatedStorage.NovaCoop.Client.LobbyClient).Confirm(2)
```

**Automated specs.**
`tests/` emulates the parts of the engine these systems use in plain Luau: virtual time, instances, players, remotes, prompts, teleports and characters.

```
python3 tests/run.py                # everything
python3 tests/run.py Lobby Session  # specs whose file name matches
```

It needs the `luau` CLI on PATH, or in `LUAU=/path/to/luau`.

## Reference: remotes and replicated state

You don't need these to use NovaCoop, but they help with debugging and with building your own client code.

| Name | Kind | |
|---|---|---|
| `NovaCoopLobby` | RemoteEvent, client to server | `Leave`, `Confirm(size)`, `Start`, `Transfer(userId)` |
| `NovaCoopLobbyNotice` | RemoteEvent, server to client | `(kind, detail)` |
| `NovaCoopSession` | RemoteEvent, client to server | `VoteReplay`, `Return` |
| `NovaCoopSessionNotice` | RemoteEvent, server to client | `Simulated`, `ReturnFailed` |
| `NovaCoopInteract` | RemoteEvent, client to server | `(Press \| Begin \| End, id, target, sentAt)` |
| `NovaCoopInteractEvent` | RemoteEvent, server to client | `(kind, id, target, detail)` |
| `NovaCoopLobby` | ReplicatedState channel | `{ Lobbies = { [id] = LobbyInfo } }` |
| `NovaCoopSession` | ReplicatedState channel | State, Round, Leader, Members, Result, ReplayVotes... |
| `NovaCoopProgress` | ReplicatedState channel | Run, Chapter, Stats, Objectives, Players, Contributions... |

All remotes are in `ReplicatedStorage.NovaKitNet`.
Every client call is rate limited and type-checked by NovaKit's `Net` before it reaches NovaCoop.
