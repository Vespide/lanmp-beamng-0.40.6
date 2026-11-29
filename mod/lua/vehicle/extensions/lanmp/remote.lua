-- This Source Code Form is subject to the terms of the bCDDL, v. 1.1.
-- If a copy of the bCDDL was not distributed with this
-- file, You can obtain one at http://beamng.com/bCDDL-1.1.txt
-- Contributor: Vespide (https://github.com/Vespide), 2026

-- lanmp: vehicle Lua extension, loaded by lanmp_core (GE) on each ghost car.
-- Instead of teleporting the car (expensive, jerky), it is pushed toward the wanted state with a
-- spring + damper, through thrusters.applyAccel (lua/vehicle/thrusters.lua:123).
--
-- Controlled delay: we keep the received states (timestamped by the sender) and display the state from
-- DELAY seconds ago, interpolated between the two surrounding states. Packets arriving late or
-- in bursts are absorbed by this buffer. If the buffer runs dry (losses), we extrapolate with the velocity.

local M = {}

local KP, KD = 36, 12        -- position: angular frequency ~6 rad/s, critical damping (KD = 2*sqrt(KP))
local KR, KW = 36, 12        -- rotation: same tuning
local MAX_ACCEL = 40         -- m/s²: cap so that a big error does not tear the car apart
local MAX_ANG_ACCEL = 30     -- rad/s²
local EXTRAP_MAX = 0.5       -- s: without a new packet beyond this, the target stops moving forward
local DELAY = 0.1            -- s: deliberate display delay
local CLOCK_GAIN = 0.03      -- share of the clock offset corrected at each packet (smooths the jitter)
local CLOCK_SNAP = 0.5       -- s: beyond this, reset the clock and forget the states (pause, slow motion, reconnection)
local CLOCK_JUMP = 0.15      -- s: beyond this, reset the clock at once but keep the states (game stutter)
local MAX_SNAPS = 64
local LEAD_STEP = 0.0005     -- s per packet: the lead changes by 0.05 s per second at most (no jump when the ping changes)
local ACC_TAU = 0.05         -- s: smoothing of the received acceleration (differentiating 100 velocities/s amplifies noise)
local DIST_TAU = 0.3         -- s: smoothing of the estimate of the car's own forces
local DIST_MAX = 15          -- m/s²: cap of this estimate
local DIST_SKIP = 50         -- m/s²: beyond this (crash, teleport, landing), reading ignored

local snaps = {}             -- {t, pos, vel, dir, up, angVel}, sorted by t (sender's clock)
local renderT                -- displayed instant, in the sender's clock
local prevDir, prevUp
local prevVel, lastCmd       -- to measure what the physics adds to our push
local dist = vec3(0, 0, 0)   -- acceleration due to the car itself (turned tires, friction, slope, gravity in the air)
-- s during which realistic + neutral are set again every frame (on load and after each reset):
-- done only once right after the reset, controllers not yet reset could put P / brake back
-- (logs Nov 27 01:44: ghost stuck at 0 km/h after a repair)
local FREE_TIME = 1
local freeLeft = FREE_TIME

-- nobody drives the ghost: in "arcade" mode (default), an automatic gearbox shifts to P with ignition off
-- (automaticGearbox.lua:507, the parking lock blocks the drive wheels) and brakes by itself at low speed
-- without throttle (l.476). The "realistic" mode has none of these automatisms (updateInGear, l.543);
-- neutral then lets the wheels spin freely, automatic and manual gearboxes alike.
local function freeDrivetrain()
  local mc = controller.mainController
  if not (mc and mc.setGearboxMode and mc.shiftToGearIndex) then return end
  mc.setGearboxMode("realistic")
  mc.shiftToGearIndex(0) -- 0 = N (automaticGearbox.lua:664, manualGearbox.lua:185)
end

-- message to the shared log, through lanmp_core (GE) which adds the player number
local function ghostLog(level, msg)
  obj:queueGameEngineLua(string.format('local e = extensions.lanmp_core if e and e.ghostLog then e.ghostLog(%d, %q, %q) end',
    obj:getId(), level, msg))
end

local function kmh(vec)
  local x = vec:length() * 3.6
  return x == x and math.floor(math.min(x, 99999)) or -1 -- NaN -> -1
end

-- 0.27 diagnostics: TELEPORT loops (logs Nov 28 12:51: after each repositioning the ghost stays in place).
-- We record what the driver measures and pushes a few frames after each repositioning by the GE.
-- shortcut: remove once a test in 0.29 (fixed reference node) shows that the loops are gone
local TP_PROBES = {[1] = true, [5] = true, [15] = true} -- frames after the repositioning (~0.02 / 0.1 / 0.3 s at 50 FPS)
local tpFrames -- nil, or number of frames since the last repositioning

local function clampLen(v, maxLen)
  local l = v:length()
  if l > maxLen then return v * (maxLen / l) end
  return v
end

-- rotation approximated by cross products on the forward and up axes: accurate for small angles,
-- enough here because the error stays small (beyond 5 m, the GE teleports)
local function rotDelta(d1, u1, d2, u2)
  return d1:cross(d2) + u1:cross(u2)
end

-- called by the GE through queueLuaCommand on each STATE packet received; ts = sender's clock (s)
local lead = DELAY           -- s: lead to make up = DELAY + network travel (provided by the GE)

-- lat: one-way latency estimated by the GE (s), missing from an older version
local function setTarget(ts, px, py, pz, vx, vy, vz, dx, dy, dz, ux, uy, uz, steer, lat)
  local wanted = DELAY + (lat or 0)
  lead = renderT and lead + math.max(-LEAD_STEP, math.min(LEAD_STEP, wanted - lead)) or wanted
  local s = {t = ts, pos = vec3(px, py, pz), vel = vec3(vx, vy, vz), dir = vec3(dx, dy, dz), up = vec3(ux, uy, uz),
    angVel = vec3(0, 0, 0), acc = vec3(0, 0, 0), steer = steer or 0}
  local last = snaps[#snaps]
  if last then
    if ts <= last.t then
      if last.t - ts < 1 then return end      -- late packet: already outdated
      snaps, renderT = {}, nil                -- sender's clock went backward (reconnection, modulo)
    else
      local h = ts - last.t
      s.angVel = rotDelta(last.dir, last.up, s.dir, s.up) / h
      s.acc = last.acc + ((s.vel - last.vel) / h - last.acc) * math.min(1, h / ACC_TAU)
    end
  end
  snaps[#snaps + 1] = s
  if #snaps > MAX_SNAPS then table.remove(snaps, 1) end

  local err = (ts - DELAY) - (renderT or -math.huge)
  -- reset (car respawned, pause...): the old states are worthless, otherwise we would interpolate toward them
  if math.abs(err) > CLOCK_SNAP then renderT, snaps = ts - DELAY, {s}
  -- game frozen for a moment (car loading: 0.3-0.8 s in the logs): renderT took that delay all at once.
  -- Made up at 3 % per packet, the ghost stayed displayed too far in the past -> teleports in a loop.
  elseif math.abs(err) > CLOCK_JUMP then renderT = ts - DELAY
  else renderT = renderT + err * CLOCK_GAIN end
end

-- wanted state at instant renderT: pos, vel, dir, up, angular velocity, steering, acceleration
local function sample()
  while #snaps >= 3 and snaps[2].t <= renderT do table.remove(snaps, 1) end
  local a, b = snaps[1], snaps[2]
  if b and renderT > a.t and renderT < b.t then
    -- cubic Hermite: goes through both positions while respecting both velocities (no break)
    local h = b.t - a.t
    local u = (renderT - a.t) / h
    local u2, u3 = u * u, u * u * u
    local pos = a.pos * (2 * u3 - 3 * u2 + 1) + a.vel * ((u3 - 2 * u2 + u) * h)
      + b.pos * (-2 * u3 + 3 * u2) + b.vel * ((u3 - u2) * h)
    local dir = (a.dir * (1 - u) + b.dir * u):normalized()
    local up = (a.up * (1 - u) + b.up * u):normalized()
    return pos, a.vel * (1 - u) + b.vel * u, dir, up, b.angVel, a.steer * (1 - u) + b.steer * u, a.acc * (1 - u) + b.acc * u
  end
  -- before the first state (waiting for the buffer) or after the last one (losses): capped extrapolation
  local s = (b and renderT >= b.t) and b or a
  local age = math.max(0, math.min(renderT - s.t, EXTRAP_MAX))
  return s.pos + s.vel * age, s.vel, s.dir, s.up, s.angVel, s.steer, vec3(0, 0, 0)
end

local function updateGFX(dt)
  if not renderT or dt <= 0 then return end
  renderT = renderT + dt
  -- nobody drives the ghost: the handbrake set at spawn/reset (vehicleController.lua:854)
  -- never releases by itself (it waits for throttle, l.526). We release it like dragAi.lua:16.
  if (electrics.values.parkingbrake or 0) > 0 then input.event("parkingbrake", 0, 1) end
  if freeLeft > 0 then freeDrivetrain() freeLeft = freeLeft - dt end
  -- .ref = the reference node (like getRefNodeId on the GE side); NOT .cid as in thrusters.lua:126: that is the number
  -- of the refNodes row (0, optimization.lua:67), hence node 0. Logs Nov 28 19:08-19:28: when the part of node 0
  -- came off (crash, then repair), the push went into that piece ("cluster" 1900 km/h) instead of the
  -- car, the ghost slowed down by itself and was repositioned every 1.6 s (231 of the 277 player repositionings).
  local refId = v.data.refNodes and v.data.refNodes[0].ref or 0

  local goalPos, goalVel, goalDir, goalUp, goalAngVel, goalSteer, goalAcc = sample()
  -- sample() returns the state from DELAY + network travel ago (~0.13 s, i.e. 3-4 m at 100 km/h): we extend it
  -- to the sender's present, otherwise crashes do not happen at the same place for both players
  goalPos = goalPos + goalVel * lead + goalAcc * (0.5 * lead * lead)
  goalVel = goalVel + goalAcc * lead
  goalDir = (goalDir + goalAngVel:cross(goalDir) * lead):normalized()
  goalUp = (goalUp + goalAngVel:cross(goalUp) * lead):normalized()
  -- sender's steering, applied as the game AI does (ai.lua:437)
  input.event("steering", goalSteer, "FILTER_AI", nil, nil, nil, "ai")
  -- NOT getClusterVelocityWithoutWheels (scriptai.lua:523): right after a repositioning by the GE it stays wrong for more
  -- than 0.3 s (logs Nov 28 13:31: 104 km/h measured for 33 actual, or 0 for 47), the spring pushed at full force in the
  -- wrong direction, the ghost fell behind and got repositioned in a loop. obj:getVelocity stayed right.
  -- (True cause, found in 0.28: it measured the piece of node 0, see refId above.)
  local vel = obj:getVelocity()
  -- what the car did by itself in the previous frame = measured acceleration - our push
  if prevVel then
    local own = (vel - prevVel) / dt - lastCmd
    if own:length() < DIST_SKIP then dist = dist + (clampLen(own, DIST_MAX) - dist) * math.min(1, dt / DIST_TAU) end
  end
  -- feedforward: we already push by the sender's acceleration (minus what the car does by itself),
  -- the spring only corrects the remaining gap instead of chasing every braking/turn
  local accel = clampLen(goalAcc - dist + (goalPos - obj:getPosition()) * KP + (goalVel - vel) * KD, MAX_ACCEL)
  prevVel, lastCmd = vel, accel

  local dir, up = obj:getDirectionVector(), obj:getDirectionVectorUp()
  local angVel = prevDir and rotDelta(prevDir, prevUp, dir, up) / dt or vec3(0, 0, 0)
  prevDir, prevUp = dir, up
  local angAccel = rotDelta(dir, up, goalDir, goalUp) * KR + (goalAngVel - angVel) * KW

  thrusters.applyAccel(accel, dt, refId, clampLen(angAccel, MAX_ANG_ACCEL))

  if tpFrames then
    tpFrames = tpFrames + 1
    if TP_PROBES[tpFrames] then
      -- "forward" < 0: the driver is braking the ghost; "measured" = obj:getVelocity (used since 0.28),
      -- "cluster" = velocity of the pushed piece (reference node since 0.29): must stay equal to "measured"
      local fwd = goalVel:length() > 0.5 and goalVel:normalized()
      ghostLog('D', string.format('TP+%d: measured %d km/h (cluster %d km/h), target %d km/h, push %.1f m/s2 (%.1f forward), '
        .. 'own %.1f m/s2, distance %.1f m, handbrake %.1f, brake %.2f, gear %s',
        tpFrames, kmh(vel), kmh(obj:getClusterVelocityWithoutWheels(refId)), kmh(goalVel), accel:length(), fwd and accel:dot(fwd) or 0,
        dist:length(), (goalPos - obj:getPosition()):length(), electrics.values.parkingbrake or 0,
        electrics.values.brake or 0, tostring(electrics.values.gear)))
    end
    if tpFrames >= 15 then tpFrames = nil end
  end
end

-- Damage of the sender, read on their side by lanmp_damage: "beamCount|cid:length,...|cid,...".
-- Same calls as beamstate.load (beamstate.lua:1523-1530). Beams the sender did not damage go back to
-- their original length: the dents the ghost got by itself disappear, the sender is authoritative.
-- shortcut: a beam broken only on my side stays broken (no "unbreak" without a repair); it is the rest
-- lengths that change, the body regains its shape in a few frames instead of being placed node by node.
local origLen -- cid -> rest length on load (new ghost), same beams as lanmp_damage
local warnedCount -- sender's beam count already reported as different (once per value)

local function recordOrig()
  origLen = {}
  for _, b in pairs(v.data.beams) do
    if (b.beamType or 0) == 0 and (tonumber(b.beamPrecompressionTime) or 0) <= 0 then
      origLen[b.cid] = obj:getBeamRestLength(b.cid)
    end
  end
end

local function applyDamage(blob)
  local count, def, broken = blob:match('^(%d+)|([^|]*)|([^|]*)$')
  -- different beam count = not the same car (different parts or mod version): leave it alone
  -- without this message, the GE logged "received" and nothing said that the dents were not applied (analysis Nov 28)
  local mine = tableSizeC(v.data.beams)
  if tonumber(count) ~= mine then
    if warnedCount ~= count then
      warnedCount = count
      ghostLog('W', string.format('DAMAGE: damage ignored, the other player\'s car has %s beams and its copy here %d '
        .. '(different version of the car mod or different parts?)', tostring(count), mine))
    end
    return
  end
  if not origLen then recordOrig() end
  local want = {}
  for cid, len in def:gmatch('(%d+):([%d%.]+)') do want[tonumber(cid)] = tonumber(len) end
  for cid, len in pairs(origLen) do
    local l = want[cid] or len
    if not obj:beamIsBroken(cid) and math.abs(obj:getBeamRestLength(cid) - l) > 0.001 then obj:setBeamLength(cid, l) end
  end
  for cid in broken:gmatch('%d+') do
    cid = tonumber(cid)
    if not obj:beamIsBroken(cid) then obj:breakBeam(cid) end
  end
end

M.setTarget = setTarget
M.applyDamage = applyDamage
M.onTeleport = function() tpFrames = 0 end -- called by the GE right after its repositioning (setClusterPosRelRot)
M.onExtensionLoaded = recordOrig
M.updateGFX = updateGFX
M.onReset = function() -- the reset restores the default gearbox; the velocity jumps, measure again
  freeLeft, prevVel, dist = FREE_TIME, nil, vec3(0, 0, 0)
  -- orientation from before the reset: the angular velocity measured next frame would be wrong (steering jerk)
  prevDir, prevUp = nil, nil
end

return M
