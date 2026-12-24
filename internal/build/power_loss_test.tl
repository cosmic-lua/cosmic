--- What is left of the files cosmic keeps after a loss of power at any moment ([`internal.build.disk_fixture`]): a
--- store that said it kept a thing has it, and one that did not say so still opens. `FUZZ_SEED` and `FUZZ_ITERS` pick
--- the moments and what the disk held on to (cosmic/fuzz.tl).

local Acme = require("cosmic.acme")
local Disk = require("internal.build.disk_fixture")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Fuzz = require("cosmic.fuzz")
local Git = require("cosmic.git")
local Store = require("cosmic.tailnet.store")
local type Http = require("cosmic.http")
local Rand = require("cosmic.rand")
local git_fixture = require("internal.build.git_fixture")

--- The bytes a loss of power draws from: 0 keeps the most.
local function gen(src: Fuzz.Source): string
  return Fuzz.bytes(src, 60)
end

local runs = 0

--- Runs `work` on a disk under `tmp`, which tells `kept` each time it is sure of something, then takes the power at a
--- change drawn from `input`: `check` is given the directory left and how often `kept` was told by then.
local function lose(tmp: string, input: string, before: function(string), work: function(string, function()),
                    check: function(string, integer): boolean, string): boolean, string
  runs = runs + 1
  local live, left = ("%s/live%d"):format(tmp, runs), ("%s/left%d"):format(tmp, runs)
  assert(Fs.mkdirs(live))
  before(live)
  local draws = Disk.draws(input)
  local disk <close> = Disk.record(live)
  local sure: mut {integer} = {}
  work(live, function()
    local at = disk:count()
    sure[#sure + 1] = at
  end)
  local last = disk:count() - draws:int(0, disk:count())
  disk:after_power_loss(left, last, draws)
  disk:close()
  local told = 0
  for _, at in ipairs(sure) do
    if at <= last then told = told + 1 end
  end
  local ok, why = check(left, told)
  assert(Fs.remove_tree(live))
  assert(Fs.remove_tree(left))
  return ok, why
end

local function fuzz_tailnet_store(tmp: string): Fuzz.Target
  return Fuzz.target({
    name = "tailnet store power loss", gen = gen,
    check = function(input: string): boolean, string
      return lose(tmp, input, function(_live: string) end, function(live: string, kept: function())
        local store = Store.dir(live .. "/tailnet")
        for i = 1, 3 do
          assert(store:write("machine", ("key %d"):format(i)))
          kept()
        end
      end, function(left: string, told: integer): boolean, string
        local value, why = Store.dir(left .. "/tailnet"):read("machine")
        if value == nil then return false, tostring(why) end
        if value == false then return told == 0, "lost after " .. tostring(told) end
        return tonumber(value:sub(5))! >= told, value .. " after " .. tostring(told)
      end)
    end,
  })
end

local PERSON <const>: Git.Person = { name = "A", email = "a@b", time = 1700000000, tz = "+0000" }

local function fuzz_git_commit(tmp: string): Fuzz.Target
  return Fuzz.target({
    name = "git commit power loss", gen = gen,
    cost = 5,
    check = function(input: string): boolean, string
      return lose(tmp, input, function(live: string)
        git_fixture.empty(live)
      end, function(live: string, kept: function())
        local repo = assert(Git.open(live))
        for i = 1, 3 do
          assert(Fs.write(live .. "/f", ("text %d\n"):format(i)))
          assert(repo:add({ "f" }))
          assert(repo:commit({ message = tostring(i), author = PERSON, committer = PERSON }))
          kept()
        end
      end, function(left: string, told: integer): boolean, string
        local repo, why = Git.open(left)
        if repo == nil then return false, "open: " .. tostring(why) end
        local head, why2 = repo:head()
        if head == nil then return false, "head: " .. tostring(why2) end
        if head == false then return told == 0, "no head after " .. tostring(told) end
        local log, why3 = repo:log()
        if log == nil then return false, "log: " .. tostring(why3) end
        local files, why4 = repo:files("HEAD")
        if files == nil then return false, "files: " .. tostring(why4) end
        local blob, why5 = repo:read(files["f"]!.oid)
        if blob == nil then return false, "blob: " .. tostring(why5) end
        return #log >= told, ("%d commits after %d"):format(#log, told)
      end)
    end,
  })
end

--- An `add` of enough files, in directories enough, that their blobs go in one pack and their trees in another: each
--- object the index or a commit names is in the store.
local function fuzz_git_large_add(tmp: string): Fuzz.Target
  return Fuzz.target({
    cost = 5, name = "git large add power loss", gen = gen,
    check = function(input: string): boolean, string
      return lose(tmp, input, function(live: string)
        git_fixture.empty(live)
        for i = 1, 33 do
          assert(Fs.mkdirs(("%s/d%d"):format(live, i)))
        end
      end, function(live: string, kept: function())
        local repo = assert(Git.open(live))
        local names: mut {string} = {}
        for i = 1, 33 do
          names[i] = ("d%d/f"):format(i)
          assert(Fs.write(live .. "/" .. names[i]!, ("text %d\n"):format(i)))
        end
        assert(repo:add(names))
        kept()
        assert(repo:commit({ message = "all", author = PERSON, committer = PERSON }))
        kept()
      end, function(left: string, told: integer): boolean, string
        local repo, why = Git.open(left)
        if repo == nil then return false, "open: " .. tostring(why) end
        local log, why2 = repo:log()
        if log == nil then
          if told >= 2 then return false, "log: " .. tostring(why2) end
          log = {}
        end
        if #log < told // 2 then return false, ("%d commits after %d"):format(#log, told) end
        for _, commit in ipairs(log) do
          local files, why3 = repo:files(commit.oid)
          if files == nil then return false, "files: " .. tostring(why3) end
          for name, file in pairs(files) do
            if repo:read(file.oid) == nil then return false, "committed " .. name end
          end
        end
        -- A commit of what the index names has each tree and blob. A lock in the way is one the power went in.
        local _, _ = Fs.remove(left .. "/.git/index.lock")
        local _, _ = Fs.remove(left .. "/.git/HEAD.lock")
        local _, _ = Fs.remove(left .. "/.git/refs/heads/main.lock")
        local tree, why4 = repo:commit({ message = "after", author = PERSON, committer = PERSON, allow_empty = true })
        if tree == nil then return false, "commit: " .. tostring(why4) end
        local files, why5 = repo:files(tree)
        if files == nil then return false, "files of the index: " .. tostring(why5) end
        local count = 0
        for name, file in pairs(files) do
          count = count + 1
          if repo:read(file.oid) == nil then return false, "indexed " .. name end
        end
        return count == 33 or (count == 0 and told == 0), ("%d files after %d"):format(count, told)
      end)
    end,
  })
end

--- The power goes as a large `add` returns, on a disk that keeps no more than it must: each object is there.
local function test_a_large_add_is_synced(tmp: string)
  local live = tmp .. "/live"
  git_fixture.empty(live)
  local names: mut {string} = {}
  for i = 1, 33 do
    names[i] = "f" .. tostring(i)
    assert(Fs.write(live .. "/" .. names[i]!, ("text %d\n"):format(i)))
  end
  local disk <close> = Disk.record(live)
  assert(assert(Git.open(live)):add(names))
  local rng = Rand.new(7)
  for i = 1, 20 do
    local left = ("%s/left%d"):format(tmp, i)
    disk:after_power_loss(left, disk:count(), {
      int = function(_self: Fuzz.Source, min: integer, max: integer): integer
        return rng:int(min, max)
      end,
    })
    local repo = assert(Git.open(left))
    for n = 1, 33 do
      assert(repo:read(git_fixture.blob_oid(("text %d\n"):format(n))))
    end
  end
end

--- The power goes as a pack is kept in a store that a group shares, where each file is moved once more.
local function test_a_shared_pack_is_synced(tmp: string)
  local from, live = tmp .. "/from", tmp .. "/live"
  git_fixture.empty(from)
  git_fixture.empty(live)
  assert(Fs.append(live .. "/.git/config", "[core]\n\tsharedRepository = group\n"))
  local names: mut {string} = {}
  for i = 1, 33 do
    names[i] = "f" .. tostring(i)
    assert(Fs.write(from .. "/" .. names[i]!, ("text %d\n"):format(i)))
  end
  assert(assert(Git.open(from)):add(names))
  local pack = ""
  for _, name in ipairs(assert(Fs.walk(from .. "/.git/objects/pack"))) do
    if name:find("%.pack$") ~= nil then
      pack = assert(Fs.read(from .. "/.git/objects/pack/" .. name))
    end
  end
  local disk <close> = Disk.record(live)
  assert(assert(Git.open(live)):index_pack(pack) == 33)
  local rng = Rand.new(7)
  for i = 1, 20 do
    local left = ("%s/left%d"):format(tmp, i)
    disk:after_power_loss(left, disk:count(), {
      int = function(_self: Fuzz.Source, min: integer, max: integer): integer
        return rng:int(min, max)
      end,
    })
    assert(assert(Git.open(left)):read(git_fixture.blob_oid("text 1\n")))
  end
end

--- Asks for a certificate in `dir` from a CA that is not there: why it came to nothing.
local function unanswered(dir: string): string
  local auto = Acme.auto({
    names = { "example.com" }, dir = dir, terms_agreed = true, directory = "https://ca.test/directory",
    request = function(): (Http.Reply) | (nil, Failure) return nil, Failure.new("no answer") end,
  })
  local pairs_of, why = auto.certs:load()
  assert(pairs_of == nil)
  return tostring(why)
end

local function fuzz_acme_account(tmp: string): Fuzz.Target
  return Fuzz.target({
    name = "acme account key power loss", gen = gen,
    check = function(input: string): boolean, string
      local made = ""
      return lose(tmp, input, function(_live: string) end, function(live: string, kept: function())
        local _ = unanswered(live .. "/acme")
        kept()
        made = assert(Fs.read(live .. "/acme/account.pem"))
      end, function(left: string, told: integer): boolean, string
        local why = unanswered(left .. "/acme")
        if why:find("no answer", 1, true) == nil then return false, why end
        return told == 0 or Fs.read(left .. "/acme/account.pem")! == made, "another key"
      end)
    end,
  })
end
