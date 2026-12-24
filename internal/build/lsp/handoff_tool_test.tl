--- A session of `cosmic lsp` handed over an `exec` ([`internal.build.lsp.handoff`]) to this program itself, run by its
--- launcher as a rebuilt tool is, and a listener replaced so. What a session hands over, and when, is in handoff_test.tl.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local Net = require("cosmic.net")
local Test = require("cosmic.test")
local build_paths = require("internal.build.paths")
local protocol = require("internal.build.lsp.protocol")
local session_fixture = require("internal.build.lsp.session_fixture")

--- The program itself, the system's shell, which runs its launcher, and a loopback a listener listens on. The time is for
--- macOS, where a stopped listener's port is in use for 30 s more, twice in one test.
Test.policy{
  timeout = 120,
  profiles = { "cosmic", "system" },
  grants = { { path = "o/bin", letters = "rx" } },
  loopback = { "127.0.0.1" },
}

--- Serves standard input in the project it runs in, as `cosmic lsp` does, and at a save takes the tool for one the
--- checkout has outdated and rebuilt: [`reboot.recheck`]'s part, its hook asked and the process replaced by the program
--- running `lsp`, is done here, since a test's worker sees no checkout to rebuild a tool from. The checkout it takes the
--- tool to be of is one beside the project, whose build directory the session is handed over in.
local REPLACED <const> = [[
local how = ...
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local Proc = require("cosmic.proc")
local Stream = require("cosmic.stream")
local bare = require("internal.build.bare")
local build_paths = require("internal.build.paths")
local fresh_tool = require("internal.build.fresh_tool")
local lsp = require("internal.build.lsp")
local session = require("internal.build.lsp.session")
local tree = require("internal.build.tree")
local root = assert(Fs.absolute("."))
local checkout = root .. "/../checkout"
local own: fresh_tool.Seen = { tool = build_paths.resolve(checkout).tool, environment = {},
  meta = { built_from = assert(tree.built_from(checkout)) } }
local checks = 0
local reenter = lsp.reentry(function(_at: string, before_enter: function(): {string:string}?, string): integer?
  checks = checks + 1
  -- The open is the first check, and the save the second.
  if checks == 1 then return nil end
  local environment = Env.all()
  for name, value in pairs((assert(before_enter()))) do
    environment[name] = value
  end
  -- A rebuild of its own marks the process it enters, and entering a tool another run rebuilt does not.
  if how == "marked" then environment["COSMIC_REBOOTED"] = "1" end
  error(tostring(Proc.exec({ assert(Proc.executable()), "lsp" }, { env = environment })))
end, function() end, own)
local _ = session.serve(session.new(root, { reenter = reenter }), Stream.from_fd(0), bare.out)
error("the process was not replaced")
]]

--- Runs [`REPLACED`] with the word `how` under `tmp`: the save that was about to be handled is handled in the program that
--- replaces the process, against the project's modules and the text the editor holds, and so is what the editor sends after.
local function goes_on(tmp: string, how: string)
  assert(Fs.mkdirs(tmp .. "/project"))
  local root = session_fixture.made_project(tmp .. "/project")
  assert(Fs.mkdirs(tmp .. "/checkout/core"))
  assert(Fs.mkdirs(build_paths.resolve(tmp .. "/checkout").bin))
  assert(Fs.write(root .. "/helper.tl",
    "local record helper\nend\n\nfunction helper.twice(n: integer): integer\n  return n * 2\nend\n\nreturn helper\n"))
  local good = 'local helper = require("helper")\nlocal n: integer = helper.twice(2)\nreturn n\n'
  local bad = 'local helper = require("helper")\nlocal n: string = helper.twice(2)\nreturn n\n'
  local started = Test.cosmic({ "-e", REPLACED, how }, {
    cwd = root, stdin = "stream", stdout = "stream", stderr = "capture", timeout_ns = Clock.seconds(30),
  })
  local handle <close> = assert(Child.start(started.argv, started.options))
  local input = assert(handle.stdin_stream)
  local frames = protocol.frames(assert(handle.stdout_stream))
  assert(input:write(protocol.frame(session_fixture.initialize(root)) .. protocol.frame(session_fixture.open(root, "main.tl", good)) ..
      protocol.frame(session_fixture.change(root, "main.tl", bad)) ..
      protocol.frame(session_fixture.save(root, "main.tl"))))
  -- The first process: the response to `initialize`, and what it published of the open and the change.
  for _ = 1, 3 do
    assert(frames:next())
  end
  -- The second, of the save: it was sent no `initialize` and no document, and finds the error of the unsaved text.
  local published = frames:next()
  if published == nil then
    local ended = assert(handle:wait(Clock.seconds(20)))
    error("the session ended at the hand-over: " .. (ended.stderr or ""))
  end
  assert(session_fixture.sent(published).method == "textDocument/publishDiagnostics" and
      published:find("string", 1, true) ~= nil, published)
  assert(input:write(protocol.frame(session_fixture.at(7, "textDocument/definition", root, "main.tl", 1, 26)) ..
      protocol.frame(session_fixture.SHUTDOWN) .. protocol.frame(session_fixture.EXIT)))
  local defined = assert(frames:next())
  assert(session_fixture.sent(defined).id == 7 and defined:find("/helper.tl", 1, true) ~= nil, defined)
  assert(input:close())
  local result = assert(handle:wait(Clock.seconds(20)))
  -- An exit of 0 is the successor's, after the `shutdown` it was sent.
  assert(result.code == 0, tostring(result.code) .. ": " .. (result.stderr or ""))
