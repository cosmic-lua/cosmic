local type Mounts = require("internal.cosmic.mounts")
local Packed = require("internal.cosmic.packed")
local Reach = require("internal.cosmic.reach")

--- Returns what gives the directory `base` of the files that `served` names.
local function mounts(served: {string}, base: string): {string}
  local reach: Mounts.Reach = { paths = {}, mounts = {} }
  Reach.served(reach, Packed.pack(served), base)
  return reach.mounts
end

local function gives(got: {string}, wanted: {string})
  assert(table.concat(got, "|") == table.concat(wanted, "|"), table.concat(got, "|"))
end

local function test_a_mount_is_the_address_and_the_directory_that_the_program_finds()
  gives(mounts({ "unix", "/srv/a.sock", "0", "0", "" }, "/"), { "unix:/srv/a.sock\n/" })
  gives(mounts({ "unix", "/srv/a.sock", "0", "0", "year//2027/" }, "/notes"), { "unix:/srv/a.sock\n/year/2027/notes" })
  gives(mounts({ "tcp", "127.0.0.1", "564", "7", "" }, "/b"), { "tcp:127.0.0.1:564\n/b" })
  gives(mounts({ "tcp", "::1", "564", "7", "" }, "/"), { "tcp:[::1]:564\n/" })
  gives(mounts({ "url", "TCP://notes.example:564", "0", "0", "b" }, "/"), { "tcp:notes.example:564\n/b" })
  gives(mounts({ "url", "tcp://[::1]:564", "0", "0", "" }, "/"), { "tcp:[::1]:564\n/" })
  gives(mounts({ "volume", Packed.pack({ "tcp", "127.0.0.1", "564", "7", "" }) }, "/b"), { "tcp:127.0.0.1:564\n/b" })
  gives(mounts({ "url", "wss://notes.example/files?key=1", "0", "0", "" }, "/b"), { "wss://notes.example/files?key=1\n/b" })
end

local function test_a_folder_of_services_gives_each_or_the_one_that_is_bound()
  gives(mounts({ "services", "/srv" }, "/"), { "unix:/srv\n/" })
  gives(mounts({ "services", "/srv" }, "/notes/year"), { "unix:/srv/notes.sock\n/year", "unix:/srv/notes\n/year" })
  gives(mounts({ "services", "/srv" }, "/notes"), { "unix:/srv/notes.sock\n/", "unix:/srv/notes\n/" })
end

local function test_the_policy_names_all_that_is_reached()
  local text = assert(Reach.text({ paths = { { path = "/a", letters = "rwxc" } }, mounts = { "tcp:a:1\n/" } }))
  assert(text == '{"calls":["fork","fattr"],"caps":[],"connect":[],"mounts":["tcp:a:1\\u000a/"],"paths":[{"letters":"rwxc","path":"/a"}]}', text)
  -- One that has nothing mounted is held all the same.
  assert(assert(Reach.text({ paths = {}, mounts = {} })):find('"mounts":[]', 1, true) ~= nil)
end
