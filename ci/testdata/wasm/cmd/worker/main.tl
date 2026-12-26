--- Run by core/wasm/worker_check.mjs in Cloudflare's own runtime, as a Worker.

local Clock = require("cosmic.clock")
local Codec = require("cosmic.codec")
local D1 = require("cosmic.cloudflare.d1")
local Env = require("cosmic.env")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local Http = require("cosmic.http")
local Kv = require("cosmic.cloudflare.kv")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Rand = require("cosmic.rand")
local Server = require("cosmic.http.server")
local Sqlite = require("cosmic.sqlite")
local Stream = require("cosmic.stream")
local sys = require("cosmic.sys")

--- Three lines, which come one after another.
local class News is Stream.Reader
  mut left: integer
  skip?: function(News, n: integer): (true) | (nil, Failure)
  function read(self, _?: integer): (string | false) | (nil, Failure)
    if self.left == 0 then return false end
    self.left = self.left - 1
    assert(Clock.sleep(Clock.ms(20)))
    return "news " .. tostring(self.left) .. "\n"
  end
  function close(self): (true) | (nil, Failure) return true end
end

--- Lines with no end.
local class Endless is Stream.Reader
  skip?: function(Endless, n: integer): (true) | (nil, Failure)
  more: function()
  over: function()
  function read(self, _?: integer): (string | false) | (nil, Failure)
    self.more()
    return string.rep("on and on\n", 1000)
  end
  function close(self): (true) | (nil, Failure)
    self.over()
    return true
  end
end

--- The most bytes of a file that `change` makes, and the files.
local MOST <const>, NAMES <const> = 400000, { "a", "b", "c", "d" }

