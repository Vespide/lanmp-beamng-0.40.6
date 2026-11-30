# Technical changelog

Working notes: what the logs showed, what was changed and what to check next. User-facing summary: README, Changelog.

## 1.0.4 (no in-game test log at release time)

### Player list and teleport (Shift+L window)
- **Added:** list of the players (ping, speed, distance) with a Teleport button (`teleportTo`, `spawn.safeTeleport` without
  reset: damage kept, no reset sent). Target: last received STATE, at most 3 s old, 7 m behind the car.
- **Added:** current map of each player, as trailing fields of PING and PLAYERS (ignored by 1.0.3). Unknown or different
  map = button disabled, otherwise the coordinates would be those of another map.
- **Check:** `PLAYERTP` lines; free place found in traffic, tunnels, on bridges and slopes; copy seen by the others
  (one `TELEPORT` line expected on their PC); collisions back afterwards; damage unchanged.

## 1.0.3 (no in-game test log at release time)

Analysis: host and client logs of Nov 29, 16:03-16:30, both PCs on 1.0.2 (3683 shared lines, no config refused).

### Collisions took too long to come back
- **Seen:** 117 periods without collisions, median 2.0 s, 8 over 5 s. A fixed 2 s restarted after every spawn, repair and
  teleport, so they chained up: 12.9 s after 7 teleports in a row at 115 km/h (16:07:09). The 22 s and 26 s ones are
  mostly pauses (menu), during which copies are frozen on purpose.
- **Changed:** the copy becomes solid 0.5 s after a spawn or repair and 0.25 s after a teleport, as soon as its box
  overlaps no other car (`clearOfOthers`). The old delay was only there to avoid becoming solid inside another car.
- **Check:** `COLLISION: car of player jN solid after X s` now gives the real duration.

### Small jump of the other player's car
- **Seen:** the raw last ping (median 24-36 ms, spikes up to 3 s) moved the target of the copy: up to 10 m at 119 km/h.
- **Changed:** latency = lowest of the last 5 pings (also in the player list), and the lead of the copy changes by at
  most 0.05 s per second. Off-game simulation, 108 km/h with a 1 s spike of 300 ms one way: 8.0 m -> 1.2 m.
- **Seen:** 31 repairs reset the car twice within 0.5 s, so the copy was repaired twice.
- **Changed:** a second reset within 0.5 s and 2 m is the same repair (`SAME_REPAIR_DIST`).
- **Seen:** 836 of the 1407 damage sends had the same broken beams and at most 3 deformed beams of difference
  (4 KB every 0.5 s, applied to the copy each time).
- **Changed:** damage is sent when a beam breaks or has moved by more than 5 mm since the last send (`SEND_DIFF`).
  The periodic resend every 2 s is unchanged.
- **Changed:** no second teleport within 0.25 s of the previous one (6 pairs under 0.5 s in the logs).

### Not fixed
- Freezes of 1 to 3.4 s of a whole game (7 teleports) while a car loads: the copy is repositioned once afterwards.
- 16:07:09-12: the copy kept the right speed but lost 12 m in 0.25-0.4 s, 6 times. Probably the host's physics running
  slower than real time; not proven, to look at again if it comes back.
