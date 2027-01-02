-- luacheck configuration for this flake's Lua sources (currently just the
-- Hammerspoon config under modules/home-manager/config-files). It is read
-- by the lua-config fixture in flake.nix, which runs luacheck from this
-- directory.
--
-- Formatting is not luacheck's job: stylua owns it (the lua FORMAT profile in
-- nix/scripts' agent-format), and stylua.toml alongside this file is what
-- stylua reads here (indent_type = "Spaces", indent_width = 2,
-- column_width = 120), so its built-in defaults do not apply. max_line_length
-- restates that same 120 only to pin the two tools to the same number, so
-- neither can start flagging what the other deliberately produces.
std = "lua54"
max_line_length = 120

-- Hammerspoon scripts run inside the Hammerspoon application, which injects
-- every API entry point under the `hs` global. It is a real runtime global that
-- luacheck cannot see, and it is only ever read (`hs.autoLaunch(...)`,
-- `hs.eventtap.new(...)`, ...), never assigned.
files["modules/home-manager/config-files/hammerspoon-init.lua"] = {
  read_globals = { "hs" },
}
