--- The pieces of a policy start that need no sandbox: how a `nest` start
--- takes the database descriptor off the start, and how its root binds a
--- held file from that descriptor.

local Hold = require("cosmic.child.hold")
local Proc = require("cosmic.proc")
local Rules = require("cosmic.sandbox")

--- A `nest` start hands no database descriptor and names none: the start
--- without it holds no fd 253 and no COSMIC_PORTABLE_DATABASE_FD, keeps
--- every other descriptor and variable, and gives back the one it took,
--- which its root binds the database from.
local function test_a_nest_start_takes_the_database_descriptor_off_the_start()
  local found: Proc.Relaunch = { argv = { "/core", "--database", "/db" },
    env = { COSMIC_PORTABLE_DATABASE_FD = "253", OTHER = "kept" }, fds = { [253] = 9, [254] = 10 } }
  local stripped, handed = Hold.without_database_fd(found)
  assert(handed == 9, tostring(handed))
  assert(stripped.fds[253] == nil and stripped.fds[254] == 10)
  assert(stripped.env["COSMIC_PORTABLE_DATABASE_FD"] == nil and stripped.env["OTHER"] == "kept")
  assert(found.fds[253] == 9, "the start given is left as it was")
  local none, none_handed = Hold.without_database_fd({ argv = { "/core", "--database", "/db" }, env = {}, fds = {} })
  assert(none_handed == nil and next(none.fds) == nil)
end

--- A grant of a file this process holds open, at its own name, is bound
--- from the descriptor; a grant with `from`, or of another file, by path.
local function test_a_root_binds_a_held_file_from_its_descriptor(tmp: string)
  local merged: Rules.Policy = { grants = {
    { path = tmp .. "/db", letters = "r" },
    { path = tmp .. "/other", letters = "r" },
    { path = tmp .. "/shown", from = tmp .. "/db", letters = "r" },
  } }
  local root = assert(Hold.root_of(merged, tmp, {}, true, false, { [tmp .. "/db"] = 7 }))
  local by: mut {string:integer} = {}
  for _, bind in ipairs(assert(root.binds)) do
    if bind.fd ~= nil then by[bind.at or bind.path] = bind.fd end
  end
  assert(by[tmp .. "/db"] == 7)
  assert(by[tmp .. "/other"] == nil and by[tmp .. "/shown"] == nil)
end
