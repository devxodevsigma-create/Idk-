# NovaKit: project state

Updated 2026-12-10 · branch `novakit-phase-1`

| Phase | Scope | Status |
|---|---|---|
| 1 | Player data, currencies, secure replication and networking, lifecycle and utilities | **Done; waiting for review.** Not yet run in Roblox Studio |
| 2 | Incremental engine | Not started |
| 3–7 | Game feel, UI animation, simulator components, offline progress / monetization / tutorial / analytics, example game and review | Not started |

## Completed modules

| Module | Location | Lines | Role |
|---|---|---|---|
| DataService | `src/NovaKitServer/DataService.luau` | 999 | Player data on ProfileStore |
| CurrencyService | `src/NovaKitServer/CurrencyService.luau` | 487 | Server-authoritative balances |
| StateReplicator | `src/NovaKitServer/StateReplicator.luau` | 283 | Per-player private replication |
| ReplicatedState | `src/NovaKit/Client/ReplicatedState.luau` | 297 | Client mirror (frozen, copy-on-write) |
| PlayerData | `src/NovaKit/Client/PlayerData.luau` | 15 | The `"Data"` channel mirror |
| CurrencyClient | `src/NovaKit/Client/CurrencyClient.luau` | 59 | Balances for UI |
| Net | `src/NovaKit/Net.luau` | 318 | Validated, rate-limited remotes |
| Loader | `src/NovaKit/Loader.luau` | 139 | Init/Start lifecycle |
| Path | `src/NovaKit/Path.luau` | 151 | Path parsing and helpers |
| Storable | `src/NovaKit/Storable.luau` | 114 | DataStore-safety checks |

Also in the repo:
- an example game, `examples/basic`;
- the test harness and runner in `tests/`, plus 10 spec files;
- the API reference, [API.md](API.md).

How the pieces connect:

```
client request ─► Net (rate limit + argument checks) ─► game code
                                                          │
             CurrencyService ─ RegisterKey/Get/Set ─► DataService ─► profile.Data ─► ProfileStore (saves)
                                                          │
                                                 StateReplicator ("Data", ≤20 msg/s/player)
                                                          │ RemoteEvent, owner only
client UI ◄─ Observe ◄─ PlayerData / CurrencyClient ◄─ ReplicatedState (frozen copy)
```

## Decisions

1. **ProfileStore as the save layer.** It provides session locking, auto-save, safe shutdown and
   an offline mock, and it reads data saved by ProfileService. DataService wraps it rather than
   hiding it (`GetProfile` is the escape hatch).
2. **Writes go through paths and are validated at write time.** `Storable.check` rejects
   anything a DataStore can't save at the line that caused it, instead of failing the whole
   save later.
3. **Migrations run on a copy, with a version number.** A failing migration never changes
   saved data. Data from a newer version is refused (with a kick), so an older server can't
   overwrite it.
4. **Own replicator instead of Replica.** NovaKit only needs per-player, owner-only state.
   Writing it ourselves gave three things:
   - path-level patches, batched at a fixed rate, with repeated changes merged;
   - frozen client state, which makes change detection exact;
   - no second write API: DataService writes are the replication signal.
5. **Own Net instead of Comm or Zap.** The point is to validate arguments and rate-limit at the
   boundary with no build step. It is a thin layer over normal remotes, so a Zap/ByteNet
   transport can replace it later without changing callers.
6. **Composition.** CurrencyService owns a key inside DataService through `RegisterKey` and the
   public API. There is no inheritance and no framework; `Loader` only orders `Init`/`Start`.
7. **Errors for bugs, return values for normal conditions.** Invalid arguments raise errors at
   the caller's line. A player who isn't loaded, or can't afford something, gets
   `false`/`nil`.
8. **Balances are doubles, capped at `Max` (default 1e308).** No big-number type in Phase 1.
   See the Phase 2 decisions below.
9. **`ClaimOnce` lives in the profile.** Session locking makes it hold across servers, so codes
   and one-time rewards can't be claimed twice.
10. **Unloading is tied to ProfileStore's `OnLastSave`.** `ObservePlayers` cleanups run before
    the final save in every case: the player leaves, another server takes the session, or the
    server shuts down.
11. **Dependencies are vendored, not installed with Wally.** That keeps "insert two model files
    in Studio" possible. Versions and licenses are documented below.
12. **Types check cleanly under both Luau solvers.** Studio and luau-lsp may run either one.

## Public API

Full reference: [API.md](API.md).

- **Server:**
  - `DataService.new(config)`: `Start`, `Get`, `Set`, `Increment`, `Update`, `Insert`, `Remove`,
    `ClaimOnce`, `OnChanged`, `ObservePlayers`, `WaitForData`, `RegisterKey`
  - `CurrencyService.new(data, definitions, options)`: `Add`, `AddMany`, `Spend`, `SpendMany`,
    `Set`, `CanAfford`, `CanAffordAll`, and the `Changed` signal
  - `StateReplicator.new(channel)`: `Track`, `Changed`, `Untrack`
  - `Net.OnServerEvent`, `Net.OnServerInvoke`
