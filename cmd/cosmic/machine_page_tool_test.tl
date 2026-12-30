--- `cosmic machine --page` run as a program, with `cosmic machine --listen` as its socket `computer`.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local Test = require("cosmic.test")
local Cases = require("cmd.cosmic.machine_page_fixture")

Test.policy{ profiles = { "cosmic", "system" }, grants = { { path = "o/bin", letters = "rx" } }, loopback = { "127.0.0.1" } }

--- The machines of the hosts. A handle that is collected ends its child, so each is kept until this program ends.
local machines: mut {Child.Handle} = {}

--- Starts the host, with a machine of its own as the socket `computer`, which the host carries as any other.
local function start(words: {string}, options: Child.Options): Child.Handle
  local at = assert(options.cwd) .. "/computer.sock"
  local machine = Test.cosmic({ "machine", "--listen", at }, {
    env = options.env, cwd = options.cwd, ends_with_parent = true, timeout_ns = options.timeout_ns,
  })
  local handle = assert(Child.start(machine.argv, machine.options))
  machines[#machines + 1] = handle
  for _ = 1, 600 do
    if Fs.stat(at) ~= nil then break end
    assert(Clock.sleep(Clock.ms(50)))
  end
  local started = Test.cosmic({ "machine", "--socket", at, table.unpack(words) }, options)
  return assert(Child.start(started.argv, started.options))
end

--- A key signs in with the code first, and then without it. Only a page that is signed in has the sockets.
local function test_signs_in(tmp: string) Cases.signs_in(start, tmp, "computer") end

--- The socket `computer` starts programs of this computer and ends them.
local function test_serves_a_machine(tmp: string) Cases.serves_a_machine(start, tmp) end

--- The programs of a page end when it goes away without a word, and when the host ends, also one that a shell started and
--- that takes no SIGTERM.
local function test_no_program_outlives_its_page(tmp: string)
  Cases.no_program_outlives_its_page(start, tmp, "computer", function(name: string): string
    return assert(Json.encode({ id = "1", start = { words = { "sh", "-c", Cases.endless(name) } } }))
  end)
end

--- A browser can cut a message into frames, with a ping between two of them.
local function test_joins_frames(tmp: string) Cases.joins_frames(start, tmp) end

--- An empty key is refused, because it would then need no code.
local function test_needs_a_key(tmp: string) Cases.needs_a_key(start, tmp) end

--- The page connects to a Unix socket by its path.
local function test_connects(tmp: string) Cases.connects(start, tmp) end

--- The socket `computer` carries much to a Unix socket and back, as the app sends it.
local function test_carries_much(tmp: string) Cases.carries_much(start, tmp) end

--- The bytes of a Unix socket reach the page, and the end of each direction does too.
local function test_carries_a_socket(tmp: string) Cases.carries_a_socket(start, tmp, "computer") end

--- A program of this user offers sockets at `host.sock`, and the page and the program at `--to` reach them.
local function test_offers_sockets(tmp: string) Cases.offers_sockets(start, tmp) end

--- A page that goes away ends the connection of its socket, also if the other end is silent. A reply
--- arrives whole from one that takes no more bytes.
local function test_either_end_goes_away(tmp: string) Cases.either_end_goes_away(start, tmp) end

--- A page that goes away also ends the connection to a program that takes no bytes.
local function test_nobody_takes_the_bytes(tmp: string) Cases.nobody_takes_the_bytes(start, tmp) end

--- A signal ends the command while the page has a socket open.
local function test_ends_with_an_open_socket(tmp: string)
  Cases.ends_with_an_open_socket(start, tmp)
end

--- Any other path is a file of the site.
local function test_gives_the_site(tmp: string) Cases.gives_the_site(start, tmp) end
