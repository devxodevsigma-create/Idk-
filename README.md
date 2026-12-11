# NovaKit and NovaCoop

Reusable, strictly typed Luau modules for Roblox games.

- **NovaKit** (`src/NovaKit`, `src/NovaKitServer`) is the foundation:
  - validated, rate-limited remotes (`Net`)
  - saved player data on ProfileStore (`DataService`)
  - currencies
  - server-to-client state replication (`StateReplicator`, `ReplicatedState`)
- **NovaCoop** (`src/NovaCoop`, `src/NovaCoopServer`) builds multiplayer co-op games on top of NovaKit:
  - physical party lobbies with reserved-server teleports
  - game sessions with replay and return to the lobby
  - chapters, objectives, stats and milestones
  - press, hold, repeat and timing interactions

  See **[docs/NovaCoop.md](docs/NovaCoop.md)** for installation, integration and examples.

Neither toolkit creates maps, UI, models or effects. Each exposes APIs and events that your own assets connect to.

## Layout

```
src/NovaKit, src/NovaKitServer      NovaKit (ReplicatedStorage / ServerScriptService)
src/NovaCoop, src/NovaCoopServer    NovaCoop (ReplicatedStorage / ServerScriptService)
examples/coop                       a lobby place and a game place wired together
docs/                               guides
tests/                              engine emulation, specs and the runner
*.project.json                      Rojo projects: the dev place and one per package
```

Every module starts with a header comment that documents its API and behaviour.

## Development

Use the tools pinned in `rokit.toml` (Rojo, StyLua, Selene).
`default.project.json` builds a place that contains every module.

The specs run outside Roblox against an emulated engine:

```
python3 tests/run.py            # all specs
python3 tests/run.py Lobby      # only matching spec files
```

The runner needs the [`luau`](https://github.com/luau-lang/luau/releases) CLI on PATH, or set `LUAU=/path/to/luau`.
