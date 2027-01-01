--- The parts of [`cosmic.service`], and a service at a socket.

local Clock = require("cosmic.clock")
local Directory = require("cosmic.directory")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Service = require("cosmic.service")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")

Test.policy{ loopback = { "127.0.0.1" } }

local READS <const>: Directory.How = { reads = true, writes = false, appends = false, empties = false }

local function opened(at: Service.At, path: string): Directory.Open
  return assert(assert(assert(at(path, "")).open)(READS))
end

--- Reads `open` to its end, a few bytes at a time.
local function all_of(open: Directory.Open): string
  local out = ""
  while true do
    local part = assert(assert(open.read)(#out, 3))
    if part == "" then return out end
    out = out .. part
  end
end

local function test_a_folder_has_fixed_entries_and_found_ones()
  local text = Service.file({ read = function(): string return "x" end })
  local at = Service.folder({ b = text, a = Service.folder({ deep = text }) }, {
    names = function(): {string} return { "found" } end,
    find = function(name: string): Service.At?
      return if name == "found" or name == "hidden" then text else nil end
    end,
  })
  local names = assert(assert(assert(at("", "")).names)())
  assert(table.concat(names, " ") == "a b found", table.concat(names, " "))
  for _, path in ipairs({ "b", "a/deep", "found", "hidden" }) do
    assert(assert(at(path, "")).read ~= nil, path)
  end
  for _, path in ipairs({ "c", "a/c", "b/deep", "found/deep" }) do
    assert(at(path, "") == nil, path)
  end
end

local function test_a_part_learns_who_asks()
  local function who(_: string, user: string): Directory.File?
    return { read = function(): string return user end }
  end
  local at = Service.folder({ a = Service.folder({ fixed = who }, {
    names = function(): {string} return {} end,
    find = function(_: string): Service.At? return who end,
  }) })
  for _, path in ipairs({ "a/fixed", "a/found" }) do
    assert(assert(assert(at(path, "ann")).read)() == "ann", path)
  end
end

local function test_a_readme_is_at_the_top(tmp: string)
  local text = "Says hello.\n\n    hello    the word\n"
  Poll.run(function()
    local files <close> = assert(Directory.serve(tmp .. "/n", Service.folder({ README = Service.readme(text) })))
    assert(Fs.read(tmp .. "/n/README") == text)
    assert(assert(Fs.stat(tmp .. "/n/README")).size == #text)
    local written = Fs.write(tmp .. "/n/README", "x")
    assert(written == nil and Fs.read(tmp .. "/n/README") == text)
    files:close()
  end)
end

local function test_a_log_gives_the_bytes_from_an_offset_and_waits_at_its_end()
  Poll.run(function()
    local log = Service.log()
    for _, piece in ipairs({ "one", "", "two", "three" }) do
      log:append(piece)
    end
    assert(log:read(0, 100) == "onetwothree")
    assert(log:read(2, 3) == "etw")
    assert(log:read(6, 2) == "th")
    local late: string? = nil
    local reader = Poll.spawn(function() late = assert(log:read(11, 100)) end)
    assert(Clock.sleep(Clock.ms(5)))
    assert(late == nil, "a read at the end waits")
    log:append("four")
    assert(reader:join())
    assert(late == "four", late)
    log:finish()
    assert(log:read(15, 100) == "")
    local failed = Service.log()
    failed:finish(Failure.new("no more"))
    local none, why = failed:read(0, 1)
    assert(none == nil and tostring(why) == "no more")
  end)
end

local function test_event_waits_until_the_log_has_grown()
  Poll.run(function()
    local log = Service.log()
    log:append("one")
    local at = Service.file(log:event("log"))
    local open = opened(at, "")
    local read = assert(open.read)
    local late: string? = nil
    local reader = Poll.spawn(function() late = assert(read(0, 100)) end)
    assert(Clock.sleep(Clock.ms(5)))
    assert(late == nil, "what was there at the open is no event")
    log:append("two")
    assert(reader:join())
    assert(late == '{"file":"log","size":6}\n', late)
    -- What came between two reads is one line, also if the reads are small.
    log:append("three")
    log:append("four")
    local line = ""
    while #line < 25 do
      line = line .. assert(read(24 + #line, 10))
    end
    assert(line == '{"file":"log","size":15}\n', line)
    -- Two reads that wait on one open do not mix their lines.
    local parts: mut {string} = {}
    local two: mut {Poll.Task} = {}
    for i = 1, 2 do
      two[i] = Poll.spawn(function()
        local part = assert(read(49, 10))
        parts[#parts + 1] = part
      end)
    end
    assert(Clock.sleep(Clock.ms(5)))
    log:append("!")
    for _, task in ipairs(two) do
      assert(task:join())
    end
    local last = assert(read(69, 100))
    parts[#parts + 1] = last
    assert(table.concat(parts) == '{"file":"log","size":16}\n', table.concat(parts))
    log:finish()
    assert(read(74, 100) == "")
    local failed = Service.log()
    local fails = assert(opened(Service.file(failed:event("log")), "").read)
    failed:finish(Failure.new("no more"))
    local none, why = fails(0, 100)
    assert(none == nil and tostring(why) == "no more")
  end)
end

local function test_a_control_file_takes_lines_and_says_what_is_now()
  local took: mut {string} = {}
  local function take(value: string, name: string): (true) | (nil, Failure)
    if value == "bad" then return nil, Failure.new("use: model NAME") end
    took[#took + 1] = name .. "=" .. value
    return true
  end
  local at = Service.control(function(): string return "took " .. tostring(#took) .. "\n" end, { model = take, one = take, stop = Service.bare(function(name: string): (true) | (nil, Failure)
    return take("", name)
  end) })
  local open = opened(at, "")
  assert(all_of(open) == "took 0\n")
  local write = assert(open.write)
  assert(write("model  opus 5 \n\nstop"))
  assert(table.concat(took, ",") == "model=opus 5,stop=", table.concat(took, ","))
  -- The next read has what is there now.
  assert(all_of(open) == "took 2\n")
  local refused, why = write("one\nbad\nstop\n")
  assert(refused == nil and tostring(why) == "no such command. Use model, one or stop", tostring(why))
  assert(#took == 3, "the lines after a refused one are not taken")
  refused, why = write("model bad\n")
  assert(refused == nil and tostring(why) == "use: model NAME", tostring(why))
  refused, why = write("stop now\n")
  assert(refused == nil and tostring(why) == "stop takes nothing after it, and nothing was done", tostring(why))
  assert(#took == 3)
end

local function test_an_exchange_takes_a_text_whole_and_gives_its_answer()
  Poll.run(function()
    local last: Service.Log? = nil
    local at = Service.exchange(function(text: string): (Service.Log) | (nil, Failure)
      local log = Service.log()
      log:append(text:upper())
      log:finish()
      last = log
      return log
    end, function(): Service.Log? return last end)
    assert(all_of(opened(at, "")) == "", "nothing was asked yet")
    local open = opened(at, "")
    local write, close = assert(open.write), assert(open.close)
    assert(write("he"))
    assert(write("llo"))
    assert(last == nil, "a text is whole at the read")
    assert(all_of(open) == "HELLO")
    assert(write("again"))
    assert(all_of(open) == "AGAIN")
    assert(write("closed"))
    assert(close(true))
    assert(all_of(opened(at, "")) == "CLOSED")
    -- A writer that was cut off asks nothing.
    local cut = opened(at, "")
    assert(assert(cut.write)("remove all in"))
    assert(assert(cut.close)(false))
    assert(all_of(opened(at, "")) == "CLOSED")
  end)
end

local function test_a_post_is_all_that_one_open_writes()
  local posts: mut {string} = {}
  local at = Service.posts(function(): string return table.concat(posts, "|") end, function(text: string): (true) | (nil, Failure)
    if text == "no" then return nil, Failure.new("refused") end
    posts[#posts + 1] = text
    return true
  end)
  local function post(whole: boolean, ...: string): (true) | (nil, Failure)
    local open = opened(at, "")
    for _, part in ipairs({ ... }) do
      assert(assert(open.write)(part))
    end
    return assert(open.close)(whole)
  end
  assert(post(true))
  assert(post(true, "one ", "two"))
  assert(post(false, "cut "))
  local done, why = post(true, "n", "o")
  assert(done == nil and why!.message == "refused")
  assert(post(true, "three"))
  assert(all_of(opened(at, "")) == "one two|three")
end

local function test_a_read_whose_reply_was_lost_has_it_again()
  Poll.run(function()
    local log = Service.log()
    log:append("one two")
    log:finish()
    local at = Service.exchange(function(_: string): (Service.Log) | (nil, Failure) return log end, function(): Service.Log?
      return log
    end)
    local open = opened(at, "")
    local read = assert(open.read)
    -- The offset moves with what the program got.
    assert(read(0, 4) == "one ")
    assert(read(0, 4) == "one ", "it did not get that")
    assert(read(4, 4) == "two")
    assert(read(7, 4) == "")
    assert(assert(open.write)("ask"))
    assert(read(10, 3) == "one" and read(10, 3) == "one" and read(13, 9) == " two")
    local ctl = assert(opened(Service.control(function(): string return "a b\n" end, {}), "").read)
    assert(ctl(0, 2) == "a " and ctl(0, 2) == "a " and ctl(2, 9) == "b\n" and ctl(4, 9) == "")
  end)
end

local function test_a_refused_text_does_not_bring_the_old_answer_back()
  Poll.run(function()
    local at = Service.exchange(function(text: string): (Service.Log) | (nil, Failure)
      if text == "no" then return nil, Failure.new("refused") end
      local log = Service.log()
      log:append("old")
      log:finish()
      return log
    end, function(): Service.Log?
      local log = Service.log()
      log:append("of another")
      log:finish()
      return log
    end)
    local open = opened(at, "")
    local read, write = assert(open.read), assert(open.write)
    assert(write("hi"))
    assert(read(2, 9) == "old")
    assert(write("no"))
    assert(read(2, 9) == nil)
    assert(read(2, 9) == "", "the answer to the text before")
    -- Nor the rest of one that was read in part, nor the last answer to somebody else.
    assert(write("hi"))
    assert(read(2, 1) == "o")
    assert(write("no"))
    assert(read(3, 9) == nil and read(3, 9) == "")
    local other = opened(at, "")
    assert(assert(other.write)("no"))
    assert(assert(other.read)(0, 9) == nil and assert(other.read)(0, 9) == "")
  end)
end

local function test_reads_at_once_lose_nothing()
  Poll.run(function()
    local log = Service.log()
    local at = Service.exchange(function(_: string): (Service.Log) | (nil, Failure)
      log = Service.log()
      return log
    end, function(): Service.Log? return log end)
    local open = opened(at, "")
    local read = assert(open.read)
    local got: mut {string} = {}
    local function reads(offset: integer): Poll.Task
      return Poll.spawn(function()
        local part = read(offset, 9) or "failed"
        got[#got + 1] = part
      end)
    end
    local one, two = reads(0), reads(0)
    assert(Clock.sleep(Clock.ms(2)))
    log:append("abc")
    assert(one:join() and two:join())
    log:append("def")
    assert(table.concat(got, " ") == "abc abc" and read(3, 9) == "def", table.concat(got, " "))
    -- A read of the answer before moves nothing in the next.
    local before = log
    local late = reads(6)
    assert(Clock.sleep(Clock.ms(2)))
    assert(assert(open.write)("next"))
    local first = reads(10)
    assert(Clock.sleep(Clock.ms(2)))
    before:append("12345")
    assert(late:join())
    log:append("xyz")
    assert(first:join())
    log:append("uvw")
    assert(got[4] == "xyz" and read(13, 9) == "uvw", table.concat(got, " "))
  end)
end

local function test_a_text_that_is_refused_fails_the_close(tmp: string)
  Poll.run(function()
    local files <close> = assert(Directory.serve(tmp .. "/n", Service.folder({
      cons = Service.exchange(function(_: string): (Service.Log) | (nil, Failure)
        return nil, Failure.new("the disk is full")
      end,
        function(): Service.Log? return nil end),
    })))
    local written, why = Fs.append(tmp .. "/n/cons", "hello")
    assert(written == nil and tostring(why):find("the disk is full", 1, true) ~= nil, tostring(why))
    files:close()
  end)
end

local function test_a_service_runs_until_a_signal(tmp: string)
  local socket = Net.unix(tmp .. "/x.sock")
  local ended = false
  Poll.run(function()
    local client = Poll.spawn(function()
      local mount <close> = assert(Directory.mount(tmp .. "/x", socket))
      while not assert(Fs.status(tmp .. "/x.sock")).exists do
        assert(Clock.sleep(Clock.ms(1)))
      end
      assert(Fs.read(tmp .. "/x/note") == "hello")
      mount:close()
      assert(sys.kill(sys.getpid(), sys.SIGTERM))
    end)
    assert(Service.run("x", function(): Service.At
      return Service.folder({ note = Service.file({ read = function(): string return "hello" end }) })
    end, function() ended = true end, socket))
    assert(client:join())
  end)
  assert(ended)
  local _ = Test.raises(function()
    local _, _ = Service.run("x", function(): Service.At error("boom") end, nil, socket)
  end, "boom")
  assert(not assert(Fs.status(tmp .. "/x.sock")).exists, "a service that was not made leaves its socket")
  Poll.run(function()
    local held = assert(Net.listen(socket))
    local made = false
    local ran, _ = Service.run("x", function(): (Service.At) | (nil, Failure)
      made = true
      return nil, Failure.new("made")
    end, nil, socket)
    assert(ran == nil and not made, "a second service was made while the first one listens")
    assert(held:close())
  end)
  assert(not assert(Fs.status(tmp .. "/x.sock")).exists, "the socket goes with the service")
end

--- A socket is found by the names of the program: it listens in a directory that is bound at another path, and connects there by each
--- name. What is bound over the directory later does not move a mount.
local function test_a_socket_in_a_bound_directory(tmp: string)
  assert(Fs.mkdirs(tmp .. "/real"))
  assert(Fs.mkdirs(tmp .. "/other"))
  assert(Directory.bind(tmp .. "/real", tmp .. "/b"))
  Poll.run(function()
    local note = Service.folder({ note = Service.file({ read = function(): string return "hello" end }) })
    local served <close> = assert(Directory.listen(Net.unix(tmp .. "/b/x"), note))
    assert(Fs.stat(tmp .. "/real/x") ~= nil)
    for _, path in ipairs({ tmp .. "/b/x", tmp .. "/real/x" }) do
      assert(assert(Net.connect(Net.unix(path))):close())
      local _ <close> = assert(Directory.mount(tmp .. "/n", Net.unix(path)))
      assert(Fs.read(tmp .. "/n/note") == "hello", path)
    end
    -- A service at a link takes the place of nothing, as with no bind.
    assert(Fs.symlink(tmp .. "/gone", tmp .. "/real/to"))
    for _, stale in ipairs({ false, true }) do
      local none, _ = Directory.listen(Net.unix(tmp .. "/b/to"), note, if stale then { stale = "replace" } else nil end)
      assert(none == nil and Fs.lstat(tmp .. "/gone") == nil)
    end
    local mount <close> = assert(Directory.mount(tmp .. "/m", Net.unix(tmp .. "/b/x")))
    assert(Directory.bind(tmp .. "/other", tmp .. "/b"))
    assert(Fs.read(tmp .. "/m/note") == "hello")
    local none, why = Net.connect(Net.unix(tmp .. "/b/x"))
    assert(none == nil and why.message:find(tmp .. "/b/x", 1, true) ~= nil, tostring(why))
    mount:close()
    -- By a link to its bound path, and in the second directory of a union.
    assert(Directory.bind(tmp .. "/real", tmp .. "/c"))
    assert(Fs.symlink(tmp .. "/c/x", tmp .. "/link"))
    assert(Directory.bind(tmp .. "/other", tmp .. "/c", { order = "before" }))
    for _, path in ipairs({ tmp .. "/link", tmp .. "/c/x" }) do
      local _ <close> = assert(Directory.mount(tmp .. "/n", Net.unix(path)))
      assert(Fs.read(tmp .. "/n/note") == "hello", path)
    end
    served:close()
  end)
  assert(Fs.stat(tmp .. "/real/x") == nil, "the socket goes with the service")
  assert(Directory.unmount(tmp .. "/b"))
  assert(Directory.unmount(tmp .. "/c"))
end
