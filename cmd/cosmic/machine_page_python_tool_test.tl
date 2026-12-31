--- The host in Python, doc/guides/host.py, run as a program with the cases of `cosmic machine --page`.

local Child = require("cosmic.child")
local Fs = require("cosmic.fs")
local Proc = require("cosmic.proc")
local Test = require("cosmic.test")
local Cases = require("cmd.cosmic.machine_page_fixture")

Test.policy{
  profiles = { "cosmic", "system" },
  grants = { { path = "o/bin", letters = "rx" }, { path = "testdata/machine_page/", letters = "r" }, { path = "doc/guides/host.py", letters = "r" }, { path = "/usr/bin/python3", letters = "r" } },
  loopback = { "127.0.0.1" },
  requires = { "path:/usr/bin/python3" },
}

--- The one of the system, by its path: on the macOS of GitHub, PATH finds that of Homebrew first, which a test may not run.
local PYTHON = "/usr/bin/python3"

local function start(words: {string}, options: Child.Options): Child.Handle
  -- The host starts the `sh` of its PATH. This one starts `cosmic sh` as a child and not with `exec`, so a host must end
  -- the whole group. The PATH is for the start of cosmic, which needs programs such as `uname`.
  local bin = assert(options.cwd) .. "/bin"
  assert(Fs.mkdirs(bin))
  assert(Fs.write(bin .. "/sh", '#!/bin/sh\nPATH=/usr/bin:/bin "' .. assert(Proc.executable()) .. '" sh "$@"\nexit $?\n', 0x1ed))
  return assert(Child.start({ PYTHON, assert(Fs.absolute("doc/guides/host.py")), table.unpack(words) }, options))
end

--- A key signs in with the code first, and then without it. Only a page that is signed in has the sockets.
local function test_signs_in(tmp: string) Cases.signs_in(start, tmp) end

--- The socket `computer` starts programs of this computer and ends them, with the answers of the golden file.
local function test_serves_a_machine(tmp: string) Cases.serves_a_machine(start, tmp) end

--- A program ends before the socket that started it.
local function test_ends_its_program_first(tmp: string) Cases.ends_its_program_first(start, tmp) end

--- The programs of a page end when it goes away without a word, and when the host ends, also one that a shell started and
--- that takes no SIGTERM.
local function test_no_program_outlives_its_page(tmp: string)
  Cases.no_program_outlives_its_page(start, tmp)
end

--- A browser can cut a message into frames, with a ping between two of them.
local function test_joins_frames(tmp: string) Cases.joins_frames(start, tmp) end

--- An empty key is refused, because it would then need no code.
local function test_needs_a_key(tmp: string) Cases.needs_a_key(start, tmp) end

--- The page connects to a Unix socket by its path.
local function test_connects(tmp: string) Cases.connects(start, tmp) end

--- The bytes of a Unix socket reach the page, and the end of each direction does too.
local function test_carries_a_socket(tmp: string) Cases.carries_a_socket(start, tmp) end

--- A page that goes away ends the connection of its socket, also if the other end is silent. A reply
--- arrives whole from one that takes no more bytes.
local function test_either_end_goes_away(tmp: string) Cases.either_end_goes_away(start, tmp) end

--- A signal ends the command while the page has a socket open.
local function test_ends_with_an_open_socket(tmp: string)
  Cases.ends_with_an_open_socket(start, tmp)
end

--- Any other path is a file of the site.
local function test_gives_the_site(tmp: string) Cases.gives_the_site(start, tmp) end
