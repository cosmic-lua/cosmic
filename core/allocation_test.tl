--- The paths a C binding takes when an allocation fails, walked the way
--- Lua's own test suite walks them: run the same work with the first
--- allocation refused, then the second, and so on, until it runs with
--- every allocation granted. Each refusal raises "not enough memory"
--- wherever Lua asked for memory, or makes a C allocation of the core's
--- own (core/memory.h) return NULL, and each must leave nothing behind
--- -- no descriptor, no statement, no block on the C heap, no HTTP
--- transfer -- and nothing freed that is still in use.
---
--- "Nothing behind" is checked after a collection: when memory is so
--- short that Lua cannot even call a guard's close, the guard's __gc is
--- what releases it (core/guard.h), and a refusal walk reaches exactly
--- such points. Each run is followed by one, with allocations granted
--- again: a finalizer left pending would otherwise be run by a step of
--- the collector during the next run's refusals, fail to be called, and
--- never be called again.
---
--- Only the checked core can refuse an allocation (core/testing.h), and
--- CI runs this suite on it; any other core has no instrument to
--- refuse one with: this module requires `checked`, so another core finds
--- it not applicable, and core/instrument_test.tl checks that the
--- instruments raise there. The
--- walks that start the program again, or count the store's
--- databases, are core/allocation_tool_test.tl's and
--- core/allocation_store_test.tl's, so these stand while the tree moves.
--- The children-list walk is core/allocation_children_test.tl's: it
--- also requires the children file in this process's mounted /proc. The
--- maps walk, which only Linux takes, is core/allocation_maps_test.tl's.

local AllocationFixture = require("internal.build.allocation_fixture")
local rsa_fixture = require("internal.build.rsa_fixture")
local x509_fixture = require("internal.build.x509_fixture")
local Bigint = require("cosmic.bigint")
local Cipher = require("cosmic.cipher")
local HttpReplyFixture = require("internal.build.http_reply_fixture")
-- The raw X25519 on bytes, whose allocations are checked here.
local raw_cipher = require("internal.cosmic.cipher")
local Codec = require("cosmic.codec")
local Compress = require("cosmic.compress")
local Csv = require("cosmic.csv")
local CsvFile = require("cosmic.csv.file")
local Dns = require("cosmic.dns")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local Html = require("cosmic.html")
--- The raw joiner of chunks, whose buffer a parser hides.
local raw_chunks = require("internal.cosmic.chunks")
local Slots = require("cosmic.template.slots")
local raw_html = require("internal.cosmic.html")
local raw_delta = require("internal.cosmic.delta")
local Hpack = require("cosmic.http.hpack")
local Http = require("cosmic.http")
-- The raw trust store, whose loading the roots walk refuses.
local raw_x509 = require("internal.cosmic.x509")
local Image = require("cosmic.image")
local image_fixture = require("internal.build.image_fixture")
local Json = require("cosmic.json")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Protobuf = require("cosmic.protobuf")
-- The raw signing operations on bytes, which the fixtures build keys of.
local Sign = require("internal.cosmic.sign")
local Sqlite = require("cosmic.sqlite")
local SqliteFixture = require("internal.build.sqlite_fixture")
local scrypt = require("internal.cosmic.scrypt")
local type raw_sqlite = require("internal.cosmic.sqlite")
local Store = require("cosmic.store")
local sys = require("cosmic.sys")
local testing = require("internal.cosmic.testing")
local raw_compress = require("internal.cosmic.compress")
local type raw_socket = require("internal.cosmic.socket")
local type raw_process = require("internal.cosmic.process")
local Clock = require("cosmic.clock")
local Test = require("cosmic.test")
local unix_socket = require("internal.build.unix_socket")
local Vector = require("cosmic.vector")
local Xml = require("cosmic.xml")

--- The socket cases listen on the worker's own loopback. `store_text`: the source lookup inflates the row of
--- [`cosmic.compress`]'s source, which a pure store withholds.
Test.policy{ cpu_features = true, requires = { "checked" }, loopback = { "127.0.0.1" }, store_text = true }

local process = require("internal.cosmic.process")

local socket = require("internal.cosmic.socket")
local socket_fixture = require("internal.build.socket_fixture")

local function test_a_refused_allocation_raises_and_is_counted()
  -- Made before refusal starts: the closure is itself an allocation,
  -- and nothing after a refusal outside pcall could even report.
  local allocate = function(): {string} return { string.rep("x", 100) } end
  testing.fail_allocations(0)
  local ok = pcall(allocate) -- checked: alternatives_as_value
  local refused = testing.allow_allocations()
  assert(not ok, "a refused allocation must raise")
  assert(refused >= 1, "the refusal must be counted")
  assert(testing.allow_allocations() == 0, "the count starts over")
end

