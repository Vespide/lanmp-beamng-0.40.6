-- This Source Code Form is subject to the terms of the bCDDL, v. 1.1.
-- If a copy of the bCDDL was not distributed with this
-- file, You can obtain one at http://beamng.com/bCDDL-1.1.txt
-- Contributor: Vespide (https://github.com/Vespide), 2026

-- lanmp: homemade LAN multiplayer for BeamNG.drive (step 4: smoothed ghost movement)
-- GE extension, extension name "lanmp_core" (lanmp/ folder + core.lua file).
--
-- Text packets: "LMP2|seq|TYPE|arg1|arg2..."
--   HELLO|map|name         client -> host, sent again every second until WELCOME
--   WELCOME|id|map         host -> client, player id 2..4 (the host is 1)
--   FULL                   host -> client, game full
--   PING|t|map   PONG|t    both ways, t sent back unchanged to measure the RTT; map = current map of the sender
--   PLAYERS|id:ms:name;id:ms:name...|id=map;id=map...   host -> clients every second (ms = ping seen by the host, -1 unknown)
--   RESYNC                 host -> unknown client (host reloaded): send a HELLO again
--   STATE|id|model|px|py|pz|rx|ry|rz|rw|vx|vy|vz|dx|dy|dz|ux|uy|uz|repairs|clock|steering   100 times/s: my car
--                          (position, rotation, velocity, forward and up vectors, repair counter, steering -1..1).
--                          Client -> host, relayed by the host to the other clients (the host enforces the sender id)
--   CONFIG|id|ver|i|n|chunk   every 2 s, relayed likewise; the n chunks joined together give
--                          "model|paint1;paint2;paint3|config"
--                          ver changes when the config or the paint changes
--   DAMAGE|id|ver|i|n|chunk   damage of my car, as soon as it changes then every 2 s, relayed likewise;
--                          joined: "beamCount|cid:restLength,...|brokenCid,..." (lanmp_damage, vehicle Lua)
--   TRAFFIC|vid|model|...|clock   host -> clients 20 times/s: one traffic car of the host (STATE fields)
--   TCONFIG|vid|ver|i|n|chunk   host -> clients every 2 s: its config, split likewise
--   BYE                    clean disconnect
--   LOG|who|level|message  client -> host: one [lanmp] line of its log, for the shared log
--   SLOG|line              host -> clients: each line of the shared log, so that they have the same file
-- seq: per-sender counter; a packet with seq <= last received is ignored (late or duplicate).

local M = {}
M.dependencies = {"ui_imgui"} -- like core/metrics.lua

local logTag = 'lanmp'

-- On-screen text, in the game language: mod/locales/translations/<language>/lanmp.translation.json, key
-- "lanmp.<key>" (loaded by core/locales.lua like the game translations). Read again on every call, and _tr clears its
-- cache on language change: the player list and the traffic tool follow the language without reloading.
-- en = English text if the key is missing; logs always stay in English (EN) to be comparable between PCs.
local function EN(_, en, ...)
  if select('#', ...) == 0 then return en end
  return string.format(en, ...)
end
local function T(key, en, ...)
  local s = _tr and _tr('lanmp.' .. key, en) or en
  if type(s) ~= 'string' then s = en end
  if select('#', ...) == 0 then return s end
  local ok, out = pcall(string.format, s, ...) -- translation with one %s too many: fall back to English
  return ok and out or string.format(en, ...)
end
local PROTO = 'LMP2' -- LMP2: CONFIG/TCONFIG split into chunks
local DEFAULT_PORT = 47800
local MAX_PLAYERS = 4
local PING_INTERVAL = 1     -- s
local PING_LOG = 10         -- s between two PING lines in the shared log (current ping + worst of the 10 s)
-- 20 s and not 5: the other player can freeze for 17 s while spawning a modded car (logs Nov 27 04:44:00-04:44:17),
-- and we cannot see it from here. A clean disconnect sends BYE: this delay only matters for real connection losses.
local PEER_TIMEOUT = 20     -- s without any packet -> player considered lost
local CONNECT_TIMEOUT = 10  -- s to get the WELCOME
local RECONNECT_TIMEOUT = 60 -- s of retries after a connection loss (map loading, Ctrl+L on the host...)
local STATE_INTERVAL = 1 / 100 -- s (in practice capped by the FPS: one send per frame at most)
local RESPAWN_RETRY = 5       -- s before retrying a failed spawn
local TELEPORT_DIST = 5       -- m: beyond this, teleport instead of pushing (spawn, reset, big lag)
local PLAYER_TP_FRESH = 3     -- s: no teleport to a player whose last position is older
local PLAYER_TP_BEHIND = 7    -- m behind the other car, so as not to land in its way
local PLAYER_TP_COOLDOWN = 1  -- s between two teleports (double click)
local MAX_SPEED = 280         -- m/s (~1000 km/h): beyond this the received velocity is absurd, replaced by 0
-- collisions come back as soon as the copy overlaps no other car (clearOfOthers); these delays only let the game apply
-- the spawn, reset or teleport. A fixed 2 s after each of them added up to 13 s without collisions (logs Nov 29 16:07).
local SOLID_DELAY = 0.5       -- s after a spawn or a repair
local SOLID_DELAY_TP = 0.25   -- s after a teleport
local RTT_SAMPLES = 5         -- pings kept to estimate the latency
local SAME_REPAIR_DIST = 2    -- m: second reset of the same repair closer than this, copy not repaired again
local CONFIG_WAIT = 2.5       -- s waiting for a player's config before spawning their car with the default one
local RESET_GRACE = 0.5       -- s without repositioning after a repair (the reset is not applied yet)
local SPAWN_RESET_IGNORE = 1  -- s after a spawn during which a change of the reset counter is ignored
local CONFIG_INTERVAL = 2     -- s: the config is sent again in a loop, so losing a packet does not matter
local MAX_CONFIG_LEN = 60000  -- bytes: a custom config can take several KB
-- a UDP packet bigger than the MTU (~1400 with Hamachi) is fragmented by IP, and the fragments get lost
-- or blocked one way (firewall, Hamachi): so the config is sent in chunks that fit in one packet
local CONFIG_CHUNK = 1000     -- bytes per chunk
local DAMAGE_POLL = 0.5       -- s between two damage readings of my car
local TRAFFIC_INTERVAL = 1 / 20 -- s: traffic less often than players (bandwidth, modest CPU)
local TRAFFIC_TIMEOUT = 3     -- s without news of a traffic car -> deleted on the client
-- traffic far from every player -> ghost (no collisions to compute); two thresholds to avoid flip-flopping
local TRAFFIC_GHOST_DIST = 150 -- m: beyond this, a solid car becomes a ghost
local TRAFFIC_SOLID_DIST = 120 -- m: below this, a ghost car becomes solid again
-- client: traffic copy very far from me -> pooled (neither physics nor rendering), like the game pooling
local TRAFFIC_HIDE_DIST = 300  -- m: beyond this, the copy is pooled
local TRAFFIC_SHOW_DIST = 250  -- m: below this, it comes back (teleported to its place)

-- same require as lua/ge/extensions/editor/sceneTree.lua; the native module
-- is also the `socket` global used by core/remoteController.lua and vehicle/protocols.lua (OutGauge)
local socket = require("socket")
local im = ui_imgui

local udp            -- non-blocking UDP socket
local mode           -- nil | 'host' | 'client'
local myId           -- 1 for the host, 2..4 for an accepted client
local myName = 'Player'
local peers = {}     -- key "ip:port" -> {ip, port, id, name, lastSeen, lastSeq, rtt}
local roster = {}    -- id -> {name, ms}: the displayed list, identical for everyone
local sendSeq = 0
local localPort                -- local UDP port actually opened
local hostIp, hostPort         -- client side: the target host
local connectDeadline, nextHelloAt, nextPingAt -- connectDeadline not nil = handshake in progress
local nextPingLogAt = 0
local reconnecting = false
local serializing = false      -- Ctrl+L in progress: no BYE, we reconnect afterwards
local remotes = {}             -- player id -> {vid, model, failedAt, solidAfter, solid, cfgVer, resets}: the others' cars
local configs = {}             -- player id -> {ver, model, paints, config}: last config received
local myResets = 0             -- repair counter of my car, sent in STATE
local myCfg = {sig = nil, ver = 0}
local nextConfigAt = 0
local collisions = true        -- mp_collisions(false) to go back to ghosts
local nextStateAt = 0
local frame, frameDt, lastFrameAt = 0, 0, nil -- number and duration of the current frame (onUpdate)
local nextTrafficAt, nextTrafficCfgAt = 0, 0
local chunkBufs = {}           -- key (player id or "t<vid>") -> {ver, n, parts, got}: config being received
local cfgWait = {}             -- player id -> {model, since}: car seen in STATE, config not received yet
local dmgBufs = {}             -- player id -> DAMAGE chunks being received
local myDmg = {}               -- {sig, ver}: last damage of my car (text from lanmp_damage)
local nextDamageAt = 0
local bigWarned = {}           -- models whose config exceeds MAX_CONFIG_LEN (already reported)
local trafficCfg = {}          -- host: vid -> {sig, ver} of the traffic cars
local hostGhost = {}           -- host: vid -> true for traffic turned into ghosts because far from the players
-- diagnostics: counters shown by mp_status(), reason for not sending logged when it changes
local stats = {sent = 0, recv = {}, rejected = 0}
local lastSendInfo

local function now() return socket.gettime() end -- seconds, see ge/ge_utils.lua:1655

-- minimap (drawn below, onDrawOnMinimap): last known position of each player and traffic car
local marks = {}               -- player id or "t<vid>" -> {pos, dir, t, vid (host: its traffic car)}

-- m/s -> integer km/h for the logs; -1 if NaN (car just spawned: "-9223372036854775808 km/h", logs Nov 27 04:37:00)
local function kmh(ms)
  local x = ms * 3.6
  return x == x and math.floor(math.min(x, 99999)) or -1
end

-- number of items in an "a,b,c" list ("" -> 0)
local function nItems(s) return s == '' and 0 or select(2, s:gsub(',', ',')) + 1 end

-- Shared log ------------------------------------------------------------------
-- Each [lanmp] line goes to beamng.log as before. On top of that the host writes it to a session file,
-- and a client sends it to the host (LOG packet), which appends it to the same file: one log, one clock.

local gameLog = log
local send                     -- defined below (Connection)
local sessionLog               -- host: shared log file currently open

local function writeLine(line)
  if not sessionLog then return end
  sessionLog:write(line, '\n')
  sessionLog:flush() -- a game crash must not lose the end
end

-- host: timestamps the line, writes it and sends it back to the clients (SLOG): their file is the same as its own
local function writeSession(who, level, msg)
  local t = now()
  local line = string.format('%s.%03d [%s] %s %s', os.date('%H:%M:%S', math.floor(t)), math.floor(t % 1 * 1000), who, level, msg)
  writeLine(line)
  for _, p in pairs(peers) do send(p, 'SLOG', line) end
end

local function log(level, tag, msg)
  gameLog(level, tag, msg)
  if mode == 'host' and udp then writeSession('j1 ' .. myName, level, msg)
  elseif mode == 'client' and myId and udp then
    for _, p in pairs(peers) do send(p, 'LOG', 'j' .. myId .. ' ' .. myName, level, msg:sub(1, 900)) end
  end
end

local function openSessionLog()
  local name = 'lanmp_session_' .. os.date('%Y%m%d_%H%M%S') .. '.log'
  local f, err = io.open(name, 'w')
  if not f then gameLog('W', logTag, 'LOG: could not create ' .. name .. ' (' .. tostring(err) .. '), no shared log') return end
  sessionLog = f
  log('I', logTag, 'LOG: shared session log in ' .. name .. ' (game user folder)')
end

local function closeSessionLog()
  if sessionLog then sessionLog:close() sessionLog = nil end
end

-- Remote cars -----------------------------------------------------------------

local function isRemoteVid(vid)
  for _, r in pairs(remotes) do
    if r.vid == vid then return true end
  end
  return false
end

local function deleteRemote(id)
  local r = remotes[id]
  if not r then return end
  remotes[id] = nil
  local veh = r.vid and getObjectByID(r.vid) -- ge/ge_utils.lua:450
  if veh then
    veh:delete() -- like gameplay/traffic.lua:959
    log('I', logTag, 'DESPAWN: car of player j' .. id .. ' deleted')
  end
end

local function deleteAllRemotes()
  for id in pairs(remotes) do deleteRemote(id) end
end

-- pos, vel, dir, up: vec3; rot: quat from the sender's getRefNodeRotation()
-- player positions: my car, + the others' if withRemotes (host: the traffic is its own for everyone)
local function playerPositions(withRemotes)
  local list, me = {}, getPlayerVehicle(0)
  if me then list[1] = me:getPosition() end
  if withRemotes then
    for id, r in pairs(remotes) do
      local v = type(id) == 'number' and r.vid and getObjectByID(r.vid)
      if v then list[#list + 1] = v:getPosition() end
    end
  end
  return list
end

local function trafficNear(pos, wasSolid, players)
  local lim = wasSolid and TRAFFIC_GHOST_DIST or TRAFFIC_SOLID_DIST
  for _, p in ipairs(players) do
    if (p - pos):length() < lim then return true end
  end
  return false
end

-- estimated one-way latency (s) between the sender of id and me: half of the measured RTTs.
-- Lowest of the last RTT_SAMPLES pings: a spike (one slow packet, a freeze of either game; up to 3 s in the logs of
-- Nov 29 16:03-16:30) moved the ghost's target by up to 10 m for a second, seen as a jump of the other player's car.
-- Between two clients the packet goes through the host: my path to the host + theirs (ping from the list).
local function oneWay(id)
  local half = 0
  for _, p in pairs(peers) do
    if mode == 'client' or p.id == id then half = half + (p.rttMin or 0) / 2 end
  end
  local r = mode == 'client' and type(id) == 'number' and id ~= 1 and roster[id]
  if r and r.ms > 0 then half = half + r.ms / 2000 end
  return math.min(half, 0.3) -- cap: beyond this, extrapolating in a straight line does more harm than good
end

-- car folder name on my side: the same mod can be named "vaz2109" for one player and "VAZ2109" for the other
-- ("Vehicle not available" in the logs). Exact name first, otherwise search ignoring case.
-- Tested with the game's car list, not the folder: on Windows FS:directoryExists ignores case
-- and said "vaz2109 exists", while core_vehicles only knows "VAZ2109" (session of Nov 26 18:33).
local function knownModel(name)
  local m = core_vehicles.getModel(name) -- like agentTraffic.lua:358
  return m ~= nil and m.model ~= nil
end

local function localModel(model)
  if knownModel(model) then return model end
  local want = model:lower()
  -- same arguments as agentTraffic.lua:263 (path, pattern, depth, recursive, folders included)
  for _, path in ipairs(FS:findFiles('/vehicles/', '*', 0, false, true) or {}) do
    local name = path:match('([^/]+)/?$')
    if name and name ~= model and name:lower() == want and knownModel(name) then return name end
  end
  log('W', logTag, 'SPAWN: you have no model "' .. model .. '", even ignoring case')
  return model
end

-- true if this copy overlaps no other car it would collide with: becoming solid inside another car would blow both up.
-- Boxes like core/cameraModes/crash.lua:14, 10 % smaller so that two cars merely touching do not count.
-- Only my car, the other copies and the host's traffic: a prop (ramp, bridge) would keep a car on it a ghost forever.
local function boxAxes(box)
  local e = box:getHalfExtents()
  return box:getAxis(0) * (e.x * 0.9), box:getAxis(1) * (e.y * 0.9), box:getAxis(2) * (e.z * 0.9)
end

local function clearOfOthers(veh)
  local box = veh:getSpawnWorldOOBB()
  if not box then return true end -- nil for an invalid box (spawn.lua:145)
  local ids, me = {}, getPlayerVehicle(0)
  if me then ids[#ids + 1] = me:getId() end
  for _, r in pairs(remotes) do if r.vid and r.solid then ids[#ids + 1] = r.vid end end -- a ghost checks before becoming solid
  if mode == 'host' then
    for _, vid in ipairs(gameplay_traffic and gameplay_traffic.getTrafficList() or {}) do ids[#ids + 1] = vid end
    for _, vid in ipairs(gameplay_parking and gameplay_parking.getParkedCarsList() or {}) do ids[#ids + 1] = vid end
  end
  local c = box:getCenter()
  local x, y, z = boxAxes(box)
  for _, vid in ipairs(ids) do
    local other = vid ~= veh:getId() and not hostGhost[vid] and be:getObjectActive(vid) and getObjectByID(vid)
    local b = other and other:getSpawnWorldOOBB()
    if b and overlapsOBB_OBB(c, x, y, z, b:getCenter(), boxAxes(b)) then return false end
  end
  return true
end

-- settings of a copy, to be redone for every new vehicle Lua (spawn, in-place replacement)
local function setupGhost(veh, id)
  -- collisions disabled: it is a ghost (vehicle Lua function, see lua/vehicle/main.lua:441)
  veh:queueLuaCommand('obj:setGhostEnabled(true)')
  -- gameplay_traffic.activate() without a list (Agent Traffic Start/reset) enrolls ALL cars (traffic.lua:964):
  -- its AI drove the ghost and the host sent it back as traffic (clone of the client). This flag excludes it,
  -- as gameplay/parking.lua:618 does (read by traffic/vehicle.lua:29)
  veh:setDynDataFieldbyName("ignoreTraffic", 0, "true")
  -- traffic: same lightened physics the game AI gives its own (vehicle/ai.lua:5850, enableFastPhysicsforTraffic)
  if type(id) == 'string' then veh:queueLuaCommand('obj:setSelfCollisionMode(2) obj:setAerodynamicsMode(2)') end
  -- driver of the car on the vehicle Lua side: mod/lua/vehicle/extensions/lanmp/remote.lua
  veh:queueLuaCommand('extensions.load("lanmp_remote")')
end

local function applyState(id, model, pos, rot, vel, dir, up, resets, ts, steer)
  -- minimap: received position, even if the car is not displayed (yet) or is pooled
  marks[id] = {pos = pos, dir = dir, t = now()}
  local r = remotes[id]
  local veh = r and r.vid and getObjectByID(r.vid)

  -- player: new config received (applyConfig no longer deletes their car) -> replaced in place below
  local c0 = configs[id]
  local staleCfg = type(id) == 'number' and veh and c0 and c0.model == model and r.cfgVer ~= c0.ver
  if not veh or r.model ~= model or staleCfg then
    -- traffic: wait for its config (plates, parts) so the car is not spawned twice
    if type(id) == 'string' and not (configs[id] and configs[id].model == model) then return end
    -- player: same, but no longer than CONFIG_WAIT (config lost or too big -> default car).
    -- Without waiting, each arrival or car change spawned it twice (default, then theirs
    -- a few ms later), i.e. two game freezes (logs Nov 27 02:05:20, 02:06:38, 02:09:56, 02:10:05)
    if type(id) == 'number' and not (configs[id] and configs[id].model == model) then
      local w = cfgWait[id]
      if not w or w.model ~= model then w = {model = model, since = now()} cfgWait[id] = w end
      -- the old car stays where it is until the replacement (no more delete: see below)
      if now() - w.since < CONFIG_WAIT then return end
    end
    cfgWait[id] = nil
    if r and r.failedAt and r.model == model and now() - r.failedAt < RESPAWN_RETRY then return end
    -- player whose car exists: replaced in place, same object, like BeamMP (MPVehicleGE.lua applyVehEdit:
    -- respawn / spawn.setVehicleObject, never delete) and like the game on car change (core/vehicles.lua
    -- replaceVehicle). Delete + spawn crashed the client's game (C++ crash in delete, Nov 28 22:12:10,
    -- vaz2107_by_nsd -> host's VAZ2109). Traffic keeps delete + spawn (pooled copy, hundreds without trouble).
    local replaceVeh = type(id) == 'number' and veh or nil
    if not replaceVeh then deleteRemote(id) end
    -- like the cloning in core/vehicles.lua:1761-1764: pos = getPosition(), rot = quat(0,0,1,0) * refNodeRotation
    local opt = {pos = pos, rot = quat(0, 0, 1, 0) * rot, autoEnterVehicle = false, canSpawnAnotherVehicleCheck = false}
    -- config and paints received (CONFIG packet), same options as the cloning in core/vehicles.lua:1997-2002
    local c = configs[id]
    if c and c.model == model then
      opt.config = c.config ~= '' and c.config or nil
      opt.paint, opt.paint2, opt.paint3 = c.paints[1], c.paints[2], c.paints[3]
    end
    local name = localModel(model)
    if name ~= model then log('I', logTag, 'SPAWN: model "' .. model .. '" found in your game under the name "' .. name .. '"') end
    if replaceVeh then
      veh = core_vehicles.replaceVehicle(name, opt, replaceVeh)
    else
      veh = core_vehicles.spawnNewVehicle(name, opt)
    end
    if not veh then
      log('E', logTag, 'SPAWN: failed with model "' .. model .. '" of player j' .. id .. ' (do you have that model?)')
      if replaceVeh then deleteRemote(id) end
      remotes[id] = {model = model, failedAt = now(), seenAt = now()}
      return
    end
    -- the vehicle Lua is new (spawn or replacement): onVehicleSpawned redoes this too, in case it comes later
    setupGhost(veh, id)
    remotes[id] = {vid = veh:getId(), model = model, seenAt = now(), solidAfter = now() + SOLID_DELAY, ghostAt = now(), solid = false,
      cfgVer = c and c.model == model and c.ver or nil, resets = resets, spawnedAt = now()}
    log('I', logTag, (replaceVeh and 'SPAWN: car of player j' .. id .. ' replaced in place with "' .. model .. '"'
      or 'SPAWN: car "' .. model .. '" of player j' .. id) .. ' (vid ' .. veh:getId() .. ')'
      .. (remotes[id].cfgVer and ', with its config' or ', default config until theirs arrives'))
    return
  end

  local prevSeen = r.seenAt
  r.kmh, r.seenAt = vel:length() * 3.6, now()
  -- my game is paused (menu, car selection): physics is frozen, the ghost cannot follow.
  -- Repositioning it anyway teleported it every 0.5 s (4 series on the host on Nov 28, 13:20-13:32, all
  -- during its pauses). Nothing until it resumes: the first STATE afterwards repositions it once.
  if not be:getEnabled() then return end -- same test as simTimeAuthority.getPause (ge/simTimeAuthority.lua:38)
  -- a new car on the sender also counts one or two resets (onVehicleSpawned + onVehicleResetted):
  -- the copy we just spawned is already new, no need to repair it (logs Nov 27 02:09:56, 02:09:57)
  if resets ~= r.resets and now() - (r.spawnedAt or 0) < SPAWN_RESET_IGNORE then r.resets = resets end
  -- the game often resets twice for one repair (31 times in the logs of Nov 29 16:03-16:30): the second one made the
  -- copy jump and delayed its collisions again
  if resets ~= r.resets and now() - (r.resetAt or 0) < RESET_GRACE and (veh:getPosition() - pos):length() < SAME_REPAIR_DIST then
    r.resets = resets
  end
  if resets ~= r.resets then
    r.resets = resets
    -- NOT requestReset: it puts the car back at its spawn point (logs Nov 27 01:44:37: "35 m, ghost 4937 km/h"),
    -- then the reset-free repositioning brought it back and the ghost stayed stuck at 0 km/h, repositioned every 1-3 s.
    -- In-place repair like safeTeleport (spawn.lua:674-676): setPosRot = teleport with reset,
    -- a single reset, directly at the wanted place (rotation as is, see 0.21/0.22).
    -- without the packet's velocity: the reset's packet still carries the one from before the repair (the repaired car
    -- is stopped), the ghost left at 65-421 km/h and was repositioned 0.5 s later (logs Nov 28 20:50: 37 of 83 repositionings)
    local gap = (veh:getPosition() - pos):length()
    veh:setPosRot(pos.x, pos.y, pos.z, rot.x, rot.y, rot.z, rot.w)
    veh:resetBrokenFlexMesh()
    -- the reset takes a few frames to apply: getPosition/getVelocity stay wrong for a while.
    -- Waiting a single frame was not enough (logs Nov 27 02:07: each RESET followed by a 5-7 m TELEPORT,
    -- "ghost 352-664 km/h"): no repositioning during RESET_GRACE
    r.tpFrame, r.graceUntil, r.resetAt = frame, now() + RESET_GRACE, now()
    if r.solid then veh:queueLuaCommand('obj:setGhostEnabled(true)') r.ghostAt = now() end
    r.solid, r.solidAfter = false, now() + SOLID_DELAY
    log('I', logTag, string.format('RESET: car of player j%s repaired (no. %s), copy moved %.1f m',
      tostring(id), tostring(resets), gap))
  end

  local isTraffic = type(id) == 'string'
  if isTraffic then
    -- far from me: pooled like vehicleActivePooling.lua:341; on return, the teleport below repositions it
    local me = getPlayerVehicle(0)
    local hide = me ~= nil and (me:getPosition() - pos):length() > (r.hidden and TRAFFIC_SHOW_DIST or TRAFFIC_HIDE_DIST)
    if hide ~= (r.hidden == true) then
      veh:setActive(hide and 0 or 1)
      r.hidden = hide or nil
    end
    if hide then return end
  end

  local lat = oneWay(id)
  -- the ghost aims at the sender's present (remote.lua, lead): pos + network travel; margin for jitter
  local aim = pos + vel * lat
  local off = veh:getPosition() - aim
  local gap = off:length()
  -- the teleport only moves the car at the next physics step: in the same frame getPosition still returns the old
  -- place. After a freeze (car loading), pending packets arrive all at once and each one
  -- re-teleported the ghost (logs Nov 26 23:39:15: 3 TELEPORTs in 7 ms). Only one repositioning per frame.
  -- + duration of my frame: at 2-3 frames/s (logs Nov 27 04:46:13-43, "my frame 400-470 ms") the ghost falls 6-8 m
  -- behind between two frames and each slow frame re-teleported it. 0.5 s cap: after a freeze, reposition anyway.
  if r.tpFrame ~= frame and now() >= (r.graceUntil or 0) and gap > TELEPORT_DIST + vel:length() * (0.2 + math.min(frameDt, 0.5)) then
    -- diagnostics: height (different ground from one PC to the other?) and actual speed of the ghost (stuck?)
    -- + gap in the packets (sender frozen / network) and duration of my frame (me frozen)
    local why = string.format('%.1f m (%.1f m in height), target %d km/h, ghost %d km/h, previous packet %d ms ago, my frame %d ms',
      gap, off.z, kmh(vel:length()), kmh(veh:getVelocity():length()),
      math.floor((r.seenAt - (prevSeen or r.seenAt)) * 1000), math.floor(frameDt * 1000))
    r.tpFrame, r.graceUntil = frame, now() + SOLID_DELAY_TP -- no second teleport before this one is applied
    -- NOT setPosRot: it is the teleport WITH reset (safeTeleport, spawn.lua:674-676, resetVehicle) which
    -- repairs the whole car. Each repositioning wiped the ghost's damage (hotfix Nov 27: "the host's car
    -- repairs itself completely"). Reset-free teleport like dropPlayerAtCameraNoReset (server/commands.lua:132-135):
    -- getPosition() is the position of the reference node (spawn.lua:522), relative rotation = current⁻¹ * wanted.
    -- rot and getRefNodeRotation() come from the same getter: same convention on both sides.
    local p, refId = aim, veh:getRefNodeId()
    local d = quat(veh:getRefNodeRotation()):inversed() * rot
    veh:setClusterPosRelRot(refId, p.x, p.y, p.z, d.x, d.y, d.z, d.w)
    -- without its velocity, the ghost falls behind (MAX_ACCEL) and re-teleports in a loop at high speed.
    -- Scale 0 = velocity replaced, like veCrashTester.lua:41
    veh:applyClusterVelocityScaleAdd(refId, 0, vel.x, vel.y, vel.z)
    log('D', logTag, 'TELEPORT: ghost j' .. id .. ' too far (' .. why .. '), repositioned')
    -- 0.27 diagnostics (remote.lua, TP+n): players only, traffic would fill the log
    if not isTraffic then veh:queueLuaCommand('if lanmp_remote and lanmp_remote.onTeleport then lanmp_remote.onTeleport() end') end
    -- back to ghost for a moment: the car may land inside someone
    if r.solid then veh:queueLuaCommand('obj:setGhostEnabled(true)') r.ghostAt = now() end
    r.solid, r.solidAfter = false, now() + SOLID_DELAY_TP
  end

  local wantSolid = collisions and now() >= r.solidAfter and (not isTraffic or trafficNear(pos, r.solid, playerPositions(false)))
  if wantSolid and not r.solid then wantSolid = clearOfOthers(veh) end
  if wantSolid ~= r.solid then
    veh:queueLuaCommand('obj:setGhostEnabled(' .. tostring(not wantSolid) .. ')')
    r.solid = wantSolid
    if not isTraffic then
      log('I', logTag, 'COLLISION: car of player j' .. id
        .. (wantSolid and string.format(' solid after %.1f s', now() - (r.ghostAt or now())) or ' ghost'))
    end
  end
  -- extension reloaded if the vehicle Lua was reset (Ctrl+R) in the meantime
  veh:queueLuaCommand(string.format('if not lanmp_remote then extensions.load("lanmp_remote") end lanmp_remote.setTarget(%.3f,%.3f,%.3f,%.3f,%.3f,%.3f,%.3f,%.5f,%.5f,%.5f,%.5f,%.5f,%.5f,%.3f,%.3f)',
    ts, pos.x, pos.y, pos.z, vel.x, vel.y, vel.z, dir.x, dir.y, dir.z, up.x, up.y, up.z, steer, lat))
end

local function cleanModel(s)
  return type(s) == 'string' and #s <= 64 and s:match('^[%w_%-]+$') and s or nil
end

-- f: fields of the STATE packet, from index 5 (model); nil if something is wrong
local function decodeState(f)
  local model = cleanModel(f[5])
  local n = {}
  for i = 6, 23 do
    local x = tonumber(f[i])
    if not x or x ~= x or math.abs(x) > 1e6 then return nil end -- missing, NaN or absurd
    n[#n + 1] = x
  end
  if not model then return nil end
  local steer = math.max(-1, math.min(1, tonumber(f[24]) or 0)) -- missing from an older version: wheels straight
  -- car change on the sender: a STATE once left with 120,973 km/h (logs), the ghost was launched with it
  local vel = vec3(n[8], n[9], n[10])
  if vel:length() > MAX_SPEED then vel = vec3(0, 0, 0) end
  return model, vec3(n[1], n[2], n[3]), quat(n[4], n[5], n[6], n[7]), vel,
    vec3(n[11], n[12], n[13]), vec3(n[14], n[15], n[16]), n[17], n[18], steer
end

-- STATE fields (from the model on) of a car, or nil + the reason if its model is rejected
local function vehStateFields(veh, resets)
  local model = cleanModel(veh:getJBeamFilename())
  if not model then return nil, 'model name rejected: "' .. tostring(veh:getJBeamFilename()) .. '"' end
  local p, r, v = veh:getPosition(), quat(veh:getRefNodeRotation()), veh:getVelocity()
  -- same getters as core/quickAccess.lua:2701; the vehicle Lua has the same ones (obj:getDirectionVector...)
  local d, u = veh:getDirectionVector(), veh:getDirectionVectorUp()
  -- steering: the vehicle Lua sends us steering_input when it changes (like career/.../step01enterVehicle.lua:104,163);
  -- the traffic AI fills it too (ai.lua:437 -> input.event). Without it the ghost's front wheels stay straight
  -- and the tires fight the spring in every turn.
  local steer = 0
  if core_vehicleBridge then
    core_vehicleBridge.registerValueChangeNotification(veh, 'steering_input') -- does nothing if already registered
    steer = tonumber(core_vehicleBridge.getCachedVehicleData(veh:getId(), 'steering_input')) or 0
  end
  return string.format('%s|%.3f|%.3f|%.3f|%.5f|%.5f|%.5f|%.5f|%.3f|%.3f|%.3f|%.5f|%.5f|%.5f|%.5f|%.5f|%.5f|%d|%.3f|%.3f',
    model, p.x, p.y, p.z, r.x, r.y, r.z, r.w, v.x, v.y, v.z, d.x, d.y, d.z, u.x, u.y, u.z, resets, now() % 100000, steer)
end

-- my car, or nil + the reason (menu, no car, or I got into a ghost)
local function myStateFields()
  local veh = getPlayerVehicle(0) -- ge/ge_utils.lua:441
  if not veh then return nil, 'no player car' end
  if isRemoteVid(veh:getId()) then return nil, 'you are in the ghost car of another player (Tab to go back)' end
  return vehStateFields(veh, myResets)
end

-- Config and paint ----------------------------------------------------------------
-- one paint = 8 numbers (rgba color + metallic, roughness, clearcoat, clearcoatRoughness),
-- format of createVehiclePaint (ge/ge_utils.lua:949)

local function encodePaint(p)
  local c = p.baseColor
  return string.format('%.4f,%.4f,%.4f,%.4f,%.3f,%.3f,%.3f,%.3f', c[1], c[2], c[3], c[4],
    p.metallic, p.roughness, p.clearcoat, p.clearcoatRoughness)
end


local function decodePaints(s)
  local paints = {}
  for _, ps in ipairs(split(s or '', ';')) do
    local n = {}
    for _, x in ipairs(split(ps, ',')) do n[#n + 1] = tonumber(x) end
    if #n ~= 8 then return nil end
    paints[#paints + 1] = createVehiclePaint({x = n[1], y = n[2], z = n[3], w = n[4]}, {n[5], n[6], n[7], n[8]})
  end
  return #paints == 3 and paints or nil
end

-- "model|paints|config" of my car; the config is veh.partConfig as is
-- (.pc path or custom config), like the cloning in core/vehicles.lua:1999
-- live: live config (player's car); otherwise partConfig as is (traffic, see below)
local function myConfigFields(veh, live)
  local m = veh:getMetallicPaintData() or {} -- core/vehicles.lua:1996; "or {}" like gameplay/traffic.lua:314
  local paints = {
    encodePaint(createVehiclePaint(veh.color, m[1])),
    encodePaint(createVehiclePaint(veh.colorPalette0, m[2])),
    encodePaint(createVehiclePaint(veh.colorPalette1, m[3])),
  }
  -- veh.partConfig = spawn config (often just a .pc path): it does not follow part changes
  -- (Ctrl+W -> partmgmt.mergeConfig). We send the live config, the one the game saves as .pc (partmgmt.lua:648).
  local config = tostring(veh.partConfig or '')
  local vd = extensions.core_vehicle_manager and extensions.core_vehicle_manager.getVehicleData(veh:getId())
  if live and vd and type(vd.config) == 'table' then
    -- shallow copy without additionalVehicleData (local data); same insertion order every time,
    -- so same text as long as the config does not change (otherwise the others would respawn the car every 2 s)
    local c = {}
    for k, v in pairs(vd.config) do
      if k ~= 'additionalVehicleData' and k ~= 'partsTree' then c[k] = v end
    end
    -- partsTree lists all compatible parts of every slot (suitablePartNames): on a modded car this
    -- exceeds MAX_CONFIG_LEN and we fell back to the default .pc. The game saves .pc files the same way (partmgmt.lua:684)
    if vd.config.partsTree then c.parts, c.format = extensions.core_vehicle_partmgmt.partsTreeToPartsMap(vd.config.partsTree), 2 end
    local s = serialize(c)
    if #s <= MAX_CONFIG_LEN then config = s
    elseif not bigWarned[veh:getJBeamFilename()] then -- once per model, otherwise every 2 s
      bigWarned[veh:getJBeamFilename()] = true
      log('W', logTag, 'CONFIG: config of ' .. tostring(veh:getJBeamFilename()) .. ' too big (' .. #s .. ' B), sending the original .pc')
    end
  end
  return cleanModel(veh:getJBeamFilename()) .. '|' .. table.concat(paints, ';') .. '|' .. config
end

-- The game runs a config text starting with "{" as Lua (partmgmt.lua:276 -> deserialize -> loadstring): a text received
-- from the network must be pure data, otherwise any peer could run code here. Accepted: what serialize() writes
-- (strings, numbers, true/false/nil, tables, numeric vec3/quat/QuatF), or a .pc path / config name.
local function safeConfig(s)
  if s == '' then return true end
  if s:sub(1, 1) ~= '{' then return not s:find('[%c{}()%[%]"\'=;]') and not s:find('..', 1, true) end -- gameplay/drag/core.lua:450 runs this form too
  local out, i = {}, 1
  while true do -- every string literal is replaced by 0: only the structure remains
    local q = s:find('"', i, true)
    out[#out + 1] = s:sub(i, (q or #s + 1) - 1)
    if not q then break end
    local j = q + 1
    while s:sub(j, j) ~= '"' do
      if j > #s then return false end
      j = j + (s:sub(j, j) == '\\' and 2 or 1)
    end
    out[#out + 1], i = '0', j + 1
  end
  local rest = table.concat(out)
  if rest:find('[[', 1, true) or rest:find('[=', 1, true) or rest:find('--', 1, true) then return false end -- long string, comment
  for _, fn in ipairs({'vec3', 'quat', 'QuatF'}) do rest = rest:gsub('%f[%w_]' .. fn .. '%([%d%.,eE+-]*%)', '0') end
  for _, word in ipairs({'true', 'false', 'nil'}) do rest = rest:gsub('%f[%w_]' .. word .. '%f[^%w_]', '0') end
  rest = rest:gsub('%f[%w_.]%d*%.?%d+[eE][+-]?%d+', '0')
  -- no letter left = no name, so no call; loadstring only compiles here (a malformed text would crash the game's deserialize)
  return rest:find('^[%d%.,={}%[%]%s-]*$') ~= nil and loadstring('return ' .. s) ~= nil
end

-- CONFIG received: we remember it, and if the displayed car does not have this version it is respawned:
-- the next STATE makes it appear with the right config
local function applyConfig(id, ver, model, paintsStr, config)
  local c = configs[id]
  if c and c.ver == ver then return end
  local paints = decodePaints(paintsStr)
  if not paints or not cleanModel(model) or #config > MAX_CONFIG_LEN then
    log('W', logTag, 'CONFIG: unreadable config from player j' .. id .. ', ignored')
    return
  end
  if not safeConfig(config) then
    log('W', logTag, 'CONFIG: config of player j' .. id .. ' refused (not pure data), default config used')
    config = ''
  end
  configs[id] = {ver = ver, model = model, paints = paints, config = config}
  local r = remotes[id]
  -- traffic recycled by the host: new config on each recycling, and the respawn froze the client 0.3-0.8 s
  -- (then the ghosts teleported in a loop). Same parts = we keep the car.
  -- shortcut: the new paint is not applied, repaint without respawn if the color is a problem
  if type(id) == 'string' and r and r.vid and c and c.model == model and c.config == config then
    r.cfgVer = ver
    log('I', logTag, 'CONFIG: traffic j' .. id .. ' recycled, same parts, car kept')
    return
  end
  log('I', logTag, 'CONFIG: new config of player j' .. id .. ' (' .. model .. ', ' .. (config ~= '' and config:sub(1, 60) or 'default') .. ')')
  -- traffic: deleted, the next TRAFFIC makes it appear again. Player: replaced in place by applyState (BeamMP)
  if type(id) == 'string' and r and r.vid and r.cfgVer ~= ver then deleteRemote(id) end
end

-- one chunk received (CONFIG, TCONFIG, DAMAGE); returns the joined text once all n are there, otherwise nil.
-- A lost chunk comes back 2 s later (sent in a loop), the others stay in memory.
local function addChunk(bufs, key, ver, i, n, part)
  if not (ver and i and n) or n < 1 or i < 1 or i > n or n * CONFIG_CHUNK > MAX_CONFIG_LEN + CONFIG_CHUNK then return end
  local b = bufs[key]
  if not b or b.ver ~= ver or b.n ~= n then
    b = {ver = ver, n = n, parts = {}, got = 0}
    bufs[key] = b
  end
  if not b.parts[i] then b.parts[i], b.got = part, b.got + 1 end
  if b.got < n then return end
  bufs[key] = nil
  return table.concat(b.parts)
end

local function addConfigChunk(key, ver, i, n, part)
  if configs[key] and configs[key].ver == ver then return end -- already applied
  local s = addChunk(chunkBufs, key, ver, i, n, part)
  local model, paints, config = (s or ''):match('^([^|]*)|([^|]*)|(.*)$')
  if model then applyConfig(key, ver, model, paints, config) end
end

local function currentMap()
  return getCurrentLevelIdentifier() or 'menu' -- nil when off-map, see common/utils.lua:1104
end

-- the nickname travels in the packets and is shown by the game UI: separators and markup are removed, size limited
local function cleanName(name)
  name = tostring(name or ''):gsub('[|:;%c<>&%[%]{}]', ''):sub(1, 20)
  return name ~= '' and name or 'Player'
end

-- received text, shown by the game UI
local function cleanMap(m)
  return (tostring(m or ''):gsub('[^%w_%-%. ]', ''):sub(1, 64))
end

send = function(peer, msgType, ...)
  sendSeq = sendSeq + 1
  udp:sendto(table.concat({PROTO, sendSeq, msgType, ...}, '|'), peer.ip, peer.port)
end

-- sends "model|paints|config" in chunks of CONFIG_CHUNK bytes: msgType|id|ver|i|n|chunk
local function sendConfig(msgType, id, ver, fields)
  local n = math.ceil(#fields / CONFIG_CHUNK)
  for i = 1, n do
    local part = fields:sub((i - 1) * CONFIG_CHUNK + 1, i * CONFIG_CHUNK)
    for _, p in pairs(peers) do send(p, msgType, id, ver, i, n, part) end
  end
end

-- Damage -----------------------------------------------------------------------
-- Each PC only computed its own crashes: the copy of my car on the other PC did not have my dents (hotfix Nov 27).
-- My car: lanmp_damage (vehicle Lua) reads its damage, we send it like the config. On the other PCs the
-- ghost takes it as is, overriding the dents it got by itself: the owner is authoritative.

local function sendDamage()
  if myDmg.sig and udp and myId then sendConfig('DAMAGE', myId, myDmg.ver, myDmg.sig) end
end

-- called back by lanmp_damage (queueGameEngineLua) when the damage of my car changes
local function damageReport(vid, blob)
  local veh = getPlayerVehicle(0)
  if not (veh and veh:getId() == vid) or type(blob) ~= 'string' or blob == myDmg.sig then return end
  local _, def, broken = blob:match('^(%d+)|([^|]*)|([^|]*)$')
  if not def then return end
  -- version taken from the clock, like the config: stays unique after a Ctrl+L
  myDmg.sig, myDmg.ver = blob, math.floor(now() * 1000) % 1000000000
  log('D', logTag, string.format('DAMAGE: my car, %d deformed beams and %d broken, sent to the others (%d B)',
    nItems(def), nItems(broken), #blob))
  sendDamage()
end

-- joined DAMAGE of a player: we pass it to their ghost (remote.lua, applyDamage)
local function applyDamage(id, ver, blob)
  local _, def, broken = blob:match('^(%d+)|([%d:.,]*)|([%d,]*)$')
  if not def then return end -- malformed: nothing goes to the vehicle Lua
  local r = remotes[id]
  local veh = r and r.vid and getObjectByID(r.vid)
  if not veh then return end -- not spawned yet: the next send (2 s) will catch up
  veh:queueLuaCommand(string.format('if lanmp_remote then lanmp_remote.applyDamage(%q) end', blob))
  if r.dmgVer ~= ver then
    r.dmgVer = ver
    -- "received": the ghost may still ignore it (different beam count), it then says so itself (ghostLog)
    log('D', logTag, string.format('DAMAGE: damage of player j%d received (%d deformed beams, %d broken)',
      id, nItems(def), nItems(broken)))
  end
end

-- message from a ghost (remote.lua, vehicle Lua of this PC): we add which player it is the copy of
local function ghostLog(vid, level, msg)
  local who
  for id, r in pairs(remotes) do if r.vid == vid then who = id end end
  if not who or type(msg) ~= 'string' then return end
  level = ({D = 'D', I = 'I', W = 'W', E = 'E'})[level] or 'I'
  log(level, logTag, 'GHOST: ghost j' .. tostring(who) .. ', ' .. msg:sub(1, 400))
end

local function parsePort(port)
  -- history: mp_host("192.168.1.57") in the console silently used the default port
  if port ~= nil and not tonumber(port) then
    log('W', logTag, 'Port "' .. tostring(port) .. '" ignored (mp_host([port]) does not take an IP), using port ' .. DEFAULT_PORT)
  end
  port = tonumber(port) or DEFAULT_PORT
  if port < 1 or port > 65535 or port % 1 ~= 0 then
    log('E', logTag, 'Invalid port: ' .. tostring(port))
    return nil
  end
  return port
end

-- Player list ----------------------------------------------------------

local function notify(key, en, ...)
  log('I', logTag, 'SESSION: ' .. EN(key, en, ...)) -- shows up in the console (~) and beamng.log
  ui_message('LAN MP: ' .. T(key, en, ...), 5, 'lanmp_event')
end

-- replaces the list and announces who joins / leaves (except oneself)
local function setRoster(newRoster)
  if next(roster) == nil then
    local names = {}
    for id, r in pairs(newRoster) do
      if id ~= myId then names[#names + 1] = r.name .. ' (j' .. id .. ')' end
    end
    if #names > 0 then notify('session.already', 'already in the session: %s', table.concat(names, ', ')) end
  else
    for id, r in pairs(newRoster) do
      if id ~= myId and not roster[id] then notify('session.joined', '%s (j%s) joined the session', r.name, id) end
    end
    for id, r in pairs(roster) do
      if id ~= myId and not newRoster[id] then
        notify('session.left', '%s (j%s) left the session', r.name, id)
        deleteRemote(id)
      end
    end
  end
  roster = newRoster
end

local function hostRoster()
  local r = {[1] = {name = myName, ms = 0, map = cleanMap(currentMap())}}
  for _, p in pairs(peers) do
    r[p.id] = {name = p.name, ms = p.rttMin and math.floor(p.rttMin * 1000) or -1, map = p.map}
  end
  return r
end

local function encodeRoster(r)
  local parts = {}
  for id, e in pairs(r) do parts[#parts + 1] = id .. ':' .. e.ms .. ':' .. e.name end
  return table.concat(parts, ';')
end

local function encodeMaps(r)
  local parts = {}
  for id, e in pairs(r) do if e.map then parts[#parts + 1] = id .. '=' .. e.map end end
  return table.concat(parts, ';')
end

local function decodeRoster(s, maps)
  local r = {}
  for _, entry in ipairs(split(s or '', ';')) do
    local id, ms, name = entry:match('^(%d+):(%-?%d+):(.*)$')
    id = tonumber(id)
    if id and id >= 1 and id <= MAX_PLAYERS then r[id] = {name = cleanName(name), ms = tonumber(ms)} end
  end
  for _, entry in ipairs(split(maps or '', ';')) do -- missing with a host older than 1.0.4
    local id, map = entry:match('^(%d+)=(.*)$')
    id = tonumber(id)
    if id and r[id] then r[id].map = cleanMap(map) end
  end
  return r
end

-- Connection ------------------------------------------------------------------

local function closeSocket()
  if udp then udp:close() end
  deleteAllRemotes()
  for vid in pairs(hostGhost) do -- the host's traffic stays in its game: give it its collisions back
    local v = getObjectByID(vid)
    if v then v:queueLuaCommand('obj:setGhostEnabled(false)') end
  end
  hostGhost = {}
  stats, lastSendInfo = {sent = 0, recv = {}, rejected = 0}, nil
  configs, trafficCfg, chunkBufs, cfgWait, dmgBufs, marks = {}, {}, {}, {}, {}, {}
  closeSessionLog()
  udp, mode, myId, localPort = nil, nil, nil, nil
  peers, roster = {}, {}
  connectDeadline, reconnecting = nil, false
end

-- same sequence as core/remoteController.lua: udp(), setsockname, settimeout(0)
local function openSocket(bindPort)
  closeSocket()
  udp = socket.udp()
  local ok, err = udp:setsockname('*', bindPort)
  if not ok then
    log('E', logTag, 'Could not open UDP port ' .. bindPort .. ': ' .. tostring(err))
    udp:close()
    udp = nil
    return false
  end
  udp:settimeout(0)
  local _, p = udp:getsockname()
  localPort = tonumber(p)
  sendSeq = 0
  nextPingAt = now()
  return true
end

-- client: the host no longer answers or was reloaded -> redo the handshake without closing everything
local function startReconnect(p, key, en, ...)
  if connectDeadline then return end
  log('W', logTag, 'RECONNECT: ' .. EN(key, en, ...) .. ', retrying for ' .. RECONNECT_TIMEOUT .. ' s')
  ui_message('LAN MP: ' .. T('reconnect', '%s, reconnecting...', T(key, en, ...)), 5, 'lanmp_event', 'warning')
  local t = now()
  myId, p.lastSeq, p.lastSeen = nil, nil, t
  connectDeadline, nextHelloAt, reconnecting = t + RECONNECT_TIMEOUT, t, true
end

-- name: player nickname, nil = the host
local function checkMap(otherMap, name)
  if otherMap ~= currentMap() then
    otherMap = cleanMap(otherMap)
    local en = 'Different map: %s is on "%s", you are on "%s"'
    log('W', logTag, 'MAP: ' .. EN('map.diff', en, name or 'the host', tostring(otherMap), currentMap()))
    ui_message('LAN MP: ' .. T('map.diff', en, name or T('map.host', 'the host'), tostring(otherMap), currentMap()),
      8, 'lanmp_warn', 'warning')
  end
end

local function freeId()
  local used = {}
  for _, p in pairs(peers) do used[p.id] = true end
  for id = 2, MAX_PLAYERS do
    if not used[id] then return id end
  end
end

local function dropPeer(key, rkey, ren, ...)
  local reason = EN(rkey, ren, ...)
  local p = peers[key]
  if not p then return end
  peers[key] = nil
  -- their config and damage leave with them: on their return the host respawned their car with the old
  -- config, then a second time when the new one arrived (logs Nov 27 04:44:18: vid 28843 then 29666, two freezes)
  configs[p.id], cfgWait[p.id], chunkBufs[p.id], dmgBufs[p.id] = nil, nil, nil, nil
  log('I', logTag, 'DISCONNECT: ' .. tostring(p.name) .. ' (j' .. tostring(p.id) .. ', ' .. key .. ') ' .. reason)
  if mode == 'client' then -- the client has only one peer: the host
    local en = 'connection to the host ended (%s)'
    log('I', logTag, 'SESSION: ' .. EN('session.ended', en, reason))
    ui_message('LAN MP: ' .. T('session.ended', en, T(rkey, ren, ...)), 5, 'lanmp_event')
    closeSocket()
  else
    setRoster(hostRoster())
  end
end

-- Receiving ------------------------------------------------------------------

local function handlePacket(data, ip, port)
  local f = split(data, '|')
  local seq, msgType = tonumber(f[2]), f[3]
  if f[1] ~= PROTO or not seq or not msgType then return end -- not ours / malformed

  local key = ip .. ':' .. port
  local p = peers[key]
  local t = now()

  if mode == 'host' then
    if msgType == 'HELLO' then
      if not p then
        local id = freeId()
        if not id then
          udp:sendto(table.concat({PROTO, 0, 'FULL'}, '|'), ip, port)
          log('W', logTag, 'FULL: rejected ' .. key .. ' (maximum ' .. MAX_PLAYERS .. ' players)')
          return
        end
        p = {ip = ip, port = port, id = id, name = cleanName(f[5])}
        peers[key] = p
        log('I', logTag, 'CONNECT: ' .. p.name .. ' (j' .. id .. ') from ' .. key .. ', map "' .. tostring(f[4]):gsub('%c', ' '):sub(1, 64) .. '"')
        checkMap(f[4], p.name)
        setRoster(hostRoster())
      elseif cleanName(f[5]) ~= p.name then -- HELLO from a client already there: new nickname (Shift+L window)
        log('I', logTag, 'NAME: j' .. p.id .. ' ' .. p.name .. ' is now called ' .. cleanName(f[5]))
        p.name = cleanName(f[5])
        setRoster(hostRoster())
      end
      p.map = cleanMap(f[4])
      p.lastSeq, p.lastSeen = seq, t -- HELLO resets the sequence
      send(p, 'WELCOME', p.id, currentMap()) -- also sent again if the previous WELCOME got lost
      send(p, 'PLAYERS', encodeRoster(roster), encodeMaps(roster)) -- the list right away, without waiting for the next second
      return
    end
    if not p then
      -- client that thinks we are connected (we were reloaded): ask it to redo the handshake
      if msgType ~= 'BYE' then udp:sendto(table.concat({PROTO, 0, 'RESYNC'}, '|'), ip, port) end
      return
    end

  else -- client: we only listen to the target host
    if not p then return end
    if msgType == 'WELCOME' then
      p.lastSeq, p.lastSeen = seq, t
      if not myId then
        myId = tonumber(f[4])
        connectDeadline, reconnecting = nil, false
        if not sessionLog then openSessionLog() end -- kept during a reconnection
        log('I', logTag, 'WELCOME: connected to ' .. key .. ' as ' .. myName .. ' (j' .. tostring(myId) .. ')')
        ui_message('LAN MP: ' .. T('connected', 'connected (j%s)', tostring(myId)), 5, 'lanmp_event')
        checkMap(f[5])
      end
      return
    elseif msgType == 'RESYNC' then
      startReconnect(p, 'reconnect.resync', 'the host no longer knew you (timeout or reload)')
      return
    elseif msgType == 'FULL' then
      log('E', logTag, 'FULL: game full, connection rejected by ' .. key)
      ui_message('LAN MP: ' .. T('full', 'game full'), 5, 'lanmp_event', 'error')
      closeSocket()
      return
    end
    if not myId then return end -- nothing else before the WELCOME
  end

  if p.lastSeq and seq <= p.lastSeq then return end -- late or duplicate
  p.lastSeq, p.lastSeen = seq, t

  if msgType == 'PING' then
    send(p, 'PONG', f[4] or '')
    if f[5] then p.map = cleanMap(f[5]) end -- follows map changes; missing before 1.0.4
  elseif msgType == 'PONG' then
    local sent = tonumber(f[4])
    if sent then
      p.rtt = t - sent
      p.rttMax = math.max(p.rttMax or 0, p.rtt)
      p.rtts = p.rtts or {}
      table.insert(p.rtts, 1, p.rtt)
      p.rtts[RTT_SAMPLES + 1] = nil
      p.rttMin = math.min(unpack(p.rtts))
    end
  elseif msgType == 'STATE' then
    local model, pos, rot, vel, dir, up, resets, ts, steer = decodeState(f)
    if not model then
      stats.rejected = stats.rejected + 1
      if stats.rejected == 1 then
        -- 24 fields but rejected: a NaN or huge value (exploding car, logs Nov 28 21:13:40), not a version issue
        log('W', logTag, 'STATE: packet rejected from ' .. key .. (#f >= 24 and ' (invalid value: NaN or huge)'
          or ' (' .. #f .. ' fields, 24 expected; different mod versions?)'))
      end
      return
    end
    local fromId = mode == 'host' and p.id or tonumber(f[4]) or 0
    if not stats.recv[fromId] then
      stats.recv[fromId] = 0
      log('I', logTag, 'STATE: first packet received from j' .. fromId .. ' (model "' .. model .. '")')
    end
    stats.recv[fromId] = stats.recv[fromId] + 1
    if mode == 'host' then
      applyState(p.id, model, pos, rot, vel, dir, up, resets, ts, steer)
      -- relay to the other clients, with the id enforced by the host
      local fields = table.concat(f, '|', 5)
      for k, other in pairs(peers) do
        if k ~= key then send(other, 'STATE', p.id, fields) end
      end
    else
      local id = tonumber(f[4])
      if id and id ~= myId and id >= 1 and id <= MAX_PLAYERS then applyState(id, model, pos, rot, vel, dir, up, resets, ts, steer) end
    end
  elseif msgType == 'CONFIG' then
    -- CONFIG|id|ver|i|n|chunk (the chunk can contain '|', we join the end back)
    local ver, i, n, part = tonumber(f[5]), tonumber(f[6]), tonumber(f[7]), table.concat(f, '|', 8)
    if mode == 'host' then
      addConfigChunk(p.id, ver, i, n, part)
      local fields = table.concat(f, '|', 5)
      for k, other in pairs(peers) do
        if k ~= key then send(other, 'CONFIG', p.id, fields) end
      end
    else
      local id = tonumber(f[4])
      if id and id ~= myId and id >= 1 and id <= MAX_PLAYERS then addConfigChunk(id, ver, i, n, part) end
    end
  elseif msgType == 'DAMAGE' then
    -- DAMAGE|id|ver|i|n|chunk, relayed by the host like CONFIG
    local ver, i, n, part = tonumber(f[5]), tonumber(f[6]), tonumber(f[7]), table.concat(f, '|', 8)
    local id = mode == 'host' and p.id or tonumber(f[4])
    if mode == 'host' then
      local fields = table.concat(f, '|', 5)
      for k, other in pairs(peers) do
        if k ~= key then send(other, 'DAMAGE', p.id, fields) end
      end
    end
    if id and id ~= myId and id >= 1 and id <= MAX_PLAYERS then
      local s = addChunk(dmgBufs, id, ver, i, n, part)
      if s then applyDamage(id, ver, s) end
    end
  elseif msgType == 'TRAFFIC' and mode == 'client' then
    -- host traffic: key "t<vid>" in remotes/configs, so as not to clash with player ids 1..4
    local vid = tonumber(f[4])
    local model, pos, rot, vel, dir, up, _, ts, steer = decodeState(f)
    if vid and model then applyState('t' .. vid, model, pos, rot, vel, dir, up, 0, ts, steer) end
  elseif msgType == 'TCONFIG' and mode == 'client' then
    local vid = tonumber(f[4])
    if vid then addConfigChunk('t' .. vid, tonumber(f[5]), tonumber(f[6]), tonumber(f[7]), table.concat(f, '|', 8)) end
  elseif msgType == 'PLAYERS' and mode == 'client' then
    setRoster(decodeRoster(f[4], f[5]))
  elseif msgType == 'LOG' and mode == 'host' then
    -- LOG|who|level|message (the message can contain '|')
    writeSession(cleanName(f[4]), tostring(f[5]):sub(1, 1), (table.concat(f, '|', 6):gsub('%c', ' ')))
  elseif msgType == 'SLOG' and mode == 'client' then
    writeLine((table.concat(f, '|', 4):gsub('%c', ' '))) -- line already timestamped by the host
  elseif msgType == 'BYE' then
    dropPeer(key, 'drop.bye', 'left the game')
  end
end

-- Console commands ----------------------------------------------------------

local function setCollisions(on)
  collisions = on ~= false
  log('I', logTag, 'COLLISION: ' .. (collisions and 'enabled' or 'disabled (ghosts)') .. ' for the others\' cars')
end

local function setName(name)
  if cleanName(name) == myName then return end
  myName = cleanName(name)
  log('I', logTag, 'NAME: nickname = ' .. myName)
  -- connected: the host takes the new nickname from a HELLO (it only renames it) and puts it in PLAYERS
  if mode == 'client' and myId then
    for _, p in pairs(peers) do send(p, 'HELLO', currentMap(), myName) end
  end
end

local function host(port)
  port = parsePort(port)
  if not port or not openSocket(port) then return end
  mode, myId = 'host', 1
  roster = hostRoster()
  openSessionLog()
  log('I', logTag, 'HOST: ' .. myName .. ' listening on UDP *:' .. port .. ', map "' .. currentMap() .. '"')
  ui_message('LAN MP: ' .. T('hosting', 'hosting on port %s', port), 5, 'lanmp_event')
end

-- bindPort: only after Ctrl+L, to keep the same local port (the host then recognizes us)
local function join(ip, port, bindPort)
  if type(ip) ~= 'string' or not ip:match('^%d+%.%d+%.%d+%.%d+$') then
    log('E', logTag, 'Invalid IP: ' .. tostring(ip) .. ' (expected, with quotes: mp_join("25.x.x.x"))')
    return
  end
  port = parsePort(port)
  if not port then return end
  if not (bindPort and openSocket(bindPort)) and not openSocket(0) then return end -- 0: port chosen by the OS
  mode, hostIp, hostPort = 'client', ip, port
  peers[ip .. ':' .. port] = {ip = ip, port = port, id = 1, lastSeen = now()}
  connectDeadline, nextHelloAt = now() + CONNECT_TIMEOUT, now()
  log('I', logTag, 'JOIN: ' .. myName .. ' is connecting to ' .. ip .. ':' .. port .. '...')
  ui_message('LAN MP: ' .. T('connectingTo', 'connecting to %s...', ip), 5, 'lanmp_event')
end

local function stop()
  if not mode then
    log('I', logTag, 'STOP: nothing to stop')
    return
  end
  for _, p in pairs(peers) do send(p, 'BYE') end
  log('I', logTag, 'STOP: ' .. mode .. ' stopped, BYE sent')
  closeSocket()
end

-- tr: T for the screen, EN for the log (mp_status)
local function rosterLine(id, tr)
  local r = roster[id]
  local info = id == 1 and tr('roster.host', 'host') or (r.ms >= 0 and r.ms .. ' ms' or '? ms')
  -- speed: mine live, the others' from their last STATE
  local me, rem = id == myId and getPlayerVehicle(0), remotes[id]
  local speed = me and me:getVelocity():length() * 3.6 or rem and rem.kmh
  if speed then info = info .. string.format('  %d km/h', math.floor(speed + 0.5)) end
  -- default nickname (travels in English; "Jugador" = saved by or received from lanmp <= 1.0): shown in each player's language
  local name = (r.name == 'Player' or r.name == 'Jugador') and tr('roster.defaultName', 'Player') or r.name
  return 'j' .. id .. '  ' .. name .. '  ' .. info .. (id == myId and '  ' .. tr('roster.you', '(you)') or '')
end

local function rosterLines(tr)
  local lines = {}
  for id = 1, MAX_PLAYERS do
    if roster[id] then lines[#lines + 1] = rosterLine(id, tr) end
  end
  return lines
end

local function status()
  local txt = not mode and 'disconnected'
    or (mode == 'client' and not myId) and (reconnecting and 'reconnecting...' or 'connecting...')
    or table.concat(rosterLines(EN), ' | ')
  log('I', logTag, 'STATUS: ' .. txt)
  local recv = {}
  for id, n in pairs(stats.recv) do recv[#recv + 1] = 'j' .. id .. '=' .. n end
  log('I', logTag, 'STATUS: positions sent ' .. stats.sent .. ', received ' .. (#recv > 0 and table.concat(recv, ' ') or 'none')
    .. ', rejected ' .. stats.rejected .. ' | ' .. tostring(lastSendInfo))
  local me = getPlayerVehicle(0)
  for id, r in pairs(remotes) do
    local veh = r.vid and getObjectByID(r.vid)
    local where = veh and veh:getPosition()
    log('I', logTag, string.format('STATUS: ghost j%s "%s" vid %s : %s', id, tostring(r.model), tostring(r.vid),
      not veh and 'NOT FOUND in the scene'
      or string.format('at (%.0f, %.0f, %.0f), %.0f m from you', where.x, where.y, where.z, me and (where - me:getPosition()):length() or -1)))
  end
  if next(remotes) == nil then log('I', logTag, 'STATUS: no ghost created') end
  return txt
end

-- Display ------------------------------------------------------------------

local winPos, pivot = im.ImVec2(0, 0), im.ImVec2(0.5, 1) -- anchored by the middle of the bottom edge
local winFlags = im.WindowFlags_AlwaysAutoResize + im.WindowFlags_NoResize + im.WindowFlags_NoMove
  + im.WindowFlags_NoCollapse + im.WindowFlags_NoDocking + im.WindowFlags_NoTitleBar
  + im.WindowFlags_NoInputs + im.WindowFlags_NoFocusOnAppearing

-- fixed window centered at the bottom, modeled on core/metrics.lua
local function drawHud()
  local vp = im.GetMainViewport()
  winPos.x = vp.Pos.x + vp.Size.x * 0.5
  winPos.y = vp.Pos.y + vp.Size.y - 8
  im.SetNextWindowPos(winPos, im.Cond_Always, pivot)
  im.SetNextWindowBgAlpha(0.6)
  if im.Begin('##lanmpPlayers', nil, winFlags) then
    if mode == 'client' and not myId then
      im.TextUnformatted('LAN MP: ' .. (reconnecting and T('reconnecting', 'reconnecting...') or T('connecting', 'connecting...')))
    else
      for _, line in ipairs(rosterLines(T)) do im.TextUnformatted(line) end
    end
  end
  im.End()
end

-- Connection window (Shift+L, input_actions_lanmp.json): nickname, IP, Host / Connect / Disconnect,
-- modeled on the Agent Traffic window. Nickname and IP are kept between games in the user folder.
local ffi = require('ffi')
local SETTINGS_FILE = 'settings/lanmp.json'
local NAME_LEN, IP_LEN = 21, 16 -- cleanName keeps 20 characters; "255.255.255.255" + \0
local connectUi = {}

local function loadSettings()
  local s = jsonReadFile(SETTINGS_FILE) or {}
  if type(s.name) == 'string' then myName = cleanName(s.name) end
  connectUi.ip = im.ArrayChar(IP_LEN, type(s.ip) == 'string' and s.ip:sub(1, IP_LEN - 1) or '')
end

local function saveSettings()
  jsonWriteFile(SETTINGS_FILE, {name = myName, ip = ffi.string(connectUi.ip)}, true)
end

local function toggleConnectUi()
  if not connectUi.show then connectUi.show = im.BoolPtr(false) end
  connectUi.show[0] = not connectUi.show[0]
  if connectUi.show[0] then connectUi.name = im.ArrayChar(NAME_LEN, myName) end -- current nickname (mp_name included)
end

-- Teleport to a player ------------------------------------------------------

-- distance to player id, or nil + the reason why I cannot be teleported to them (text key, English text)
local function teleportTarget(id)
  local r, m, me = roster[id], marks[id], getPlayerVehicle(0)
  if not r or not me then return nil, 'tp.noCar', 'no car' end
  if isRemoteVid(me:getId()) then return nil, 'tp.ghost', 'you are in another player\'s car' end
  -- without this, we would go to coordinates of another map. Map unknown (lanmp < 1.0.4): no teleport either
  if not r.map or r.map ~= cleanMap(currentMap()) then return nil, 'tp.map', 'other map' end
  if not m or now() - m.t > PLAYER_TP_FRESH then return nil, 'tp.noCar', 'no car' end
  return (me:getPosition() - m.pos):length()
end

local nextTpAt = 0
local function teleportTo(id)
  id = tonumber(id)
  if not udp or not id or id == myId or now() < nextTpAt then return false end
  local dist, key, en = teleportTarget(id)
  if not dist then
    log('W', logTag, 'PLAYERTP: j' .. id .. ' refused: ' .. EN(key, en))
    return false
  end
  nextTpAt = now() + PLAYER_TP_COOLDOWN
  local m, veh = marks[id], getPlayerVehicle(0)
  -- behind the car along its own direction (slopes); flat if it stands on its nose
  local dir = vec3(m.dir.x, m.dir.y, math.abs(m.dir.z) < 0.5 and m.dir.z or 0)
  dir = dir:length() > 0.1 and dir:normalized() or vec3(0, 1, 0)
  -- game function (ge/spawn.lua): looks for a free place on the ground, visible from the other car (not behind a wall).
  -- removeTraffic = false: the host's traffic stays where it is, we land next to it.
  -- resetVehicle = false: no repair, so the damage stays and no reset is sent to the others
  spawn.safeTeleport(veh, m.pos - dir * PLAYER_TP_BEHIND, quatFromDir(dir), nil, m.pos + vec3(0, 0, 1), false, nil, false)
  log('I', logTag, string.format('PLAYERTP: teleported to j%d, %.0f m away', id, dist))
  return true
end

-- player list of the connection window, one Teleport button per other player
local function drawPlayers()
  im.Separator()
  im.TextUnformatted(T('tp.players', 'Players'))
  if not im.BeginTable('##lanmpPlayerTable', 2) then return end
  for id = 1, MAX_PLAYERS do
    if roster[id] then
      im.TableNextColumn()
      im.TextUnformatted(rosterLine(id, T))
      im.TableNextColumn()
      if id ~= myId then
        local dist, key, en = teleportTarget(id)
        im.BeginDisabled(dist == nil)
        if im.Button(T('tp.button', 'Teleport') .. '###lanmpTp' .. id) then teleportTo(id) end
        im.EndDisabled()
        im.SameLine()
        im.TextUnformatted(dist and string.format('%d m', math.floor(dist + 0.5)) or T(key, en))
      end
    end
  end
  im.EndTable()
end

local function drawConnectUi()
  if not (connectUi.show and connectUi.show[0]) then return end
  if im.Begin(T('ui.title', 'LAN MP: connection') .. '###lanmpConnect', connectUi.show, im.WindowFlags_AlwaysAutoResize) then
    im.TextUnformatted(T('ui.name', 'Nickname'))
    im.PushItemWidth(220)
    im.InputText('##lanmpName', connectUi.name, NAME_LEN)
    -- applied when leaving the field: a single HELLO and one log line, not one per letter
    if im.IsItemDeactivatedAfterEdit() then
      setName(ffi.string(connectUi.name))
      saveSettings()
    end
    im.TextUnformatted(T('ui.ip', 'Host IP'))
    im.InputText('##lanmpIp', connectUi.ip, IP_LEN, im.InputTextFlags_CharsDecimal)
    im.PopItemWidth()
    local ip = ffi.string(connectUi.ip)
    local ipOk = ip:match('^%d+%.%d+%.%d+%.%d+$') ~= nil

    im.BeginDisabled(mode ~= nil)
    if im.Button(T('ui.host', 'Host') .. '###lanmpHost') then host() end
    im.SameLine()
    im.BeginDisabled(not ipOk)
    if im.Button(T('ui.join', 'Connect') .. '###lanmpJoin') then
      saveSettings()
      join(ip)
    end
    im.EndDisabled()
    im.EndDisabled()
    im.SameLine()
    im.BeginDisabled(mode == nil)
    if im.Button(T('ui.stop', 'Disconnect') .. '###lanmpStop') then stop() end
    im.EndDisabled()

    local state = not mode and T('ui.offline', 'disconnected')
      or mode == 'host' and T('hosting', 'hosting on port %s', localPort)
      or not myId and (reconnecting and T('reconnecting', 'reconnecting...') or T('connectingTo', 'connecting to %s...', hostIp))
      or T('ui.connectedTo', 'connected to %s', hostIp)
    im.TextUnformatted(state)
    if ip ~= '' and not ipOk and not mode then im.TextUnformatted(T('ui.badIp', 'Invalid IP (e.g. 25.1.2.3)')) end
    if myId and next(roster) then drawPlayers() end
  end
  im.End()
end

-- Minimap -----------------------------------------------------------------
-- Drawn on top of the game minimap, hook "onDrawOnMinimap" (ui/apps/minimap/minimap.lua:366), with its tools
-- (vehicles.lua:52 for the arrow, utils.lua drawEdgePointer for the edge, like route.lua:drawRoutePointer).
-- Both PCs draw the same cars from the same data: on the host its traffic cars, on the
-- client the received TRAFFIC positions, including pooled copies (beyond TRAFFIC_HIDE_DIST).
local MARK_TTL = TRAFFIC_TIMEOUT -- s without a new position -> mark removed
local GREEN = color(40, 220, 60, 255)  -- players
local WHITE = color(255, 255, 255, 255) -- traffic (hotfix Nov 28 19:50)
local EDGE_INSET = 0.08 -- fraction of the minimap size: edge arrow inset by that much (all resolutions)

-- The minimap gives its size to its utils (setMinimapState, minimap.lua:298), which do not expose it: we record it
-- on the way to draw the edge arrow in a smaller frame. Without a reading (1st frame), arrow at the game's edge.
local box = {}
local function minimapStateSpy(...)
  local w, h, _, _, _, _, _, _, _, _, ox, oy, mmMode = ...
  box.w, box.h, box.ox, box.oy, box.circle = w, h, ox or 0, oy or 0, (mmMode or 'circle') == 'circle'
  return box.orig(...)
end
local function watchMinimapSize(u)
  if u.setMinimapState ~= minimapStateSpy then -- 1st time, or utils reloaded by the game
    box.orig, box.w = u.setMinimapState, nil
    u.setMinimapState = minimapStateSpy
  end
end
local function unwatchMinimapSize()
  local u = rawget(_G, 'ui_apps_minimap_utils')
  if u and u.setMinimapState == minimapStateSpy then u.setMinimapState = box.orig end
end

-- arrow at the edge, toward a player off the map; false if they are inside (nothing drawn), like drawEdgePointer
local function edgePointer(td, u, pos, bg, dpi, xx, xy, yx, yy, xo, yo, layer)
  if not box.w then return u.drawEdgePointer(pos, GREEN, nil, 7) end
  local i = EDGE_INSET * math.min(box.w, box.h)
  return td:edgePointer(pos.x, pos.y, box.w - 2 * i, box.h - 2 * i, box.ox + i, box.oy + i, box.circle, 7, math.huge, dpi,
    GREEN, bg, WHITE, xx, xy, yx, yy, xo, yo, layer)
end

local function onDrawOnMinimap(td)
  local u, mm = ui_apps_minimap_utils, ui_apps_minimap_minimap
  if not (udp and u and mm) then return end
  watchMinimapSize(u)
  if not next(marks) then return end
  local layers = require("ui/apps/minimap/layers")
  local xx, xy, yx, yy, xo, yo = u.getWorldToMapTransform()
  local bg = (u.getCurrentStyleColors() or u.colors).navBg
  local scale, dpi, t = mm.getScale(), u.dpi or 1, now()
  for key, m in pairs(marks) do
    if t - m.t > MARK_TTL then
      marks[key] = nil -- car gone (despawn, player left): no more arrow
    else
      local isPlayer = type(key) == 'number'
      -- car present on my side: its true place (right on the game's arrow); otherwise the last received position
      local vid = m.vid or (remotes[key] and remotes[key].vid)
      local veh = vid and be:getObjectActive(vid) and getObjectByID(vid)
      local pos, dir = m.pos, m.dir
      if veh then pos, dir = veh:getPosition(), veh:getDirectionVector() end
      -- player off the map: arrow at the edge, toward them
      if not (isPlayer and edgePointer(td, u, pos, bg, dpi, xx, xy, yx, yy, xo, yo, layers.ROUTE_POINTER)) then
        local fwd = vec3(dir.x, dir.y, 0):normalized()
        -- above the game's arrows (VEHICLES_*), below the round/square mask and my own arrow
        td:vehicleMarker(pos.x, pos.y, fwd.x, fwd.y, isPlayer and GREEN or WHITE, bg, isPlayer and 1 or 0.8, false, scale, dpi,
          xx, xy, yx, yy, xo, yo, layers.VEHICLES_USABLE + (isPlayer and 5 or 2))
      end
    end
  end
end

-- Loop ---------------------------------------------------------------------

-- out of onUpdate, which is at the limit of 60 upvalues of LuaJIT
local function sendPings(t)
  nextPingAt = t + PING_INTERVAL
  if mode == 'host' then
    roster = hostRoster() -- updates the pings, the player list does not change here
    local enc, maps = encodeRoster(roster), encodeMaps(roster)
    for _, p in pairs(peers) do send(p, 'PLAYERS', enc, maps) end
  end
  for _, p in pairs(peers) do send(p, 'PING', string.format('%.4f', t), cleanMap(currentMap())) end
end

local function onUpdate()
  drawConnectUi() -- also when offline: that is where you connect
  if not udp then lastFrameAt = nil return end
  local t0 = now()
  frame, frameDt, lastFrameAt = frame + 1, lastFrameAt and t0 - lastFrameAt or 0, t0
  -- my game froze (car loading: 12 s on the host, logs Nov 27 04:43:35-47): the others are not to blame,
  -- this time does not count toward their silence. Otherwise the host dropped the client as soon as it woke up.
  if frameDt > 1 then
    for _, p in pairs(peers) do if p.lastSeen then p.lastSeen = p.lastSeen + frameDt end end
    if connectDeadline then connectDeadline = connectDeadline + frameDt end
  end

  while udp do -- handlePacket can close the socket
    local data, ip, port = udp:receivefrom(65535)
    if not data then break end
    handlePacket(data, ip, port)
  end
  if not udp then return end

  local t = now()

  if mode == 'client' and not myId then
    if t > connectDeadline then
      log('E', logTag, 'TIMEOUT: the host does not answer (IP, port, Hamachi, firewall?)')
      ui_message('LAN MP: ' .. T('unreachable', 'host unreachable'), 8, 'lanmp_event', 'error')
      closeSocket()
      return
    end
    if t >= nextHelloAt then
      nextHelloAt = t + 1
      for _, p in pairs(peers) do send(p, 'HELLO', currentMap(), myName) end
    end
    drawHud()
    return
  end

  for key, p in pairs(peers) do
    if t - p.lastSeen > PEER_TIMEOUT then
      if mode == 'client' then
        startReconnect(p, 'reconnect.timeout', 'no answer from the host for %s s', PEER_TIMEOUT)
        return
      end
      dropPeer(key, 'drop.timeout', 'lost (timeout %s s)', PEER_TIMEOUT)
    end
  end

  if t >= nextPingAt then sendPings(t) end
  -- each PC logs what it measures: host and client must see the same round trip, otherwise one of them is freezing
  if t >= nextPingLogAt then
    nextPingLogAt = t + PING_LOG
    for _, p in pairs(peers) do
      if p.id and p.rtt then
        log('I', logTag, string.format('PING: with j%d %d ms (max %d ms in %d s)', p.id, math.floor(p.rtt * 1000),
          math.floor((p.rttMax or p.rtt) * 1000), PING_LOG))
        p.rttMax = nil
      end
    end
  end

  -- car change: the others wait for its config to spawn it (CONFIG_WAIT), so we send it
  -- without waiting for the 2 s cycle; 0.5 s delay so that the new car's data is ready
  local pv = getPlayerVehicle(0)
  local pvId = pv and pv:getId()
  if pvId ~= myCfg.vid then
    myCfg.vid = pvId
    myDmg.sig = nil -- new car: nothing is sent before its first reading (report(true))
    nextConfigAt = math.min(nextConfigAt, t + 0.5)
  end

  if t >= nextConfigAt then
    nextConfigAt = t + CONFIG_INTERVAL
    local veh = getPlayerVehicle(0)
    if veh and not isRemoteVid(veh:getId()) and cleanModel(veh:getJBeamFilename()) then
      local fields = myConfigFields(veh, true)
      if fields ~= myCfg.sig then
        -- version taken from the clock: stays unique after a Ctrl+L, unlike a counter that would restart from 0
        myCfg.sig, myCfg.ver = fields, math.floor(t * 1000) % 1000000000
        log('I', logTag, 'CONFIG: my car changed (config or paint), sending to the others (' .. #fields .. ' B)')
      end
      sendConfig('CONFIG', myId, myCfg.ver, fields)
      sendDamage()
    end
  end

  -- damage of my car: lanmp_damage reads it and calls damageReport back when it changes
  if t >= nextDamageAt then
    nextDamageAt = t + DAMAGE_POLL
    local veh = getPlayerVehicle(0)
    if veh and not isRemoteVid(veh:getId()) then
      veh:queueLuaCommand('if not lanmp_damage then extensions.load("lanmp_damage") end lanmp_damage.report('
        .. tostring(myDmg.sig == nil) .. ')')
    end
  end

  -- road traffic (Agent Traffic or game traffic): the host runs the AI, the clients only display copies
  if mode == 'host' and gameplay_traffic and t >= nextTrafficAt then
    nextTrafficAt = math.max(nextTrafficAt + TRAFFIC_INTERVAL, t - TRAFFIC_INTERVAL)
    local sendCfg = t >= nextTrafficCfgAt
    if sendCfg then nextTrafficCfgAt = t + CONFIG_INTERVAL end
    -- + parked cars (Agent Traffic "Parked" option): separate list in gameplay_parking
    local ids, ghosts = {}, {}
    for _, r in pairs(remotes) do if r.vid then ghosts[r.vid] = true end end -- never send a ghost back (clone)
    for _, vid in ipairs(gameplay_traffic.getTrafficList() or {}) do if not ghosts[vid] then ids[#ids + 1] = vid end end
    for _, vid in ipairs(gameplay_parking and gameplay_parking.getParkedCarsList() or {}) do
      if not ghosts[vid] then ids[#ids + 1] = vid end
    end
    local players = playerPositions(true)
    for _, vid in ipairs(ids) do
      local veh = be:getObjectActive(vid) and getObjectByID(vid) -- pooled cars ignored, see traffic.lua:574
      if veh then
        local ghost = not trafficNear(veh:getPosition(), not hostGhost[vid], players)
        if ghost ~= (hostGhost[vid] == true) then
          veh:queueLuaCommand('obj:setGhostEnabled(' .. tostring(ghost) .. ')')
          hostGhost[vid] = ghost or nil
        end
        -- minimap: same cars as those sent to the clients
        marks['t' .. vid] = {pos = veh:getPosition(), dir = veh:getDirectionVector(), t = t, vid = vid}
      end
      local fields = veh and vehStateFields(veh, 0)
      if fields then
        for _, p in pairs(peers) do send(p, 'TRAFFIC', vid, fields) end
        if sendCfg then
          -- partConfig is enough: Agent Traffic puts the full config there at spawn (spawn.lua:585-590), and the live
          -- config of 15 cars sent all at once overflows the UDP buffers -> the client no longer saw any traffic
          local cfgFields, c = myConfigFields(veh, false), trafficCfg[vid] or {}
          if cfgFields ~= c.sig then
            c.sig, c.ver = cfgFields, math.floor(t * 1000) % 1000000000
          end
          trafficCfg[vid] = c
          sendConfig('TCONFIG', vid, c.ver, cfgFields)
        end
      end
    end
  end
  if mode == 'client' then
    for id, r in pairs(remotes) do
      -- shortcut: deleted then recreated if the host puts it back in service (pooling); hiding it would avoid that spawn
      if type(id) == 'string' and r.seenAt and t - r.seenAt > TRAFFIC_TIMEOUT then
        deleteRemote(id)
        configs[id] = nil
      end
    end
  end

  if t >= nextStateAt then
    -- fixed step: "t + interval" lost up to one frame per send (30 Hz requested -> 20 actual at 60 FPS)
    nextStateAt = math.max(nextStateAt + STATE_INTERVAL, t - STATE_INTERVAL)
    local fields, why = myStateFields()
    local info = fields and 'sending my car' or ('nothing to send: ' .. why)
    if info ~= lastSendInfo then
      lastSendInfo = info
      log(fields and 'I' or 'W', logTag, 'STATE: ' .. info)
    end
    if fields then
      for _, p in pairs(peers) do send(p, 'STATE', myId, fields) end
      stats.sent = stats.sent + 1
    end
  end

  drawHud()
end

local function onExtensionLoaded()
  -- rawset: avoids the "set new global variable" warning (detectGlobalWrites, lua/common/utils.lua)
  rawset(_G, 'mp_host', host)
  rawset(_G, 'mp_join', join)
  rawset(_G, 'mp_stop', stop)
  rawset(_G, 'mp_status', status)
  rawset(_G, 'mp_name', setName)
  rawset(_G, 'mp_collisions', setCollisions)
  loadSettings()
  log('I', logTag, 'LOADED: lanmp_core extension loaded. Commands: mp_name("nickname"), mp_host([port]), mp_join("ip"[, port]), mp_stop(), mp_status(), mp_collisions(true|false)')
end

-- GE hooks (ge/main.lua:1154 and 1180): my car was repaired (R) or reloaded (Ctrl+R, part change)
-- -> the counter changes in STATE and the others repair their copy
-- how: 'reset' (onVehicleResetted: R, Insert, in-place repair) or 'spawn' (Ctrl+R, new parts/car)
local function countMyReset(vid, how)
  local veh = getPlayerVehicle(0)
  if veh and veh:getId() == vid then
    myResets = myResets + 1
    -- one line per repair in the shared log (hotfix Nov 28 22:25): damage cleared, speed, place
    local _, def, broken = (myDmg.sig or ''):match('^(%d+)|([^|]*)|([^|]*)$')
    local p = veh:getPosition()
    log('I', logTag, string.format('REPAIR: my car "%s" %s (no. %d), damage cleared: %d deformed beams and %d broken, '
      .. 'at %d km/h, at (%.0f, %.0f, %.0f)', tostring(veh:getJBeamFilename()),
      how == 'spawn' and 'reloaded' or 'repaired', myResets, def and nItems(def) or 0, broken and nItems(broken) or 0,
      math.floor(veh:getVelocity():length() * 3.6 + 0.5), p.x, p.y, p.z))
    -- no more resending (every 2 s) of the damage from before the repair: on the other PC it broke the parts of the
    -- already repaired copy again (a broken beam cannot be mended) -> "you have to repair twice" (hotfix Nov 28 21:37).
    -- Read right away: the others get the new car without waiting for DAMAGE_POLL.
    myDmg.sig, nextDamageAt = nil, 0
  end
end

-- GE hook (ge/main.lua:1180): also after an in-place replacement (same vid, new vehicle Lua, like BeamMP's
-- MPVehicleGE.lua onVehicleSpawned, which reloads its vehicle extensions there)
local function onVehicleSpawned(vid)
  countMyReset(vid, 'spawn')
  for id, r in pairs(remotes) do
    local veh = r.vid == vid and getObjectByID(vid)
    if veh then setupGhost(veh, id) end
  end
end

-- Ctrl+L: the game saves this table before reloading the Lua and gives it back to us (common/extensions.lua:992-1071)
local function onSerialize()
  serializing = true
  local vids = {}
  for _, r in pairs(remotes) do vids[#vids + 1] = r.vid end
  return {name = myName, mode = mode, localPort = localPort, hostIp = hostIp, hostPort = hostPort, sendSeq = sendSeq, vids = vids,
    collisions = collisions}
end

local function onDeserialized(d)
  myName = cleanName(d.name)
  collisions = d.collisions ~= false
  -- the ghosts survive the Lua reload but we lost track of them: we delete them, they will reappear
  for _, vid in ipairs(d.vids or {}) do
    local veh = getObjectByID(vid)
    if veh then veh:delete() end
  end
  if d.mode == 'host' then
    host(d.localPort)
  elseif d.mode == 'client' then
    join(d.hostIp, d.hostPort, d.localPort)
    reconnecting = true
  end
  -- continue the numbering: otherwise the others would ignore our packets as "late"
  if udp then sendSeq = tonumber(d.sendSeq) or 0 end
  if d.mode then log('I', logTag, 'RELOAD: ' .. d.mode .. ' session restored after reloading the Lua') end
end

local function onExtensionUnloaded()
  unwatchMinimapSize()
  if mode and not serializing then stop() elseif udp then udp:close() end
  for _, k in ipairs({'mp_host', 'mp_join', 'mp_stop', 'mp_status', 'mp_name', 'mp_collisions'}) do rawset(_G, k, nil) end
  log('I', logTag, 'UNLOADED: extension unloaded')
end

M.host = host
M.join = join
M.stop = stop
M.status = status
M.isClient = function() return mode == 'client' end
M.damageReport = damageReport
M.ghostLog = ghostLog
M.T = T -- for agentTraffic.lua ("lanmp.traffic.*" keys)
M.onDrawOnMinimap = onDrawOnMinimap
M.setName = setName
M.toggleConnectUi = toggleConnectUi -- Shift+L key
M.setCollisions = setCollisions
M.teleportTo = teleportTo
M.onUpdate = onUpdate
M.safeConfig = safeConfig -- for test_minimap.lua
M.handlePacket = handlePacket -- for test_minimap.lua (packets without a network)
M.onExtensionLoaded = onExtensionLoaded
M.onExtensionUnloaded = onExtensionUnloaded
M.onVehicleResetted = function(vid) countMyReset(vid, 'reset') end
M.onVehicleSpawned = onVehicleSpawned
M.onSerialize = onSerialize
M.onDeserialized = onDeserialized

return M
