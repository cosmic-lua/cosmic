--- `cosmic machine --page` run as a program.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Test = require("cosmic.test")
local Cases = require("cmd.cosmic.machine_page_fixture")

Test.policy{ profiles = { "cosmic", "system" }, grants = { { path = "o/bin", letters = "rx" }, { path = "testdata/machine_page/", letters = "r" } }, loopback = { "127.0.0.1" } }

local function start(words: {string}, options: Child.Options): Child.Handle
  local started = Test.cosmic({ "machine", table.unpack(words) }, options)
  return assert(Child.start(started.argv, started.options))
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

--- A page that goes away also ends the connection to a program that takes no bytes.
local function test_nobody_takes_the_bytes(tmp: string) Cases.nobody_takes_the_bytes(start, tmp) end

--- The same for a service.
local function test_a_service_takes_no_bytes(tmp: string)
  Cases.nobody_takes_the_bytes(start, tmp, "services")
end

--- A signal ends the command while the page has a socket open.
local function test_ends_with_an_open_socket(tmp: string)
  Cases.ends_with_an_open_socket(start, tmp)
end

--- A page that is signed in has the services that the host was started with, and no other. Each learns the session of its
--- caller, whatever name the page gives.
local function test_gives_the_named_services(tmp: string)
  Cases.gives_the_named_services(start, tmp)
end

--- A service that no page can have is refused at the start.
local function test_refuses_a_service()
  for _, case in ipairs({
      { "--service is for a page", "--service", "notes" },
      { "two services with the name cmd", "--page", "1", "--service", "/cmd", "--service", "/tmp/cmd.sock" },
      { "--service needs the name", "--page", "1", "--service", "" },
      { "--service needs the name", "--page", "1", "--service", "/tmp/" },
  }) do
    local started = Test.cosmic({ "machine", table.unpack(case, 2) }, { stderr = "capture", timeout_ns = Clock.seconds(30) })
    local ended = assert(Child.run(started.argv, started.options))
    assert(ended.code ~= 0 and ended.stderr!:find(case[1]!, 1, true) ~= nil, ended.stderr)
  end
end

--- Any other path is a file of the site.
local function test_gives_the_site(tmp: string) Cases.gives_the_site(start, tmp) end
