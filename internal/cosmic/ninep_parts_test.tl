--- A connection that has only parts of a server's files.

local Clock = require("cosmic.clock")
local Directory = require("cosmic.directory")
local Fs = require("cosmic.fs")
local Net = require("cosmic.net")
local ninep = require("internal.cosmic.ninep")
local ninep_parts = require("internal.cosmic.ninep_parts")
local Poll = require("cosmic.poll")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")

Test.policy{ loopback = { "127.0.0.1" } }

--- Passes on all that `from` reads.
local function pumps(from: Net.Conn, to: Net.Conn)
  while true do
    local data = from:read()
    if not (data is string) or to:write(data) == nil then break end
  end
  local _, _ = to:close()
end

--- Runs `does` in a task of [`Poll.run`] with a path where another program would have the files of `at`, each connection
--- limited by `limits` in turn, and with the address of the whole.
local function limited(tmp: string, at: Directory.At, limits: {{string}}, does: function(string, Net.Address))
  Poll.run(function()
    local server <close> = assert(Directory.listen(Net.tcp("127.0.0.1", 0), at))
    local whole = server.server!.listener.address
    local between = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
    local accepts = Poll.spawn(function()
      while true do
        local near = between:accept()
        if near == nil then return end
        local far = assert(Net.connect(whole))
        for _, parts in ipairs(limits) do
          assert(far:write(ninep_parts.limit(parts)))
        end
        local _ = Poll.spawn(function() pumps(near, far) end)
        local _ = Poll.spawn(function() pumps(far, near) end)
      end
    end)
    do
      local _mount <close> = assert(Directory.mount(tmp .. "/some", between.address))
      does(tmp .. "/some", whole)
    end
    accepts:cancel()
    assert(between:close())
  end)
end

--- Serves `top`, `logs/a`, `logs/b/c` and `keys/k`, and adds to `done` what changes.
local function tree(done: mut {string}): Directory.At
  local names: {string: {string}} = { [""] = { "top", "logs", "keys" }, logs = { "a", "b" }, ["logs/b"] = { "c" }, keys = { "k" } }
  local files: {string: boolean} = { top = true, ["logs/a"] = true, ["logs/b/c"] = true, ["keys/k"] = true }
  return function(path: string): Directory.File?
    local inside = names[path]
    if inside ~= nil then
      return {
        names = function(): {string} return inside end,
        make = function(name: string): true
          done[#done + 1] = "make " .. path .. "/" .. name
          return true
        end,
        remove = function(name: string): true
          done[#done + 1] = "remove " .. path .. "/" .. name
          return true
        end,
        move = function(from: string, name: string): true
          done[#done + 1] = "move " .. from .. " " .. path .. "/" .. name
          return true
        end,
      }
    elseif files[path] == true then
      return {
        read = function(): string return "in " .. path end,
        write = function(data: string): true
          done[#done + 1] = "write " .. path .. " " .. data
          return true
        end,
      }
    end
    return nil
  end
end

local function list(path: string): string
  local names: mut {string} = {}
  for name in pairs(assert(sys.readdir(path))) do
    names[#names + 1] = name
  end
  table.sort(names)
  return table.concat(names, " ")
end

local function test_a_connection_has_only_its_parts(tmp: string)
  local done: mut {string} = {}
  limited(tmp, tree(done), { { "/logs/b", "/top" } }, function(at: string, _: Net.Address)
    assert(list(at) == "logs top" and list(at .. "/logs") == "b" and list(at .. "/logs/b") == "c")
    assert(assert(Fs.read(at .. "/top")) == "in top" and assert(Fs.read(at .. "/logs/b/c")) == "in logs/b/c")
    for _, path in ipairs({ "/keys", "/keys/k", "/logs/a", "/logs/b/../a", "/logs/bb" }) do
      local _, _, errno = sys.stat(at .. path)
      assert(errno == sys.ENOENT, path)
      local _, _, unopened = sys.open(at .. path, sys.O_RDONLY)
      assert(unopened == sys.ENOENT, path)
    end
    local _, _, unwritten = sys.open(at .. "/keys/k", sys.O_WRONLY)
    assert(unwritten == sys.ENOENT)
    -- A part stays where it is, and what is above it is only the way there.
    -- The server here makes nothing, so what is then looked for is not there.
    local _, _, _ = sys.mkdir(at .. "/logs/b/new")
    assert(sys.rename(at .. "/logs/b/c", at .. "/logs/b/d"))
    local made, _, _ = sys.mkdir(at .. "/logs/new")
    local removed, _, _ = sys.rmdir(at .. "/logs/b")
    local unlinked, _, _ = sys.unlink(at .. "/top")
    local out, _, _ = sys.rename(at .. "/logs/b/c", at .. "/logs/c")
    local moved, _, _ = sys.rename(at .. "/logs/b", at .. "/logs/e")
    assert(not made and not removed and not unlinked and not out and not moved)
    assert(table.concat(done, ", ") == "make logs/b/new, move logs/b/c logs/b/d", table.concat(done, ", "))
  end)
end

local function test_a_later_limit_only_takes_more_away(tmp: string)
  limited(tmp, tree({}), { { "/logs" }, { "/logs/b", "/keys" } }, function(at: string, _: Net.Address)
    assert(list(at) == "logs" and list(at .. "/logs") == "b")
    local _, _, errno = sys.stat(at .. "/keys")
    assert(errno == sys.ENOENT)
  end)
end

--- Nothing is given by mistake: not by a limit to nothing, by one that comes late, or by one that never ends.
local function test_a_limit_that_is_wrong_gives_nothing(tmp: string)
  limited(tmp, tree({}), { {} }, function(at: string, whole: Net.Address)
    local _, _, errno = sys.stat(at .. "/top")
    assert(errno == sys.ENOENT)
    local version = ninep.encode(ninep.Tversion, ninep.NOTAG, { ninep.MSIZE, ninep.VERSION })
    local long = ninep_parts.limit({ "/top" }):sub(1, 8) .. "\xff\xff\xff\xff"
    for _, sent in ipairs({ version .. ninep_parts.limit({ "/top" }), long }) do
      local conn <close> = assert(Net.connect(whole, { timeout_ns = Clock.seconds(30) }))
      assert(conn:write(sent))
      -- It is closed, after the reply to the version.
      while true do
        local data, why = conn:read()
        assert(data ~= nil or why!.kind ~= "timeout")
        if not (data is string) then break end
      end
    end
  end)
end
