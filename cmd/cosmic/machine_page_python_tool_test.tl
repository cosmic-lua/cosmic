--- The host in Python, doc/guides/host.py, run as a program with the cases of `cosmic machine --page`. It has no socket
--- `computer`. doc/guides/programs.py gives programs to it in the sockets folder, and a script stands in for their `claude`.

local Child = require("cosmic.child")
local Fs = require("cosmic.fs")
local Proc = require("cosmic.proc")
local Stream = require("cosmic.stream")
local Test = require("cosmic.test")
local Cases = require("cmd.cosmic.machine_page_fixture")

Test.policy{
  profiles = { "system" },
  env = { "PATH" },
  grants = { { path = "doc/guides/host.py", letters = "r" }, { path = "doc/guides/programs.py", letters = "r" } },
  loopback = { "127.0.0.1" },
  requires = { "program:python3" },
}

--- The program that it offers.
local OWN <const> = "claude"
--- Prints its arguments, then each line that it reads, and fails. With the model `first` or `last`, it runs until its end.
local CLAUDE <const> = [[#!/bin/sh
cd "$HOME"
for word; do
  case $word in
    --model=first) ]] .. Cases.endless("first") .. [[ ;;
    --model=last) ]] .. Cases.endless("last") .. [[ ;;
  esac
  printf '%s\n' "$word"
done
while read -r line; do printf 'got %s\n' "$line"; done
echo why it failed >&2
exit 3
]]

--- Starts the host in the home folder of `options`, and the programs with the script in their PATH. Returns once the
--- programs are offered.
local function start(words: {string}, options: Child.Options): Child.Handle
  local python = assert(Proc.find("python3"))
  local env: mut {string: string} = {}
  for name, value in pairs(assert(options.env)) do
    env[name] = value
  end
  local folder = assert(env["HOME"]) .. "/bin"
  assert(Fs.mkdirs(folder))
  assert(Fs.write(folder .. "/" .. OWN, CLAUDE))
  assert(Fs.chmod(folder .. "/" .. OWN, 0x1ed))
  local host = assert(Child.start({ python, assert(Fs.absolute("doc/guides/host.py")), table.unpack(words) }, {
    env = env, cwd = options.cwd, stdout = options.stdout, ends_with_parent = options.ends_with_parent, timeout_ns = options.timeout_ns,
  }))
  env["PATH"] = folder .. ":" .. (env["PATH"] or "")
  local programs = assert(Child.start({ python, assert(Fs.absolute("doc/guides/programs.py")) }, {
    env = env, cwd = options.cwd, stdout = "stream", ends_with_parent = true, timeout_ns = options.timeout_ns,
  }))
  local said = Stream.lines(assert(programs.stdout_stream)):next()
  assert(said is string and said:find(" has " .. OWN, 1, true) ~= nil, "the programs are not offered")
  return host
end

--- A key signs in with the code first, and then without it. Only a page that is signed in has the sockets.
local function test_signs_in(tmp: string) Cases.signs_in(start, tmp, OWN) end

--- The code is for one key, and a session has an end.
local function test_signs_in_one_key(tmp: string) Cases.signs_in_one_key(start, tmp) end

--- The page can start the programs that the host names, and no other. The host decides what reaches them.
local function test_serves_a_program(tmp: string) Cases.serves_a_program(start, tmp, OWN) end

--- The programs of a page end when it goes away without a word, and when the host ends, also one that a shell started and
--- that takes no SIGTERM.
local function test_no_program_outlives_its_page(tmp: string)
  Cases.no_program_outlives_its_page(start, tmp, OWN, function(name: string): string
    return '["--model=' .. name .. '"]'
  end)
end

--- A browser can cut a message into frames, with a ping between two of them.
local function test_joins_frames(tmp: string) Cases.joins_frames(start, tmp) end

--- An empty key is refused, because it would then need no code.
local function test_needs_a_key(tmp: string) Cases.needs_a_key(start, tmp) end

--- The bytes of a Unix socket reach the page, and the end of each direction does too.
local function test_carries_a_socket(tmp: string) Cases.carries_a_socket(start, tmp, OWN) end

--- A program of this user listens in the sockets folder, and the page and the program at `--to` reach it.
local function test_offers_sockets(tmp: string) Cases.offers_sockets(start, tmp) end

--- A page that goes away ends the connection of its socket, also if the other end is silent. A reply
--- arrives whole from one that takes no more bytes.
local function test_either_end_goes_away(tmp: string) Cases.either_end_goes_away(start, tmp) end

--- A signal ends the command while the page has a socket open.
local function test_ends_with_an_open_socket(tmp: string)
  Cases.ends_with_an_open_socket(start, tmp)
end

--- Any other path is a file of the site.
local function test_gives_the_site(tmp: string) Cases.gives_the_site(start, tmp) end
