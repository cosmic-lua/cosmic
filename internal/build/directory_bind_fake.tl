--- The child of cosmic/directory_bind_test.tl, a main for [`Fake.build`], because a new root holds for the rest of a process. Each
--- word is a step: "bind", "join" (a bind after "b" or "a", with "c" or not), "unmount", "link", "dirs" (the directories in
--- one), "watch" (waits for what a line of the shell changes), "cd", "cwd", "ls", "cat", "put", "save" (a new
--- file, synced), "mkdir", "real", "new" (renames to a new name), "volume" (mounts a database at a directory, and serves it to who this program starts), "memory" (mounts a volume in memory), "keep" (opens a database and writes a row), "row" (writes one more to
--- it and prints how many there are), "serve" (serves files at a directory), "asked" (prints which
--- of its names were asked for, and how often), "start" (starts the program that is named), "held"
--- (starts `pwd` in a directory, under a policy that gives the second one), "move", "remove" and "clear" (rename, rmdir and remove a tree), "become"
--- (is replaced by this program) and "run" (starts this program). The last two hand it the rest of the words. A step that is
--- refused prints why.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Directory = require("cosmic.directory")
local Fs = require("cosmic.fs")
local Poll = require("cosmic.poll")
local Proc = require("cosmic.proc")
local Sqlite = require("cosmic.sqlite")
local sys = require("cosmic.sys")
local Volume = require("cosmic.volume")
local volume_server = require("internal.cosmic.volume_server")
local Watch = require("cosmic.watch")

--- What stays open until the end.
local volumes: mut {Volume.Open} = {}
local servers: mut {volume_server.Served} = {}
local folders: mut {Directory.Served} = {}
local database: Sqlite.Handle? = nil
--- How often each name was asked for in what "serve" serves.
local asked: mut {string: integer} = {}

