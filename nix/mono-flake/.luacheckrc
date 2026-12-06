-- luacheck configuration for this flake's Lua sources (currently just the
-- Hammerspoon config under home-manager/config-files). It is read by the
-- lua-config fixture in flake.nix, which runs luacheck from this directory.
--
-- Formatting is not luacheck's job: stylua owns it (the lua FORMAT profile in
-- nix/scripts' agent-format), and this repo has no stylua.toml, so stylua's
-- defaults apply. max_line_length is spelled out only to pin the two tools to
-- the same number -- luacheck's default matches stylua's 120 anyway -- so
-- neither can start flagging what the other deliberately produces.
std = "lua54"
max_line_length = 120

-- Hammerspoon scripts run inside the Hammerspoon application, which injects
-- every API entry point under the `hs` global. It is a real runtime global that
-- luacheck cannot see, and it is only ever read (`hs.autoLaunch(...)`,
-- `hs.eventtap.new(...)`, ...), never assigned.
files["home-manager/config-files/hammerspoon-init.lua"] = {
  read_globals = { "hs" },
}
