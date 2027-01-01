--- Holds that `os` runs a command through the files of [`cosmic.service.commands`].

local Clock = require("cosmic.clock")
local Commands = require("cosmic.service.commands")
local Directory = require("cosmic.directory")
local Failure = require("cosmic.failure")
local Flow = require("internal.shell.flow")
local Fs = require("cosmic.fs")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Session = require("internal.shell.session")
local Test = require("cosmic.test")

--- The commands are cosmic's own shell.
Test.policy{ profiles = { "cosmic" }, grants = { { path = "o/bin", letters = "rx" } }, loopback = { "127.0.0.1" } }

--- What the shell prints for `line` in `dir`, both streams, and its status.
local function sh(dir: string, line: string, input?: Flow.Open): string
  local out: mut {string} = {}
  local printed <const> = Flow.output(function(more: string): (true) | (nil, Failure)
    out[#out + 1] = more
    return true
  end)
  local shell = Session.new({
    name = "sh", args = {}, interactive = false, options = {},
    apart = {
      cwd = dir, vars = { PATH = "/bin" },
      fds = { [0] = input or Flow.reader(Flow.text("")), [1] = Flow.writer(printed), [2] = Flow.writer(printed) },
    },
  })
  local status = shell:finish(function(): integer return shell:source(line) end)
  return table.concat(out) .. tostring(status)
end

--- Runs `does` with the commands at `c` in `tmp`, and then sees that none is left.
local function served(tmp: string, does: function(prints: function(line: string, wanted: string, input?: Flow.Open)))
  Poll.run(function()
    -- Not every sandbox of a test lets it have a Unix socket.
    local files <close> = assert(Directory.listen(Net.tcp("127.0.0.1", 0), Commands.open()))
    local mounted <close> = assert(Directory.mount(tmp .. "/c", files.server!.listener.address))
    does(function(line: string, wanted: string, input?: Flow.Open)
      local got = sh(tmp, line, input)
      assert(got == wanted, ("%s\n  must print: %q\n  prints:     %q"):format(line, wanted, got))
    end)
    local left = ""
    for _ = 1, 1000 do
      left = table.concat(assert(Fs.list(tmp .. "/c")), " ")
      if left == "clone" then break end
      assert(Clock.sleep(Clock.ms(5)))
    end
    assert(left == "README clone", left)
    mounted:close()
    files:close()
  end)
end

local function test_a_command_has_its_streams_and_status(tmp: string)
  served(tmp, function(prints: function(line: string, wanted: string))
    prints("os -m c cosmic sh -c 'echo \"$1\"; exit 3' x 'a  \"b\n'; echo $?", "a  \"b\n\n3\n0")
    prints("printf 'one\\ntwo' | os -m c cosmic sh -c 'cat; echo; echo bad >&2' 2>err; cat err", "one\ntwo\nbad\n0")
    prints("mkdir in; os -m c -d $PWD/in cosmic sh -c 'echo x > here'; cat in/here", "x\n0")
    prints("os -m c cosmic sh -c 'kill -9 $$'; echo $?", "137\n0")
    prints("head -c 300000 /dev/zero | os -m c cosmic sh -c 'cat; head -c 300000 /dev/zero >&2' 2>err | wc -c; wc -c < err",
      "300000\n300000\n0")
  end)
end

local function test_the_input_of_a_loop(tmp: string)
  served(tmp, function(prints: function(line: string, wanted: string))
    prints("printf '1\\n2\\n' | while read n; do os -n -m c cosmic sh -c \"cat; echo got $n\"; done", "got 1\ngot 2\n0")
    prints("printf '1\\n2\\n' | while read n; do os -m c cosmic sh -c 'cat'; done", "2\n0")
  end)
end

--- Each of these would last for longer than any test if one side did not end with the other.
local function test_one_side_ends_with_the_other(tmp: string)
  served(tmp, function(prints: function(line: string, wanted: string, input?: Flow.Open))
    prints("yes | os -m c cosmic sh -c 'head -n 1'", "y\n0")
    prints("os -m c cosmic sh -c 'yes' | head -n 1", "y\n0")
    prints("os -m c cosmic sh -c 'yes >&2' 2>&1 >/dev/null | head -n 1", "y\n0")
    -- Nobody writes to this pipe or closes it.
    prints("os -m c cosmic sh -c 'echo done'", "done\n0", Flow.pipe().from)
    prints("timeout 0.5 os -m c cosmic sh -c 'sleep 600'; echo $?", "124\n0")
  end)
end

--- A command that is stopped at one of many moments says nothing, and ends the loop that it is in.
local function test_a_stop_at_any_moment(tmp: string)
  served(tmp, function(prints: function(line: string, wanted: string))
    for _, ms in ipairs({ 1, 3, 6, 10, 14, 18, 23, 28, 35, 60, 100, 200 }) do
      prints(("timeout %.3f sh -c 'while true; do os -n -m c cosmic sh -c true; done'; echo $?"):format(ms / 1000), "124\n0")
    end
  end)
end

local function test_what_it_refuses(tmp: string)
  served(tmp, function(prints: function(line: string, wanted: string))
    prints("os -m c no-such-program-here; echo $?", "os: no-such-program-here: No such file or directory\n127\n0")
    prints("os -m c -d /no/such/place cosmic sh -c true; echo $?", "os: cosmic in /no/such/place: No such file or directory\n127\n0")
    prints("mkdir plain; os -m plain true; ls plain", "os: no commands at plain; -m DIR says where they are\n0")
    prints("os -m elsewhere true", "os: no commands at elsewhere; -m DIR says where they are\n126")
    prints("os -m c cosmic $(printf '\\377')", "os: a word is not UTF-8, which the commands do not take\n126")
    prints("os -m c", "os: give a command\nusage: os [-n] [-m DIR] [-d DIR] COMMAND [WORD]...\n2")
    prints("os -m c cosmic sh -c 'echo ${#1}' x $(head -c 100000 /dev/zero | tr '\\0' a)", "100000\n0")
  end)
end
