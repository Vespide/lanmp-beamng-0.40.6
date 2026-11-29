-- This Source Code Form is subject to the terms of the bCDDL, v. 1.1.
-- If a copy of the bCDDL was not distributed with this
-- file, You can obtain one at http://beamng.com/bCDDL-1.1.txt
-- Contributor: Vespide (https://github.com/Vespide), 2026

-- lanmp: vehicle Lua extension loaded by lanmp_core (GE) on MY car: reads its damage for the others.
-- Deformation = rest length of the beams, like beamstate.save (beamstate.lua:1485-1490), + broken beams.
-- Not the onBeamDeformed hook: the game only calls it for beams with a trigger (main.lua:375).
-- Format: "beamCount|cid:length,cid:length,...|cid,cid,..." (read back by remote.lua, applyDamage)

local M = {}

local MIN_DIFF = 0.002 -- m: below this, beam considered intact
local SEND_DIFF = 0.005 -- m: beam moved less than this since the last send, not worth sending (4 KB every 0.5 s and a jolt of the copy)
local MAX_LEN = 59000  -- bytes: under lanmp_core's MAX_CONFIG_LEN (sent in chunks)

local orig, origBroken -- new car: rest length of the tracked beams, beams broken from the start
local lastBlob
local sentLen, sentBroken -- last damage sent: cid -> length of the deformed beams, text of the broken ones

-- normal beam (type 0 or missing) without progressive precompression: the others (hydros, bounded suspension,
-- tires) change length while driving, and precompression varies it right after the spawn (beamstate.lua:749)
local function tracked(b)
  return (b.beamType or 0) == 0 and (tonumber(b.beamPrecompressionTime) or 0) <= 0
end

local function init()
  orig, origBroken, lastBlob, sentLen, sentBroken = {}, {}, nil, {}, nil
  for _, b in pairs(v.data.beams) do
    if tracked(b) then orig[b.cid] = obj:getBeamRestLength(b.cid) end
    if obj:beamIsBroken(b.cid) then origBroken[b.cid] = true end
  end
end

-- called by the GE every DAMAGE_POLL; force: send again even without change (new car, GE reloaded)
local function report(force)
  if not orig then init() end
  local def, broken, size, lens, moved = {}, {}, 0, {}, false
  for _, b in pairs(v.data.beams) do
    local cid = b.cid
    if size >= MAX_LEN then break end -- shortcut: beyond this, the rest of the damage is not sent; split it if a car ever gets there
    if obj:beamIsBroken(cid) then
      if not origBroken[cid] then broken[#broken + 1], size = cid, size + 6 end
    elseif orig[cid] then
      local len = obj:getBeamRestLength(cid)
      if math.abs(len - orig[cid]) > MIN_DIFF then
        local s = string.format('%d:%.3f', cid, len)
        def[#def + 1], size = s, size + #s + 1
        lens[cid] = len
      end
      if math.abs(len - (sentLen[cid] or orig[cid])) > SEND_DIFF then moved = true end
    end
  end
  local blob = tableSizeC(v.data.beams) .. '|' .. table.concat(def, ',') .. '|' .. table.concat(broken, ',')
  local brokenText = table.concat(broken, ',')
  local back = next(sentLen) ~= nil and next(lens) == nil -- fully repaired: always said, even for tiny dents
  if not force and (blob == lastBlob or not (moved or back or brokenText ~= sentBroken)) then return end
  lastBlob, sentLen, sentBroken = blob, lens, brokenText
  -- extensions.lanmp_core: same access as the T key (input_actions_lanmp.json)
  obj:queueGameEngineLua(string.format('local e = extensions.lanmp_core if e then e.damageReport(%d, %q) end', obj:getId(), blob))
end

-- Faster repair (Insert key, vehicle/recovery.lua) (hotfix Nov 28 21:37 and 22:25). Its settings are
-- module locals, and debug.setupvalue is forbidden in the vehicle Lua (0.31: "function not allowed by sandbox",
-- logs Nov 28 22:04). debug.getupvalue is allowed: we find updateGFXRecovery (upvalue of beginRecoveringPreview) and,
-- during a rewind, call it REWIND_EXTRA more times per frame: delay, speed and acceleration x3
-- (0.17 s before starting instead of 0.5 s, then 9 -> 60 -> 150 m/s instead of 3 -> 20 -> 50).
-- shortcut: depends on the name updateGFXRecovery in recovery.lua; if the game renames it, normal speed (W line)
local REWIND_EXTRA = 2
local rewindFn

local function findRewind()
  local begin = recovery and recovery.beginRecoveringPreview
  if type(begin) ~= 'function' then return end
  for i = 1, 200 do
    local ok, n, val = pcall(debug.getupvalue, begin, i)
    if not ok or n == nil then break end
    if n == 'updateGFXRecovery' then return val end
  end
  log('W', 'lanmp', 'REPAIR: game rewind not found, normal speed')
end

-- vehicle extensions: called every frame (vehicle/main.lua), before recovery.updateGFX
local function updateGFX(dt)
  for _ = 1, REWIND_EXTRA do
    if not rewindFn or recovery.updateGFX ~= rewindFn then return end -- not rewinding (anymore)
    rewindFn(dt)
  end
end

M.onExtensionLoaded = function()
  init()
  rewindFn = findRewind()
end
M.updateGFX = updateGFX
M.report = report

return M
