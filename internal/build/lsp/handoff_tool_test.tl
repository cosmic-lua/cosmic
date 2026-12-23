--- A session of `cosmic lsp` handed over an `exec` ([`internal.build.lsp.handoff`]) to this program itself, run by its
--- launcher as a rebuilt tool is. What a session hands over, and when, is in handoff_test.tl.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local Test = require("cosmic.test")
local build_paths = require("internal.build.paths")
local protocol = require("internal.build.lsp.protocol")
local session_fixture = require("internal.build.lsp.session_fixture")

--- The program itself, and the system's shell, which runs its launcher.
Test.policy{ profiles = { "cosmic", "system" }, grants = { { path = "o/bin", letters = "rx" } } }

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
