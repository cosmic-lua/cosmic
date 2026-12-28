--- Checks the native host by the cases that a page's host passes (core/wasm/host_cases.json), and by a few of its own:
---
---     bin/cosmic core/native/host_check.tl HOST PROGRAM [CASE...]
---
--- HOST is `cosmic-host` as `bin/zig build native-host` leaves it, and PROGRAM is internal/ci/testdata/wasm/cmd/page, built with
--- `--arch wasi-wasm32`. Each case is a word of PROGRAM, and all run if none is named. Prints a line for each, and exits 1
--- if one fails.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Http = require("cosmic.http")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Server = require("cosmic.http.server")
local Shape = require("cosmic.shape")
local Tls = require("cosmic.tls")

--- How many cases run at a time.
local AT_ONCE <const> = 4

--- One run of the program, while it lasts.
local record Running
  --- The directory that it has as `/`.
  root: string
  --- What it printed so far.
  mut said: string
end

local record Case
  name: string
  --- What follows the program's name; the name of the case if nil.
  words?: {string}
  --- Options of `cosmic-host`.
  options?: {string}
  --- What it reads on its input, a moment after it starts.
  input?: string
  --- What it prints; what host_cases.json has for the name if nil.
  prints?: string
  --- Runs as a task beside it.
  beside?: function(Running)
  --- What runs in the same root, once this has passed.
  after?: Case
end

--- Returns the database that `program`, a module, has in it. Raises if there is none.
local function database_of(program: string): string
  local bytes = assert(Fs.read(program))
  local at: integer = 0
  while true do
    at = assert((bytes:find("SQLite format 3\0", at + 1, true)), "no database in " .. program)
    local page, _ = string.unpack(">I2", bytes, at + 16)
    local pages, _ = string.unpack(">I4", bytes, at + 28)
    -- The core has these words too, with no header after them.
    if page == 4096 and pages > 0 and at + page * pages - 1 <= #bytes then return bytes:sub(at, at + page * pages - 1) end
  end
end

--- Waits until the program has printed `text`. It never returns if it does not, and ends with the case.
local function until_said(run: Running, text: string)
  while not run.said:find(text, 1, true) do
    assert(Clock.sleep(Clock.ms(5)))
  end
end

