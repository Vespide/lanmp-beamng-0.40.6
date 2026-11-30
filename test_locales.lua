-- This Source Code Form is subject to the terms of the bCDDL, v. 1.1.
-- If a copy of the bCDDL was not distributed with this
-- file, You can obtain one at http://beamng.com/bCDDL-1.1.txt
-- Contributor: Vespide (https://github.com/Vespide), 2026

-- Off-game test of the translations: luajit test_locales.lua (from the repository root)
-- Every key used in the code exists in all languages, with as many %s as the English text (string.format).

local DIR = 'mod/locales/translations/'
local LANGS = {'de_DE', 'en-US', 'es_419', 'es_ES', 'fr_FR', 'ja_JP', 'ko_KR', 'pl_PL', 'pt_BR', 'pt_PT', 'ru_RU',
  'zh_Hans', 'zh_Hant'} -- those of the game (BeamNG.drive/locales/translations)

local function read(path)
  local f = assert(io.open(path, 'rb'), 'missing: ' .. path)
  local s = f:read('*a')
  f:close()
  return s
end

-- flat JSON {"key": "text", ...}: enough to read the generated files, not a real parser
local function readFlatJson(path)
  local s, t, i = read(path), {}, 1
  local function str()
    i = assert(s:find('"', i, true), 'quote expected') + 1
    local out = {}
    while true do
      local c = s:sub(i, i)
      assert(c ~= '', 'unterminated text in ' .. path)
      if c == '"' then i = i + 1 return table.concat(out) end
      if c == '\\' then
        local e = s:sub(i + 1, i + 1)
        out[#out + 1] = ({n = '\n', t = '\t', ['"'] = '"', ['\\'] = '\\', ['/'] = '/'})[e] or assert(nil, 'escape \\' .. e)
        i = i + 2
      else
        out[#out + 1], i = c, i + 1
      end
    end
  end
  while s:find('"', i, true) do
    local k = str()
    i = assert(s:find(':', i, true)) + 1
    t[k] = str()
  end
  return t
end

-- keys used by the code (without the "lanmp." prefix)
local used = {}
local core, traffic = read('mod/lua/ge/extensions/lanmp/core.lua'), read('mod/lua/ge/extensions/lanmp/agentTraffic.lua')
for _, pat in ipairs({"%f[%w_]T%('([%w%.]+)'", "%f[%w_]tr%('([%w%.]+)'", "notify%('([%w%.]+)'",
    "startReconnect%(p, '([%w%.]+)'", "dropPeer%(key, '([%w%.]+)'", "EN%('([%w%.]+)'", "return nil, '(tp%.%w+)'"}) do
  for k in core:gmatch(pat) do used[k] = true end
end
for _, pat in ipairs({'%f[%w_]T%("(%w+)"', '{"(%w+)", "', 'warnKey="(%w+)"'}) do
  for k in traffic:gmatch(pat) do used['traffic.' .. k] = true end
end
for k in read('mod/lua/ge/extensions/core/input/actions/input_actions_lanmp.json'):gmatch('"lanmp%.([%w%.]+)"') do used[k] = true end
local n = 0
for _ in pairs(used) do n = n + 1 end
assert(n > 80, 'keys found in the code: ' .. n .. ' (patterns outdated?)')

local function countS(s) local _, c = s:gsub('%%s', '') return c end
local ref = readFlatJson(DIR .. 'en-US/lanmp.translation.json')
for k in pairs(used) do assert(ref['lanmp.' .. k], 'en-US: missing key lanmp.' .. k) end
for _, lang in ipairs(LANGS) do
  local t = readFlatJson(DIR .. lang .. '/lanmp.translation.json')
  for k, v in pairs(ref) do
    assert(t[k], lang .. ' : missing key ' .. k)
    assert(countS(t[k]) == countS(v), lang .. ' : different number of %s for ' .. k)
    local _, pct = t[k]:gsub('%%', '')
    assert(pct == countS(t[k]), lang .. ' : lone % (string.format crashes) in ' .. k)
  end
  for k in pairs(t) do assert(ref[k], lang .. ' : extra key ' .. k) end
end

print(string.format('test_locales: OK (%d keys, %d languages)', n, #LANGS))
