# Legal notices

## License

lanmp is distributed under the **beamNG Common Development and Distribution License (bCDDL) 1.1**.
The full text is in [LICENSE](LICENSE) and at <https://beamng.com/bCDDL-1.1.txt>.
The mod zip contains the complete Lua source code and a copy of both files.
The source code is available at <https://github.com/Vespide/lanmp-beamng-0.40.6>.

Contributor: Vespide, 2026.

## Third-party code

**Agent Traffic Tool**: `mod/lua/ge/extensions/lanmp/agentTraffic.lua` is a modified version of
`lua/ge/extensions/core/agentTrafficTool.lua` from the Agent Traffic mod by **AgentMooshroom5**, released under the
bCDDL 1.1. The header of the file keeps the original license notice and lists the changes made by Vespide.
No vehicle, texture or other asset of that mod is included: players install the original mod themselves.

**BeamNG.drive**: some code follows the Lua sources shipped with the game by **BeamNG GmbH** (bCDDL 1.1).
Comments point to the game files concerned. No game asset is included.

**BeamMP**: no BeamMP code is included. Replacing a vehicle in place instead of deleting and spawning it again was
decided after studying how BeamMP (AGPL-3.0-or-later) handles vehicle edits; only the idea was reused.

## Trademarks and affiliation

lanmp is an unofficial, fan-made mod. It is not affiliated with, endorsed or supported by BeamNG GmbH, the BeamMP
team, AgentMooshroom5 or LogMeIn (Hamachi). BeamNG, BeamNG.drive, BeamMP, Hamachi and the vehicle names mentioned
belong to their respective owners and are only used for identification.

## Network and privacy

lanmp opens a UDP port on the host and is meant for a LAN or a VPN between people who trust each other: traffic is
neither encrypted nor authenticated. Do not expose the port to the internet.
Session logs (`lanmp_session_*.log`) contain nicknames and IP addresses and are copied to every connected player;
read them before sharing them publicly. The nickname and the last host IP are saved in `settings/lanmp.json`.
lanmp sends nothing to any other server.

## Warranty

Provided "as is", without warranty of any kind: see sections 5 and 7 of the license.
