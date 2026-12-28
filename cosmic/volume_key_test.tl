--- Encrypted volumes: the `key` of [`Volume.open`] and of [`Volume.Open.copy`].

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Fake = require("cosmic.fake")
local Fs = require("cosmic.fs")
local Mounts = require("internal.cosmic.mounts")
local Sqlite = require("cosmic.sqlite")
local sys = require("cosmic.sys")
local Volume = require("cosmic.volume")
local _ = require("internal.build.volume_child_fake")

local KEY <const> = ("k"):rep(32)
local OTHER <const> = ("o"):rep(32)

--- Fails where a file beside the volume holds `text`, or has it in its name.
local function assert_nowhere(dir: string, text: string)
  for _, name in ipairs(assert(Fs.list(dir))) do
    assert(name:find(text, 1, true) == nil, name)
    local bytes = assert(Fs.read(dir .. "/" .. name))
    assert(bytes:find(text, 1, true) == nil, name .. " holds " .. text)
  end
end

local function test_a_closed_volume_is_locked(tmp: string)
  local dir, at = tmp .. "/kept", tmp .. "/v"
  assert(Fs.mkdirs(dir))
  local path = dir .. "/home.db"
  do
    local volume <close> = assert(Volume.open(path, { key = KEY }))
    assert(volume:mount(at))
    assert(Fs.mkdirs(at .. "/secretplace"))
    assert(Fs.write(at .. "/secretplace/secretfile", ("secretwords "):rep(5000)))
    local before = assert(volume:snapshot("secretmoment"))
    assert(Fs.write(at .. "/secretplace/secretfile", "secretlater"))
    -- A database in it, whose log is a file of the volume too.
    local db <close> = assert(Sqlite.open(at .. "/secret.db", { writable = true, wal = true }))
    assert(db:exec("CREATE TABLE secretnames (t TEXT); INSERT INTO secretnames VALUES ('secretvalue')"))
    assert_nowhere(dir, "secret")
    local past <close> = assert(volume:at(before.id))
    assert(past:mount(tmp .. "/then"))
    assert(#assert(Fs.read(tmp .. "/then/secretplace/secretfile")) == 60000)
  end
  assert_nowhere(dir, "secret")
  assert(Fs.read(at .. "/secretplace/secretfile") == nil)
  local none, none_why = Volume.open(path)
  assert(none == nil and none_why.code == Sqlite.NOTADB, tostring(none_why))
  local other, other_why = Volume.open(path, { key = OTHER })
  assert(other == nil and other_why.code == Sqlite.NOTADB, tostring(other_why))
  local volume <close> = assert(Volume.open(path, { key = KEY }))
  assert(volume:mount(at))
  assert(Fs.read(at .. "/secretplace/secretfile") == "secretlater")
end

local function test_a_plain_volume_gets_a_key_by_a_copy(tmp: string)
  local path = tmp .. "/home.db"
  local id = 0
  do
    local volume <close> = assert(Volume.open(path))
    assert(volume:mount(tmp .. "/v"))
    assert(Fs.write(tmp .. "/v/f", "one"))
    id = assert(volume:snapshot()).id
    assert(Fs.write(tmp .. "/v/f", "two"))
    assert(volume:copy(tmp .. "/new.db", { key = KEY }))
    assert(volume:copy(tmp .. "/new.db") == nil)
  end
  assert(Fs.rename(tmp .. "/new.db", path))
  assert(Volume.open(path) == nil)
  local volume <close> = assert(Volume.open(path, { key = KEY }))
  assert(volume:mount(tmp .. "/v"))
  assert(Fs.read(tmp .. "/v/f") == "two")
  assert(volume:restore(id))
  assert(Fs.read(tmp .. "/v/f") == "one")
end

--- The key goes to it through a pipe: no variable of a child has it, and what the caller hands it keeps its number.
local function test_a_child_has_the_encrypted_volumes_of_its_parent(tmp: string)
  local program = assert(Fake.build(tmp .. "/bin", "internal.build.volume_child_fake"))
  local first <close> = assert(Volume.open(tmp .. "/first.db", { key = KEY }))
  local plain <close> = assert(Volume.open(tmp .. "/plain.db"))
  local second <close> = assert(Volume.open(tmp .. "/second.db", { key = OTHER }))
  assert(first:mount(tmp .. "/v"))
  assert(Fs.mkdirs(tmp .. "/v/d"))
  assert(plain:mount(tmp .. "/v/d/plain"))
  assert(second:mount(tmp .. "/v/d/in"))
  local null = assert(sys.open("/dev/null", sys.O_RDONLY))
  for _, name in ipairs({ "/v/made", "/v/d/plain/made", "/v/d/in/made" }) do
    local ran = assert(Child.run({ program, tmp .. name }, { input = "text", cwd = tmp .. "/v/d", fds = { [3] = null }, stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(30) }))
    assert(ran.ok, tostring(ran.stderr))
    assert(Fs.read(tmp .. name) == "text")
  end
  assert(sys.close(null))
  local handed = Mounts.now!.handed(nil)
  assert(handed.keys == KEY .. OTHER)
  assert(handed.text:find("kkkk", 1, true) == nil and handed.text:find("oooo", 1, true) == nil)
end

--- Where a volume has a journal that keeps its bytes, to open a file in it opens that journal.
local function test_an_encrypted_database_in_an_encrypted_volume_with_a_journal(tmp: string)
  local volume <close> = assert(Volume.open(tmp .. "/home.db", { key = KEY }))
  assert(volume.files.db:exec("PRAGMA journal_mode = PERSIST"))
  assert(volume:mount(tmp .. "/v"))
  for i = 1, 3 do
    local db <close> = assert(Sqlite.open(tmp .. "/v/in.db", { writable = true, key = OTHER }))
    -- It syncs nothing, as the log that a sync is of is not there.
    assert(db:exec("PRAGMA synchronous = OFF; CREATE TABLE IF NOT EXISTS a (t TEXT); INSERT INTO a VALUES ('t')"))
    assert(assert(db:one("SELECT count(*) FROM a")):integer(1) == i)
  end
end
