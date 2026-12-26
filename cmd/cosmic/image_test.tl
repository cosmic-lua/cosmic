--- `cosmic image` (cmd/cosmic/image.tl), run in this process with its input and output stood in for, and the
--- program itself on a pseudo-terminal.

local Child = require("cosmic.child")
local Fs = require("cosmic.fs")
local Image = require("cosmic.image")
local Test = require("cosmic.test")
local bare = require("internal.build.bare")
local bare_fixture = require("internal.build.bare_fixture")
local sys = require("cosmic.sys")
local image = require("cmd.cosmic.image")

--- The program itself, which a test starts.
Test.policy{ profiles = { "cosmic" }, grants = { { path = "o/bin", letters = "rx" } } }

local RED <const>: Image.Pixels = { width = 16, height = 16, rgba = string.rep("\255\0\0\255", 256) }

local function run(words: {string}, files: {string: string}, cells?: Image.TextOptions, stdin?: string): bare_fixture.Ran
  return bare_fixture.capture(function(io: bare_fixture.Writers): integer
    return image.run(bare_fixture.argv("image", words), {
      out = io.out,
      err = io.err,
      stdin = bare.stdin_of(stdin),
      read = function(path: string): string?, string
        local data = files[path]
        if data == nil then return nil, path .. ": no such file" end
        return data, ""
      end,
      cells = function(): Image.TextOptions? return cells end,
    })
  end)
end

local function test_it_prints_a_line_and_the_picture_where_the_terminal_draws()
  local png = assert(Image.encode(RED))
  local line = "red.png: PNG, 16 x 16\n"
  local plain = run({ "red.png" }, { ["red.png"] = png })
  assert(plain.code == 0 and plain.out == line and plain.err == "", plain.out .. plain.err)
  local shown = run({ "red.png" }, { ["red.png"] = png }, { columns = 1 })
  assert(shown.code == 0 and shown.out == line .. assert(Image.text(RED, { columns = 1 })), shown.err)
  local piped = run({ "-" }, {}, nil, assert(Image.encode(RED, { format = "jpeg" })))
  assert(piped.code == 0 and piped.out == "standard input: JPEG, 16 x 16\n", piped.out .. piped.err)
end

local function test_it_goes_on_past_a_file_that_fails()
  local png = assert(Image.encode(RED))
  local ran = run({ "none.png", "notes.txt", "cut.png", "a\27[2J.png" },
    { ["notes.txt"] = "hello", ["cut.png"] = png:sub(1, 40), ["a\27[2J.png"] = png }, {})
  assert(ran.code == 5, tostring(ran.code))
  assert(ran.err:find("none.png: no such file", 1, true) ~= nil, ran.err)
  assert(ran.err:find("image: notes.txt: not a PNG, JPEG, GIF or WebP image", 1, true) ~= nil, ran.err)
  assert(ran.err:find("cut.png: ", 1, true) ~= nil, ran.err)
  assert(ran.out:find("\27[2J", 1, true) == nil and ran.out:find("\27_G", 1, true) ~= nil, "a name moved the terminal")
end

local function test_it_refuses_no_file_an_empty_name_and_standard_input_twice()
  local refused: {{string}} = { {}, { "" }, { "-", "-" } }
  for _, words in ipairs(refused) do
    local ran = run(words, {})
    assert(ran.code == 2 and ran.out == "" and ran.err ~= "", ran.err)
  end
end

--- What the program prints for red.png on a terminal of 10 columns whose environment is `env`.
local function on_a_terminal(tmp: string, env: {string: string}): string
  assert(Fs.write(tmp .. "/red.png", assert(Image.encode({ width = 160, height = 16, rgba = string.rep(RED.rgba, 10) }))))
  local program = Test.cosmic({ "image", "red.png" }, { cwd = tmp, env = env, timeout_ns = Child.FOREVER })
  local started = assert(Child.start_on_pty(program.argv, program.options,
    { streams = { 1 }, keep_slave = true, rows = 30, columns = 10 }))
  -- The slave stays open until all is read, since macOS drops what the master has not read when the last slave
  -- closes. So an end mark, not the end of the terminal, says that the program wrote no more. What it writes is
  -- small enough for the terminal to hold.
  assert(started.child:wait())
  assert(sys.write(started.slave, "\4end") == 4)
  local said = ""
  while said:sub(-4) ~= "\4end" do
    said = said .. assert(sys.read(started.master, 65536))
  end
  assert(sys.close(started.slave))
  assert(sys.close(started.master))
  return said:sub(1, -5)
end

local function test_the_program_draws_in_the_terminals_that_can(tmp: string)
  local probe, _ = sys.openpty()
  if probe == nil then
    Test.skip("this worker has no pty devices to open")
    return
  end
  assert(sys.close(probe.slave))
  assert(sys.close(probe.master))
  local line = "red.png: PNG, 160 x 16\r\n"
  local can: {{string: string}} = { { TERM = "xterm-kitty" }, { TERM = "xterm-256color", TERM_PROGRAM = "iTerm.app" },
    { TERM = "xterm-256color", KONSOLE_VERSION = "250400" } }
  for _, env in ipairs(can) do
    local out = on_a_terminal(tmp, env)
    assert(out:sub(1, #line) == line and out:find("\27_Ga=T,f=100,q=2,c=10,m=0;", 1, true) ~= nil, out)
  end
  local named = on_a_terminal(tmp, { TERM = "xterm-kitty", COLUMNS = "7", LINES = "20" })
  assert(named:find(",c=7,", 1, true) ~= nil, named)
  local not_these: {{string: string}} = { { TERM = "xterm-256color" }, { TERM = "xterm-kitty", TMUX = "/tmp/tmux" },
    { TERM = "xterm-256color", TERM_PROGRAM = "WezTerm", STY = "1.x" }, { TERM = "dumb", TERM_PROGRAM = "WezTerm" }, { TERM = "xterm-kitty", ZELLIJ = "0" },
    { TERM = "xterm-256color", TERM_PROGRAM = "vscode", KONSOLE_VERSION = "250400" },
    { TERM = "tmux-256color", TERM_PROGRAM = "ghostty" } }
  for _, env in ipairs(not_these) do
    local out = on_a_terminal(tmp, env)
    assert(out == line, out)
  end
end
