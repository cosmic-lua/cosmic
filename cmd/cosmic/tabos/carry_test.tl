--- A desktop taken elsewhere: what comes along, what stays behind, and that the cosmic it lies in still runs.
local Artifact = require("internal.build.artifact")
local Carry = require("cmd.cosmic.tabos.carry")
local Fs = require("cosmic.fs")
local Home = require("cmd.cosmic.tabos.home")
local Sqlite = require("cosmic.sqlite")
local Test = require("cosmic.test")

Test.policy{}

--- An empty directory `name` in `tmp`.
local function folder(tmp: string, name: string): string
  assert(Fs.mkdirs(tmp .. "/" .. name))
  return tmp .. "/" .. name
end

local function test_all_comes_along_but_what_names_the_machine(tmp: string)
  local from, to, work = folder(tmp, "from"), folder(tmp, "to"), folder(tmp, "work")
  local keys, files = assert(Home.open(from))
  local comes = { ["secret.openrouter"] = "a key", ["secret.notes"] = '{"a":"b"}', ["wireguard.config"] = "a tunnel", ["tab.control"] = "https://control.example",
    ["tab.name"] = "a-tab-of-mine" }
  local stays = { ["_machinekey"] = "privkey:1", ["cookies"] = "[]", ["secret.hosts"] = "[]", ["secret.github"] = "a sign-in", ["wireguard.on"] = "yes", ["tab.exit"] = "gopeer", ["tab.serve"] = "on", ["profile-1"] = "node" }
  assert(keys:write_all(comes))
  assert(keys:write_all(stays))
  assert(files:write("run.sh", "\0\xff", 493, true))
  assert(files:write("d/", ""))
  local key = assert(Carry.key())
  local sealed = assert(Carry.sealed(from, work, key, "k7f2"))
  for _, value in pairs(comes) do
    assert(sealed:find(value, 1, true) == nil, value)
  end
  -- As a person may type it.
  assert(Carry.open(sealed, " " .. key:upper():gsub("-", " ") .. "\n", "one", to, work))
  local there, held = assert(Home.open(to))
  for name, value in pairs(comes) do
    assert(there:read(name) == value, name)
  end
  for name in pairs(stays) do
    assert(there:read(name) == false, name)
  end
  assert(there:read("tab.down") == "yes" and there:read("secret.carried") == "one" and there:read(Home.OPENING) == false)
  local body, _, mode = held:read("run.sh")
  assert(body == "\0\xff" and mode == 493 and #assert(held:list()) == 2)
  assert(assert(held:list())[2]!.agent and not assert(held:list())[1]!.agent)
  assert(#assert(Fs.list(work)) == 0, "nothing that is open is left behind")
end

local function test_another_key_or_a_changed_file_opens_nothing(tmp: string)
  local from, to, work = folder(tmp, "from"), folder(tmp, "to"), folder(tmp, "work")
  assert(assert(Home.open(from)):write("secret.openrouter", "a key"))
  local key, other = assert(Carry.key()), assert(Carry.key())
  local sealed = assert(Carry.sealed(from, work, key, "k7f2"))
  local function refused(text: string, with: string, says: string)
    local ok, why = Carry.open(text, with, "one", to, work)
    assert(ok == nil and tostring(why):find(says, 1, true) ~= nil, tostring(why))
  end
  refused(sealed, other, "does not open")
  refused(sealed, "short", "5 groups")
  refused(sealed:sub(1, -2), key, "does not open")
  refused(sealed:sub(1, 30), key, "cut off")
  refused("x" .. sealed, key, "no desktop")
  assert(assert(Home.open(to)):read("secret.openrouter") == false)
end

local function test_one_that_does_not_come_whole_leaves_nothing(tmp: string)
  local from, to, work = folder(tmp, "from"), folder(tmp, "to"), folder(tmp, "work")
  local keys, files = assert(Home.open(from))
  assert(keys:write("secret.notes", '{"a":"b"}'))
  assert(files:write("a.tl", "print(1)"))
  local key = assert(Carry.key())
  local sealed = assert(Carry.sealed(from, work, key, "k7f2"))
  local there, held = assert(Home.open(to))
  assert(held.db:exec("CREATE TRIGGER full BEFORE INSERT ON file BEGIN SELECT RAISE(ABORT, 'no room'); END"))
  local ok, why = Carry.open(sealed, key, "one", to, work)
  assert(ok == nil and tostring(why):find("no room", 1, true) ~= nil, tostring(why))
  assert(#assert(there.db:rows("SELECT name FROM keep")) == 0 and #assert(held:list()) == 0)
  -- The keys come first: where they do not, no file is there.
  assert(there.db:exec("CREATE TRIGGER full BEFORE INSERT ON keep BEGIN SELECT RAISE(ABORT, 'no room'); END"))
  assert(held.db:exec("DROP TRIGGER full"))
  assert(Carry.open(sealed, key, "one", to, work) == nil and #assert(held:list()) == 0)
  assert(there.db:exec("DROP TRIGGER full"))
  -- A tab that ended between the two parts had the keys alone: the next start takes them away, and then all comes.
  assert(there:write_all({ [Home.OPENING] = "yes", ["secret.notes"] = "{}" }))
  assert(Home.open(to))
  assert(#assert(there.db:rows("SELECT name FROM keep")) == 0)
  assert(Carry.open(sealed, key, "one", to, work))
  assert(there:read("secret.notes") == '{"a":"b"}' and #assert(held:list()) == 1)
  -- One that ended after them had all.
  assert(there:write(Home.OPENING, "yes"))
  assert(Home.open(to))
  assert(there:read(Home.OPENING) == false and there:read("secret.notes") ~= false)
end

local function test_too_many_files_are_refused_with_their_size(tmp: string)
  local from, work = folder(tmp, "from"), folder(tmp, "work")
  local _, files = assert(Home.open(from))
  for i = 1, 3 do
    assert(files.db:run("INSERT INTO file (path, type, body, at) VALUES (?1, 'text/plain', zeroblob(70000000), 0)", { "f" .. tostring(i) }))
  end
  local key = assert(Carry.key())
  local sealed, why = Carry.sealed(from, work, key, "k7f2")
  assert(sealed == nil and why!.message:find("210 MB, and 200 MB", 1, true) ~= nil, tostring(why))
end

local function test_the_program_is_whole_and_has_the_sealed_part(tmp: string)
  local db = assert(Sqlite.open(tmp .. "/cosmic.db", { writable = true }))
  assert(db:exec("CREATE TABLE payload (program TEXT, path TEXT, data BLOB, sha256 TEXT, type TEXT, gzip BLOB, zstd BLOB, PRIMARY KEY (program, path)) WITHOUT ROWID"))
  assert(db:close())
  -- The head's last part is its manifest, whose first fields a reader of the trailer looks at.
  local head = ("\0"):rep(100) .. "CosmicM1" .. string.pack(">I4I4I8", 3, 4096, 100 + 4096)
  assert(Fs.write(tmp .. "/head", head .. ("\0"):rep(100 + 4096 - #head)))
  for _, sealed in ipairs({ "one", "another" }) do
    assert(Carry.program(tmp .. "/head", tmp .. "/cosmic.db", sealed, tmp .. "/out"))
    local parts = assert(Artifact.intact(assert(Fs.read(tmp .. "/out"))))
    assert(Fs.write(tmp .. "/found.db", parts.database))
    local found <close> = assert(Sqlite.open(tmp .. "/found.db"))
    local rows = assert(found:rows("SELECT data FROM payload WHERE program = 'cosmic' AND path = ?1", { Carry.PATH }))
    assert(#rows == 1 and rows[1]!:blob(1) == sealed)
  end
end
