-- luacheck: run by build.sh (and by hand: luacheck .)
-- BeamNG ships LuaJIT 2.1; the game globals come from BeamNG.drive/lua (common/, ge/, vehicle/)
std = "luajit"
codes = true
max_line_length = false -- the mod has long comments and single-line format() calls
exclude_files = {"*.zip"}

-- shared by GE and vehicle Lua (lua/common/utils.lua, mathlib)
read_globals = {
  "log", "dump", "vec3", "quat", "split", "serialize", "deserialize", "deepcopy",
  "tableSize", "tableSizeC", "jsonReadFile", "jsonWriteFile", "jsonEncode", "jsonDecode",
  "extensions", "settings",
}

-- game Lua (GE)
files["mod/lua/ge"] = {
  read_globals = {
    "be", "Engine", "FS", "getPlayerVehicle", "getObjectByID", "overlapsOBB_OBB", "getCurrentLevelIdentifier",
    "ui_message", "ui_imgui", "createVehiclePaint", "setExtensionUnloadMode", "guihooks",
    "core_vehicles", "core_vehicleBridge", "core_camera", "gameplay_traffic", "gameplay_parking", "color",
    "ui_apps_minimap_utils", "ui_apps_minimap_minimap", "_tr",
    "lanmp_core", "spawn", "quatFromDir",
  },
}
files["mod/scripts"] = {read_globals = {"setExtensionUnloadMode"}}

-- vehicle Lua
files["mod/lua/vehicle"] = {
  read_globals = {"v", "obj", "input", "electrics", "controller", "thrusters", "guihooks", "recovery"},
}