end

local function test_a_projects_session_goes_on_in_the_program_its_own_rebuild_wrote(tmp: string)
  goes_on(tmp, "marked")
end

local function test_a_projects_session_goes_on_in_the_program_another_run_rebuilt(tmp: string)
  goes_on(tmp, "unmarked")
end

--- A program an editor's session started inherits the name of the file that session was handed, and takes no part in it:
--- it checks its tool as it starts.
local function test_a_file_handed_to_another_process_is_no_session_of_this_one(tmp: string)
  local environment = Env.all()
  environment["COSMIC_LSP_HANDOFF"] = tmp .. "/lsp-handoff-1-abcd.json"
  local started = Test.cosmic({ "-e", 'print(require("internal.build.lsp.handoff").given(), ' ..
      'require("cmd.cosmic.stale").goes_on({ "lsp" }))' }, { env = environment, stdout = "capture", stderr = "capture",
        timeout_ns = Clock.seconds(30) })
  local result = assert(Child.run(started.argv, started.options))
  assert(result.stdout == "nil\tfalse\n", (result.stdout or "") .. (result.stderr or ""))
end

--- Listens as `cosmic lsp --listen` does, at a port the system chooses, and takes the tool for one its checkout has
--- outdated from the first open on, by the files it was itself entered for then. The first time it is to be replaced it is not, as where a rebuild fails; the second, at
--- files that changed since, the program running the command line given takes its place.
local LISTENING <const> = [[
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local Net = require("cosmic.net")
local Proc = require("cosmic.proc")
local bare = require("internal.build.bare")
local handoff = require("internal.build.lsp.handoff")
local lsp = require("internal.build.lsp")
local asked, replaced = 0, 0
Proc.exit(lsp.listening(assert(Fs.absolute(".")), { Net.tcp("127.0.0.1", 0) }, {
  outdated = function(): string?
    asked = asked + 1
    -- The first open finds the files a listener was replaced for whose place this one took, and the third those the second
    -- was not replaced for.
    return if asked == 1 then "entered" elseif asked <= 3 then "first" else "second" end
  end,
  replace = function(argv: {string}, outdated: string)
    replaced = replaced + 1
    bare.err("replacing " .. tostring(replaced) .. " at " .. tostring(asked))
    if replaced == 1 then return end
    local environment = Env.all()
    for name, value in pairs(handoff.listening(outdated)) do
      environment[name] = value
    end
    local words: mut {string} = { assert(Proc.executable()) }
    for _, word in ipairs(argv) do
      words[#words + 1] = word
    end
    error(tostring(Proc.exec(words, { env = environment })))
  end,
}, "entered"))
]]

--- A listener whose tool is outdated ends its connections and listens again at the port it had: itself where it was not
--- replaced, held by the same files no second time, and the program that takes its place once the files have changed.
local function test_a_listener_outdated_by_its_checkout_starts_again_where_it_listened(tmp: string)
  assert(Fs.mkdirs(tmp .. "/project"))
  local root = session_fixture.made_project(tmp .. "/project")
  local err = tmp .. "/err"
  local opened = assert(Fs.open_write(err))
  local started = Test.cosmic({ "-e", LISTENING }, { cwd = root, stdout = opened.fd, stderr = opened.fd, timeout_ns = Clock.seconds(110) })
  local handle <close> = assert(Child.start(started.argv, started.options))
  assert(opened:close())
  -- macOS keeps the port for 30 s after each of the two stops.
  local deadline = Clock.monotonic_ns() + Clock.seconds(100)
  --- Waits until the listener has said it listens `times` times, always at one port, which it returns.
  local function listens(times: integer): integer
    while true do
      local said = assert(Fs.read(err))
      local count = 0
      local port: string? = nil
      for at in said:gmatch("cosmic: lsp: listening at 127%.0%.0%.1:(%d+)\n") do
        assert(port == nil or port == at, said)
        port, count = at, count + 1
      end
      if count >= times and port ~= nil then return assert(math.tointeger(tonumber(port))) end
      assert(Clock.monotonic_ns() < deadline, said)
      local ended, _ = Child.wait_any({ handle }, Clock.ms(10))
      assert(ended == nil, said)
    end
  end
  --- Connects and opens a document with an error in it. Where the connection `lasts`, it is told of the error and asks
  --- again; else the connection ends, whatever was sent first.
  local function opens(port: integer, lasts: boolean)
    local conn <close> = assert(Net.connect(Net.tcp("127.0.0.1", port), { timeout_ns = Clock.seconds(20) }))
    assert(conn:write(protocol.frame(session_fixture.initialize(root)) ..
        protocol.frame(session_fixture.open(root, "main.tl", 'local n: integer = "x"\nreturn n\n'))))
    local frames = protocol.frames(conn)
    if lasts then
      assert(frames:next())
      local published = assert(frames:next(), "the connection ended")
      assert(published:find("not_assignable", 1, true) ~= nil, published)
      assert(conn:write(protocol.frame(session_fixture.at(7, "textDocument/definition", root, "main.tl", 1, 7))))
      assert(session_fixture.sent((assert(frames:next(), "the connection ended"))).id == 7)
      return
    end
    while true do
      local body, why = frames:next()
      if body == nil then
        assert(why:find("timed out", 1, true) == nil, "the connection outlived the tool: " .. why)
        return
      end
    end
  end
  local entered = listens(1)
  opens(entered, true)
  opens(entered, false)
  local port = listens(2)
  -- The files it was not replaced for hold it no second time, and files that changed since do.
  opens(port, true)
  opens(port, false)
  opens(listens(3), true)
  assert(handle:stop())
  local result = assert(handle:wait(Clock.seconds(20)))
  local said = assert(Fs.read(err))
  assert(result.code == 0 and said:find("replacing 1 at 2\n", 1, true) ~= nil and
      said:find("replacing 2 at 4\n", 1, true) ~= nil, tostring(result.code) .. ": " .. said)
end

--- Listens as a listener that takes another's place does, at the port given.
local SUCCEEDING <const> = [[
local Net = require("cosmic.net")
local Proc = require("cosmic.proc")
local lsp = require("internal.build.lsp")
Proc.exit(lsp.listening(".", { Net.tcp("127.0.0.1", assert(math.tointeger(tonumber(arg[1])))) }, {
  outdated = function(): string? return nil end,
  replace = function(_argv: {string}, _outdated: string) end,
}, arg[2]))
]]

--- A listener that takes another's place waits for a port still in use, and one that takes no place is refused at once.
local function test_a_listener_that_starts_again_waits_for_its_port(tmp: string)
  local holder <close> = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
  local port = tostring(holder.address.port)
  local refused = Test.cosmic({ "-e", SUCCEEDING, port }, { cwd = tmp, stderr = "capture", timeout_ns = Clock.seconds(30) })
  local first = assert(Child.run(refused.argv, refused.options))
  assert(first.code == 5 and first.stderr!:find("waiting", 1, true) == nil, first.stderr)
  local again = Test.cosmic({ "-e", SUCCEEDING, port, "entered" }, { cwd = tmp, stderr = "stream", timeout_ns = Clock.seconds(30) })
  local handle <close> = assert(Child.start(again.argv, again.options))
  local said = ""
  local function told(words: string)
    while said:find(words, 1, true) == nil do
      local chunk = handle.stderr_stream!:read()
      assert(chunk ~= nil and chunk ~= false, said)
      said = said .. chunk
    end
  end
  told("waiting for it to be free")
  assert(holder:close())
  told("listening at 127.0.0.1:" .. port)
  assert(handle:stop())
  assert(assert(handle:wait(Clock.seconds(20))).code == 0, said)
end