--- Makes one change to the file `name` under `root`, or to two, as `rng` has it.
local function change(root: string, rng: Rand.Source)
  local path = root .. NAMES[rng:int(1, #NAMES)]!
  local kind = rng:int(1, 10)
  if kind == 1 then
    local _, _ = sys.unlink(path)
  elseif kind == 2 then
    local to = root .. NAMES[rng:int(1, #NAMES)]!
    if to ~= path then
      local _, _ = sys.rename(path, to)
    end
  else
    local fd = assert(sys.open(path, sys.O_RDWR | sys.O_CREAT, 0x180))
    -- A file that loses its name while it is open, and is written to after that.
    if kind == 3 then assert(sys.unlink(path)) end
    if kind < 6 then
      assert(sys.ftruncate(fd, rng:int(0, MOST)))
    end
    assert(sys.lseek(fd, rng:int(0, MOST), sys.SEEK_SET))
    assert(sys.write(fd, rng:bytes(rng:int(1, 100000))))
    assert(sys.close(fd))
  end
end

--- What the files under `root` hold, in one hash.
local function sum(root: string): string
  local out: mut {string} = {}
  for i, name in ipairs(NAMES) do
    local there = assert(Fs.status(root .. name)).exists
    out[i] = if there then Hash.hex_sha256(assert(Fs.read(root .. name))) else "none" end
  end
  return Hash.hex_sha256(table.concat(out, " "))
end

--- What a D1 database keeps and refuses.
local function d1(): string
  local db = assert(D1.named("DB"))
  assert(db:run("DROP TABLE IF EXISTS t"))
  assert(db:run("CREATE TABLE t (id INTEGER PRIMARY KEY, body)"))
  local rows = assert(db:rows("SELECT ?1, ?2, ?3, ?4, ?5", { 7, 0.5, "é", Sqlite.NULL, Sqlite.blob("\xff\0") }))
  local row = rows[1]!
  local cells: mut {string} = {}
  for i = 1, row:count() do
    cells[i] = row:kind(i) .. " " .. (if row:kind(i) == "blob" then Codec.hex(row:blob(i)) else row:as_text(i) or "" end)
  end
  -- What is kept is what a file of SQLite keeps: a whole number stays one.
  local kinds = assert(db:rows("SELECT typeof(?1), 'n' || ?1, (7 / ?2) || '', typeof(?), 'i' || (?4 = -1e300 * 1e10), typeof(?5), CAST(?6 AS TEXT) -- ?9",
    { 7, 2, 2.0, -math.huge, Sqlite.NULL, math.maxinteger }))[1]!:texts()
  -- Two columns of one name are two.
  local same = assert(db:rows("SELECT 'a' AS x, 'a' AS x"))[1]!:texts()
  local done = assert(db:run("INSERT INTO t (body) VALUES (?1)", { "one" }))
  local bad = db:rows("SELECT * FROM nowhere")
  local half = db:batch({ { sql = "INSERT INTO t (body) VALUES ('two')" }, { sql = "INSERT INTO t (id) VALUES (1)" } })
  assert(half == nil)
  local count = assert(db:rows("SELECT count(*) FROM t"))[1]!:integer(1)
  local stale = assert(db:rows("SELECT count(*) FROM t", nil, { stale = true }))[1]!:integer(1)
  return table.concat(cells, " ") .. " | " .. table.concat(same, " ") .. " | " .. table.concat(kinds, " ") .. " | changes " .. tostring(done.changes) .. " id " ..
    tostring(done.last_insert_rowid) .. " | " .. (if bad == nil then "refused" else "taken" end) .. " | nothing of a batch that fails: " ..
    tostring(count) .. " | stale " .. tostring(stale)
end

--- What a KV namespace keeps.
local function kv(): string
  local cache = assert(Kv.named("CACHE"))
  local before = tostring(cache:get("a/b?")!)
  assert(cache:put("a/b?", "é\0\xc3\xbf", { ttl_seconds = 60 }))
  local kept = cache:get("a/b?")!
  assert(cache:put("c0", "x"))
  local big = ("x"):rep(17 << 20)
  assert(cache:put("big", big))
  assert(cache:get("big")! == big)
  assert(cache:delete("big"))
  local keys = assert(cache:keys())
  assert(cache:delete("a/b?"))
  return before .. " | " .. tostring(kept) .. " kept | " .. table.concat(keys, " ") .. " | " .. tostring(cache:get("a/b?")!)
end

return function(): integer
  -- A relative path, so in the directory that is kept.
  local db <close> = assert(Sqlite.open("visits.db", { writable = true }))
  assert(db:exec("CREATE TABLE IF NOT EXISTS visits (id INTEGER PRIMARY KEY)"))
  local serving: Net.Server? = nil
  -- How many endless answers are over, and how many bytes they had.
  local closed, made = 0, 0
  local function answer(req: Server.Request): Server.Reply
    local path = req.path
    if path == "/visit" then
      assert(db:exec("INSERT INTO visits DEFAULT VALUES"))
      return { status = 200, body = assert(db:one("SELECT count(*) FROM visits")):as_text(1) }
    elseif path == "/echo" then
      return { status = 200, body = req.body }
    elseif path == "/change" then
      -- The same changes to files that are kept and to files in memory, whose host is held to a model by host_check.mjs.
      local seed = math.tointeger(tonumber(req.query))!
      assert(Fs.mkdirs("/tmp/same"))
      assert(Fs.mkdirs("/data/kept"))
      local kept, same = Rand.new(seed), Rand.new(seed)
      for _ = 1, 60 do
        change("/data/kept/", kept)
        change("/tmp/same/", same)
        -- The host puts the files in place where the program waits.
        if same:int(1, 3) + kept:int(1, 3) > 4 then assert(Clock.sleep(Clock.ms(1))) end
      end
      assert(sum("/data/kept/") == sum("/tmp/same/"), "the files differ")
      return { status = 200, body = sum("/data/kept/") }
    elseif path == "/sum" then
      return { status = 200, body = sum("/data/kept/") }
    elseif path == "/large" then
      return { status = 200, headers = { ["Content-Type"] = req.query }, body = string.rep("a line of text\n", 100000) }
    elseif path == "/head" then
      local headers = req.headers
      return { status = 200, headers = { ["Set-Cookie"] = { "a=1", "b=2" } },
        body = table.concat({ req.method, req.target, headers["host"] or "", headers["x-forwarded-for"] or "none",
          headers["x-forwarded-proto"] or "none", headers["forwarded"] or "none", headers["x-said"] or "none",
          Env.get("GIVEN") or "none", assert(sys.getcwd()), Env.get("HOME") or "none" }, " ") }
    elseif path == "/none" then
      return { status = 204 }
    elseif path == "/tcp" then
      local conn <close> = assert(Net.connect(Net.tcp("127.0.0.1", math.tointeger(tonumber(req.query))!), { timeout_ns = Clock.seconds(5) }))
      assert(conn:write("ping"))
      return { status = 200, body = assert(Stream.read_all(conn)) }
    elseif path == "/d1" then
      return { status = 200, body = d1() }
    elseif path == "/kv" then
      return { status = 200, body = kv() }
    elseif path == "/ask" then
      local reply = assert(Http.get(req.query, { timeout_ns = Clock.seconds(5) }))
      return { status = 200, body = tostring(reply.status) .. " " .. reply.body }
    elseif path == "/beneath" then
      -- A sleep that C stands under, where no clock moves.
      return { status = 200, body = (string.gsub("x", "x", function(): string
        assert(Clock.sleep(Clock.ms(50)))
        return "slept"
      end)) }
    elseif path == "/news" then
      local news: News = { left = 3, skip = nil }
      return { status = 200, until_gone = true, body = news }
    elseif path == "/endless" then
      local endless: Endless = { skip = nil, more = function() made = made + 10000 end, over = function()
        closed = closed + 1
      end }
      return { status = 200, until_gone = true, body = endless }
    elseif path == "/closed" then
      return { status = 200, body = tostring(closed) .. " " .. tostring(made) }
    elseif path == "/refused" then
      assert(Fs.write("/data/refused", "its commit is refused"))
      return { status = 200, body = "it is kept" }
    elseif path == "/there" then
      return { status = 200, body = tostring(assert(Fs.status("/data/refused")).exists) }
    elseif path == "/end" then
      Poll.spawn(function()
        assert(Clock.sleep(Clock.ms(20)))
        serving!:stop()
      end)
      return { status = 200, body = "it ends" }
    end
    return { status = 404, body = "no such page" }
  end
  assert(Server.serve({
    listeners = { Net.tcp("127.0.0.1", 0) },
    limits = { body_bytes = 8000000 },
    compress = true,
    handle = answer,
    on_ready = function(_: {Net.Address}, server: Net.Server) serving = server end,
  }))
  return 3
end