local function own(words: {string}, from: integer): {string}
  local argv: mut {string} = { assert(Proc.executable()) }
  for i = from, #words do
    argv[#argv + 1] = words[i]!
  end
  return argv
end

local function steps(words: {string})
  local at = 1
  local function word(): string
    at = at + 1
    return words[at - 1] or error("a word is missing")
  end
  while at <= #words do
    local step = word()
    if step == "bind" then
      local old = word()
      local done, why = Directory.bind(old, word())
      if done == nil then print(tostring(why)) end
    elseif step == "join" then
      local how = word()
      local old = word()
      local done, why = Directory.bind(old, word(), {
        order = if how:find("b") ~= nil then "before" else "after" end, creates = how:find("c") ~= nil,
      })
      if done == nil then print(tostring(why)) end
    elseif step == "link" then
      local target = word()
      local done, why = Fs.symlink(target, word())
      if done == nil then print(tostring(why)) end
    elseif step == "dirs" then
      local found, why = sys.linked_names(word())
      local dirs = if found ~= nil then table.move(found.dirs, 1, #found.dirs, 1, {}) else { why } end
      table.sort(dirs)
      print(table.concat(dirs, " "))
    elseif step == "watch" then
      -- What it watches, then what makes the change, by the system's own name.
      local watch <close> = assert(Watch.open({ word() }))
      assert(Child.run({ "/bin/sh", "-c", word() }, { timeout_ns = Clock.seconds(30) }))
      local changed, why = watch:wait(Clock.seconds(20))
      print(if changed ~= nil then "changed" else tostring(why) end)
    elseif step == "unmount" then
      local done, why = Directory.unmount(word())
      if done == nil then print(tostring(why)) end
    elseif step == "cd" then
      local done, why = sys.chdir(word())
      if not done then print(why) end
    elseif step == "cwd" then
      print(assert(sys.getcwd()))
    elseif step == "ls" then
      local names, why = Fs.list(word())
      print(if names ~= nil then table.concat(names, " ") else tostring(why) end)
    elseif step == "cat" then
      local text, why = Fs.read(word())
      print(text or tostring(why))
    elseif step == "put" then
      local path = word()
      local done, why = Fs.write(path, word())
      if done == nil then print(tostring(why)) end
    elseif step == "save" then
      local path = word()
      local done, why = Fs.write_new(path, word())
      if done == nil then print(tostring(why)) end
    elseif step == "mkdir" then
      local done, why = Fs.mkdirs(word())
      if done == nil then print(tostring(why)) end
    elseif step == "real" then
      local path, why = sys.realpath(word())
      print(path or why)
    elseif step == "volume" then
      local volume = assert(Volume.open(word()))
      volumes[#volumes + 1] = volume
      local done, why = volume:mount(word())
      if done == nil then print(tostring(why)) end
      local server = assert(volume_server.serve(volume.files))
      servers[#servers + 1] = server
    elseif step == "memory" then
      local volume = assert(Volume.memory())
      volumes[#volumes + 1] = volume
      local done, why = volume:mount(word())
      if done == nil then print(tostring(why)) end
    elseif step == "keep" then
      local db = assert(Sqlite.open(word(), { writable = true }))
      assert(db:exec("PRAGMA journal_mode = TRUNCATE; CREATE TABLE IF NOT EXISTS t (x); INSERT INTO t VALUES (1)"))
      database = db
    elseif step == "row" then
      local done, why = database!:exec("INSERT INTO t VALUES (2)")
      local rows = 0
      for _, _ in ipairs(assert(database!:rows("SELECT x FROM t"))) do
        rows = rows + 1
      end
      print(if done == nil then tostring(why) else tostring(rows) end)
    elseif step == "serve" then
      local folder = assert(Directory.serve(word(), function(path: string): Directory.File?
        asked[path] = (asked[path] or 0) + 1
        if path == "" then return { names = function(): {string} return { "body", "sub" } end } end
        if path == "sub" then return { names = function(): {string} return { "deep" } end } end
        if path == "body" or path == "sub/deep" then
          return { read = function(): string return "served " .. path end }
        end
        return nil
      end))
      folders[#folders + 1] = folder
    elseif step == "asked" then
      local names: mut {string} = {}
      for name, times in pairs(asked) do
        if name ~= "" then names[#names + 1] = name .. " " .. tostring(times) end
      end
      table.sort(names)
      print(table.concat(names, ", "))
      asked = {}
    elseif step == "start" then
      local ran, why = Child.run({ word() }, { stdout = "capture", timeout_ns = Clock.seconds(30) })
      print(if ran ~= nil then ran.stdout else tostring(why) end)
    elseif step == "held" then
      local cwd = word()
      local ran, why = Child.run({ "/bin/pwd" }, {
        cwd = cwd, policy = { grants = { { profile = "system" }, { path = word(), letters = "r" } } }, stdout = "capture", timeout_ns = Clock.seconds(30),
      })
      print(if ran ~= nil then (ran.stdout!:gsub("\n", "")) else tostring(why) end)
    elseif step == "move" then
      local from = word()
      local done, why = Fs.rename(from, word())
      if done == nil then print(tostring(why)) end
    elseif step == "new" then
      local from = word()
      local done, why = sys.rename_new(from, word())
      if not done then print(why) end
    elseif step == "remove" then
      local done, why = sys.rmdir(word())
      if not done then print(why) end
    elseif step == "clear" then
      local done, why = Fs.remove_tree(word())
      if done == nil then print(tostring(why)) end
    elseif step == "become" then
      assert(Fs.stdout:sync())
      error(tostring(Proc.exec(own(words, at))))
    elseif step == "run" then
      assert(Fs.stdout:sync())
      local ran = assert(Child.run(own(words, at), { stdin = "null", timeout_ns = Clock.seconds(30) }))
      assert(ran.ok)
      break
    else
      error("no such step: " .. step)
    end
  end
end

local function main(words: {string}): integer
  Poll.run(function()
    steps(words)
    for _, folder in ipairs(folders) do
      folder:close()
    end
    for _, server in ipairs(servers) do
      server:close()
    end
  end)
  return 0
end

return main
