-- This Source Code Form is subject to the terms of the bCDDL, v. 1.1.
-- If a copy of the bCDDL was not distributed with this
-- file, You can obtain one at http://beamng.com/bCDDL-1.1.txt
-- Contributor: Vespide (https://github.com/Vespide), 2026

-- Off-game test of the minimap and the pause: luajit test_minimap.lua (from the repository root)
-- core.lua is loaded with a fake game: everything not defined here answers with a function that does nothing.

local function vec3(x, y, z)
  local v = {x = x or 0, y = y or 0, z = z or 0}
  return setmetatable(v, {
    __sub = function(a, b) return vec3(a.x - b.x, a.y - b.y, a.z - b.z) end,
    __add = function(a, b) return vec3(a.x + b.x, a.y + b.y, a.z + b.z) end,
    __mul = function(a, k) return vec3(a.x * k, a.y * k, a.z * k) end,
    __index = {
      length = function(a) return math.sqrt(a.x ^ 2 + a.y ^ 2 + a.z ^ 2) end,
      normalized = function(a) local l = math.sqrt(a.x ^ 2 + a.y ^ 2 + a.z ^ 2) return vec3(a.x / l, a.y / l, a.z / l) end,
    },
  })
end

-- imgui: the WindowFlags_* flags are added up on load, the rest is called
local nop = setmetatable({}, {__index = function(_, k) return k:match('^WindowFlags') and 0 or function() end end})
local clock, enabled, sent, drawn, pointers = 1000, true, {}, {}, {}
local udpMock = {
  setsockname = function() return true end, settimeout = function() end, getsockname = function() return '0.0.0.0', 47800 end,
  sendto = function(_, data) sent[#sent + 1] = data end, receivefrom = function() end, close = function() end,
}
-- layers of the real minimap (game sources next to the project), as require does in the game
package.path = '../BeamNG.drive/lua/ge/extensions/?.lua;' .. package.path
package.loaded.socket = {gettime = function() return clock end, udp = function() return udpMock end}

local ghostCar = {queued = {}}
function ghostCar:getId() return 50 end
function ghostCar:getPosition() return vec3(0, 0, 0) end
function ghostCar:queueLuaCommand(c) self.queued[#self.queued + 1] = c end
for _, k in ipairs({'setDynDataFieldbyName', 'delete', 'setClusterPosRelRot', 'applyClusterVelocityScaleAdd', 'getRefNodeId', 'getRefNodeRotation'}) do
  ghostCar[k] = function() end
end
function ghostCar:getVelocity() return vec3(0, 0, 0) end
-- box of a car: only its center matters, overlapsOBB_OBB is replaced by a distance below
local function boxAt(x)
  return {getCenter = function() return vec3(x, 0, 0) end, getHalfExtents = function() return vec3(1, 2, 1) end,
    getAxis = function() return vec3(1, 0, 0) end}
end
function ghostCar:getSpawnWorldOOBB() return boxAt(0) end
local otherCarX = 100
local otherCar = {getId = function() return 70 end, getSpawnWorldOOBB = function() return boxAt(otherCarX) end}

local env = setmetatable({
  vec3 = vec3,
  quat = function(x, y, z, w) return setmetatable({x = x or 0, y = y or 0, z = z or 0, w = w or 1}, {__mul = function(a) return a end, __index = {inversed = function(a) return a end}}) end, log = function() end, ui_message = function() end,
  split = function(s, sep) local t = {} for x in (s .. sep):gmatch('(.-)' .. sep:gsub('%p', '%%%0')) do t[#t + 1] = x end return t end,
  color = function(r, g, b, a) return {r, g, b, a} end,
  createVehiclePaint = function(c) return {baseColor = {c.x, c.y, c.z, c.w}} end,
  getCurrentLevelIdentifier = function() return 'industrial' end,
  getPlayerVehicle = function() return nil end,
  getObjectByID = function(id) return id == 50 and ghostCar or nil end,
  be = {getEnabled = function() return enabled end, getObjectActive = function() return false end},
  core_vehicles = {spawnNewVehicle = function() return ghostCar end, getModel = function() return {model = {}} end},
  overlapsOBB_OBB = function(a, _, _, _, b) return math.abs(a.x - b.x) < 4 end,
  ui_imgui = nop, ui_apps_minimap_minimap = {getScale = function() return 1 end},
  ui_apps_minimap_utils = {
    dpi = 1, colors = {navBg = 'bg'}, getCurrentStyleColors = function() return nil end,
    getWorldToMapTransform = function() return 1, 0, 0, 1, 0, 0 end,
    drawEdgePointer = function(pos, fill) if pos.x > 500 then pointers[#pointers + 1] = fill return true end return false end,
    setMinimapState = function(...) end, -- replaced by core.lua (records the size)
  },
}, {__index = _G})
local core = assert(loadfile('mod/lua/ge/extensions/lanmp/core.lua', 't', env))()
local edges = {}
local td = {
  vehicleMarker = function(_, x, y, _, _, clr, _, size) drawn[#drawn + 1] = {x = x, y = y, clr = clr, size = size} end,
  edgePointer = function(_, x, _, w, h, ox, oy, circle, _, _, _, fill)
    if x <= 500 then return false end
    edges[#edges + 1] = {w = w, h = h, ox = ox, oy = oy, circle = circle, fill = fill}
    return true
  end,
}

-- host, one client j2
core.host()
local function packet(...) return table.concat({'LMP2', ...}, '|') end
local seq = 0
local function recv(...) seq = seq + 1 core.handlePacket(packet(seq, ...), '25.0.0.2', 50000) end
recv('HELLO', 'industrial', 'Guest')
local function state(x)
  -- STATE|id|model|pos(3)|rot(4)|vel(3)|dir(3)|up(3)|repairs|clock|steering
  recv('STATE', 0, 'etki', x, 0, 0, 0, 0, 0, 1, 1, 0, 0, 0, 1, 0, 0, 0, 1, 0, clock % 100000, 0)
end

-- j2 on the map: green arrow at their received position (their car still waits for its config)
state(10)
core.onDrawOnMinimap(td)
assert(#drawn == 1 and drawn[1].x == 10 and drawn[1].clr[2] == 220, 'player not drawn in green')

-- j2 off the map: arrow at the edge, no car arrow
drawn = {}
state(900)
core.onDrawOnMinimap(td)
assert(#drawn == 0 and #pointers == 1 and pointers[1][2] == 220, 'no arrow at the edge')

-- the minimap gave its size (400 x 300, offset 10/20, square): arrow in a frame inset by 8 % of 300
env.ui_apps_minimap_utils.setMinimapState(400, 300, 0, 0, nil, nil, nil, 1, 1, td, 10, 20, 'square', 1)
pointers = {}
core.onDrawOnMinimap(td)
local e = edges[1]
assert(#pointers == 0 and e and e.w == 352 and e.h == 252 and e.ox == 34 and e.oy == 44 and not e.circle and e.fill[2] == 220,
  'edge arrow not inset')

-- no news for 3 s: the mark disappears
drawn, pointers = {}, {}
clock = clock + 4
core.onDrawOnMinimap(td)
assert(#drawn == 0 and #pointers == 0, 'mark not removed')

-- game paused: j2's car (spawned after CONFIG_WAIT) is neither pushed nor repositioned
state(10)
clock = clock + 3
state(10) -- CONFIG_WAIT exceeded: spawned with the default config
assert(#ghostCar.queued > 0, 'car of j2 did not spawn')
ghostCar.queued = {}
enabled = false
state(20)
assert(#ghostCar.queued == 0, 'ghost driven during the pause: ' .. tostring(ghostCar.queued[1]))
enabled = true
state(20)
assert(#ghostCar.queued > 0, 'ghost not resumed after the pause')

-- client: the traffic received from the host is drawn in white
core.stop()
core.join('25.0.0.1')
local function fromHost(...) seq = seq + 1 core.handlePacket(packet(seq, ...), '25.0.0.1', 47800) end
fromHost('WELCOME', 2, 'industrial')
fromHost('TRAFFIC', 7, 'etki', 30, 0, 0, 0, 0, 0, 1, 1, 0, 0, 0, 1, 0, 0, 0, 1, 0, clock % 100000, 0)
drawn = {}
core.onDrawOnMinimap(td)
assert(#drawn == 1 and drawn[1].x == 30 and drawn[1].clr[1] == 255 and drawn[1].clr[2] == 255 and drawn[1].clr[3] == 255,
  'traffic not in white')


-- new nickname (Shift+L window): the host renames the client on its HELLO, without a new connection
core.stop()
core.host()
recv('HELLO', 'industrial', 'Guest')
recv('HELLO', 'industrial', 'Buddy')
assert(core.status():find('j2  Buddy', 1, true), 'client nickname not changed: ' .. core.status())

-- collisions: back quickly, but never while overlapping another car
env.getPlayerVehicle = function() return otherCar end
env.getObjectByID = function(id) return id == 50 and ghostCar or id == 70 and otherCar or nil end
env.be.getObjectActive = function() return true end
function otherCar:getPosition() return vec3(otherCarX, 0, 0) end
clock = clock + 10
state(0)
clock = clock + 3
state(0) -- j2's car appears
local function solidCmd() return table.concat(ghostCar.queued, ' '):find('setGhostEnabled(false)', 1, true) end
ghostCar.queued = {}
otherCarX = 1
clock = clock + 5
state(0)
assert(not solidCmd(), 'solid inside another car')
otherCarX = 100
state(0)
assert(solidCmd(), 'not solid once clear of the other car')
-- one repair = two resets 20 ms apart: the copy is repaired once, and solid again after 0.5 s
local repairs = 0
ghostCar.setPosRot = function() repairs = repairs + 1 end
ghostCar.resetBrokenFlexMesh = function() end
local function reset(n)
  recv('STATE', 0, 'etki', 0, 0, 0, 0, 0, 0, 1, 1, 0, 0, 0, 1, 0, 0, 0, 1, n, clock % 100000, 0)
end
clock = clock + 5
reset(1)
clock = clock + 0.02
reset(2)
assert(repairs == 1, 'copy repaired ' .. repairs .. ' times for one repair')
ghostCar.queued = {}
clock = clock + 0.3
reset(2)
assert(not solidCmd(), 'solid before the reset is applied')
clock = clock + 0.25
reset(2)
assert(solidCmd(), 'still not solid 0.57 s after the repair')
clock = clock + 5
reset(3)
assert(repairs == 2, 'a real second repair must be applied')
-- a ping spike does not move the target: latency = lowest of the last pings (last argument of setTarget)
local function lat() return tonumber(ghostCar.queued[#ghostCar.queued]:match(',([%d.]+)%)$')) end
for _, ms in ipairs({40, 40, 600}) do recv('PONG', string.format('%.4f', clock - ms / 1000)) end
clock = clock + 5
reset(3)
assert(math.abs(lat() - 0.02) < 0.002, 'ping spike applied: ' .. tostring(lat()))
for _ = 1, 5 do recv('PONG', string.format('%.4f', clock - 0.2)) end
reset(3)
assert(math.abs(lat() - 0.1) < 0.002, 'lasting ping change ignored: ' .. tostring(lat()))
core.stop()
core.host()
recv('HELLO', 'industrial', 'Buddy')
env.getPlayerVehicle = function() return nil end
env.be.getObjectActive = function() return false end

-- j2 changes car: the copy is replaced in place (same object, like BeamMP), never deleted (client crash
-- on Nov 28 22:12:10 in delete); its ghost settings are redone (new vehicle Lua)
local deleted, replaced = 0, {}
ghostCar.delete = function() deleted = deleted + 1 end
env.core_vehicles.replaceVehicle = function(name, _, veh) replaced[#replaced + 1] = name return veh end
clock = clock + 10
state(10)
clock = clock + 3
state(10) -- CONFIG_WAIT exceeded: etki spawns (default config)
local P = '0,0,0,1,0,0,0,0'
recv('CONFIG', 0, 777, 1, 1, 'covet|' .. P .. ';' .. P .. ';' .. P .. '|')
ghostCar.queued = {}
recv('STATE', 0, 'covet', 10, 0, 0, 0, 0, 0, 1, 1, 0, 0, 0, 1, 0, 0, 0, 1, 0, clock % 100000, 0)
assert(deleted == 0 and replaced[1] == 'covet', 'copy deleted instead of replaced (' .. deleted .. ' delete)')
assert(table.concat(ghostCar.queued, ' '):find('lanmp_remote', 1, true), 'driver not reloaded after the replacement')

-- my car repaired: no more resending of the earlier damage (it broke the copy again on the other PC), read right away
local myCar = setmetatable({queued = {}}, {__index = function() return function() end end}) -- the rest: does nothing
function myCar:getId() return 60 end
function myCar:queueLuaCommand(c) self.queued[#self.queued + 1] = c end
function myCar:getJBeamFilename() return 'etki' end
function myCar:getPosition() return vec3(1, 2, 3) end
function myCar:getVelocity() return vec3(10, 0, 0) end
myCar.color, myCar.colorPalette0, myCar.colorPalette1 = {x = 1, y = 0, z = 0, w = 1}, {x = 0, y = 0, z = 0, w = 1}, {x = 0, y = 0, z = 0, w = 1}
env.extensions = {}
env.createVehiclePaint = function(c) return {baseColor = {c.x, c.y, c.z, c.w}, metallic = 0, roughness = 0, clearcoat = 0, clearcoatRoughness = 0} end
env.serialize = tostring
env.getPlayerVehicle = function() return myCar end
pcall(core.onUpdate) -- 1st frame with this car: "new car", nothing to send again
core.damageReport(60, '6|1:0.950|5')
local function sentDamage()
  for _, d in ipairs(sent) do if d:find('|DAMAGE|', 1, true) then return d end end
end
assert(sentDamage(), 'damage not sent')
-- without a repair, the periodic resend does send it (otherwise the test below would prove nothing)
sent = {}
clock = clock + 3
pcall(core.onUpdate)
assert(sentDamage(), 'no periodic resend of the damage')
sent = {}
core.onVehicleResetted(60)
-- one line per repair in the shared log (sent back to the clients as SLOG), with the damage cleared
local repairLine = table.concat(sent, '\n'):match('REPAIR: [^\n]*')
assert(repairLine == 'REPAIR: my car "etki" repaired (no. 1), damage cleared: 1 deformed beams and 1 broken, at 36 km/h, at (1, 2, 3)',
  tostring(repairLine))
sent, myCar.queued = {}, {}
clock = clock + 3 -- beyond the periodic resend (CONFIG_INTERVAL)
pcall(core.onUpdate) -- the fake game cannot do everything (STATE): only damage and reading matter
assert(not sentDamage(), 'old damage sent again after the repair: ' .. tostring((sentDamage())))
assert(myCar.queued[1] and myCar.queued[1]:find('report(true)', 1, true), 'reading not forced: ' .. tostring(myCar.queued[1]))

-- config received from the network: the game would run it as Lua, only pure data may get through
for _, ok in ipairs({'', 'vehicles/etki/a b.pc', 'base', '{}', '{["parts"]={["a"]="b",["c"]=""},["vars"]={["$x"]=-1.5e-05},["l"]={1,2}}',
    '{["s"]="os.exit() -- [[ \\" ) (",["b"]=true,["n"]=nil,["p"]=vec3(1,-2,3.5)}', '{[1]=1,[2]={false}}', '{["a"]={{1},{2}}}',
    '{["s"]="a\\\nb"}'}) do
  assert(core.safeConfig(ok), 'valid config refused: ' .. ok)
end
for _, bad in ipairs({'{os.exit()}', '{(function() end)()}', '{f{}}', '{f"x"}', '{[[x]]}', '{[=[x]=]}', '{} --', '{a=b}', "{'x'}",
    '{["a"]="x"..f()}', '{"a', '{vec3(os.exit())}', '{("x"):rep(9)}', '{}; os.exit()', '{truex}', '{0xf}', '{["s"]="a\nb"}', '{',
    '{"\\"}', '../x.pc', 'x()', 'f"x"', "f'x'", 'f[[x]]', 'f{}', 'a; b', '{#"a"}', '{e1}', '{1e5x}', '{f\\n{}}', '{"a"}\0'}) do
  assert(not core.safeConfig(bad), 'dangerous config accepted: ' .. bad)
end
-- end to end: the spawn never gets the dangerous text, and the player's markup is removed
clock = clock + 10
recv('CONFIG', 0, 778, 1, 1, 'etki|' .. P .. ';' .. P .. ';' .. P .. '|{os.exit()}')
local spawned
env.core_vehicles.replaceVehicle = function(_, opt, veh) spawned = opt return veh end
recv('STATE', 0, 'etki', 10, 0, 0, 0, 0, 0, 1, 1, 0, 0, 0, 1, 0, 0, 0, 1, 0, clock % 100000, 0)
assert(spawned and spawned.config == nil, 'dangerous config spawned')
recv('HELLO', 'industrial', '<b>x</b>')
assert(not core.status():find('<', 1, true), 'markup kept in the nickname')

-- player list and teleport button (Shift+L window)
core.stop()
local tp, buttons, texts, pressed = {}, {}, {}, nil
local disabled = 0
env.spawn = {safeTeleport = function(...) tp[#tp + 1] = {...} end}
env.quatFromDir = function(d) return d end
nop.BeginTable = function() return true end
nop.Begin = function() return true end
nop.BoolPtr = function(v) return {[0] = v} end
nop.ArrayChar = function(n, s) return require('ffi').new('char[?]', n, s or '') end
nop.BeginDisabled = function(d) disabled = disabled * 2 + (d and 1 or 0) end
nop.EndDisabled = function() disabled = math.floor(disabled / 2) end
nop.TextUnformatted = function(s) texts[#texts + 1] = s end
nop.Button = function(s)
  buttons[s] = disabled == 0
  return s == pressed and disabled == 0
end
-- viewport of the HUD: not tested here
nop.GetMainViewport = function() return {Pos = {x = 0, y = 0}, Size = {x = 1, y = 1}} end
nop.ImVec2 = function(x, y) return {x = x, y = y} end
env.jsonReadFile = function() return {} end
env.rawset = function() end
core.onExtensionLoaded()
local function draw(press)
  pressed, buttons, texts = press, {}, {}
  pcall(core.onUpdate) -- the window is drawn first; the fake game cannot do the rest
end
core.host()
core.toggleConnectUi()
clock = clock + 10
recv('HELLO', 'industrial', 'Buddy')
local J2 = 'Teleport###lanmpTp2'
draw()
assert(buttons[J2] == false, 'button enabled without a position')
assert(buttons['Teleport###lanmpTp1'] == nil, 'teleport button on myself')
recv('STATE', 0, 'etki', 101, 2, 3, 0, 0, 0, 1, 1, 0, 0, 1, 0, 0, 0, 0, 1, 0, clock % 100000, 0)
recv('PING', '1', 'industrial')
-- the roster is refreshed every second
clock = clock + 1.1
draw()
draw()
assert(buttons[J2] == true, 'button not enabled: ' .. table.concat(texts, ' / '))
assert(table.concat(texts, '/'):find('j2  Buddy', 1, true) and table.concat(texts, '/'):find('100 m', 1, true), table.concat(texts, '/'))
draw(J2)
assert(#tp == 1 and tp[1][1] == myCar and tp[1][2].x == 94 and tp[1][6] == false and tp[1][8] == false, 'wrong teleport')
draw(J2)
assert(#tp == 1, 'double click teleported twice')
clock = clock + 1.1
assert(core.teleportTo(1) == false and core.teleportTo(3) == false and core.teleportTo('x') == false and #tp == 1, 'invalid target accepted')
clock = clock + 2
assert(core.teleportTo(2) == false, 'stale position accepted')
-- j2 changes map, then comes back to an unknown one (hostile text cleaned)
state(101)
recv('PING', '1', 'utah')
clock = clock + 1.1
draw()
draw()
assert(buttons[J2] == false and table.concat(texts, '/'):find('other map', 1, true), 'other map accepted')
assert(core.teleportTo(2) == false and #tp == 1, 'teleported to another map')
-- client side: maps of PLAYERS; a host older than 1.0.4 does not send them
core.stop()
core.join('25.0.0.1')
fromHost('WELCOME', 2, 'industrial')
local function hostState() fromHost('STATE', 1, 'etki', 101, 2, 3, 0, 0, 0, 1, 1, 0, 0, 0, 0, 1, 0, 1, 0, 0, clock % 100000, 0) end
clock = clock + 5
hostState()
fromHost('PLAYERS', '1:0:Host;2:20:Me')
assert(core.teleportTo(1) == false, 'unknown map accepted')
fromHost('PLAYERS', '1:0:Host;2:20:Me', '1=industrial;2=industrial;9=x;bad')
assert(core.teleportTo(1) == true and #tp == 2, 'client not teleported')
-- host car on its nose: direction flattened, finite position
assert(tp[2][2].x == 101 and tp[2][2].y == -5, 'wrong place behind a car on its nose')
core.stop()
clock = clock + 5
assert(core.teleportTo(1) == false, 'teleported while offline')

print('test_minimap: OK')