--- A sort of a plain list works in memory of its own, and in place where it is refused: it raises nothing.
local function test_a_sort_with_no_memory_is_done_in_place()
  local texts, numbers: mut {string}, mut {integer} = {}, {}
  for i = 1, 100 do
    texts[#texts + 1] = ("%03d"):format((i * 37) % 101)
    numbers[#numbers + 1] = (i * 37) % 101
  end
  testing.fail_allocations(0)
  table.sort(texts)
  table.sort(numbers)
  local refused = testing.allow_allocations()
  assert(refused == 2, "each sort asks for memory once: " .. tostring(refused))
  for i = 1, 100 do assert(numbers[i] == i and texts[i] == ("%03d"):format(i)) end
end

local function test_readdir_releases_its_directory_whenever_an_allocation_fails(tmp: string)
  assert(sys.mkdir(tmp .. "/d"))
  for i = 1, 40 do
    local _, _ = sys.close((assert(sys.open(tmp .. "/d/entry-" .. tostring(i), sys.O_CREAT | sys.O_WRONLY, 420))))
  end
  local before = AllocationFixture.next_descriptor(tmp)
  local ended = AllocationFixture.under_every_failure(function()
    assert(sys.readdir(tmp .. "/d"))
  end)
  assert(ended > 0, "listing forty entries allocates")
  collectgarbage("collect")
  local after = AllocationFixture.next_descriptor(tmp)
  assert(after == before, "a refused allocation left descriptor " .. tostring(before) .. " open")
end

local function test_the_store_finalizes_its_statement_whenever_an_allocation_fails()
  local before = testing.open_statements()
  local ended = AllocationFixture.under_every_failure(function()
    assert(Store.bytecode("cosmic.fs"))
  end)
  ended = ended + AllocationFixture.under_every_failure(function()
    Store.meta("runtime_basis")
  end)
  assert(ended > 0, "copying a module's bytes out allocates")
  collectgarbage("collect")
  assert(testing.open_statements() == before,
    "a refused allocation left " .. tostring((testing.open_statements() - before)) ..
      " statements open")
end

--- print builds its line in a buffer that moves to the heap past 1 KB;
--- a refusal at any point of that must raise, never free the buffer out
--- from under itself.
local function test_print_survives_every_refused_allocation()
  local long = string.rep(".", 1100)
  local ended = AllocationFixture.under_every_failure(function()
    print("allocation_test: a long print under refusal ->", long, 42)
  end)
  assert(ended > 0, "a line past the inline buffer allocates")
end

--- open_temporary builds its result with the descriptor already open; a
--- refusal while it does must close it, not leave it to the process.
local function test_open_temporary_closes_its_descriptor_whenever_an_allocation_fails(tmp: string)
  local path = tmp .. "/t"
  local before = AllocationFixture.next_descriptor(tmp)
  -- Taken on the line that makes the call, so no hook runs between the
  -- binding's return and the test holding what it returned.
  local received: sys.TemporaryFile? = nil
  local opened = 0
  local ended = AllocationFixture.under_every_failure(function()
    received = sys.open_temporary(path, 420)
  end, function()
    local value = received
    if value ~= nil then
      local _, _ = sys.close(value.fd)
      received = nil
      opened = opened + 1
    end
  end)
  assert(ended > 0, "building the answer allocates")
  assert(opened >= 1, "the run with nothing refused opens a file")
  collectgarbage("collect")
  local after = AllocationFixture.next_descriptor(tmp)
  assert(after == before, "a refused allocation left descriptor " .. tostring(before) .. " open")
end

--- execve holds its argv and environment arrays while it fills them from
--- the tables; a refusal at any point of that, and a failed execve after
--- it, must come back through the guards that free them.
local function test_execve_survives_every_refused_allocation(tmp: string)
  local missing = tmp .. "/no-such-program"
  local ended = AllocationFixture.under_every_failure(function()
    local ok, trouble = sys.execve(missing, { missing, "an argument" }, { NAME = "value" })
    assert(ok == false and trouble ~= nil, -- checked: compare_disjoint
      "a program that is not there cannot run")
  end)
  assert(ended > 0, "joining the environment allocates")
end

--- A pipe is made after its result is: a refusal leaves neither end open.
local function test_pipe_leaves_no_end_open_whenever_an_allocation_fails(tmp: string)
  local before = AllocationFixture.next_descriptor(tmp)
  -- Taken on the line that makes the call, and released in `settle`, so
  -- a refused coverage hook cannot fall between the two.
  local received: sys.Pipe? = nil
  local made = 0
  local ended = AllocationFixture.under_every_failure(function()
    received = sys.pipe()
  end, function()
    local pipe = received
    if pipe ~= nil then
      local _, _ = sys.close(pipe.reader)
      local _, _ = sys.close(pipe.writer)
      received = nil
      made = made + 1
    end
  end)
  assert(ended > 0, "building the answer allocates")
  assert(made >= 1, "the run with nothing refused makes a pipe")
  local after = AllocationFixture.next_descriptor(tmp)
  assert(after == before, "a refused allocation left descriptor " .. tostring(before) .. " open")
end

--- A socket owns its descriptor from the call that makes it: a refusal
--- anywhere after -- before [`cosmic.net`] has wrapped it, or while it
--- builds the wrap -- leaves none to the process. Over the loopback, which
--- needs no socket file.
local function test_net_leaves_no_descriptor_whenever_an_allocation_fails(tmp: string)
  local before = AllocationFixture.next_descriptor(tmp)
  local ended = AllocationFixture.under_every_failure(function()
    local server <close> = assert(Net.listen(Net.tcp("127.0.0.1", 0), { timeout_ns = Clock.seconds(5) }))
    local client <close> = assert(Net.connect(server.address, { timeout_ns = Clock.seconds(5) }))
    local accepted <close> = assert(server:accept())
    assert(client:write("hello"))
    assert(Test.chunk(accepted) == "hello")
  end)
  assert(ended > 0, "listening, connecting and accepting allocate")
  local after = AllocationFixture.next_descriptor(tmp)
  assert(after == before, "a refused allocation left descriptor " .. tostring(before) .. " open")
end

--- Every allocation in making sockets and receiving packets is walked;
--- ownership is in place before the wrapper or sender table is built.
local function test_udp_leaves_no_descriptor_whenever_an_allocation_fails(tmp: string)
  local before = AllocationFixture.next_descriptor(tmp)
  local ended = AllocationFixture.under_every_failure(function()
    local server <close> = assert(Net.datagram(Net.udp("127.0.0.1", 0)))
    local client <close> = assert(Net.datagram(Net.udp("127.0.0.1", 0)))
    assert(client:send("hello", server.address))
    local packet = assert(server:receive(Clock.seconds(5)))
    assert(packet.data == "hello" and packet.address.port == client.address.port)
    assert(server:send("", packet.address))
    assert(assert(client:receive(Clock.seconds(5))).data == "")
  end)
  assert(ended > 0, "binding and receiving allocate")
  assert(AllocationFixture.next_descriptor(tmp) == before, "a refused allocation left descriptor " .. tostring(before) .. " open")
end

--- A packet given to receive is left as it was when an allocation in
--- receiving into it is refused: the strings and any address table are
--- made before its first field is written.
local function test_a_packet_received_into_is_whole_whenever_an_allocation_fails(tmp: string)
  local before = AllocationFixture.next_descriptor(tmp)
  local ended = AllocationFixture.under_every_failure(function()
    local server <close> = assert(Net.datagram(Net.udp("127.0.0.1", 0), { timeout_ns = Clock.seconds(5) }))
    local client <close> = assert(Net.datagram(Net.udp("127.0.0.1", 0), { timeout_ns = Clock.seconds(5) }))
    local into: raw_socket.Packet = { data = "old", hops = 300, address = { kind = "udp", host = "0.0.0.0", port = 1 } }
    assert(client:send("hello", server.address))
    local ok, packet = pcall(function(): raw_socket.Packet?
      local got, _ = server:receive(nil, into)
      return got
    end)
    if not ok or packet == nil then
      assert(into.data == "old" and into.hops == 300)
      assert(into.address.host == "0.0.0.0" and into.address.port == 1)
    else
      assert(rawequal(packet, into) and into.data == "hello")
    end
  end)
  assert(ended > 0, "binding and receiving allocate")
  assert(AllocationFixture.next_descriptor(tmp) == before, "a refused allocation left descriptor " .. tostring(before) .. " open")
end

--- A lookup from a hosts file, which opens no socket, under every
--- refusal: each raises or returns, no descriptor is left open, and the
--- next lookup returns the same. c-ares allocates on the counted heap in
--- this core (core/testing_checked.c), so its allocations are refused too,
--- and a channel left shows as its blocks.
local function test_resolve_leaves_no_descriptor_whenever_an_allocation_fails(tmp: string)
  local hosts = tmp .. "/hosts"
  assert(Fs.write(hosts, "192.0.2.1 a.example.test\n2001:db8::1 a.example.test\n"))
  local before = AllocationFixture.next_descriptor(tmp)
  local bytes, blocks = testing.c_heap()
  local ended = AllocationFixture.under_every_failure(function()
    local found = assert(Net.resolve("a.example.test", { hosts_file = hosts, timeout_ns = Clock.seconds(5) }))
    assert(#found == 2)
  end)
  assert(ended > 0, "answering allocates")
  AllocationFixture.assert_c_heap(bytes, blocks, "resolving under refusal")
  assert(AllocationFixture.next_descriptor(tmp) == before, "a refused allocation left descriptor " .. tostring(before) .. " open")
end

--- A lookup keeps a c-ares channel: under every refusal, started,
--- stepped and ended, it leaves no descriptor open and its Lookup's
--- `step` and `result` return or raise.
local function test_lookup_leaves_no_descriptor_whenever_an_allocation_fails(tmp: string)
  local hosts = tmp .. "/hosts"
  assert(Fs.write(hosts, "192.0.2.1 a.example.test\n"))
  local before = AllocationFixture.next_descriptor(tmp)
  local bytes, blocks = testing.c_heap()
  local ended = AllocationFixture.under_every_failure(function()
    local answered <close> = assert(socket.lookup("a.example.test", 5000, nil, hosts))
    assert(answered:step(nil, nil))
    assert(#assert(answered:result()) == 1)
  end)
  assert(ended > 0, "starting a lookup allocates")
  AllocationFixture.assert_c_heap(bytes, blocks, "a lookup under refusal")
  assert(AllocationFixture.next_descriptor(tmp) == before, "a refused allocation left descriptor " .. tostring(before) .. " open")
end

--- A lookup of records, answered over loopback: the question c-ares makes
--- and writes, the search, the response it reads and the copy kept for
--- `answer`. A refusal of any allocation of these, c-ares's own among
--- them, leaves no descriptor and no block.
local function test_a_record_lookup_leaves_nothing_whenever_an_allocation_fails(tmp: string)
  local server <close> = assert(Net.datagram(Net.udp("127.0.0.1", 0)))
  local servers = "127.0.0.1:" .. tostring(server.address.port)
  local text: Dns.Record = { name = "a.example.test", type = Dns.TXT, class = Dns.IN, cache_flush = false, ttl_seconds = 60,
    txt = { "found" } }
  local before = AllocationFixture.next_descriptor(tmp)
  local bytes, blocks = testing.c_heap()
  local ended = AllocationFixture.under_every_failure(function()
    local lookup <close> = assert(socket.lookup("a.example.test", 5000, servers, nil, false, Dns.TXT))
    assert(not lookup:step(nil, nil))
    local asked = assert(server:receive(0))
    local query = assert(Dns.decode(asked.data))
    assert(server:send(assert(Dns.encode({ ...Dns.reply(query), answers = { text } })), asked.address))
    assert(lookup:wait(5000))
    local response = assert(lookup:answer())
    local found = assert(Dns.decode(response))
    assert(assert(found.answers[1]).name == "a.example.test")
  end, function()
    -- A query a refused run left unread is not the next run's.
    local stale = server:receive(0)
    while stale ~= nil do stale = server:receive(0) end
  end)
  assert(ended > 0, "a lookup of records allocates")
  AllocationFixture.assert_c_heap(bytes, blocks, "a record lookup under refusal")
  assert(AllocationFixture.next_descriptor(tmp) == before, "a refused allocation left descriptor " .. tostring(before) .. " open")
end

--- With one allocation refused and the rest granted, a lookup of records
--- still ends, answered or failed: no query is left with no timer to end
--- it. The server answers each query with the response code `rcode`: 0
--- ends the query, and 2, a server's failure, has c-ares send it again.
--- Some run is sent it `sends` times or more before its refusal, which may
--- have it sent again whatever the code: not each run, as a slow one may
--- spend a try on c-ares's timer.
local function ends_whichever_allocation_fails(rcode: integer, sends: integer)
  local server <close> = assert(Net.datagram(Net.udp("127.0.0.1", 0)))
  local servers = "127.0.0.1:" .. tostring(server.address.port)
  local bytes, blocks = testing.c_heap()
  local lookup: raw_socket.Lookup? = nil
  local ended = false
  local function begin()
    lookup = socket.lookup("a.example.test", 200, servers, nil, false, Dns.TXT)
    ended = lookup == nil
  end
  local function advance()
    local running = lookup
    if running == nil then return end
    local _, _ = running:wait(200)
    ended = running:step(nil, nil)
  end
  local walked, most = 0, 0
  for after = 0, 10000 do
    local received = 0
    -- What is granted before the refusal, less what c-ares's part of the run has used of it. The server's own
    -- allocations, between the parts, are not of the walk.
    local left = after
    local spent = false
    local function part(work: function()): boolean
      if not spent then testing.fail_allocations(left, true) end
      local ok, _ = pcall(work)
      local refused, used = testing.allow_allocations()
      if refused > 0 then spent = true elseif not spent then left = left - used end
      return ok
    end
    lookup, ended = nil, false
    ended = not part(begin) or ended
    local deadline = Clock.monotonic_ns() + Clock.seconds(5)
    while not ended do
      local asked = server:receive(0)
      if asked ~= nil then
        if not spent then received = received + 1 end
        local query = assert(Dns.decode(asked.data))
        assert(server:send(assert(Dns.encode({ ...Dns.reply(query), rcode = rcode })), asked.address))
      end
      local _ = part(advance)
      assert(ended or Clock.monotonic_ns() < deadline, ("the lookup does not end with allocation %d refused"):format(after))
    end
    local finished = lookup
    if finished ~= nil then finished:close() end
    lookup = nil
    -- A lookup that did not begin is the collector's to release, and not in a later run's refusal.
    collectgarbage("collect")
    -- A query the run ended without reading is not the next run's.
    local stale = server:receive(0)
    while stale ~= nil do stale = server:receive(0) end
    most = math.max(most, received)
    if not spent then break end
    walked = walked + 1
  end
  assert(walked > 0, "a lookup of records allocates")
  assert(most >= sends, ("the query was sent %d times"):format(most))
  AllocationFixture.assert_c_heap(bytes, blocks, "a record lookup with one refusal")
end

local function test_a_record_lookup_answered_ends_whichever_allocation_fails()
  ends_whichever_allocation_fails(0, 1)
end

local function test_a_record_lookup_sent_again_ends_whichever_allocation_fails()
  ends_whichever_allocation_fails(2, 2)
end

--- A unix listener owns its socket file too: a refusal anywhere leaves
--- neither the descriptor nor the file to the process, and the next
--- listener takes the same path.
local function test_net_leaves_no_descriptor_or_socket_file_whenever_an_allocation_fails(
    tmp: string)
  unix_socket.skip_if_refused(tmp)
  local path = tmp .. "/s.sock"
  local before = AllocationFixture.next_descriptor(tmp)
  local ended = AllocationFixture.under_every_failure(function()
    local server <close> = assert(Net.listen(Net.unix(path), { timeout_ns = Clock.seconds(5) }))
    local client <close> = assert(Net.connect(server.address, { timeout_ns = Clock.seconds(5) }))
    local accepted <close> = assert(server:accept())
    assert(client:write("hello"))
    assert(Test.chunk(accepted) == "hello")
  end)
  assert(ended > 0, "listening, connecting and accepting allocate")
  local after = AllocationFixture.next_descriptor(tmp)
  assert(after == before, "a refused allocation left descriptor " .. tostring(before) .. " open")
  assert(sys.lstat(path) == nil, "a refused allocation left the socket file behind")
end

--- The same holds of a connect that waits through a run: a refusal
--- anywhere, a run torn down by one included, leaves no descriptor to
--- the process.
local function test_net_in_a_run_leaves_no_descriptor_whenever_an_allocation_fails(tmp: string)
  local before = AllocationFixture.next_descriptor(tmp)
  local ended = AllocationFixture.under_every_failure(function()
    local server <close> = assert(Net.listen(Net.tcp("127.0.0.1", 0), { timeout_ns = Clock.seconds(5) }))
    Poll.run(function()
      local client <close> = assert(Net.connect(server.address, { timeout_ns = Clock.seconds(5) }))
      local accepted <close> = assert(server:accept())
      assert(client:write("x"))
      assert(Test.chunk(accepted) == "x")
    end)
  end)
  assert(ended > 0, "connecting in a run allocates")
  local after = AllocationFixture.next_descriptor(tmp)
  assert(after == before, "a refused allocation left descriptor " .. tostring(before) .. " open")
end

--- A run's epoll instance is numbered past what `next_descriptor` sees, so every descriptor is counted: a refusal as the
--- run makes its set, or makes it again where the instance took a number that is waited on, leaves none open.
local function test_a_runs_epoll_set_leaves_no_descriptor_whenever_an_allocation_fails()
  local ends = assert(sys.pipe())
  -- What the run's first instance is numbered, as nothing else is opened there.
  local taken, _, _ = sys.epoll_create()
  if taken ~= nil then local _, _ = sys.close(taken) end
  local before = testing.open_descriptors()
  local ended = AllocationFixture.under_every_failure(function()
    Poll.run(function()
      -- Both in the first poll, so the number is waited on as the instance is made.
      assert(Poll.wait_any({ ends.writer, taken or ends.writer }, { sys.POLLOUT, sys.POLLOUT }, Clock.seconds(5)))
    end)
  end)
  local after = testing.open_descriptors()
  assert(sys.close(ends.reader))
  assert(sys.close(ends.writer))
  assert(ended > 0, "a run allocates")
  assert(after == before, "a refused allocation left a descriptor open")
end

--- A run makes its set again after an event of a file it no longer knows: one closed under a wait, and open elsewhere.
--- The new instance most often takes the old one's number, and a refusal leaves neither open.
local function test_a_set_made_again_leaves_no_descriptor_whenever_an_allocation_fails()
  local ends = assert(sys.pipe())
  assert(sys.set_nonblocking(ends.reader, true))
  local before = testing.open_descriptors()
  local copy = -1
  local ended = AllocationFixture.under_every_failure(function()
    local _, _ = sys.read(ends.reader, 4096)
    Poll.run(function()
      copy = assert(sys.dup(ends.reader))
      local waiter = Poll.spawn(function() local _, _ = Poll.readable(copy, Clock.seconds(5)) end)
      assert(Clock.sleep(0))
      assert(Clock.sleep(0))
      local _, _ = sys.close(copy)
      copy = -1
      assert(sys.write(ends.writer, "x") == 1)
      assert(waiter:join())
      -- One wait hears of the copy's file, and the next makes the set again.
      for _ = 1, 3 do
        assert(Poll.readable(ends.reader, Clock.seconds(5)))
      end
    end)
  end, function()
    -- The copy is the test's own to close, which a refusal may have kept it from.
    if copy >= 0 then assert(sys.close(copy)) end
    copy = -1
  end)
  local after = testing.open_descriptors()
  assert(sys.close(ends.reader))
  assert(sys.close(ends.writer))
  assert(ended > 0, "a run allocates")
  assert(after == before, "a refused allocation left a descriptor open")
end

local assert_c_heap = AllocationFixture.assert_c_heap

--- `getgroups` lists the groups into a block Lua owns, not the C heap's,
--- so a refusal of the list's table after it leaves nothing behind.
local function test_getgroups_leaves_nothing_whenever_an_allocation_fails()
  local bytes, blocks = testing.c_heap()
  local ended = AllocationFixture.under_every_failure(function()
    assert(sys.getgroups())
  end)
  assert(ended > 0, "listing the groups allocates")
  assert_c_heap(bytes, blocks, "getgroups under refusal")
end

--- `getifaddrs` holds libc's list in a guard while it builds the table, so
--- a refusal anywhere in the table frees it; a core that has no
--- `getifaddrs` (every one but Darwin's) fails with ENOSYS under refusal
--- too.
local function test_getifaddrs_survives_every_refused_allocation()
  local darwin = assert(sys.uname()).sysname == "Darwin"
  local bytes, blocks = testing.c_heap()
  local ended = AllocationFixture.under_every_failure(function()
    local listed, why, errno = sys.getifaddrs()
    if darwin then assert(listed ~= nil, why) else assert(listed == nil and errno == sys.ENOSYS) end
  end)
  assert(not darwin or ended > 0, "the list's table allocates")
  assert_c_heap(bytes, blocks, "getifaddrs under refusal")
end

--- `interfaces` holds libc's list in a guard as `getifaddrs` does, so a
--- refusal anywhere in the table frees it.
local function test_interfaces_survives_every_refused_allocation()
  local bytes, blocks = testing.c_heap()
  local ended = AllocationFixture.under_every_failure(function()
    assert(socket.interfaces())
  end)
  assert(ended > 0, "the list's table allocates")
  assert_c_heap(bytes, blocks, "interfaces under refusal")
end

--- The C heap counts what the core's C allocates and frees, and a
--- refused C allocation is counted with Lua's.
local function test_the_c_heap_counts_its_blocks_and_refusals()
  collectgarbage("collect")
  local bytes, blocks = testing.c_heap()
  do
    local _stream = assert(Compress.decoder("raw"))
    local held_bytes, held_blocks = testing.c_heap()
    assert(held_blocks == blocks + 1 and held_bytes > bytes, "a decoder holds its window")
  end
  assert_c_heap(bytes, blocks, "a collected decoder")
  -- Some run grants the userdata and refuses the window alone: the
  -- decoder returns nil and a Failure for that refused C allocation,
  -- which is a Lua table, so every allocation after the one refused is
  -- granted.
  local answered = false
  -- Made before any refusal, so a refused allocation is the decoder's.
  local function decoder_said(): string
    local made, trouble = raw_compress.inflater("raw")
    if made == nil then return trouble.message end
    return ""
  end
  for after = 0, 100 do
    testing.fail_allocations(after, true)
    local ok, said = pcall(decoder_said)
    local refused = testing.allow_allocations()
    if ok and said ~= "" then
      assert(said == "compress: out of memory", said)
      assert(refused >= 1, "the refused window is counted")
      answered = true
      break
    end
    if refused == 0 then break end
  end
  assert(answered, "no run refused the window alone")
  assert_c_heap(bytes, blocks, "a refused decoder")
end

--- "hello, cosmic!", as `xz -c`, `bzip2 -c` and `zstd -c` write it.
local hello = "hello, cosmic!"
local hello_xz = "\253\55\122\88\90\0\0\4\230\214\180\70\2\0\33\1\28\0\0\0\16\207\88\204\1\0\13\104\101\108\108\111\44\32\99\111\115\109\105\99\33\0\0\0\195\231\225\101\211\83\88\122\0\1\38\14\8\27\224\4\31\182\243\125\1\0\0\0\0\4\89\90"
local hello_zst = "\40\181\47\253\4\88\113\0\0\104\101\108\108\111\44\32\99\111\115\109\105\99\33\150\176\201\168"
local hello_bz2 = "\66\90\104\57\49\65\89\38\83\89\153\84\167\133\0\0\3\17\128\96\4\10\102\136\0\32\0\34\0\30\160\128\105\166\135\131\39\44\211\152\60\93\201\20\225\66\66\101\82\158\20"

--- Decodes `packed` with `stream` in two pieces and at most four bytes
--- an update, so input is kept back between updates, and returns what
--- came out.
local function decode_in_pieces(stream: Compress.Stream, packed: string): string
  local parts: mut {string} = {}
  local half = #packed // 2
  for _, piece in ipairs({ packed:sub(1, half), packed:sub(half + 1) }) do
    while true do
      parts[#parts + 1] = assert(stream:update(piece, 4))
      if not stream:pending() then break end
      piece = ""
    end
  end
  parts[#parts + 1] = assert(stream:finish())
  return table.concat(parts)
end

local record Decoding
  name: string
  make: function(): (Compress.Stream) | (nil, Failure)
  input: string
end

--- Every decoder, over a small vector with bytes trailing it, and the
--- deflater, whenever an allocation fails: a refusal raises or returns
--- nil and a message, and leaves no block behind.
local function test_compress_leaves_nothing_whenever_an_allocation_fails()
  local function packed(format: Compress.Format): string
    local encoder = assert(Compress.encoder(format))
    return assert(encoder:update(hello)) .. assert(encoder:finish())
  end
  local decodings: {Decoding} = {
    { name = "raw", input = packed("raw"),
      make = function(): (Compress.Stream) | (nil, Failure) return Compress.decoder("raw") end },
    { name = "zlib", input = packed("zlib"),
      make = function(): (Compress.Stream) | (nil, Failure) return Compress.decoder("zlib") end },
    { name = "gzip", input = packed("gzip") .. "trailing",
      make = function(): (Compress.Stream) | (nil, Failure) return Compress.decoder("gzip") end },
    { name = "xz", input = hello_xz .. "trailing",
      make = function(): (Compress.Stream) | (nil, Failure) return Compress.decoder("xz") end },
    { name = "bz2", input = hello_bz2 .. "trailing",
      make = function(): (Compress.Stream) | (nil, Failure) return Compress.decoder("bz2") end },
    { name = "zstd", input = hello_zst .. "trailing",
      make = function(): (Compress.Stream) | (nil, Failure) return Compress.decoder("zstd") end },
  }
  collectgarbage("collect")
  local bytes, blocks = testing.c_heap()
  local ended = 0
  for _, decoding in ipairs(decodings) do
    ended = ended + AllocationFixture.under_every_failure(function()
      local stream = assert(decoding.make())
      assert(decode_in_pieces(stream, decoding.input) == hello, decoding.name .. " decodes")
      assert(stream:done(), decoding.name .. " is done")
    end)
    assert_c_heap(bytes, blocks, decoding.name .. " decoding under refusal")
  end
  ended = ended + AllocationFixture.under_every_failure(function()
    local encoder = assert(Compress.encoder("gzip"))
    local out = assert(encoder:update(string.rep(hello, 64))) .. assert(encoder:finish())
    assert(#out > 0)
  end)
  assert_c_heap(bytes, blocks, "deflating under refusal")
  local encoders: {Compress.Format} = { "zstd", "xz", "bz2" }
  for _, format in ipairs(encoders) do
    ended = ended + AllocationFixture.under_every_failure(function()
      local encoder = assert(Compress.encoder(format, { level = 1 }))
      local out = assert(encoder:update(string.rep(hello, 64))) .. assert(encoder:finish())
      assert(#out > 0)
    end)
    assert_c_heap(bytes, blocks, format .. " encoding under refusal")
  end
  assert(ended > 0, "decoding allocates")
end

--- A one-byte update allocates nothing in proportion to the codec's
--- output slice: after fifty updates to warm the stream and the coverage
--- hook, 1950 more of each bzip2, xz and zstd decoder and of the zstd encoder
--- run on 50 granted allocations (they need fewer than 5; a slice boxed
--- per update needs thousands). Counting allocations, not time, keeps
--- this from flaking.
local function test_one_byte_updates_do_not_allocate_a_slice_each()
  local noise: mut {string} = {}
  local x = 4242
  for i = 1, 3000 do
    x = (x * 1103515245 + 12345) % 2147483648
    noise[i] = string.char((x >> 16) % 256)
  end
  local plain = table.concat(noise)
  local record Case
    name: string
    input: string
    make: function(): (Compress.Stream) | (nil, Failure)
  end
  local cases: {Case} = {
    { name = "zstd encoder", input = plain,
      make = function(): (Compress.Stream) | (nil, Failure) return Compress.encoder("zstd") end },
    { name = "zstd decoder", input = assert(Compress.encode("zstd", plain)),
      make = function(): (Compress.Stream) | (nil, Failure) return Compress.decoder("zstd") end },
    -- Many small streams, one after another: each starts the decoder anew.
    { name = "xz decoder", input = hello_xz:rep(40),
      make = function(): (Compress.Stream) | (nil, Failure) return Compress.decoder("xz") end },
    { name = "bz2 decoder", input = hello_bz2:rep(40),
      make = function(): (Compress.Stream) | (nil, Failure) return Compress.decoder("bz2") end },
  }
  local count = 2000
  local warm = 50
  local granted = 50
  for _, case in ipairs(cases) do
    -- The one-byte inputs, and the stream, are made before refusal starts.
    local pieces: mut {string} = {}
    for i = 1, count do
      pieces[#pieces + 1] = case.input:sub(i, i)
    end
    local stream = assert(case.make())
    local function run(first: integer): integer
      for i = first, count do
        local out, _ = stream:update(assert(pieces[i]))
        if out == nil then return i end
      end
      return count + 1
    end
    for i = 1, warm do
      assert(stream:update(assert(pieces[i])))
    end
    testing.fail_allocations(granted)
    local done, reached = pcall(run, warm + 1)
    local refused = testing.allow_allocations()
    assert(done and refused == 0 and reached == count + 1,
      case.name .. " allocated past " .. tostring(granted) .. " in " .. tostring(reached) .. " updates")
  end
end

--- A JPEG's EXIF that names orientation 6.
local EXIF_6 <const> = "\xff\xe1" .. string.pack(">I2", 34) .. "Exif\0\0MM\0\42" ..
  string.pack(">I4I2I2I2I4I2I2I4", 8, 1, 0x112, 3, 1, 6, 0, 0)

--- A decoded image is a block of the C heap that Lua is given as a string:
--- a refusal at any step, that one's too, leaves none of it, and neither
--- does an image that is refused half way.
local function test_an_image_leaves_nothing_whenever_an_allocation_fails()
  local png = assert(Codec.unbase64(
    "iVBORw0KGgoAAAANSUhEUgAAAAIAAAABCAYAAAD0In+KAAAAEUlEQVR4nGP4z8Dwn4HhfwMAD3oDfgvLLrEAAAAASUVORK5CYII="))
  local parts: mut {string} = {}
  for i = 1, 64 * 64 do
    parts[i] = string.char((i * 97) % 251, (i * 61) % 241, (i * 193) % 239, 255)
  end
  local noise = { width = 64, height = 64, rgba = table.concat(parts) }
  collectgarbage("collect")
  local bytes, blocks = testing.c_heap()
  local ended = AllocationFixture.under_every_failure(function()
    local image = assert(Image.decode(png))
    assert(image.rgba == "\255\0\0\255\0\0\255\128")
    local again = assert(Image.encode(image))
    assert(assert(Image.info(again)).width == 2)
    assert(assert(Image.resize(image, 3, 2)).height == 2)
    -- One the core resizes on its side.
    assert(assert(Image.resize(noise, 1, 256)).height == 256)
    -- Larger than what is first taken for it.
    assert(#assert(Image.encode(noise, { format = "jpeg", quality = 100 })) > 8192)
    -- Turned as it is decoded: an orientation of 6 beside the picture.
    local photo = assert(Image.encode(image, { format = "jpeg" }))
    local turned = assert(Image.decode(photo:sub(1, 2) .. EXIF_6 .. photo:sub(3)))
    assert(turned.width == 1 and turned.height == 2)
    local cut, why = Image.decode(png:sub(1, 45))
    assert(cut == nil and (tostring(why) == "image: truncated PNG" or tostring(why) == "image: out of memory"))
  end)
  assert(ended > 0, "an image allocates")
  assert_c_heap(bytes, blocks, "an image under refusal")
end

--- The frames of an animation hold a canvas, and a second one where a frame
--- is taken off again, until they are closed or refused.
local function test_frames_leave_nothing_whenever_an_allocation_fails()
  local gif = image_fixture.gif_header(1, 1) .. image_fixture.gif_frame(0, 0, 1, 1, "\1", nil, false, 3) ..
    image_fixture.gif_frame(0, 0, 1, 1, "\2")
  local webp = image_fixture.webp(image_fixture.vp8x(2, 17, 9) .. image_fixture.anmf(0, 0, 17, 9, image_fixture.WEBP_LOSSLESS:sub(13)))
  collectgarbage("collect")
  local bytes, blocks = testing.c_heap()
  local ended = AllocationFixture.under_every_failure(function()
    for _, image in ipairs({ gif, webp }) do
      local frames <close> = assert(Image.frames(image))
      for _ = 1, 2 do
        local frame, why = frames:next()
        if frame == nil then error(why) end
      end
    end
  end)
  assert(ended > 0, "frames allocate")
  assert_c_heap(bytes, blocks, "frames under refusal")
end

--- A loop that drops each image holds a few at a time, though Lua counts no
--- byte of them: 4 MiB an image, and 64 MiB before a collection.
local function test_a_loop_over_images_holds_few_of_them()
  collectgarbage("collect")
  local start = testing.c_heap()
  local most = 0
  local gif: mut {string} = { image_fixture.gif_header(1024, 1024) }
  for _ = 1, 50 do
    gif[#gif + 1] = image_fixture.gif_frame(0, 0, 1, 1, "\1")
  end
  local bytes = table.concat(gif)
  local frames <close> = assert(Image.frames(bytes .. ";"))
  while true do
    local frame, why = frames:next()
    if frame == nil then error(why) end
    if frame == false then break end
    most = math.max(most, testing.c_heap() - start)
  end
  assert(most < (100 << 20), ("%d bytes over frames"):format(most))
  collectgarbage("collect")
  -- After the last frame the canvas is gone, with the frames still open.
  assert(testing.c_heap() - start < (1 << 20), "the canvas outlives the last frame")
  most = 0
  for _ = 1, 50 do
    assert(Image.decode(table.concat(gif, "", 1, 2)))
    most = math.max(most, testing.c_heap() - start)
  end
  assert(most < (100 << 20), ("%d bytes over images"):format(most))
end

--- `deflate` and `inflate` in a query, and the store's source lookup
--- that inflates a row, leave no block on the C heap whenever an
--- allocation fails, and give the whole text back when none does.
local function test_deflate_and_inflate_leave_nothing_whenever_an_allocation_fails()
  local db = assert(Sqlite.memory())
  local text = string.rep("deflated source, inflated again\n", 64)
  collectgarbage("collect")
  local bytes, blocks = testing.c_heap()
  local ended = AllocationFixture.under_every_failure(function()
    local rows = assert(db:rows("SELECT inflate(deflate(?1))",
      { { text = text } }))
    local row = assert(rows[1], "the query answers a row")
    assert(row:blob(1) == text)
  end)
  assert(ended > 0, "a query allocates")
  -- Closed first: the handle keeps the query's statement, and its copy of the SQL, for the next run of it.
  assert(db:close())
  assert_c_heap(bytes, blocks, "deflate and inflate under refusal")
  ended = AllocationFixture.under_every_failure(function()
    local source = assert(Store.source("cosmic.compress"))
    assert(source:find("function Compress.encode", 1, true) ~= nil)
  end)
  assert(ended > 0, "a source lookup allocates")
  assert_c_heap(bytes, blocks, "the source lookup under refusal")
end

--- The vector functions parse, copy and build blobs and text with
--- SQLite's allocator; a refusal in any of them leaves no block on the C
--- heap, and with none refused a query yields its rows in full.
local function test_vector_functions_leave_nothing_whenever_an_allocation_fails()
  local db = assert(Sqlite.memory())
  collectgarbage("collect")
  local bytes, blocks = testing.c_heap()
  local ended = AllocationFixture.under_every_failure(function()
    local rows = assert(db:rows([[
      SELECT vector_text(l2_normalize(subvector('[3, 4, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]', 1, 2))),
             cosine_distance('[1, 2, 3]', '[3, 2, 1]'),
             hamming_distance(binary_quantize('[1, -1, 2]'), binary_quantize('[1, 1, 2]')),
             vector_dims(vector('[1, 2, 3, 4, 5]'))
    ]]))
    local row = assert(rows[1])
    assert(row:text(1) == "[0.600000024,0.800000012]")
    assert(row:integer(3) == 1 and row:integer(4) == 5)
  end)
  assert(ended > 0, "a query allocates")
  -- Closed first, as above.
  assert(db:close())
  assert_c_heap(bytes, blocks, "the vector functions under refusal")
end

--- The `csv` virtual table holds its arguments, a window on its file, a text and a row's cells in SQLite's allocator; a
--- refusal of any leaves no block on the C heap, and the readers and the writer of [`cosmic.csv`] read in full when none
--- is.
local function test_csv_leaves_nothing_whenever_an_allocation_fails(tmp: string)
  local path = tmp .. "/rows.csv"
  local text = 'a,b\n1,"x ""y"""\n' .. ("z"):rep(70000) .. ",2\n"
  assert(Fs.write(path, text))
  collectgarbage("collect")
  local bytes, blocks = testing.c_heap()
  local ended = AllocationFixture.under_every_failure(function()
    local db = assert(Sqlite.memory())
    assert(assert(CsvFile.load(db, "t", { path = path, raw = true })).count == 2)
    assert(assert(db:one("SELECT b FROM t")):text(1) == 'x "y"')
    assert(assert(CsvFile.load(db, "u", { text = text, raw = true })).count == 2)
    assert(db:close())
    assert(Csv.encode(assert(Csv.decode(text))) == text and #assert(Csv.table(text)).rows == 2)
  end)
  assert(ended > 0, "a load allocates")
  assert_c_heap(bytes, blocks, "a CSV load under refusal")
end

--- A load that raises holds no text and leaves no savepoint, so a transaction can start, whatever else is refused.
local function test_a_load_that_raises_leaves_no_text_and_no_savepoint(tmp: string)
  local path = tmp .. "/rows.csv"
  local text = "a,b\n1,2\n"
  assert(Fs.write(path, text))
  local db = assert(Sqlite.memory())
  local count = 0
  local sources: {CsvFile.Source} = { { text = text }, { path = path } }
  for _, source in ipairs(sources) do
    -- Made here, since a refusal outside pcall would end the test.
    local function loads() local _, _ = CsvFile.load(db, "t", source) end
    for _, once in ipairs({ true, false }) do
      local after, refused = 0, 0
      repeat
        testing.fail_allocations(after, once)
        local _, _ = pcall(loads)
        refused = testing.allow_allocations()
        assert(db:exec("BEGIN; DROP TABLE IF EXISTS main.t; COMMIT"))
        after = after + 1
      until refused == 0
      assert(after > 1, "a load allocates")
      count = count + after
    end
  end
  for n = 1, count do
    local held = "cosmic_csv_load_" .. tostring(n)
    local ok, why = db:exec("CREATE VIRTUAL TABLE temp.x USING csv(held=" .. held .. ")")
    assert(not ok and tostring(why):find("no text is held as '" .. held .. "'", 1, true) ~= nil, tostring(why))
  end
  assert(db:close())
end

--- A vector of four small numbers that differ by `i`, so a corpus of
--- them has distinct rows, some of them zero-free.
local function corpus_vector(i: integer): string
  return Vector.pack({ i % 7 - 3, i % 5 - 2, i % 3 - 1, 1 })
end

local corpus_storages: {Vector.Storage} = { "f32", "f16", "int8" }

--- A corpus holds each buffer as a userdata of Lua's own, so a refusal
--- anywhere in making one, growing it past its first capacity of 64
--- (five buffers for an int8 corpus, which keeps its codes' scales and
--- makes its bit vectors as rows are added), filtering, searching with a
--- first pass (which builds an f32 corpus's bit vectors lazily, and
--- quantizes an int8 corpus's query), clustering or ranking centroids
--- raises "not enough memory" and leaves nothing on the C heap, in every
--- storage.
local function test_a_corpus_leaves_nothing_whenever_an_allocation_fails()
  local blobs: mut {string} = {}
  for i = 1, 70 do
    table.insert(blobs, corpus_vector(i))
  end
  local query = corpus_vector(3)
  local allowed: {integer} = { 1, 5, 9, 40, 66 }
  local too_big = Vector.pack({ 70000, 1, 1, 1 })
  for _, storage in ipairs(corpus_storages) do
    collectgarbage("collect")
    local bytes, blocks = testing.c_heap()
    local ended = AllocationFixture.under_every_failure(function()
      local corpus = Vector.corpus(4, { storage = storage })
      for i, blob in ipairs(blobs) do
        corpus:add(i, blob)
      end
      assert(corpus:count() == 70)
      if storage == "f16" then
        -- Refused for its size or for memory: either way not added.
        local added, _ = pcall(corpus.add, corpus, 71, too_big)
        assert(not added and corpus:count() == 70)
      end
      local exact = assert(corpus:search(query, 3, { metric = "cosine" }))
      assert(#exact.ids == 3)
      local first_pass = assert(corpus:search(query, 3, { candidates = 10, allow = allowed }))
      assert(#first_pass.ids == 3)
      local centroids = assert(Vector.kmeans(corpus, 3, { seed = 2, iterations = 3 }))
      assert(#centroids == 3)
      assert(#Vector.nearest_n(centroids, query, 2) == 2)
    end)
    assert(ended > 0, "a corpus allocates")
    assert_c_heap(bytes, blocks, "the " .. storage .. " corpus under refusal")
  end
end

--- A refused growth, bit-vector build or search leaves the corpus as it
--- was: its count, its ids and its search results are the same once
--- allocation is granted again, and a later add and search work.
local function test_a_corpus_is_intact_after_a_refused_allocation()
  for _, storage in ipairs(corpus_storages) do
    local corpus = Vector.corpus(4, { storage = storage })
    -- Exactly the first capacity, so the next add must grow every buffer.
    for i = 1, 64 do
      corpus:add(i, corpus_vector(i))
    end
    local blob = corpus_vector(1000)
    local query = corpus_vector(3)
    local want = assert(corpus:search(query, 64, { metric = "l2" }))
    local ended = AllocationFixture.under_every_failure(function()
      -- Once the add has landed, a later pass only searches.
      if corpus:count() == 64 then local _, _ = pcall(corpus.add, corpus, 1000, blob) end
      local _, _ = pcall(function() local _, _ = corpus:search(query, 3, { candidates = 10 }) end)
    end, function()
      local n = corpus:count()
      assert(n == 64 or n == 65, "the count became " .. tostring(n))
      local all = assert(corpus:search(query, 100, { metric = "l2" }))
      assert(#all.ids == n)
      local sum = 0
      for _, id in ipairs(all.ids) do
        sum = sum + id
      end
      local extra = 0
      if n == 65 then extra = 1000 end
      assert(sum == 2080 + extra, "the ids changed")
      if n == 64 then
        for i = 1, 64 do
          assert(all.ids[i] == want.ids[i], "the answer changed")
        end
      end
      -- The first pass reads the bit vectors, which a refused growth
      -- must leave as they were.
      assert(#assert(corpus:search(query, 3, { candidates = 10 })).ids == 3)
    end)
    assert(ended > 0, "growing a corpus allocates")
    assert(corpus:count() == 65)
  end
end

--- A table of forty rows, a block's worth to grow its buffers twice, and
--- the packed block of each storage the rows make.
local function block_rows(db: Sqlite.Handle): {Vector.Storage: string}
  assert(db:exec("CREATE TABLE r (id INTEGER PRIMARY KEY, v BLOB)"))
  for i = 1, 40 do
    assert(db:run("INSERT INTO r VALUES (?1, ?2)",
      { { integer = 100 + i }, { blob = corpus_vector(i) } }))
  end
  local made: mut {Vector.Storage: string} = {}
  for _, storage in ipairs(corpus_storages) do
    local rows = assert(db:rows(("SELECT vector_block(id, v, '%s') FROM r"):format(storage)))
    made[storage] = assert(rows[1]):blob(1)
  end
  return made
end

--- The block aggregate grows four buffers and assembles one result, and
--- the table-valued function holds a heap and its result, all on the
--- core's own heap (the vtab and its cursors too, which a connection
--- keeps until it closes, so each run opens one): a refusal anywhere
--- leaves no block on the C heap, in every storage, and with none refused
--- the search yields its rows. Forty rows make the aggregate grow twice.
local function test_blocks_leave_nothing_whenever_an_allocation_fails()
  local query = corpus_vector(3)
  for _, storage in ipairs(corpus_storages) do
    collectgarbage("collect")
    local bytes, blocks = testing.c_heap()
    local ended = AllocationFixture.under_every_failure(function()
      local db = assert(Sqlite.memory())
      assert(db:exec("CREATE TABLE r (id INTEGER PRIMARY KEY, v BLOB)"))
      assert(db:exec([[
        INSERT INTO r SELECT 100 + value,
          vector('[' || (value % 7 - 3) || ',' || (value % 5 - 2) || ',' || (value % 3 - 1) || ',1]')
        FROM generate_series(1, 40)
      ]]))
      local rows = assert(db:rows(([[
        SELECT h.id, h.distance
        FROM (SELECT vector_block(id, v, '%s') AS b FROM r) AS p,
             vector_block_search(p.b, ?1, 3, 'cosine') AS h
        ORDER BY h.distance, h.id
      ]]):format(storage), { { blob = query } }))
      assert(#rows == 3)
      local more = assert(db:rows(([[
        SELECT id FROM vector_block_search((SELECT vector_block(id, v, '%s') FROM r), ?1, 5, 'l2')
      ]]):format(storage), { { blob = query } }))
      assert(#more == 5)
      assert(db:close())
    end)
    assert(ended > 0, "a block allocates")
    assert_c_heap(bytes, blocks, "the " .. storage .. " block under refusal")
  end
end

--- A refused allocation while a block is added to a corpus, in every pair
--- of storages, leaves the corpus as it was: its count, its ids and its
--- search results are the same once allocation is granted again.
local function test_a_corpus_is_intact_after_a_refused_block()
  local db = assert(Sqlite.memory())
  local made = block_rows(db)
  local query = corpus_vector(3)
  for _, from in ipairs(corpus_storages) do
    for _, into in ipairs(corpus_storages) do
      local corpus = Vector.corpus(4, { storage = into })
      -- Exactly the first capacity, so the block must grow every buffer.
      for i = 1, 64 do
        corpus:add(i, corpus_vector(i))
      end
      local block = assert(made[from])
      local ended = AllocationFixture.under_every_failure(function()
        if corpus:count() == 64 then local _, _ = pcall(corpus.add_block, corpus, block) end
      end, function()
        local n = corpus:count()
        assert(n == 64 or n == 104, "the count became " .. tostring(n))
        local all = assert(corpus:search(query, 200, { metric = "l2" }))
        assert(#all.ids == n)
        local sum = 0
        for _, id in ipairs(all.ids) do
          sum = sum + id
        end
        assert(sum == 2080 + (if n == 104 then 4820 else 0 end), "the ids changed")
        assert(#assert(corpus:search(query, 3, { candidates = 10 })).ids == 3)
      end)
      assert(ended > 0, "adding a block allocates")
      assert(corpus:count() == 104, from .. " into " .. into)
    end
  end
  assert(db:close())
end

--- Ranking the centroids a corpus made allocates only Lua's scratch.
local function test_nearest_n_leaves_nothing_whenever_an_allocation_fails()
  local centroids: mut {string} = {}
  for i = 1, 5 do
    table.insert(centroids, corpus_vector(i))
  end
  local query = corpus_vector(2)
  collectgarbage("collect")
  local bytes, blocks = testing.c_heap()
  local ended = AllocationFixture.under_every_failure(function()
    local near = Vector.nearest_n(centroids, query, 3)
    assert(#near == 3)
    assert(Vector.nearest(centroids, query) >= 1)
  end)
  assert(ended > 0, "ranking centroids allocates")
  assert_c_heap(bytes, blocks, "nearest_n under refusal")
end

--- A hasher holds no C memory of the core's own, and a refusal while it
--- updates or digests leaves none. An HMAC's operation lives inline in
--- its userdata, so what its walk covers is Lua's side of it: a refusal
--- in the userdata's allocation or the values a constructor, `update`
--- or `digest` pushes, and the collection or close of an unfinished one.
local function test_hash_leaves_nothing_whenever_an_allocation_fails()
  collectgarbage("collect")
  local bytes, blocks = testing.c_heap()
  local ended = AllocationFixture.under_every_failure(function()
    local hasher = assert(Hash.hasher("sha256"))
    hasher:update("hello, ")
    hasher:update("cosmic!")
    local digest = assert(hasher:digest())
    assert(Codec.hex(digest) == Hash.hex_sha256(hello))
  end)
  assert(ended > 0, "a hasher is an allocation")
  assert_c_heap(bytes, blocks, "hashing under refusal")
  local long_key = string.rep("k", 200)
  ended = AllocationFixture.under_every_failure(function()
    local mac = assert(Hash.hmac_hasher("sha256", long_key))
    mac:update("hello, ")
    mac:update("cosmic!")
    assert(assert(mac:digest()) == Hash.hmac("sha256", long_key, hello))
    local abandoned <close> = assert(Hash.hmac_hasher("sha512", ""))
    abandoned:update(hello)
  end)
  assert(ended > 0, "an HMAC hasher is an allocation")
  assert_c_heap(bytes, blocks, "HMAC hashing under refusal")
end

--- A password's hash holds its memory in a mapping, which no refusal of the heap's leaves behind, and its key derivation
--- allocates in AWS-LC.
local function test_scrypt_leaves_nothing_whenever_an_allocation_fails()
  collectgarbage("collect")
  local bytes, blocks = testing.c_heap()
  local ended = AllocationFixture.under_every_failure(function()
    local run <close> = assert(scrypt.start("password", "salt", 4, 1, 1))
    assert(#assert(run:step()) == 32)
  end)
  assert(ended > 0, "a run is an allocation")
  assert_c_heap(bytes, blocks, "scrypt under refusal")
end

--- A read of the bytes allocates nothing. A message is one userdata that holds its
--- fields, and each value a binding returns is a string or a table of Lua's own, so a refusal of any raises and leaves no C memory.
local function test_protobuf_leaves_nothing_whenever_an_allocation_fails()
  local inner = assert(Protobuf.writer():string(1, "a"):int(2, 7):encode())
  local bytes = assert(Protobuf.writer():int(1, 5):bytes(2, inner):bytes(2, inner):packed(3, "double", { 1.5, 2.5 })
      :packed(4, "int", { 1, 2 }):string(5, "text"):encode())
  collectgarbage("collect")
  local held, blocks = testing.c_heap()
  local ended = AllocationFixture.under_every_failure(function()
    local message = assert(Protobuf.decode(bytes))
    assert(message:int(1) == 5 and message:string(5) == "text" and message:wires(2) == 4)
    local merged = assert(message:message(2))
    assert(merged:int(2) == 7 and #assert(message:repeated_message(2)) == 2)
    assert(#assert(message:repeated_double(3)) == 2 and #assert(message:repeated_int(4)) == 2)
    assert(#message:repeated_bytes(2) == 2 and #message:fields() == 6)
    assert(#assert(message:unfit({})) == 6 and message:unfit({}, true) == nil)
    assert(assert(Protobuf.decode_varint("\x05")).value == 5)
  end)
  assert(ended > 0, "a message, each string and each list is an allocation")
  assert_c_heap(held, blocks, "reading a message under refusal")
end

--- A writer's bytes are a userdata of Lua's, replaced by a greater one as fields are written: a refusal while they
--- grow raises as Lua's own does, and the core's heap holds nothing of a writer.
local function test_a_protobuf_writer_leaves_nothing_whenever_an_allocation_fails()
  collectgarbage("collect")
  local held, blocks = testing.c_heap()
  local ended = AllocationFixture.under_every_failure(function()
    local child = Protobuf.writer():string(1, ("a"):rep(200)):sint(2, -7)
    local writer = Protobuf.writer():int(1, 5):message(2, child):packed(3, "double", { 1.5, 2.5 })
      :packed(4, "int", { 1, 2 }):bytes(5, ("b"):rep(500)):fixed32(6, 1):fixed64(7, 1):float(8, 1.5):double(9, 1.5)
      :bool(10, true)
    writer:message(11, writer)
    writer:open(12):bytes(1, ("c"):rep(300)):open(2):int(1, 1):close():close():append(("d"):rep(100))
    assert(writer:trouble() == "")
    assert(#assert(writer:encode()) > 700)
  end)
  assert(ended > 0, "a writer, its bytes and what it answers are allocations")
  collectgarbage("collect")
  assert_c_heap(held, blocks, "writing a message under refusal")
end

--- Ed25519 allocates nothing in the library: the key pair is in the signing
--- key, a userdata, and the other allocation of each binding is the string it
--- returns, whose refusal raises and leaves no C memory.
local function test_sign_leaves_nothing_whenever_an_allocation_fails()
  local seed = string.rep("s", 32)
  collectgarbage("collect")
  local bytes, blocks = testing.c_heap()
  local ended = AllocationFixture.under_every_failure(function()
    local key = Sign.ed25519_key(seed)
    local public = Sign.ed25519_public(key)
    local signature = Sign.ed25519(key, hello)
    assert(#public == 32 and #signature == 64)
    assert(Sign.ed25519_verify(public, hello, signature))
  end)
  assert(ended > 0, "a key and a signature are each a string")
  assert_c_heap(bytes, blocks, "signing under refusal")
end

--- The one allocation of the core's own each P-256 binding makes is the
--- string it returns, made after its key is destroyed, so a refusal
--- raises and leaves no C memory. AWS-LC's allocations are on the checked
--- core's counted heap, so the walk refuses and counts them too.
local function test_p256_signing_leaves_nothing_whenever_an_allocation_fails()
  local secret = string.rep("\1", 32)
  collectgarbage("collect")
  local bytes, blocks = testing.c_heap()
  local ended = AllocationFixture.under_every_failure(function()
    local drawn = Sign.p256_secret()
    local public = Sign.p256_public(secret)
    local signature = Sign.p256(secret, hello)
    assert(#drawn == 32 and #public == 65 and #signature == 64)
    assert(Sign.p256_verify(public, hello, signature))
  end)
  assert(ended > 0, "a secret, a key and a signature are each a string")
  assert_c_heap(bytes, blocks, "P-256 signing under refusal")
end

--- So with the ML-DSA bindings, whose signing key, freed by the collector,
--- holds the key its seed expands to.
local function test_mldsa_signing_leaves_nothing_whenever_an_allocation_fails()
  local seed = string.rep("s", 32)
  collectgarbage("collect")
  local bytes, blocks = testing.c_heap()
  local ended = AllocationFixture.under_every_failure(function()
    local key = Sign.mldsa_key(44, seed)
    local public, expanded = Sign.mldsa_public(key), Sign.mldsa_expanded(key)
    local signature = Sign.mldsa(key, hello)
    assert(#public == 1312 and #expanded == 2560 and #signature == 2420)
    assert(Sign.mldsa_verify(44, public, hello, signature))
  end)
  assert(ended > 0, "a key and a signature are each allocated")
  collectgarbage("collect")
  assert_c_heap(bytes, blocks, "ML-DSA signing under refusal")
end

--- So with the RSA bindings, whose signing key the collector frees, from a
--- fixed key: drawing one is too slow to repeat once for every allocation
--- the walk refuses, and it makes no allocation of the core's own before
--- the string it returns.
local function test_rsa_signing_leaves_nothing_whenever_an_allocation_fails()
  local secret = rsa_fixture.FIRST
  collectgarbage("collect")
  local bytes, blocks = testing.c_heap()
  local ended = AllocationFixture.under_every_failure(function()
    local key = Sign.rsa_key(secret)
    local public = Sign.rsa_public(key)
    -- The second signature takes what the first left in the key.
    local signature = Sign.rsa(key, hello)
    assert(#signature == 256 and Sign.rsa(key, hello) == signature)
    assert(Sign.rsa_verify(public, hello, signature))
  end)
  assert(ended > 0, "a key and a signature are each a string")
  collectgarbage("collect")
  assert_c_heap(bytes, blocks, "RSA signing under refusal")
end

--- Each call holds its numbers under one block of the core's own and a
--- guard: a refusal of the block, of the guard or of the returned string
--- leaves none. The numbers themselves, their scratch and the Montgomery
--- context are AWS-LC's allocations, which the checked core puts on its
--- counted heap (core/testing_checked.c): the walk refuses each of them
--- too, and core/bigint.c raises the refusal as "not enough memory".
local function test_bigint_leaves_nothing_whenever_an_allocation_fails()
  collectgarbage("collect")
  local bytes, blocks = testing.c_heap()
  local prime = string.rep("\255", 31) .. "\67"
  local ended = AllocationFixture.under_every_failure(function()
    local power = Bigint.powmod("\5", "\200\200", prime)
    local product = Bigint.mul(power, power)
    local sum = Bigint.add(product, power)
    assert(assert(Bigint.sub(sum, power)) == product)
    local negative, _ = Bigint.sub(power, sum)
    assert(negative == nil)
    assert(Bigint.compare(Bigint.mod(sum, prime), prime) == -1)
  end)
  assert(ended > 0, "a call's numbers are an allocation")
  assert_c_heap(bytes, blocks, "big integers under refusal")
  -- The functions for secrets hold theirs the same way, under a guard
  -- of their own.
  ended = AllocationFixture.under_every_failure(function()
    local product = Bigint.reveal(Bigint.secret_mulmod("\5", "\200\200", prime))
    assert(Bigint.reveal(Bigint.secret_powmod("\5", "\200\200", prime)) == assert(Bigint.pad(Bigint.powmod("\5", "\200\200", prime), #prime)))
    local sum = Bigint.reveal(Bigint.secret_addmod(product, prime, prime))
    assert(sum == product and Bigint.reveal(Bigint.secret_mod(sum, prime)) == product)
    assert(Bigint.reveal(Bigint.secret_submod(sum, product, prime)) == string.rep("\0", #prime))
    assert(Bigint.reveal(Bigint.secret_add(Bigint.reveal(Bigint.secret_mul(product, "\2")), "")) == "\0" .. Bigint.reveal(Bigint.secret_add(product, product)))
  end)
  assert(ended > 0, "a call's limbs are an allocation")
  assert_c_heap(bytes, blocks, "big integers for secrets under refusal")
end

--- Sealing, opening and agreeing on a key hold no C memory of the core's
--- own, and the library's context lives only between two calls into
--- Lua: a refusal of the scratch userdata (past the core's buffer), of
--- the returned string or of one of AWS-LC's allocations raises and
--- leaves nothing.
local function test_cipher_leaves_nothing_whenever_an_allocation_fails()
  local key, nonce = string.rep("k", 32), string.rep("n", 12)
  collectgarbage("collect")
  local bytes, blocks = testing.c_heap()
  local ended = AllocationFixture.under_every_failure(function()
    local sealed = Cipher.seal("chacha20-poly1305", key, nonce, hello, "aad")
    assert(Cipher.open("chacha20-poly1305", key, nonce, sealed, "aad") == hello)
    assert(Cipher.open("chacha20-poly1305", key, nonce, sealed, "other") == nil)
    assert(Cipher.open("chacha20-poly1305", key, nonce, "short") == nil)
    -- Past the core's buffer (`SCRATCH` in core/cipher.c), the scratch is a userdata.
    local long = string.rep("l", 70000)
    assert(Cipher.open("chacha20-poly1305", key, nonce, Cipher.seal("chacha20-poly1305", key, nonce, long)) == long)
    -- A message in two parts, joined in that userdata.
    local parts = raw_cipher.seal("chacha20-poly1305", key, nonce, long:sub(1, 40), nil, "head", long:sub(41))
    assert(Cipher.open("chacha20-poly1305", key, nonce, parts:sub(5)) == long)
  end)
  assert(ended > 0, "sealing is an allocation")
  assert_c_heap(bytes, blocks, "sealing under refusal")
  local low_order = string.rep("\0", 32)
  ended = AllocationFixture.under_every_failure(function()
    local public = raw_cipher.x25519_public(key)
    assert(assert(raw_cipher.x25519(nonce .. nonce .. "12345678", public)) ==
        assert(raw_cipher.x25519(key, raw_cipher.x25519_public(nonce .. nonce .. "12345678"))))
    assert(raw_cipher.x25519(key, low_order) == nil)
  end)
  assert(ended > 0, "a key agreement is an allocation")
  assert_c_heap(bytes, blocks, "key agreement under refusal")
end

--- A safe value is a userdata and a string of Lua's own, and no C memory:
--- a refusal while one is made, escaped, joined or read leaves none.
local function test_html_leaves_nothing_whenever_an_allocation_fails()
  collectgarbage("collect")
  local bytes, blocks = testing.c_heap()
  local ended = AllocationFixture.under_every_failure(function()
    local text = Html.escape("a < b & \"c\" 'd'")
    local attr = Html.escape_attr("a b\0\xc3\xa9")
    local joined = Html.concat({ Html.trust("<p>"), text, Html.trust("</p>") })
    assert(Html.raw(joined) == "<p>a &lt; b &amp; &quot;c&quot; &#39;d&#39;</p>")
    assert(Html.raw_attr(attr) == "a b&#0;\xc3\xa9")
    assert(Html.raw_url(Html.href("https://a/b")) == "https://a/b")
    assert(Html.raw_url(Html.href("javascript:x")) == "about:invalid")
    assert(Html.raw_url(Html.trust_url("x")) == "x")
    assert(Html.raw_url(Html.local_href("/a")) == "/a")
    assert(Html.raw_url_part(Html.url_part("a b")) == "a%20b")
    assert(Html.raw_url_part(Html.url_part("..")) == "%252E%252E")
    assert(Html.raw_url_part(Html.url_query({ { name = "a b", value = "c&d" }, { name = "e", value = "f" } })) == "a%20b=c%26d&e=f")
    assert(Html.raw_attr(Html.escape_css_attr("1, x\0")) == "\\31 \\2c \\20 x\xef\xbf\xbd")
    assert(Html.raw_attr(Html.escape_css_attr("a\u{a0}\u{feff}")) == "a\\a0 \\feff ")
    assert(Html.raw_json((assert(Html.json({ 1 })))) == "[1]")
    assert(Slots.text("a < b") == "a &lt; b" and Slots.attr("`\0") == "&#96;&#0;")
    assert(Slots.url("/a?b&c") == "/a?b&amp;c" and Slots.url_part("a b") == "a%20b" and Slots.css("a b") == "a\\20 b")
    assert(Slots.plain("a < b") == "a &lt; b" and Slots.local_url("/a?b&c") == "/a?b&amp;c")
    assert(Slots.json((assert(Html.json({ "&" })))) == "[&quot;&amp;&quot;]")
    assert(Slots.resource_url(raw_html.trust_resource_url("/a&b")) == "/a&amp;b")
    assert(Slots.selector(raw_html.trust_selector("#a > b")) == "#a &gt; b")
    assert(Slots.trigger(raw_html.trust_trigger("click from:#a > b")) == "click from:#a &gt; b")
  end)
  assert(ended > 0, "a safe value is an allocation")
  assert_c_heap(bytes, blocks, "escaping under refusal")
end

--- The Huffman code of header text is written into Lua's own buffer; a refusal as it grows raises, and leaves nothing.
local function test_the_header_code_leaves_nothing_whenever_an_allocation_fails()
  local text = ("a header's value "):rep(400)
  local coded = Hpack.huffman_encode(text)
  local ended = AllocationFixture.under_every_failure(function()
    assert(Hpack.huffman_encode(text) == coded and Hpack.huffman_decode(coded) == text)
    assert(Hpack.huffman_decode(coded .. "\xff\xff\xff\xff") == nil)
  end)
  assert(ended > 0, "a text past the inline buffer allocates")
end

--- A message is read into tables and strings alone, which a refusal leaves to the collector.
local function test_a_dns_message_leaves_nothing_whenever_an_allocation_fails()
  local query = Dns.query("example.com", Dns.HTTPS, 1)
  local answer: Dns.Record = {
    name = ("a\\000"):rep(20) .. ".example.com", type = Dns.HTTPS, class = Dns.IN, cache_flush = false, ttl_seconds = 1,
    svcb = { priority = 1, target = ".", mandatory = { 1 }, alpn = { "h2" }, no_default_alpn = true,
      ipv6hint = { "2001:db8::1" }, others = { [9] = ("x"):rep(100) } },
  }
  local message = assert(Dns.encode({ ...Dns.reply(query), answers = { answer } }))
  local ended = AllocationFixture.under_every_failure(function()
    local read = assert(Dns.decode(message))
    assert(#read.answers == 1 and #read.questions == 1)
    assert(Dns.decode(message:sub(1, -2)) == nil)
  end)
  assert(ended > 0, "a message's tables allocate")
end

--- The plain chunks of a body are joined in Lua's own buffer; a refusal as it is made raises, and leaves nothing.
local function test_the_chunk_joiner_leaves_nothing_whenever_an_allocation_fails()
  local body = "7d0\r\n" .. ("x"):rep(2000) .. "\r\n"
  local ended = AllocationFixture.under_every_failure(function()
    local joined, after = raw_chunks.join(body .. body, 1, 8000)
    assert(joined ~= nil and #joined == 4000 and after == 2 * #body + 1)
  end)
  assert(ended > 0, "data past the inline buffer allocates")
end

--- A delta's result is written into Lua's own buffer; a refusal raises, and leaves nothing.
local function test_a_delta_leaves_nothing_whenever_an_allocation_fails()
  local base = ("a base's line\n"):rep(400)
  -- The base's size, 5600, twice, low bits first; and a copy of it all.
  local whole = "\xe0\x2b\xe0\x2b\xb0\xe0\x15"
  local ended = AllocationFixture.under_every_failure(function()
    assert(raw_delta.apply(base, whole, #base) == base)
    assert(raw_delta.apply(base, whole .. "\0", #base) == nil)
  end)
  assert(ended > 0, "a result past the inline buffer allocates")
end

--- `encode` holds its output on the C heap; a refusal anywhere, Lua's
--- or the heap's, raises or returns nil and
--- a message, and leaves neither behind.
local function test_json_leaves_nothing_whenever_an_allocation_fails()
  local text = '{"b": [1, 2.5, "x\\u00e9", true, null], "a": {"c": {}, "d": []}}'
  local wide: mut {string: any} = {}
  for i = 1, 80 do
    local row: {Json.Value} = { i, "value " .. tostring(i) }
    wide["key" .. tostring(i)] = Json.array(row) -- checked: any_use
  end
  -- An object too large for a set of its keys on the C stack, whose
  -- keys go through a Lua table, holding a key twice.
  local wide_text = assert(Json.encode_any(wide)):gsub("}$", ',"key1":0}')
  -- A text whose tokens fill the reader's tape several times, though it takes few allocations.
  local long = '"' .. ("x"):rep(40 * 1024) .. '"'
  local large_text = '{"a": [1, ' .. long .. ', null], "b": ' .. long .. ', "d": [' .. ("1,"):rep(15000) .. '1], "c": null' .. (" "):rep(256 * 1024) .. "}"
  collectgarbage("collect")
  local bytes, blocks = testing.c_heap()
  local ended = AllocationFixture.under_every_failure(function()
    local value, trouble = Json.decode(text, { null_value = Json.null })
    assert(value ~= nil and trouble == nil, trouble)
    assert(assert(Json.encode(value)) == '{"a":{"c":{},"d":[]},"b":[1,2.5,"x\xc3\xa9",true,null]}')
    assert(assert(Json.encode_any(wide, { layout = "expanded" })):sub(1, 1) == "{")
    assert(assert(Json.encode_any(wide, { layout = "fractured", width = 60 })):sub(1, 1) == "{")
    local large, large_trouble = Json.decode_object(large_text)
    assert(large ~= nil and large["c"] == nil, large_trouble)
    local picked, pick_trouble = Json.decode(text, { only = { { "a", "c" }, { "b", 3 } } })
    assert(picked ~= nil, pick_trouble)
    local rows, rows_trouble = Json.decode_lines(text .. "\n\n" .. text .. '\n["\\ud83d"]\n' .. text,
      { lone_surrogates = true, only = { { "b", 3 } } })
    assert(rows ~= nil and #rows == 4, rows_trouble)
    local lone_value, lone_trouble = Json.decode('["\\ud83d"]', { lone_surrogates = true })
    assert(lone_value ~= nil, lone_trouble)
    local lone = lone_value as {string} -- checked: cast_refused
    assert(lone[1] == "\u{FFFD}")
    assert(Json.check(text))
    assert(assert(Json.format(text, { layout = "expanded" })):sub(1, 1) == "{")
    assert(assert(Json.format(text, { layout = "fractured", width = 20 })):sub(1, 1) == "{")
    assert(assert(Json.format("{a: [0x1F, .5]}", { json5 = true })) == '{"a":[31,0.5]}')
    assert(assert(Json.canonical((assert(Json.encode_any(wide))))):sub(1, 1) == "{")
    local _, twice = Json.decode(wide_text)
    assert(tostring(twice):match("^json: duplicate key "), twice)
  end)
  assert(ended > 0, "decoding and encoding allocate")
  assert_c_heap(bytes, blocks, "JSON under refusal")
end

--- A parser holds the text it has not read, the elements that are open and
--- the character data that is not in an event yet on the C heap, and reads
--- under `lua_pcall`; a refusal anywhere, Lua's or the C heap's, raises or
--- returns nil and a message, and leaves nothing behind.
local function test_xml_leaves_nothing_whenever_an_allocation_fails()
  local text = '<?xml version="1.0" encoding="ISO-8859-1"?><r xmlns:x="urn:x" x:k="v&amp;">' ..
    string.rep("text &lt; ", 40) .. '<!-- c --><?pi data?><x:i a="1"/></r>'
  collectgarbage("collect")
  local bytes, blocks = testing.c_heap()
  local ended = AllocationFixture.under_every_failure(function()
    local p <close> = assert(Xml.parser({ namespaces = true }))
    local first = assert(p:feed(text:sub(1, 100)))
    local rest = assert(p:feed(text:sub(101)))
    local last = assert(p:finish())
    assert(#first + #rest + #last == 7, tostring(#first + #rest + #last))
  end)
  assert(ended > 0, "parsing allocates")
  assert_c_heap(bytes, blocks, "XML under refusal")
end

--- A fault armed at a point no call passes stays armed, and disarming
--- says so; arming a new one replaces it.
local function test_fail_at_reports_a_fault_left_unfired()
  assert(not testing.fail_at(), "nothing armed")
  testing.fail_at("nowhere")
  assert(testing.fail_at("renameat", 3), "the unfired fault is reported")
  assert(testing.fail_at(), "the replacement is armed")
  assert(not testing.fail_at(), "and disarmed")
  Test.raises(function() testing.fail_at("") end) -- an empty point is refused
  Test.raises(function() testing.fail_at("renameat", -1) end) -- a negative skip is refused
end

local reply = HttpReplyFixture.whole

local record Exchange
  name: string
  options: Http.OpenOptions
end

--- Each shape of scripted exchange a request walks: a Content-Length
--- body, a chunked one, a redirect followed, an interim 100
--- Continue, and a POST with a body and a header.
local exchanges: {Exchange} = {
  { name = "a Content-Length body", options = { timeout_ns = Clock.seconds(60), script = { reply("200 OK", "", hello) } } },
  { name = "a chunked body", options = { timeout_ns = Clock.seconds(60), script = {
    "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n" ..
      "7\r\nhello, \r\n7\r\ncosmic!\r\n0\r\n\r\n" } } },
  { name = "a redirect", options = { timeout_ns = Clock.seconds(60), script = {
    reply("302 Found", "Location: /next\r\n", "moved"), reply("200 OK", "", hello) } } },
  { name = "a 100 Continue", options = { timeout_ns = Clock.seconds(60), script = {
    "HTTP/1.1 100 Continue\r\n\r\n" .. reply("200 OK", "", hello) } } },
  { name = "a POST", options = { timeout_ns = Clock.seconds(60), method = "POST", body = "payload",
    headers = { ["X-One"] = "1" }, script = { reply("200 OK", "", hello) } } },
  { name = "a redirect to another origin", options = { timeout_ns = Clock.seconds(60),
    headers = { Authorization = "Bearer x", Accept = "*/*" }, script = {
      reply("302 Found", "Location: http://other.test/next\r\n", "moved"), reply("200 OK", "", hello) } } },
}

--- Opens `options`' exchange, reads the body to its end, closes, and
--- returns the body. A response a refusal leaves open is the
--- collector's to close, as any dropped one is.
local function exchange(options: Http.OpenOptions): string
  local response = assert(Http.open("http://cosmic.test/", options))
  local parts: mut {string} = {}
  while true do
    local chunk, trouble = response:read()
    assert(chunk ~= nil, tostring(trouble))
    if chunk == false then
      break
    end
    parts[#parts + 1] = chunk
  end
  local _, _ = response:close()
  return table.concat(parts)
end

--- `open`, `read` to the end and `close`, over each exchange, whenever
--- an allocation fails -- Lua's or a C buffer's: nothing is left behind,
--- no descriptor, no block, and the run with nothing refused reads the
--- whole body. A script has no socket:
--- core/allocation_http_test.tl walks it over one.
local function test_http_leaves_nothing_whenever_an_allocation_fails(tmp: string)
  -- The first request loads modules and makes state that is kept, so it
  -- is made before anything is counted.
  local first = assert(exchanges[1], "the exchanges include a first request")
  assert(exchange(first.options) == hello)
  collectgarbage("collect")
  local before = AllocationFixture.next_descriptor(tmp)
  local bytes, blocks = testing.c_heap()
  local ended = 0
  for _, case in ipairs(exchanges) do
    ended = ended + AllocationFixture.under_every_failure(function()
      assert(exchange(case.options) == hello, case.name .. " reads the whole body")
    end)
    assert_c_heap(bytes, blocks, case.name .. " under refusal")
    local after = AllocationFixture.next_descriptor(tmp)
    assert(after == before, case.name .. " left descriptor " .. tostring(before) .. " open")
  end
  assert(ended > 0, "a request allocates")
end

--- The DER of each root the binary carries: the rows load_roots reads.
local function carried_der(): {string}
  local databases = Store.databases()
  local db = assert(databases[#databases], "the binary carries a database")
  local rows = assert(db:rows("SELECT der FROM ca_roots"))
  local ders: mut {string} = {}
  for _, row in ipairs(rows) do
    ders[#ders + 1] = row:blob(1)
  end
  return ders
end

--- Reading a certificate as `cosmic pack --refresh` checks one, whenever one of
--- AWS-LC's allocations fails: the refusal raises "no memory", never
--- reads as a certificate AWS-LC cannot read, and leaves nothing on the
--- C heap. Bytes that are no certificate say so under every refusal
--- that lets the read finish. The walk ignores what a refused run
--- raised, so a wrong answer is kept in `wrong` and asserted after it.
local function test_check_certificate_tells_no_memory_from_no_certificate()
  local der = assert(carried_der()[1], "the binary carries a root")
  local wrong: string? = nil
  local function read(bytes: string, want: boolean)
    local ran, ok, why = pcall(raw_x509.check_certificate, bytes)
    if not ran then
      if not tostring(ok):find("no memory", 1, true) and not tostring(ok):find("not enough memory", 1, true) then
        wrong = "a read raised other than for memory: " .. tostring(ok)
      end
      error(ok, 0)
    end
    if want and ok ~= true then
      wrong = "a carried root read as no certificate: " .. tostring(why)
    elseif not want and (ok == true or not tostring(why):find("not an X.509 certificate", 1, true)) then
      wrong = "bytes that are no certificate read as: " .. tostring(why)
    end
  end
  collectgarbage("collect")
  local bytes, blocks = testing.c_heap()
  local ended = AllocationFixture.under_every_failure(function()
    read(der, true)
    read("\x30\x03abc", false)
  end)
  assert(wrong == nil, wrong)
  assert(ended > 0, "reading a certificate allocates")
  assert_c_heap(bytes, blocks, "reading a certificate under refusal")
end

--- Checking a chain as cosmic.x509 does, whenever one of AWS-LC's
--- allocations fails: the refusal raises "no memory", never reads as a
--- chain that does not verify, and leaves nothing on the C heap; and
--- checking a signature under the leaf likewise raises "no memory" or
--- answers what the signature is.
local function test_verify_chain_tells_no_memory_from_a_bad_chain()
  local made = x509_fixture.chain()
  local chain = { made.leaf.der, made.middle.der }
  local anchors = { made.root.der }
  local at = 1893456000
  local signature = x509_fixture.signature(made.leaf.key, "message")
  local wrong: string? = nil
  collectgarbage("collect")
  local bytes, blocks = testing.c_heap()
  local ended = AllocationFixture.under_every_failure(function()
    local ran, ok, why = pcall(raw_x509.verify_chain, chain, anchors, at, "leaf.example", false)
    if not ran then
      if not tostring(ok):find("no memory", 1, true) and not tostring(ok):find("not enough memory", 1, true) then
        wrong = "a check raised other than for memory: " .. tostring(ok)
      end
      error(ok, 0)
    end
    if ok ~= true then wrong = "a good chain was refused: " .. tostring(why) end
    if not raw_x509.verify_signature(made.leaf.der, "sha256", "message", signature) then
      wrong = "a good signature was refused"
    end
    if raw_x509.verify_signature(made.leaf.der, "sha256", "massage", signature) then
      wrong = "a signature of another message was taken"
    end
  end)
  assert(wrong == nil, wrong)
  assert(ended > 0, "checking a chain allocates")
  assert_c_heap(bytes, blocks, "checking a chain under refusal")
end

--- Loading the trust store whenever one of AWS-LC's allocations fails:
--- the load fails as a whole, never drops a root it could not read for
--- want of memory, and frees what it made, so the next request loads it
--- again from nothing. A refused read fails it with "no memory for the
--- CA roots"; a refusal in SQLite's read of the rows fails it with "no
--- CA roots" and what SQLite could not do.
---
--- A load reads every carried root, thousands of allocations, and each
--- refused one starts the load over, so a walk of every allocation takes
--- minutes on the checked core. This refuses each of the first 64,
--- which reach the store, the first roots and the failure path, and
--- then one a 32nd further on each time (about 200 loads, a few roots
--- apart at the end), which reaches roots all through the list; each
--- read takes the same path. The first load
--- happens here, under the walk: the X.509s the store keeps are on the
--- counted heap after it, a block at least for each root, where a store
--- loaded before the walk would add none.
local function test_load_roots_drops_no_root_whenever_an_allocation_fails()
  local carried = #carried_der()
  assert(carried > 0, "the binary carries roots")
  collectgarbage("collect")
  local _, before = testing.c_heap()
  local after, ended = 0, 0
  -- What a refused run got wrong: the walk ignores what it raised, so
  -- this is asserted after each run.
  local wrong: string? = nil
  local function load_store()
    local roots, why = raw_x509.roots()
    if roots == nil then
      if not tostring(why):find("no memory for the CA roots", 1, true) and
          not tostring(why):find("no CA roots: ", 1, true) then
        wrong = "a refused load failed with: " .. tostring(why)
      end
      error(why, 0)
    end
    if #roots.carried ~= carried then
      wrong = "the store keeps " .. tostring(#roots.carried) .. " of the " .. tostring(carried) ..
        " roots the binary carries"
    end
  end
  while true do
    testing.fail_allocations(after)
    local ok, trouble = pcall(load_store)
    local refused = testing.allow_allocations()
    collectgarbage("collect")
    assert(wrong == nil, "refusing allocation " .. tostring(after) .. ": " .. tostring(wrong))
    if refused == 0 then
      assert(ok, "the load failed with every allocation granted: " .. tostring(trouble))
      break
    end
    ended = ended + 1
    local _, left = testing.c_heap()
    if left ~= before then
      -- The store loaded whole and the refusal came after it, in the
      -- table of roots: a load that fails leaves nothing, where a whole
      -- store holds a block at least for each root.
      assert(left - before >= carried, "a load refused at allocation " .. tostring(after) .. " left " ..
          tostring(left - before) .. " blocks on the C heap")
      load_store()
      assert(wrong == nil, wrong)
      break
    end
    after = if after < 64 then after + 1 else after + after // 32 end
  end
  local _, loaded = testing.c_heap()
  assert(ended > 64, "a load is many allocations")
  assert(loaded - before >= carried, "the store was loaded under the walk, not before it")
end

--- The outcome's error copy is owned before Lua builds its string or
--- returns its table. A refusal at either point must release that copy.
local function test_sqlite_exec_result_releases_its_snapshot_under_allocation_failure()
  local db = assert(Sqlite.memory())
  db:busy_timeout(Clock.ms(10))
  collectgarbage("collect")
  local bytes, blocks = testing.c_heap()
  for _, sql in ipairs({ "SELECT 1", "SELECT * FROM missing" }) do
    local ended = AllocationFixture.under_every_failure(function()
      local result = db.connection:exec_result(sql)
      assert(result.cancelled == false)
      assert((result.code == Sqlite.OK) == (sql == "SELECT 1"))
      assert((result.reason == "") == (sql == "SELECT 1"))
    end)
    assert(ended > 0, "an execution outcome allocates")
    assert_c_heap(bytes, blocks, "SQLite execution snapshot")
  end
  assert(db:exec("SELECT 1"))
  assert(db:close())
end

local function test_prepared_statements_keep_the_busy_handlers_owner_under_allocation_failure()
  local db = assert(Sqlite.memory())
  db:busy_timeout(Clock.ms(10))
  collectgarbage("collect")
  local bytes, blocks = testing.c_heap()
  local ended = AllocationFixture.under_every_failure(function()
    local statement = assert(SqliteFixture.prepare(db.connection, "SELECT 1"))
    assert(SqliteFixture.step(statement) == "row")
    assert(SqliteFixture.reset(statement))
    statement:finalize()
  end)
  assert(ended > 0)
  assert_c_heap(bytes, blocks, "a prepared statement's busy handler")
  assert(db:close())
end

--- Existing-only open shares the normal handle guard, on success and
--- on refusal: an allocation failure must leave neither handle nor fd.
local function test_sqlite_existing_only_open_releases_every_refused_allocation(tmp: string)
  local path = tmp .. "/existing.db"
  local made = assert(Sqlite.open(path, { writable = true }))
  assert(made:exec("CREATE TABLE t (a)"))
  assert(made:close())
  collectgarbage("collect")
  local before = AllocationFixture.next_descriptor(tmp)
  local statements = testing.open_statements()
  local bytes, blocks = testing.c_heap()
  for _, present in ipairs({ true, false }) do
    local target = if present then path else tmp .. "/missing.db" end
    local ended = AllocationFixture.under_every_failure(function()
      local db, why = Sqlite.open(target, { writable = true, create = false })
      if present then
        local held = assert(db, why)
        assert(held:exec("SELECT 1"))
        assert(held:close())
      else
        assert(db == nil, "a missing database must be refused")
      end
    end)
    assert(ended > 0, "opening a database allocates")
    assert(AllocationFixture.next_descriptor(tmp) == before, "an open left a descriptor behind")
    assert(testing.open_statements() == statements, "an open left a statement behind")
    assert_c_heap(bytes, blocks, "existing-only SQLite open")
  end
  assert(sys.lstat(tmp .. "/missing.db") == nil, "a refusal created the missing database")
end

--- Building a full-flush failure result under allocation refusal must
--- not consume the caller's descriptor or leak another one.
local function test_full_fsync_preserves_its_descriptor_under_allocation_failure(tmp: string)
  local fd = assert(sys.open(tmp .. "/full-flush", sys.O_CREAT | sys.O_RDWR, 420))
  assert(sys.write(fd, "data"))
  local darwin = assert(sys.uname()).sysname == "Darwin"
  local before = AllocationFixture.next_descriptor(tmp)
  AllocationFixture.under_every_failure(function()
    local ok, why, errno = sys.full_fsync(fd)
    if darwin then assert(ok, why) else assert(ok == false and errno == sys.ENOSYS) end
  end, function() assert(sys.fstat(fd), "full_fsync consumed the caller's descriptor") end)
  assert(AllocationFixture.next_descriptor(tmp) == before, "full_fsync leaked a descriptor")
  assert(sys.close(fd))
  AllocationFixture.under_every_failure(function()
    local ok, why, errno = sys.full_fsync(fd)
    assert(ok == false and why ~= "" and errno == if darwin then sys.EBADF else sys.ENOSYS end)
  end)
end

--- Credential failure still releases spawn's native argument copies and
--- status pipe when allocating the refusal itself fails.
local function test_spawn_credentials_refusal_leaks_no_resources(tmp: string)
  local before = AllocationFixture.next_descriptor(tmp)
  collectgarbage("collect")
  local heap = testing.c_heap()
  local credentials: raw_process.Credentials = { user = 65532, group = 65532 }
  local path = tmp .. "/never-executed"
  AllocationFixture.under_every_failure(function()
    local pid, _, errno = process.spawn({ path = path, argv = { path }, environment = { FIXTURE = "credentials" },
      cwd = tmp, credentials = credentials })
    assert(pid == nil and errno ~= nil) -- checked: compare_disjoint
  end)
  assert(AllocationFixture.next_descriptor(tmp) == before, "credential refusal leaked a descriptor")
  assert(testing.c_heap() == heap, "credential refusal leaked native allocations")
end

local function test_sqlite_captured_operations_release_every_refused_allocation(tmp: string)
  local db = assert(Sqlite.memory())
  collectgarbage("collect")
  local bytes, blocks = testing.c_heap()
  local statements = testing.open_statements()
  local before = AllocationFixture.next_descriptor(tmp)
  for _, present in ipairs({ true, false }) do
    local ended = AllocationFixture.under_every_failure(function()
      local opened, why = Sqlite.open(if present then ":memory:" else tmp .. "/absent" end)
      if present then
        assert(assert(opened):close())
      else
        assert(opened == nil and why.code ~= Sqlite.OK)
      end
    end)
    assert(ended > 0)
    assert(AllocationFixture.next_descriptor(tmp) == before)
    assert_c_heap(bytes, blocks, "captured SQLite open")
  end
  for _, sql in ipairs({ "SELECT ?1", "SELECT 1; SELECT * FROM missing" }) do
    local ended = AllocationFixture.under_every_failure(function()
      local prepared = db.connection:prepare_result(sql)
      if prepared is raw_sqlite.PrepareResult then
        assert(prepared.code ~= Sqlite.OK)
      else
        local statement = prepared
        assert(statement:bind_all({ "hello" }) == nil)
        assert(statement:step_result() == "row")
        statement:finalize()
      end
    end)
    assert(ended > 0)
    assert(testing.open_statements() == statements)
    assert_c_heap(bytes, blocks, "captured SQLite preparation/binding")
  end
  -- A list is copied for carray(); a refusal of the copy, or of the
  -- room its elements are gathered in, fails the binding alone.
  local lists: {Sqlite.Value} = { { integers = { 1, 2 } }, { numbers = { 0.5 } },
    { texts = { "a", "bb" } }, { blobs = { "\0", "" } } }
  for _, list in ipairs(lists) do
    local ended = AllocationFixture.under_every_failure(function()
      local statement = db.connection:prepare_result("SELECT count(*) FROM carray(?1)")
      if statement is raw_sqlite.PrepareResult then error(statement.reason) end
      assert(statement:bind_all({ list }) == nil)
      assert(statement:step_result() == "row")
      statement:finalize()
    end)
    assert(ended > 0)
    assert(testing.open_statements() == statements)
    assert_c_heap(bytes, blocks, "captured SQLite list binding")
  end
  local ended = AllocationFixture.under_every_failure(function()
    local statement = assert(SqliteFixture.prepare(db.connection, "SELECT CASE WHEN ?1 THEN 1 ELSE json('bad') END"))
    assert(statement:bind_all({ 1 }) == nil)
    assert(statement:step_result() == "row")
    assert(SqliteFixture.reset(statement))
    assert(statement:bind_all({ 0 }) == nil)
    local failed = statement:step_result()
    assert(failed is raw_sqlite.ExecResult and failed.code == 1 and failed.reason ~= "")
    statement:finalize()
  end)
  assert(ended > 0)
  assert(testing.open_statements() == statements)
  assert_c_heap(bytes, blocks, "captured SQLite step")
  -- A row that cannot be made raises out of the core's loop over the rows; the statement is the caller's still.
  local listed = AllocationFixture.under_every_failure(function()
    local statement = assert(db:prepare("SELECT value, 'text' || value, x'00', 0.5, NULL FROM generate_series(1, 9)"))
    local whole, rows = pcall(statement.rows, statement)
    statement:close()
    if not whole then error(rows, 0) end
    assert(#assert(rows) == 9)
  end)
  assert(listed > 0)
  assert(testing.open_statements() == statements)
  assert_c_heap(bytes, blocks, "SQLite rows")
  assert(db:close())
end

--- The pty pair builds its result before opening either descriptor.
--- Sandboxed workers refuse those devices; unsandboxed checked runs walk
--- successful acquisition too, and both must leave no descriptor behind.
local function test_openpty_closes_both_descriptors_whenever_an_allocation_fails(tmp: string)
  local before = AllocationFixture.next_descriptor(tmp)
  local received: sys.Pty? = nil
  local ended = AllocationFixture.under_every_failure(function()
    received = sys.openpty()
  end, function()
    local pty = received
    if pty ~= nil then
      local _, _ = sys.close(pty.master)
      local _, _ = sys.close(pty.slave)
      received = nil
    end
  end)
  assert(ended > 0, "building a pty answer allocates")
  assert(AllocationFixture.next_descriptor(tmp) == before, "a refused allocation leaked a pty descriptor")
end

--- A receive prepares its owners and guard before recvmsg installs any
--- descriptors. Failures after the receive must close both the guarded
--- rights and every owner a batch has already acquired.
local function test_rights_release_every_descriptor_when_allocation_fails(tmp: string)
  unix_socket.skip_if_refused(tmp)
  collectgarbage("collect")
  local before = testing.open_descriptors()
  local bytes, blocks = testing.c_heap()
  local ended = AllocationFixture.under_every_failure(function()
    local address: raw_socket.Address = { kind = "unix", path = tmp .. "/rights.sock" }
    local listener <close> = assert(socket.listen(address, 1))
    local sender <close> = assert(socket_fixture.connect(address, 5000))
    local receiver <close> = assert(socket.accept(listener:fd()))
    assert(socket.sendfds(sender:fd(), { listener:fd(), sender:fd() }))
    local passed = assert(socket.recvfds(receiver:fd(), 2))
    local one <close> = assert(passed[1], "two descriptors passed")
    local two <close> = assert(passed[2], "two descriptors passed")
    assert(one:fd() ~= listener:fd() and two:fd() ~= sender:fd())
  end)
  assert(ended > 0, "the descriptor receive allocates")
  assert(testing.open_descriptors() == before, "a refused allocation leaked a descriptor")
  assert(sys.lstat(tmp .. "/rights.sock") == nil, "a refused allocation leaked the channel")
  assert_c_heap(bytes, blocks, "descriptor passing under refusal")
end

--- An adopted listener is a copy the new owner holds from the call that
--- makes it: a refusal anywhere in the call leaves no copy open.
local function test_adopting_a_listener_leaves_no_descriptor_when_allocation_fails()
  collectgarbage("collect")
  local original = assert(socket.listen({ kind = "tcp", host = "127.0.0.1", port = 0 }, 1))
  local before = testing.open_descriptors()
  local ended = AllocationFixture.under_every_failure(function()
    local copy <close> = assert(socket.adopt(original:fd()))
    assert(copy:fd() ~= original:fd())
  end)
  assert(ended > 0, "adopting a listener allocates")
  assert(testing.open_descriptors() == before, "a refused allocation leaked a descriptor")
  assert(original:close())
end

--- A lowest-free probe cannot see a descriptor leaked above that slot.
--- The census must see one without assuming an ambient descriptor count.
local function test_descriptor_census_sees_a_descriptor_above_the_lowest_free(tmp: string)
  collectgarbage("collect")
  local count = testing.open_descriptors()
  local original = assert(sys.open(tmp .. "/census", sys.O_CREAT | sys.O_RDWR, 420))
  local lowest = original
  local high = original + 32
  while true do
    local ok, flags = pcall(function(): integer?
      local got, _ = sys.fd_flags(high)
      return got
    end)
    if ok and flags == nil then break end
    high = high + 1
  end
  assert(sys.dup2(original, high))
  assert(sys.close(original))
  assert(AllocationFixture.next_descriptor(tmp) == lowest, "the low slot must still be free")
  assert(testing.open_descriptors() == count + 1, "the census missed a high descriptor")
  assert(sys.close(high))
  assert(testing.open_descriptors() == count, "closing the high descriptor restores the count")
end
