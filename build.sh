#!/usr/bin/env bash
# Builds the mod zip and copies it to the game's mods folder if it exists on this PC.
set -euo pipefail
cd "$(dirname "$0")"

VERSION=1.0.3
GAME_VERSION=0.40.6 # BeamNG.drive version the mod is made for
ZIP="lanmp_${VERSION}_beamng_${GAME_VERSION}.zip"
MODS_DIR="${MODS_DIR:-$HOME/.local/share/BeamNG/BeamNG.drive/current/mods}"

# syntax check with LuaJIT (BeamNG's Lua): no zip if a file is broken
if command -v luajit >/dev/null; then
  for f in $(find mod -name '*.lua'); do
    F="$f" luajit -e 'local f,e=loadfile(os.getenv("F")) if not f then print(e) os.exit(1) end'
  done
  luajit test_damage.lua
  # the minimap test loads the real minimap layers from the game's Lua sources
  if [ -d ../BeamNG.drive/lua ]; then
    luajit test_minimap.lua
  else
    echo "../BeamNG.drive/lua not found: minimap test skipped"
  fi
  luajit test_locales.lua
  echo "Lua syntax and tests: OK"
else
  echo "luajit not found: syntax and tests not checked"
fi
# globals (W11x): missing "local", typo in a name, game global missing from .luacheckrc.
# The other warnings (luacheck ., lua-language-server --check .) do not block the zip.
if command -v luacheck >/dev/null; then
  luacheck . -q --no-color --only 11 # path first: --only swallows what follows it
  echo "Globals: OK"
else
  echo "luacheck not found: globals not checked"
fi

rm -f "$ZIP"
(cd mod && zip -qr "../$ZIP" lua scripts settings locales)
zip -q "$ZIP" LICENSE NOTICE.md # the bCDDL requires a copy of the license with the source code
echo "Created: $(pwd)/$ZIP"

if [ -d "$MODS_DIR" ]; then
  cp "$ZIP" "$MODS_DIR/"
  echo "Copied to: $MODS_DIR"
  for old in "$MODS_DIR"/lanmp*.zip; do
    [ "$(basename "$old")" = "$ZIP" ] || echo "WARNING: remove the other version, the game would load both: $old"
  done
else
  echo "Mods folder not found: $MODS_DIR"
  echo "Copy $ZIP by hand to the gaming PC, or run again with MODS_DIR=/path/to/mods ./build.sh"
fi
