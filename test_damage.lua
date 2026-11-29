-- This Source Code Form is subject to the terms of the bCDDL, v. 1.1.
-- If a copy of the bCDDL was not distributed with this
-- file, You can obtain one at http://beamng.com/bCDDL-1.1.txt
-- Contributor: Vespide (https://github.com/Vespide), 2026

-- Off-game test of the damage sync: luajit test_damage.lua (from the repository root)
-- Fake vehicle Lua: a car = beams {cid, beamType, beamPrecompressionTime}, lengths, broken ones.

local function car(id)
  local c = {beams = {}, len = {}, broken = {}, sent = nil}
  c.v = {data = {beams = {
    [0] = {cid = 0},                                    -- normal
    {cid = 1, beamType = 0},                            -- normal
    {cid = 2},                                          -- normal
    {cid = 3, beamType = 6},                            -- hydro: never tracked
    {cid = 4, beamPrecompressionTime = 0.5},            -- progressive precompression: never tracked
    {cid = 5},                                          -- normal
  }}}
  for cid = 0, 5 do c.len[cid] = 1 + cid / 10 end
  c.obj = {
    getId = function() return id end,
    getBeamRestLength = function(_, cid) return c.len[cid] end,
    setBeamLength = function(_, cid, l) c.len[cid] = l end,
    beamIsBroken = function(_, cid) return c.broken[cid] == true end,
    breakBeam = function(_, cid) c.broken[cid] = true end,
    queueGameEngineLua = function(_, cmd) c.sent = cmd end,
  }
  return c
end

-- fake vehicle/recovery.lua: updateGFXRecovery as a local, put in M.updateGFX during a rewind
local recovery = assert(loadstring([[
  local M = {calls = 0}
  local function updateGFXRecord() end
  local function updateGFXRecovery() M.calls = M.calls + 1 end
  function M.beginRecoveringPreview() M.updateGFX = updateGFXRecovery end
  M.updateGFX = updateGFXRecord
  return M
]]))()

-- loads a mod file like the game does, with the v/obj globals of car c
local function load(c, path)
  local count = function(t) local n = 0 for _ in pairs(t) do n = n + 1 end return n end
  local env = setmetatable({v = c.v, obj = c.obj, vec3 = function() return {} end, recovery = recovery,
    tableSizeC = count, tableSize = count, log = function(...) print('log', ...) end}, {__index = _G})
  local m = assert(loadfile(path, 't', env))()
  if m.onExtensionLoaded then m.onExtensionLoaded() end
  return m
end

local function blobOf(c) return c.sent and c.sent:match('damageReport%(%d+, "(.*)"%)') end

local me, ghost = car(1), car(2)
local dmg = load(me, 'mod/lua/vehicle/extensions/lanmp/damage.lua')
local rem = load(ghost, 'mod/lua/vehicle/extensions/lanmp/remote.lua')

-- faster repair (Insert): nothing outside a rewind, 2 more calls per frame during one
dmg.updateGFX(0.02)
assert(recovery.calls == 0, 'rewind called outside a repair')
recovery.beginRecoveringPreview()
dmg.updateGFX(0.02)
assert(recovery.calls == 2, 'rewind not sped up: ' .. recovery.calls)

-- new car: empty text, sent once then nothing as long as nothing changes
dmg.report(false)
assert(blobOf(me) == '6||', blobOf(me))
me.sent = nil
dmg.report(false)
assert(me.sent == nil, 'sent again without change')
dmg.report(true)
assert(blobOf(me) == '6||', 'report(true) must send again')

-- crash on my side: beam 1 shortened, 5 broken; hydro and precompression move but do not count; 2 moves by 1 mm
me.len[1], me.len[2], me.len[3], me.len[4] = 0.95, 1.201, 0.5, 0.2
me.broken[5] = true
dmg.report(false)
local blob = blobOf(me)
assert(blob == '6|1:0.950|5', blob)
-- the GE filter (core.lua, applyDamage) accepts this text
assert(blob:match('^(%d+)|([%d:.,]*)|([%d,]*)$'))

-- the ghost dented itself on beam 0 and has a moving hydro
ghost.len[0], ghost.len[3] = 0.7, 0.9
rem.applyDamage(blob)
assert(ghost.len[1] == 0.95, 'deformation not applied')
assert(ghost.len[0] == 1, 'local dent of the ghost not cleared')
assert(ghost.len[3] == 0.9, 'hydro touched')
assert(ghost.len[4] == 1.4, 'precompressed beam touched')
assert(ghost.broken[5], 'broken beam not broken')

-- another car (different beam count): nothing changes
ghost.len[1] = 1.1
rem.applyDamage('7|1:0.500|2')
assert(ghost.len[1] == 1.1 and not ghost.broken[2], 'applied to another car')
-- ... but the ghost says so in the shared log (GE: lanmp_core.ghostLog), only once for this count
assert(ghost.sent and ghost.sent:match('ghostLog%(2, "W", "DAMAGE: damage ignored.- 7 beams .- 6'), tostring(ghost.sent))
ghost.sent = nil
rem.applyDamage('7|1:0.500|2')
assert(ghost.sent == nil, 'reported twice')

-- beams creeping by a few mm: nothing sent until it adds up to SEND_DIFF
me.sent = nil
me.len[1] = 0.953
dmg.report(false)
assert(me.sent == nil, 'sent for 3 mm')
me.len[1] = 0.956
dmg.report(false)
assert(blobOf(me) == '6|1:0.956|5', 'slow creep never sent: ' .. tostring(blobOf(me)))

-- repair on my side: empty text, sent again
me.len[1], me.broken[5] = 1.1, nil
dmg.report(false)
assert(blobOf(me) == '6||', blobOf(me))

print('test_damage: OK')