local function main(words: {string}): integer
  local host, program = words[1], words[2]
  if host == nil or program == nil then
    print("usage: host_check.tl HOST PROGRAM [CASE...]")
    return 2
  end
  local expected = assert(Shape.decode_into(assert(Fs.read("core/wasm/host_cases.json")), Shape.map(Shape.list(Shape.string))))
  local scratch = assert(Fs.mkdtemp("host-check-"))
  local database = scratch .. "/program.db"
  assert(Fs.write(database, database_of(program)))
  local failed = 0

  --- Returns whether `case` passed, and says so.
  local function passes(case: Case, root: string): boolean
    local argv: mut {string} = { host, "--mount", "/=" .. root, "--mount", "/bin/page=" .. database, "--env", "PWD=/data" }
    for _, option in ipairs(case.options or {}) do
      argv[#argv + 1] = option
    end
    for _, word in ipairs({ "--", "page", "--database", "/bin/page" }) do
      argv[#argv + 1] = word
    end
    for _, word in ipairs(case.words or { case.name }) do
      argv[#argv + 1] = word
    end
    local began = Clock.monotonic_ns()
    local child <close> = assert(Child.start(argv, { stdin = "stream", stdout = "stream", stderr = "capture", timeout_ns = Clock.seconds(60) }))
    local run: Running = { root = root, said = "" }
    local input = assert(child.stdin_stream)
    local typing = Poll.spawn(function()
      assert(Clock.sleep(Clock.ms(300)))
      if case.input ~= nil then local _, _ = input:write(case.input) end
      local _, _ = input:close()
    end)
    local beside = if case.beside ~= nil then Poll.spawn(function() case.beside!(run) end) else nil end
    local output = assert(child.stdout_stream)
    while true do
      local piece = output:read()!
      if piece == false then break end
      run.said = run.said .. piece
    end
    local ended = assert(child:wait())
    if beside ~= nil then beside:kill() end
    typing:kill()
    local wanted = case.prints
    if wanted == nil then
      local text = ""
      for _, line in ipairs(assert(expected[case.name])) do
        text = text .. line .. "\n"
      end
      wanted = text
    end
    local passed = ended.code == 0 and run.said == wanted
    print(("%s %s, %d ms"):format(if passed then "passed" else "FAILED" end, case.name, (Clock.monotonic_ns() - began) // 1000000))
    if not passed then print("it ended with " .. tostring(Child.shell_status(ended)) .. " and printed:\n" .. run.said .. (ended.stderr or "") .. "instead of:\n" .. wanted!) end
    return passed
  end

  -- `localhost` is this machine's own loopback for the program too, except at a port that a program of the host listens at.
  local pair: Tls.Pair = { cert = assert(Fs.read("testdata/tls/a.pem")), key = assert(Fs.read("testdata/tls/a.key")) }
  assert(Server.serving({
    tls = Tls.certs(Tls.static({ pair })),
    handle = function(req: Server.Request): Server.Reply return { status = 200, body = req.path .. " by " .. req.tls!.version } end,
  }, function(address: Net.Address)
    local echo <close> = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
    local spare = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
    local forwarded = tostring(spare.address.port)
    assert(spare:close())
    local echoes = "=127.0.0.1:" .. tostring(echo.address.port)
    local secure = "https://localhost:" .. tostring(address.port) .. "/over"
    local cases: {Case} = {
      { name = "works", input = "late" }, { name = "keeps", after = { name = "keeps again", words = { "keeps" } } }, { name = "family", input = "late" },
      { name = "files" }, { name = "pipes" }, { name = "directories" }, { name = "readers" }, { name = "halves" }, { name = "turns" },
      { name = "held", options = { "--url", "tcp:echo.example:7" .. echoes, "--url", "tcp:ECHO.example:7" .. echoes } },
      { name = "watches", beside = function(run: Running)
        assert(Fs.mkdirs(run.root .. "/shared"))
        assert(Fs.write(run.root .. "/shared/shared.db", ""))
        until_said(run, "the page writes")
        -- Until it is told of one: it prints that before it waits.
        while true do
          assert(Fs.append(run.root .. "/shared/shared.db", "x"))
          assert(Clock.sleep(Clock.ms(50)))
        end
      end },
      { name = "serve", options = { "--forward", forwarded .. "=49152" }, beside = function(run: Running)
        until_said(run, "the page is next")
        local reply = assert(Http.get("http://127.0.0.1:" .. forwarded .. "/page", { timeout_ns = Clock.seconds(20) }))
        assert(reply.body == "GET /page from 127.0.0.1", reply.body)
      end },
      -- This program's own TLS, as the host has none.
      { name = "gets", words = { "gets", secure }, prints = "got /over by TLSv1.3\n", options = { "--env", "SSL_CERT_FILE=/ca.pem", "--mount", "/ca.pem=testdata/tls/ca.pem" } },
    }
    local wanted: mut {string:boolean} = {}
    for i = 3, #words do
      wanted[words[i]!] = true
    end
    local left: mut {Case} = {}
    for _, case in ipairs(cases) do
      if #words == 2 or wanted[case.name] == true then left[#left + 1] = case end
    end
    local runners: mut {Poll.Task} = {}
    for i = 1, AT_ONCE do
      runners[i] = Poll.spawn(function()
        while #left > 0 do
          local case = table.remove(left, 1)!
          local root = scratch .. "/" .. case.name
          assert(Fs.mkdirs(root .. "/data"))
          assert(Fs.mkdirs(root .. "/tmp"))
          local passed = passes(case, root)
          if passed and case.after ~= nil then passed = passes(case.after!, root) end
          if not passed then failed = failed + 1 end
        end
      end)
    end
    for _, runner in ipairs(runners) do
      assert(runner:join())
    end
  end))
  assert(Fs.remove_tree(scratch))
  return if failed > 0 then 1 else 0 end
end

return main