- **Client:**
  - `PlayerData` / `ReplicatedState.get(channel)`: `Observe`, `OnChanged`, `Get`, `WaitForReady`
  - `CurrencyClient`: `Observe`, `Get`, `CanAfford`
- **Both:**
  - `Net.Event`, `Net.Function`
  - `Loader.Run`, `Path`, `Storable`

## Dependencies

| Package | Version | Upstream | License |
|---|---|---|---|
| ProfileStore | 1.0.3 | MadStudioRoblox/ProfileStore @ `45c9847cbcf1fc260369c50eb335aba7c35aecdd` | Apache-2.0 |
| Signal | 2.0.3 | Sleitnick/RbxUtil `modules/signal` @ `5437776752daaeb2f6e43b23c03be2ee5af71a56` | MIT |
| Trove | 1.8.0 | Sleitnick/RbxUtil `modules/trove` @ `5437776752daaeb2f6e43b23c03be2ee5af71a56` | MIT |

All three are vendored unmodified, with their license files, under the `Packages` folders.

Tooling, pinned in `rokit.toml`: Rojo 7.7.1, selene 0.33.0, StyLua 2.6.0 and luau-lsp 1.70.1.
The tests use Luau 0.749 and Python 3.

## Verification

What was run:

- **Tests:** 133 in 10 spec files, all passing with both Immediate and Deferred signal
  behavior. 8 of them test the emulator itself.
  - DataService runs against ProfileStore in two ways: its offline mock (36 tests), and its real
    DataStore code with in-memory DataStores (6 tests). The second set covers:
    - saving on leave and reloading,
    - auto-save,
    - migrations,
    - a session taken by another server,
    - server shutdown.
- **Planted bugs:** 47 deliberate bugs, all caught by the tests.
  - DataService 17
  - CurrencyService 12
  - replication 11
  - Net and Loader 7
- **Static checks:**
  - strict type check (luau-lsp, new and old solver): 0 errors in `src` and `examples`
  - selene: 0 warnings
  - StyLua: clean
  - Rojo: builds the two model files and the example place

What was **not** done:

- NovaKit has not run in Roblox Studio or on a live server. The tests use an emulation of the
  engine (`tests/harness/Roblox.luau`), which can differ from Roblox in ways the tests can't see.
- Not checked against real Roblox services:
  - DataStores: limits, throttling, the 6-second write cooldown and size limits are not
    emulated.
  - MessagingService.
  - Real network latency and packet loss.
- "Another server" was only simulated, by sending ProfileStore's own session-end message.
- No performance measurement on devices. The one number is CPU time in the Luau CLI: 25,000
  currency transactions in about 65 ms.

## Known issues and limitations

**Data and writes**
1. `Get`/`GetData` on the server return the live tables. Changing them directly skips
   validation, replication and listeners.
2. `Set`/`Insert` store the table passed in, without copying it.
3. Server `OnChanged` fires for any write that overlaps the path, even when the value there
   didn't change. The client's `OnChanged` is exact.
4. `ClaimOnce` keys are kept forever, by design. Using it for unbounded ids grows the data.
5. String paths can't address keys that contain a dot. Use array paths for those.

**Replication**

6. `Insert`/`Remove` resend the whole array. Large inventories cost more bandwidth per change.
7. Only one DataService can run per server, because it uses the `"Data"` channel.
8. Replication relies on RemoteEvents arriving in order.
9. When data unloads, the client mirror clears to `nil` and `CurrencyClient` reports 0.

**Loading and lifecycle**

10. During a DataStore outage, loading retries for as long as the player stays (ProfileStore's
    behavior when a `Cancel` callback is given). There is no load timeout or kick. Game UI
    should show a loading state until `PlayerData` is ready.

**Currencies**

11. Numbers are doubles: exact up to 2^53, then about 15 significant digits. The maximum is
    1e308.
12. Repairs made to saved balances on load don't fire `Changed`.
13. In `AddMany`/`SpendMany`, the `Changed` events fire after the whole batch is written. If an
    earlier listener changes a balance, a later event can report a `newBalance` that is already
    outdated. The stored data is correct.
14. Leaderstats are `NumberValue`s, so the player list shows large numbers in scientific
    notation.

**Other**

15. `Net` only prints rejections in Studio. In live games, connect `Net.Rejected` to see them.
16. `DataService.GetProfile` is typed `Profile<any>`, because ProfileStore's `Profile<T>` type
    stops Luau from inferring `T` from the template.

## Next phase: Phase 2, incremental engine (not started)

What it can build on:
- `DataService:RegisterKey` for generator and upgrade state, the same way CurrencyService owns
  `"Currencies"`.
- `CurrencyService:SpendMany` for all-or-nothing purchases, with reasons for analytics.
- A separate `StateReplicator` channel for unsaved state, such as production rates.
- `Net` checks for purchase requests.

Decisions to make at the start of Phase 2:
- **Number range.** Is 1e308 enough, or should balances become a mantissa/exponent big number?
  Switching changes how CurrencyService stores balances and needs a migration.
- **Production.** Add on Heartbeat ticks, or compute from timestamps when read? Computing on
  read is cheaper, and it also answers offline progress in Phase 6.
- **What fast currencies replicate.** Send rates instead of balances, and let the client
  interpolate.
