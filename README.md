# lanmp: LAN multiplayer mod for BeamNG.drive 0.40.6

[![Latest release](https://img.shields.io/github/v/release/Vespide/lanmp-beamng-0.40.6)](https://github.com/Vespide/lanmp-beamng-0.40.6/releases/latest)
[![BeamNG.drive 0.40.6](https://img.shields.io/badge/BeamNG.drive-0.40.6-orange)](#requirements)
[![License: bCDDL 1.1](https://img.shields.io/badge/license-bCDDL%201.1-blue)](LICENSE)

![lanmp, LAN multiplayer mod for BeamNG.drive 0.40.6: 2 to 4 players, damage and traffic sync](docs/social-preview.png)

**lanmp** is a free, unofficial mod to play **BeamNG.drive in multiplayer with friends** over a **local network (LAN)**
or a VPN such as **Hamachi**. 2 to 4 players drive on the same map with synchronized cars, crashes, damage and road
traffic. One player hosts from the game: no dedicated server, no account, no launcher. It does not use BeamMP.

**[Download the latest version](https://github.com/Vespide/lanmp-beamng-0.40.6/releases/latest)** ·
[Installation](#installation) · [Hosting](#hosting) · [Joining](#joining) · [FAQ](#faq) ·
[Troubleshooting](#troubleshooting)

- **Mod version:** 1.0.4 in this repository, not released yet; latest release: 1.0.3 (off-game tests pass, feedback on in-game sessions is welcome in the issues)
- **Game version:** BeamNG.drive **0.40.6** (build 312033). Other versions are untested: the mod relies on game
  internals that may change.
- **License:** [bCDDL 1.1](LICENSE), see the [legal notices](NOTICE.md)

Not affiliated with BeamNG GmbH, BeamMP or Agent Traffic.

## Features

- host/client connection, with a ping every second and automatic reconnection after `Ctrl+L` or a map loading;
- player list (nickname, ping, speed) at the bottom center of the screen;
- player list in the connection window (**Shift+L**) with a **Teleport** button per player: puts your car behind theirs,
  without repairing it (disabled if they are on another map or have no car);
- a message when a player joins or leaves, and a warning if the players are not on the same map;
- other players' cars visible and smoothed, with collisions between players (`mp_collisions(false)` to disable them);
- synchronized damage: each car sends its deformation and broken parts every 0.5 s when they change. The copy on the
  other PCs takes exactly that damage (the owner is authoritative). Repairs, config and paint are synchronized too;
- synchronized road traffic (Agent Traffic or game traffic), parked cars included: **only the host starts the
  traffic**, the clients see its cars. Traffic cars more than 150 m away from every player become ghosts (no
  collisions) to lighten the game, and become solid again under 120 m. On a client, the traffic copies use the
  lightened physics of the game AI, and those more than 300 m away are pooled (neither physics nor display) until
  they are within 250 m again;
- minimap: the other players as green arrows (at the edge of the map when they are too far), the traffic in white;
- connection window (**Shift+L**) and on-screen texts in the 13 languages of the game. Logs are in English.

### Agent Traffic

lanmp contains a fork of Agent Traffic Tool (by AgentMooshroom5) that replaces the original tool: **T** key
(Options > Controls > "Show/hide Agent Traffic (LAN)"). On a connected client, Spawn/Start are disabled.
To use it, every player must install the original Agent Traffic mod, for its car models.

## Requirements

- the same version of lanmp for every player;
- the car models of the other players: vehicles of the game, or mods installed by everyone.

## Installation

1. Download `lanmp_1.0.3_beamng_0.40.6.zip` from the [releases](../../releases).
2. Put it in the game's `mods/` folder without unzipping it
   (Linux: `~/.local/share/BeamNG/BeamNG.drive/current/mods/`).
3. **Remove any older `lanmp*.zip`** from that folder, the game would load both.
4. In the game: **Mods** > check that lanmp is enabled.

## Hosting

1. Start Hamachi and join the same network as the other players.
2. Load a map in freeroam.
3. Press **Shift+L**, then **Host** (or type `mp_host()` in the console, `mp_host(47801)` for another port).
4. Give your Hamachi IP to the others (`hamachi` in a terminal, the `address` line, 25.x.x.x).

Warning: Shift+L is also the game's coupler lock shortcut.

## Joining

Press **Shift+L**, enter the host IP, then **Connect**. In the console: `mp_join("25.1.2.3")` (the quotes are
mandatory). For another port: `mp_join("25.1.2.3", 47801)`. `mp_stop()` closes the connection.

## Console commands

`mp_name("nickname")` (before host/join), `mp_host([port])`, `mp_join("ip"[, port])`, `mp_stop()`, `mp_status()`,
`mp_collisions(true|false)`.

## Ports

- Only the **host** has to accept incoming **UDP 47800** traffic.
- The client uses a local port chosen by the system. Nothing to open on its side.
- Arch has no active firewall by default. If you have one:
  - ufw: `sudo ufw allow in on ham0 to any port 47800 proto udp`
  - firewalld: `sudo firewall-cmd --add-port=47800/udp`
- No port forwarding on the router: Hamachi uses its own tunnel.

The connection is neither encrypted nor authenticated: use it on a LAN or a VPN, do not expose the port to the internet.

## Troubleshooting

| Symptom | Likely cause |
|---|---|
| No `[lanmp]` line in beamng.log | Mod disabled, or badly built zip (`unzip -l lanmp_*.zip` must list `scripts/` and `lua/`) |
| `Could not open UDP port` | Port already in use, by another instance of the game on the same PC for example: use `mp_host(47801)` |
| `Invalid IP` | Missing quotes: `mp_join("25.1.2.3")` |
| `TIMEOUT: the host does not answer` | Wrong IP or port, Hamachi disconnected (check `ping 25.x.x.x`), host firewall, or `mp_host()` not started |
| `Different map` | Load the same map, then run `mp_join` again |
| No list at the bottom of the screen | The UI is hidden (hide UI shortcut): show it again. Otherwise, `mp_status()` in the console |
| `attempt to call global 'mp_host'` | Extension not loaded: look for `lanmp` and `modScript` in beamng.log |

**`CONFIG: ... refused (not pure data)`** in the log: the config received from that player is not plain data, their car is
shown with its default config.

**Shared log:** on the host, `mp_host()` creates `lanmp_session_YYYYMMDD_HHMMSS.log` in the game user folder.
It contains the `[lanmp]` lines of the host and of all connected clients, at the host's time, each line marked
`[j1 …]`, `[j2 …]`. Each client gets the same file, created on connection: the host sends every line back to it.
Nothing to set up, everyone just needs the same version of the mod. These files contain nicknames and IP addresses:
read them before posting them publicly.

The game log is `~/.local/share/BeamNG/BeamNG.drive/current/beamng.log`. To follow it live:

```sh
tail -f ~/.local/share/BeamNG/BeamNG.drive/current/beamng.log | grep -E 'lanmp|modScript'
```

## FAQ

**How do I play BeamNG.drive with friends on a LAN?** Install lanmp on every PC, load the same map, one player presses
Shift+L and **Host**, the others enter the host IP and press **Connect**.

**Can I play over the internet?** Yes, through a VPN that creates a virtual LAN. lanmp was designed with Hamachi. Other
VPNs carrying UDP should work but are untested. Do not open the port directly to the internet.

**Do I need a server or an account?** No, the host's game is the server.

**How many players?** Up to 4, host included.

**Is it compatible with BeamMP?** No, they are separate mods and cannot join each other's sessions.

**Do modded cars work?** Yes, if every player has installed the same car mod.

**Is AI traffic synchronized?** Yes, the positions, configs and parked cars of the host's traffic are. Its damage is not.

**Does it work on Linux and Windows?** lanmp is pure Lua and has no native binary to install.

## Known limitations

- damage to the road traffic is not synchronized (only the players' cars are);
- a part broken only on one player's PC (not on the owner's) stays broken there until the next repair.

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md) and [SECURITY.md](SECURITY.md). If lanmp is useful to you, a star helps other
players find it.

## Building and tests

```sh
./build.sh
```

It runs the tests, builds the zip and copies it to the `mods/` folder if it exists. To use another folder:
`MODS_DIR=/path/to/mods ./build.sh`. `luajit` and `luacheck` are optional but recommended.

Off-game tests: `luajit test_damage.lua`, `luajit test_locales.lua` (keys present in all languages, same `%s`) and
`luajit test_minimap.lua`, which needs the game's `lua/` folder in `../BeamNG.drive/lua`.

```
build.sh                              builds the zip and copies it to mods/
mod/                                  content of the zip
  scripts/lanmp/modScript.lua         loads the extensions when the mod is activated
  lua/ge/extensions/lanmp/            GE extensions: core.lua (lanmp_core), agentTraffic.lua
  lua/vehicle/extensions/lanmp/       vehicle extensions: remote.lua (ghosts), damage.lua (my car)
  locales/translations/<language>/    on-screen texts ("lanmp.*" keys), loaded by the game
  settings/inputmaps/                 default keys
```

## Changelog

Technical details: [CHANGELOG.md](CHANGELOG.md).

- **1.0.4** (not released yet, build it with `./build.sh`): player list in the Shift+L window, with a button to teleport to each player. Not tested in game yet.
  Compatible on the network with 1.0.3, but the button needs 1.0.4 on both sides (and on the host).
- **1.0.3**: collisions come back about 0.5 s after a repair or a spawn instead of 2 s,
  as soon as the cars do not overlap; fewer jumps of the other players' cars (ping spikes, double repairs, needless
  damage updates). Compatible on the network with 1.0.2.
- **1.0.2**: security: a car config received from the network is refused unless it is pure data (the game would run it
  as Lua code, so any peer could execute code on the other PCs; all earlier versions are affected, do not use them);
  markup removed from received nicknames and map names; control characters removed from the shared log. First public version.
- **1.0.1**: source code, logs and documentation in English; license and legal notices; the zip name states the game
  version; `mp_status()` no longer fails when traffic copies exist. Compatible on the network with 1.0.
- **1.0**:
  - client crash fixed (C++ crash in `delete` of the copy when the host changed car): the car of a player who changes
    car or parts is now **replaced in place** (`core_vehicles.replaceVehicle`, same object) instead of being deleted
    and created again, an approach also used by BeamMP; its ghost settings are redone in `onVehicleSpawned`.
    Traffic keeps the old path;
  - rewind (Insert) x3: 0.31 caused a "FATAL LUA ERROR" (`debug.setupvalue` is forbidden by the vehicle Lua sandbox).
    The game's rewind function is now called 2 more times per frame;
  - one `REPAIR` line per repair of my car (damage cleared, speed, place) and one `RESET` line per repair of a copy.
- **0.31**: connection window Shift+L; "you have to repair twice" fixed (damage from before a repair was still sent
  every 2 s); the repaired copy no longer leaves with its velocity from before the repair; default nickname shown in
  each player's language.
- **0.30**: minimap with players in green and traffic in white, edge arrow inset by 8 %; ping in the shared log every
  10 s, measured on both sides; on-screen texts translated into the 13 languages of the game.
- **0.29**: true cause of the repositioning loops fixed: the ghost driver pushed the piece of node 0
  (`refNodes[0].cid`) instead of the reference node (`refNodes[0].ref`).
- **0.28**: ghosts no longer repositioned every 0.5 s while the game is paused; the ghost driver measures its speed
  with `obj:getVelocity()`; minimap.
- **0.27**: diagnostics after each repositioning of a player ghost (`GHOST` lines, `TP+1/5/15`), and a message when
  the copy does not have the same beam count as the original car.
- **0.26**: synchronized damage.
