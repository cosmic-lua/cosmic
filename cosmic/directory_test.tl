--- Files that a program serves: in the program itself, and in one that it starts.

local Channel = require("cosmic.channel")
local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Directory = require("cosmic.directory")
local Failure = require("cosmic.failure")
local Fake = require("cosmic.fake")
local Fs = require("cosmic.fs")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Sqlite = require("cosmic.sqlite")
local Stream = require("cosmic.stream")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")
local Volume = require("cosmic.volume")
local volume_server = require("internal.cosmic.volume_server")
local _ = require("internal.build.directory_child_fake")

Test.policy{ loopback = { "127.0.0.1" } }

local LONG <const> = Clock.seconds(30)

--- Its number on each system.
local EFBIG <const> = 27

--- What the files of a test hold, and what was done to them.
local record Held
  mut body: string
  done: mut {string}
  events: Channel.Queue<string>
  mut readers: integer
  --- Whether the last reader closed the file itself.
  mut whole: boolean
  --- How long the next read computes.
  mut computes: integer
end

local function new_held(): Held
  return { body = "first\n", done = {}, events = Channel.new({ capacity = 8 }), readers = 0, whole = false, computes = 0 }
end

--- Waits until `count` programs have the events open.
local function has_readers(held: Held, count: integer)
  while held.readers ~= count do
    assert(Clock.sleep(Clock.ms(1)))
  end
end

--- A window as files, in the directory 1.
local function files(held: Held): Directory.At
  local function wrote(verb: string): function(string): (true) | (nil, Failure)
    return function(data: string): (true) | (nil, Failure)
      held.done[#held.done + 1] = verb .. " " .. data
      if data == "bad\n" then return nil, Failure.new("no such command: bad") end
      return true
    end
  end
  return function(path: string, _: string): Directory.File?
    if path == "" then
      return { names = function(): {string} return { "1", "gone" } end }
    elseif path == "1" then
      return { names = function(): {string}
        return { "body", "ctl", "event", "ask", "mail", "raises", "small", "log" }
      end }
    elseif path == "1/body" then
      return {
        read = function(): string
          held.done[#held.done + 1] = "read"
          local ends = Clock.monotonic_ns() + held.computes
          held.computes = 0
          while Clock.monotonic_ns() < ends do end
          return held.body
        end,
        write = function(data: string): true
          held.done[#held.done + 1] = "write"
          held.body = data
          return true
        end,
        append = function(data: string): true
          held.done[#held.done + 1] = "append"
          held.body = held.body .. data
          return true
        end,
      }
    elseif path == "1/ctl" then
      return { write = wrote("ctl"), append = wrote("more") }
    elseif path == "1/event" then
      return {
        open = function(_: Directory.How): Directory.Open
          held.readers = held.readers + 1
          return {
            read = function(_: integer, _: integer): (string) | (nil, Failure)
              local event, why = held.events:receive()
              if event == nil then return nil, why end
              return if event == false then "" else event .. "\n" end
            end,
            close = function(whole: boolean): true
              held.readers, held.whole = held.readers - 1, whole
              return true
            end,
          }
        end,
      }
    elseif path == "1/ask" then
      -- Each program that has it open has an answer of its own.
      return {
        open = function(_: Directory.How): Directory.Open
          local answer = ""
          return {
            read = function(at: integer, count: integer): string
              return answer:sub(at + 1, at + count)
            end,
            write = function(question: string): true
              answer = question:upper()
              return true
            end,
          }
        end,
      }
    elseif path == "1/mail" then
      -- All that a program writes until it closes the file is one text.
      return {
        open = function(_: Directory.How): Directory.Open
          local parts: mut {string} = {}
          return {
            write = function(data: string): (true) | (nil, Failure)
              if data:find("refuse", 1, true) ~= nil then return nil, Failure.new("refused") end
              parts[#parts + 1] = data
              return true
            end,
            close = function(whole: boolean): (true) | (nil, Failure)
              if not whole then return true end
              local text = table.concat(parts)
              if text:find("spam", 1, true) ~= nil then
                return nil, Failure.new("nobody wants spam")
              end
              held.body = text
              return true
            end,
          }
        end,
      }
    elseif path == "1/small" then
      return {
        most = 8,
        read = function(): string return held.body end,
        write = function(data: string): true
          held.done[#held.done + 1] = "small"
          held.body = data
          return true
        end,
      }
    elseif path == "1/log" then
      return {
        most = 8,
        read = function(): string return held.body end,
        append = function(data: string): true
          held.body = held.body .. data
          return true
        end,
      }
    elseif path == "1/raises" then
      return { read = function(): string error("a fault of the server") end }
    end
    return nil
  end
end

--- Runs `body` with the files served at `tmp`/w.
local function served(tmp: string, body: function(string, Held))
  Poll.run(function()
    local held = new_held()
    local at = tmp .. "/w"
    local directory <close> = assert(Directory.serve(at, files(held)))
    assert(not directory.closed)
    body(at, held)
  end)
end

local function test_a_refusal_at_the_close_reaches_the_writer(tmp: string)
  served(tmp, function(at: string, held: Held)
    local mail = at .. "/1/mail"
    assert(Fs.write(mail, "hello"))
    assert(held.body == "hello")
    local sent, why = Fs.write(mail, "spam")
    assert(sent == nil and why!.message:find("nobody wants spam", 1, true) ~= nil, tostring(why))
    -- After a write that was refused, what came is a part.
    local fd = assert(sys.open(mail, sys.O_WRONLY))
    assert(sys.write(fd, "half a mail") ~= nil)
    assert(sys.write(fd, "refuse this") == nil)
    local closed, lost = sys.close(fd)
    assert(not closed and lost == "refused", tostring(lost))
    assert(held.body == "hello")
  end)
end

--- A text that is written over a mount is whole only if the program closes the file.
local function test_a_mount_that_closes_first_sends_no_part(tmp: string)
  local address = Net.unix(tmp .. "/s.sock")
  Poll.run(function()
    local held = new_held()
    local server <close> = assert(Directory.listen(address, files(held)))
    local mount <close> = assert(Directory.mount(tmp .. "/m", address))
    assert(Fs.write(tmp .. "/m/1/mail", "whole"))
    assert(held.body == "whole")
    local mail = assert(sys.open(tmp .. "/m/1/mail", sys.O_WRONLY))
    assert(sys.write(mail, "remove all in ") ~= nil)
    local body = assert(sys.open(tmp .. "/m/1/body", sys.O_WRONLY | sys.O_TRUNC))
    assert(sys.write(body, "a part") ~= nil)
    mount:close()
    server:close()
    local _, _ = sys.close(mail)
    local _, _ = sys.close(body)
    assert(held.body == "whole", held.body)
  end)
end

local function test_an_open_that_is_given_up_leaves_the_text(tmp: string)
  Poll.run(function()
    local address = Net.unix(tmp .. "/s.sock")
    local closes: mut {boolean} = {}
    local server <close> = assert(Directory.listen(address, function(path: string): Directory.File?
      if path == "" then return { names = function(): {string} return { "slow" } end } end
      return {
        open = function(_: Directory.How): Directory.Open
          Poll.shielded(function() assert(Clock.sleep(Clock.ms(60))) end)
          return {
            write = function(_: string): true return true end,
            close = function(whole: boolean): true
              closes[#closes + 1] = whole
              return true
            end,
          }
        end,
      }
    end))
    local mount <close> = assert(Directory.mount(tmp .. "/m", address))
    local task = Poll.spawn(function()
      local fd = sys.open(tmp .. "/m/slow", sys.O_WRONLY | sys.O_TRUNC)
      assert(fd == nil)
    end)
    assert(Clock.sleep(Clock.ms(20)))
    task:cancel()
    local _, _ = task:join()
    for _ = 1, 200 do
      if #closes > 0 then break end
      assert(Clock.sleep(Clock.ms(5)))
    end
    assert(#closes == 1 and closes[1] == false, "it counts as whole")
    mount:close()
    server:close()
  end)
end

local function test_a_size_that_raises_ends_no_server(tmp: string)
  Poll.run(function()
    local address = Net.unix(tmp .. "/s.sock")
    local server <close> = assert(Directory.listen(address, function(path: string): Directory.File?
      if path == "" then return { names = function(): {string} return { "bad", "good" } end } end
      if path == "good" then return { read = function(): string return "yes" end } end
      return {
        size = function(): integer error("no size today", 0) end,
        open = function(_: Directory.How): Directory.Open return {} end,
      }
    end))
    local mount <close> = assert(Directory.mount(tmp .. "/m", address))
    local stat, why = Fs.stat(tmp .. "/m/bad")
    assert(stat == nil and tostring(why):find("no size today", 1, true) ~= nil, tostring(why))
    assert(Fs.read(tmp .. "/m/good") == "yes")
    mount:close()
    server:close()
  end)
end

local function test_the_program_itself_sees_the_files(tmp: string)
  served(tmp, function(at: string, held: Held)
    assert(table.concat(assert(Fs.list(at)), " ") == "1")
    assert(table.concat(assert(Fs.list(at .. "/1")), " ") == "ask body ctl event log mail raises small")
    assert(assert(Fs.stat(at .. "/1")).kind == "dir")
    assert(assert(Fs.stat(at .. "/1/event")).kind == "file")
    local stat = assert(Fs.stat(at .. "/1/body"))
    assert(stat.kind == "file" and (stat.mode & 0x1ff) == 0x1a4)
    assert(#held.done == 0, "a look at a file reads nothing")
    assert(Fs.read(at .. "/1/body") == "first\n")
    assert(Fs.write(at .. "/1/body", "second\n"))
    assert(Fs.append(at .. "/1/body", "third\n"))
    assert(held.body == "second\nthird\n", held.body)
    assert(table.concat(held.done, " ") == "read write append", table.concat(held.done, " "))
    local _, why = Fs.read(at .. "/1/none")
    assert(why!.errno == sys.ENOENT)
    local _, raised = Fs.read(at .. "/1/raises")
    assert(tostring(raised):find("a fault of the server", 1, true) ~= nil, tostring(raised))
  end)
  assert(Fs.stat(tmp .. "/w") == nil)
end

--- A file is written in one step, however many writes that takes, and a part of it is changed as on a disk.
local function test_a_file_is_written_whole_at_its_close(tmp: string)
  served(tmp, function(at: string, held: Held)
    do
      local file <close> = assert(Fs.open_write(at .. "/1/body"))
      assert(file:write("one "))
      assert(file:write("two"))
      assert(held.body == "first\n")
      assert(file:sync())
      assert(held.body == "one two")
      assert(file:close())
    end
    assert(table.concat(held.done, " ") == "write")
    local fd = assert(sys.open(at .. "/1/body", sys.O_RDWR))
    assert(sys.lseek(fd, 4, sys.SEEK_SET) == 4)
    assert(sys.write(fd, "TWO and more") == 12)
    assert(sys.pread(fd, 100, 0) == "one TWO and more")
    assert(sys.ftruncate(fd, 7))
    assert(assert(sys.fstat(fd)).size == 7)
    assert(sys.close(fd))
    assert(held.body == "one TWO", held.body)
    -- What is appended leaves the descriptor at the end.
    local more = assert(sys.open(at .. "/1/body", sys.O_RDWR | sys.O_APPEND))
    assert(sys.write(more, "45") == 2)
    assert(sys.read(more, 10) == "")
    assert(sys.close(more))
  end)
end

--- A client that does not ask to empty a file can write one that has no content yet, but not one that cannot be read now.
local function test_a_file_with_no_content_yet_is_written(tmp: string)
  Poll.run(function()
    local held: mut {string: string} = {}
    local _files <close> = assert(Directory.serve(tmp .. "/w", function(path: string): Directory.File?
      if path == "" then return { names = function(): {string} return { "new", "broken" } end } end
      return {
        read = function(): (string) | (nil, Failure)
          if path == "broken" then return nil, Failure.system(sys.EACCES, path) end
          local text = held[path]
          if text == nil then return nil, Failure.system(sys.ENOENT, path) end
          return text
        end,
        write = function(data: string): true
          held[path] = data
          return true
        end,
      }
    end))
    local new = tmp .. "/w/new"
    local both, _, both_errno = sys.open(new, sys.O_RDWR)
    assert(both == nil and both_errno == sys.ENOENT)
    for _, text in ipairs({ "hello", "J" }) do
      local fd = assert(sys.open(new, sys.O_WRONLY))
      assert(sys.write(fd, text) == #text)
      assert(sys.close(fd))
    end
    -- The second write left what it did not write over.
    assert(held["new"] == "Jello", tostring(held["new"]))
    local broken, _, errno = sys.open(tmp .. "/w/broken", sys.O_WRONLY)
    assert(broken == nil and errno == sys.EACCES)
    held["new"] = nil
    assert(Fs.append(new, "more"))
    assert(held["new"] == "more", tostring(held["new"]))
  end)
end

--- What would make a file larger than its `most` is refused at once, and none of it reaches the service.
local function test_a_file_grows_to_its_most(tmp: string)
  served(tmp, function(at: string, held: Held)
    local small = at .. "/1/small"
    assert(Fs.write(small, "12345678"))
    assert(held.body == "12345678")
    local over, why = Fs.write(small, "123456789")
    assert(over == nil and why.errno == EFBIG, tostring(why))
    local more, no_more = Fs.append(small, "9")
    assert(more == nil and no_more.errno == EFBIG, tostring(no_more))

    local fd = assert(sys.open(small, sys.O_RDWR))
    local cut, _, cut_errno = sys.ftruncate(fd, 1 << 29)
    assert(not cut and cut_errno == EFBIG)
    -- A resize that is refused changes nothing, so the file is still good.
    assert(sys.write(fd, "abc") == 3)
    assert(sys.close(fd))
    assert(held.body == "abc45678", held.body)

    local far = assert(sys.open(small, sys.O_WRONLY | sys.O_TRUNC))
    assert(sys.write(far, "part") == 4)
    assert(sys.lseek(far, 1 << 29, sys.SEEK_SET) == (1 << 29))
    local wrote, _, far_errno = sys.write(far, "x")
    assert(wrote == nil and far_errno == EFBIG)
    local closed, _, close_errno = sys.close(far)
    assert(not closed and close_errno == EFBIG)
    assert(held.body == "abc45678" and table.concat(held.done, " ") == "small small", held.body)

    -- What is over the limit already can be made shorter.
    held.body = "0123456789abcdef"
    local long = assert(sys.open(small, sys.O_RDWR))
    assert(sys.ftruncate(long, 12))
    assert(sys.close(long))
    assert(held.body == "0123456789ab", held.body)
  end)
end

--- What is appended is counted only where the server keeps it, for a program that reads the file too.
local function test_an_append_is_held_to_the_most_where_it_is_kept(tmp: string)
  served(tmp, function(at: string, held: Held)
    held.body = "1234"
    local log = at .. "/1/log"
    local fd = assert(sys.open(log, sys.O_RDWR | sys.O_APPEND))
    assert(sys.write(fd, "5678") == 4)
    local wrote, _, errno = sys.write(fd, "9")
    assert(wrote == nil and errno == EFBIG)
    local _, _, _ = sys.close(fd)
    assert(held.body == "12345678", held.body)
    assert(Fs.append(log, "9 and more"))
    assert(held.body == "123456789 and more", held.body)
  end)
end

local function test_a_directory_is_served_in_a_run(tmp: string)
  local ok, why = pcall(function()
    local _, _ = Directory.serve(tmp .. "/w", function(_: string): Directory.File? return nil end)
  end)
  assert(not ok and tostring(why):find("outside a task of Poll.run", 1, true) ~= nil, tostring(why))
  assert(Fs.stat(tmp .. "/w") == nil)
end

--- A file with `open` has a state for each program that has it open.
local function test_an_open_file_keeps_a_state(tmp: string)
  served(tmp, function(at: string, _: Held)
    local one, two = assert(sys.open(at .. "/1/ask", sys.O_RDWR)), assert(sys.open(at .. "/1/ask", sys.O_RDWR))
    assert(sys.write(one, "one"))
    assert(sys.write(two, "two"))
    assert(sys.pread(one, 100, 0) == "ONE")
    assert(sys.pread(two, 100, 0) == "TWO")
    assert(sys.pread(two, 100, 1) == "WO")
    assert(sys.close(one))
    assert(sys.close(two))
  end)
end

local function test_what_is_refused_says_why(tmp: string)
  served(tmp, function(at: string, held: Held)
    local ok, why = Fs.write(at .. "/1/ctl", "bad\n")
    assert(ok == nil and why.message == "no such command: bad", tostring(why))
    local more, trouble = Fs.append(at .. "/1/ctl", "bad\n")
    assert(more == nil and trouble.message == "no such command: bad", tostring(trouble))
    assert(table.concat(held.done) == "ctl bad\nmore bad\n")
    local _, no_read = Fs.read(at .. "/1/ctl")
    assert(no_read!.errno == sys.EACCES)
    local _, no_write = Fs.append(at .. "/1/event", "x")
    assert(no_write!.errno == sys.EACCES)
    local _, not_there = Fs.write(at .. "/1/new", "x")
    assert(not_there!.errno == sys.ENOENT)
    local _, not_made = Fs.mkdirs(at .. "/2")
    assert(not_made!.errno == sys.EPERM)
    local _, not_removed = Fs.remove(at .. "/1/body")
    assert(not_removed!.errno == sys.EPERM)
    assert(Fs.remove(at .. "/1/none"))
    assert(Sqlite.open(at .. "/1/body") == nil)
    local fd = assert(sys.open(at .. "/1/body", sys.O_RDONLY))
    local locked, _, lock_errno = sys.flock(fd, "exclusive", 0)
    assert(not locked and lock_errno == sys.EOPNOTSUPP)
    assert(sys.close(fd))
    -- No draft is left of what was refused.
    assert(#assert(Fs.list(at .. "/1")) == 8)
  end)
end

local function test_a_reader_waits_for_an_event_and_is_missed(tmp: string)
  served(tmp, function(at: string, held: Held)
    local first, second = assert(Fs.open_read(at .. "/1/event")), assert(Fs.open_read(at .. "/1/event"))
    local lines = Stream.lines(Stream.from_fd(first.fd))
    local late = Poll.spawn(function()
      assert(Clock.sleep(Clock.ms(5)))
      assert(held.events:send("press Del"))
    end)
    assert(lines:next() == "press Del")
    assert(late:join())
    assert(held.readers == 2)
    assert(second:close())
    has_readers(held, 1)
    assert(first:close())
    has_readers(held, 0)
  end)
end

local function test_a_program_that_is_started_has_the_files(tmp: string)
  local program = assert(Fake.build(tmp .. "/bin", "internal.build.directory_child_fake"))
  served(tmp, function(at: string, held: Held)
    local function run(...: string): string
      local ran = assert(Child.run({ program, ... }, { stdout = "capture", timeout_ns = LONG }))
      assert(ran.ok, tostring(ran.stderr))
      return ran.stdout!
    end
    assert(run("read", at .. "/1/body") == "first\n\n")
    assert(run("ask", at .. "/1/ask", "who is there") == "WHO IS THERE\n")
    assert(run("write", at .. "/1/body", "by the child") == "")
    assert(run("append", at .. "/1/body", " and more") == "")
    assert(held.body == "by the child and more", held.body)
    assert(run("cancelled", at .. "/1/body", "kept") == "")
    assert(held.body == "kept", held.body)
    local both = run("both", at .. "/1/body", " twice")
    assert(both == "kept twice\n", both)
    assert(held.body == "kept twice", held.body)
    assert(held.done[#held.done] == "append", "only what is new is sent")
    -- More programs ask at once than the queue holds, while this one computes.
    held.computes = Clock.ms(200)
    local many = run("many", at .. "/1/body", "150")
    assert(many == "150\n", many)
    assert(run("write", at .. "/1/ctl", "bad\n"):find("no such command: bad", 1, true) ~= nil)
    -- A standard stream of any program can be one of the files.
    local input, output = assert(Fs.open_read(at .. "/1/body")), assert(Fs.open_write(at .. "/1/body"))
    assert(Child.run({ program, "upper" }, { stdin = input.fd, stdout = output.fd, timeout_ns = LONG }))
    assert(input:close())
    assert(output:close())
    assert(held.body == "KEPT TWICE", held.body)
    -- The pump of a program's output does not look at its writes, so the close says what was refused.
    local bad = assert(sys.open(at .. "/1/ctl", sys.O_WRONLY | sys.O_APPEND))
    assert(Fs.write(tmp .. "/bad", "bad\n"))
    local from = assert(Fs.open_read(tmp .. "/bad"))
    assert(Child.run({ program, "lower" }, { stdin = from.fd, stdout = bad, timeout_ns = LONG }))
    assert(from:close())
    local shut, why = sys.close(bad)
    assert(not shut and why == "no such command: bad", tostring(why))
    assert(held.events:send("one"))
    assert(held.events:send("last"))
    assert(run("follow", at .. "/1/event", "last") == "one\nlast\n")
    has_readers(held, 0)
    assert(held.whole, "it closed the file")
    -- One that is killed as it waits is missed too.
    local waiting <close> = assert(Child.start({ program, "follow", at .. "/1/event" }, { stdout = "null", timeout_ns = LONG }))
    has_readers(held, 1)
    assert(waiting:stop(sys.SIGKILL))
    has_readers(held, 0)
    assert(not held.whole, "it was cut off")
  end)
end

--- A mount of a part has nothing else, also in a program that is started there.
local function test_a_part_is_mounted(tmp: string)
  local program = assert(Fake.build(tmp .. "/bin", "internal.build.directory_child_fake"))
  local address = Net.unix(tmp .. "/s.sock")
  Poll.run(function()
    local server <close> = assert(Directory.listen(address, files(new_held())))
    local mount <close> = assert(Directory.mount(tmp .. "/one", address, { part = "1" }))
    assert(Fs.read(tmp .. "/one/body") == "first\n")
    assert(Fs.stat(tmp .. "/one/1") == nil and Fs.stat(tmp .. "/one/../one/1") == nil)
    local ran = assert(Child.run({ program, "read", tmp .. "/one/body" }, { stdout = "capture", timeout_ns = LONG }))
    assert(ran.stdout == "first\n\n", ran.stdout)
    local none <close> = assert(Directory.mount(tmp .. "/none", address, { part = "3" }))
    assert(Fs.read(tmp .. "/none/body") == nil)
    Test.raises(function()
      local _, _ = Directory.mount(tmp .. "/up", address, { part = "1/.." })
    end, "is no name")
    for _, part in ipairs({ "", "/" }) do
      Test.raises(function()
        local _, _ = Directory.mount(tmp .. "/up", address, { part = part })
      end, "is empty")
    end
    none:close()
    mount:close()
    server:close()
  end)
end

--- All services of a folder at one directory: those that start later are there too, also for a program that started before.
local function test_the_services_of_a_folder_are_mounted(tmp: string)
  local program = assert(Fake.build(tmp .. "/bin", "internal.build.directory_child_fake"))
  assert(Fs.mkdirs(tmp .. "/srv"))
  Poll.run(function()
    local n = tmp .. "/n"
    local mount <close> = assert(Directory.mount_services(n, tmp .. "/srv"))
    assert(#assert(Fs.list(n)) == 0)
    local one, other = new_held(), new_held()
    other.body = "other\n"
    local first = assert(Directory.listen(Net.unix(tmp .. "/srv/one.sock"), files(one)))
    local second = assert(Directory.listen(Net.unix(tmp .. "/srv/other"), files(other)))
    assert(table.concat(assert(Fs.list(n)), " ") == "one other")
    local some <close> = assert(Directory.mount_services(tmp .. "/some", tmp .. "/srv", { without = "one" }))
    assert(some.server == nil and table.concat(assert(Fs.list(tmp .. "/some")), " ") == "other" and Fs.stat(tmp .. "/some/one") == nil)
    local less = assert(Child.run({ program, "read", tmp .. "/some/one/1/body" }, { stdout = "capture", stderr = "capture", timeout_ns = LONG }))
    assert(less.stdout ~= "first\n\n", less.stdout)
    assert(assert(Fs.read(n .. "/one/1/body")) == "first\n" and assert(Fs.read(n .. "/other/1/body")) == "other\n")
    assert(table.concat(assert(Fs.list(n .. "/one")), " ") == table.concat(assert(Fs.list(n .. "/other")), " "))
    assert(Fs.write(n .. "/one/1/body", "written\n"))
    assert(one.body == "written\n")
    local ran = assert(Child.run({ program, "read", n .. "/other/1/body" }, { stdout = "capture", timeout_ns = LONG }))
    assert(ran.stdout == "other\n\n", ran.stdout)
    local _, none = Fs.read(n .. "/third/1/body")
    assert(none!.errno == sys.ENOENT, tostring(none))
    local names: mut {string: boolean} = {}
    local third = assert(Directory.listen(Net.unix(tmp .. "/srv/third.sock"), function(path: string): Directory.File?
      if path ~= "" and names[path] == nil then return nil end
      return {
        names = function(): {string} return {} end,
        make = function(name: string): true
          names[name] = true
          return true
        end,
        remove = function(name: string): true
          names[name] = nil
          return true
        end,
        move = function(from: string, name: string): true
          names[from] = nil
          names[name] = true
          return true
        end,
      }
    end))
    assert(sys.mkdir(n .. "/third/a"))
    assert(sys.rename(n .. "/third/a", n .. "/third/b"))
    assert(names["a"] == nil and names["b"] == true)
    local _, _, apart = sys.rename(n .. "/third/b", n .. "/one/b")
    assert(apart == sys.EXDEV, tostring(apart))
    assert(sys.rmdir(n .. "/third/b"))
    assert(names["b"] == nil)
    local _, _, no_service = sys.mkdir(n .. "/fourth")
    assert(no_service == sys.EPERM, tostring(no_service))
    third:close()
    first:close()
    assert(table.concat(assert(Fs.list(n)), " ") == "other")
    local _, gone = Fs.read(n .. "/one/1/body")
    assert(gone!.errno == sys.ENOENT, tostring(gone))
    second:close()
    mount:close()
  end)
end

--- Files at a socket with a name: two programs mount them, and they are back once another server listens there.
local function test_files_at_a_socket_are_mounted(tmp: string)
  local program = assert(Fake.build(tmp .. "/bin", "internal.build.directory_child_fake"))
  local address = Net.unix(tmp .. "/s.sock")
  Poll.run(function()
    local held = new_held()
    local at = tmp .. "/n/w"
    local mount <close> = assert(Directory.mount(at, address))
    local _, nobody = Fs.read(at .. "/1/body")
    assert(nobody!.errno == sys.ECONNREFUSED, tostring(nobody))
    for _, body in ipairs({ "first\n", "of the second server\n" }) do
      held.body = body
      local server = assert(Directory.listen(address, files(held)))
      assert(Fs.read(at .. "/1/body") == body)
      local ran = assert(Child.run({ program, "read", at .. "/1/body" }, { stdout = "capture", timeout_ns = LONG }))
      assert(ran.stdout == body .. "\n", ran.stdout)
      local event = assert(Fs.open_read(at .. "/1/event"))
      has_readers(held, 1)
      local lost = Poll.spawn(function()
        local got, why = event:read(100)
        assert(got == nil and why!.errno == sys.ECONNRESET, tostring(why))
      end)
      assert(Clock.sleep(Clock.ms(5)))
      server:close()
      assert(lost:join())
      assert(event:close())
      has_readers(held, 0)
    end
    mount:close()
    assert(Fs.stat(at) == nil)
  end)
end

--- The cache of a mount is for this program and for those that it starts, and a server that starts again is no failure.
local function test_a_mount_has_a_cache(tmp: string)
  local program = assert(Fake.build(tmp .. "/bin", "internal.build.directory_child_fake"))
  local function child(verb: string, path: string, data?: string): string
    local ran = assert(Child.run({ program, verb, path, data or "" }, { stdout = "capture", stderr = "capture", timeout_ns = LONG }))
    assert(ran.ok, tostring(ran.stderr))
    return ran.stdout!
  end
  Poll.run(function()
    local volume <close> = assert(Volume.memory())
    assert(volume:mount(tmp .. "/v"))
    assert(Fs.write(tmp .. "/v/one", "first"))
    local at = Net.unix(tmp .. "/s.sock")
    local listener = assert(Net.listen(at))
    local server = assert(volume_server.serve(volume.files, listener))
    local mount = assert(Directory.mount(tmp .. "/w", at, { cache = true }))
    assert(Fs.read(tmp .. "/w/one") == "first")
    assert(child("read", tmp .. "/w/one") == "first\n")
    assert(child("write", tmp .. "/w/one", "second") == "")
    assert(Fs.read(tmp .. "/w/one") == "second" and Fs.read(tmp .. "/v/one") == "second")
    assert(Fs.write(tmp .. "/w/two", "of this one"))
    assert(child("read", tmp .. "/w/two") == "of this one\n")
    assert(Fs.rename(tmp .. "/w/two", tmp .. "/w/three"))
    assert(child("read", tmp .. "/w/three") == "of this one\n")
    server:close()
    assert(listener:close())
    assert(Fs.write(tmp .. "/v/one", "third"))
    local again <close> = assert(Net.listen(at, { stale = "replace" }))
    local next_server <close> = assert(volume_server.serve(volume.files, again))
    while Fs.read(tmp .. "/w/one") ~= "third" do
      assert(Clock.sleep(Clock.ms(1)))
    end
    assert(child("read", tmp .. "/w/one") == "third\n")
    mount:close()
    mount:close()
    assert(Fs.read(tmp .. "/w/one") == nil)
    next_server:close()
  end)
end

--- The files of a service come from it at each use.
local function test_a_cache_keeps_no_file_of_a_service(tmp: string)
  local address = Net.unix(tmp .. "/s.sock")
  Poll.run(function()
    local held = new_held()
    local service <close> = assert(Directory.listen(address, files(held)))
    local mount <close> = assert(Directory.mount(tmp .. "/w", address, { cache = true }))
    -- An event is given once, to who waits for it.
    assert(held.events:send("e1"))
    assert(held.events:send("e2"))
    held.events:close()
    assert(Fs.read(tmp .. "/w/1/event") == "e1\ne2\n")
    held.body = "one"
    assert(Fs.read(tmp .. "/w/1/body") == "one")
    held.body = "two"
    assert(Fs.read(tmp .. "/w/1/body") == "two")
    assert(Fs.append(tmp .. "/w/1/body", " three"))
    assert(held.body == "two three" and held.done[#held.done] == "append")
    assert(Fs.write(tmp .. "/w/1/body", "four"))
    assert(held.body == "four" and not service.closed and not mount.closed)
  end)
end

--- What a program can do with the names, here and over a connection.
local function test_a_directory_takes_names(tmp: string)
  Poll.run(function()
    local names: mut {string} = { "notes" }
    local function index_of(name: string): integer?
      for i, one in ipairs(names) do
        if one == name then return i end
      end
      return nil
    end
    local function columns(path: string): Directory.File?
      if path == "" then
        return {
          names = function(): {string} return names end,
          make = function(name: string): (true) | (nil, Failure)
            if name == "bad" then return nil, Failure.new("bad: write another name") end
            names[#names + 1] = name
            return true
          end,
          remove = function(name: string): (true) | (nil, Failure)
            local at = index_of(name)
            if at == nil then return nil, Failure.of_errno(sys.ENOENT, "remove", name) end
            table.remove(names, at)
            return true
          end,
          move = function(from: string, name: string): (true) | (nil, Failure)
            table.remove(names, assert(index_of(from)))
            names[#names + 1] = name
            return true
          end,
        }
      end
      return if index_of(path) ~= nil then { names = function(): {string} return {} end } else nil end
    end
    local here <close> = assert(Directory.serve(tmp .. "/w", columns))
    local socket = Net.unix(tmp .. "/s")
    local there <close> = assert(Directory.listen(socket, columns))
    local mounted <close> = assert(Directory.mount(tmp .. "/m", socket))
    for _, at in ipairs({ tmp .. "/w", tmp .. "/m" }) do
      names = { "notes" }
      assert(sys.mkdir(at .. "/work"))
      assert(names[2] == "work" and assert(Fs.list(at))[2] == "work")
      local again, _, exists = sys.mkdir(at .. "/work")
      assert(not again and exists == sys.EEXIST)
      local bad, why = sys.mkdir(at .. "/bad")
      assert(not bad and why == "bad: write another name", tostring(why))
      assert(sys.rename(at .. "/work", at .. "/play"))
      assert(names[2] == "play")
      -- A directory without the functions has none of this, and `mv` then copies.
      local deep, _, not_there = sys.mkdir(at .. "/play/deep")
      assert(not deep and not_there == sys.EPERM)
      local moved, _, crosses = sys.rename(at .. "/play", at .. "/notes/play")
      assert(not moved and crosses == sys.EXDEV)
      assert(sys.rmdir(at .. "/play"))
      assert(#names == 1)
      local gone, _, missing = sys.rmdir(at .. "/play")
      assert(not gone and missing == sys.ENOENT)
      assert(Fs.remove_tree(at .. "/notes"))
      assert(#names == 0)
    end
    mounted:close()
    there:close()
    here:close()
  end)
end

--- A server that ends while nobody asks is not missed: the next call connects again.
local function test_a_mount_connects_again(tmp: string)
  Poll.run(function()
    local held = new_held()
    local first = assert(Directory.listen(Net.tcp("127.0.0.1", 0), files(held)))
    local address = first.server!.listener.address
    local mount <close> = assert(Directory.mount(tmp .. "/w", address))
    assert(Fs.read(tmp .. "/w/1/body") == "first\n")
    first:close()
    assert(Clock.sleep(Clock.ms(5)))
    local second <close> = assert(Directory.listen(address, files(held)))
    assert(Fs.read(tmp .. "/w/1/body") == "first\n")
    assert(not mount.closed and not second.closed)
  end)
end

--- A program serves at a path of Plan 9, such as /mnt/acme, which no other system has.
local function test_no_directory_above_the_files_is_needed(tmp: string)
  local program = assert(Fake.build(tmp .. "/bin", "internal.build.directory_child_fake"))
  Poll.run(function()
    local held = new_held()
    local at = tmp .. "/no/such/w"
    local directory <close> = assert(Directory.serve(at, files(held)))
    assert(Fs.read(at .. "/1/body") == "first\n")
    assert(Fs.stat(tmp .. "/no") == nil)
    local ran = assert(Child.run({ program, "read", at .. "/1/body" }, { stdout = "capture", timeout_ns = LONG }))
    assert(ran.ok and ran.stdout == "first\n\n", tostring(ran.stderr))
    assert(directory.closed == false)
  end)
end

local function test_a_program_starts_in_the_served_directory(tmp: string)
  local program = assert(Fake.build(tmp .. "/bin", "internal.build.directory_child_fake"))
  served(tmp, function(at: string, _: Held)
    local ran = assert(Child.run({ program, "read", "body" }, { cwd = at .. "/1", stdout = "capture", timeout_ns = LONG }))
    assert(ran.ok and ran.stdout == "first\n\n", tostring(ran.stderr))
  end)
end

--- The mounts of both kinds reach a child together, in the order that they were made in.
local function test_a_child_has_served_files_beside_an_encrypted_volume(tmp: string)
  local program = assert(Fake.build(tmp .. "/bin", "internal.build.directory_child_fake"))
  served(tmp, function(at: string, _: Held)
    local volume <close> = assert(Volume.open(tmp .. "/volume.db", { key = ("k"):rep(32) }))
    assert(volume:mount(tmp .. "/v"))
    assert(Fs.write(tmp .. "/v/note", "sealed"))
    local _ <close> = assert(volume_server.serve(volume.files))
    local within <close> = assert(Directory.serve(tmp .. "/v/w", function(path: string): Directory.File?
      if path == "" then return { names = function(): {string} return {} end } end
      return { read = function(): string return "within " .. path end }
    end))
    assert(not within.closed)
    -- The child has no volume of this one's memory, but the way to what is served there.
    local memory <close> = assert(Volume.memory())
    assert(memory:mount(tmp .. "/m"))
    assert(Fs.mkdirs(tmp .. "/m/d"))
    local deep <close> = assert(Directory.serve(tmp .. "/m/d/w", function(path: string): Directory.File?
      if path == "" then return { names = function(): {string} return {} end } end
      return { read = function(): string return "deep " .. path end }
    end))
    assert(not deep.closed)
    for path, text in pairs({ [at .. "/1/body"] = "first\n", [tmp .. "/v/note"] = "sealed", [tmp .. "/v/w/x"] = "within x", [tmp .. "/m/d/w/y"] = "deep y" }) do
      local ran = assert(Child.run({ program, "read", path }, { stdout = "capture", timeout_ns = LONG }))
      assert(ran.stdout == text .. "\n", ran.stdout)
    end
  end)
end

local function test_a_child_outlives_the_directory(tmp: string)
  local program = assert(Fake.build(tmp .. "/bin", "internal.build.directory_child_fake"))
  Poll.run(function()
    local held = new_held()
    local at = tmp .. "/w"
    local directory = assert(Directory.serve(at, files(held)))
    local child <close> = assert(Child.start({ program, "follow", at .. "/1/event" }, { stdout = "capture", timeout_ns = LONG }))
    has_readers(held, 1)
    -- The run ends too, though a read waits for an event.
    directory:close()
    directory:close()
    local ended = assert(child:wait())
    -- It can have been about to ask.
    assert(ended.stdout!:find("^the program that serves these files ") ~= nil and ended.stdout!:find("ended", 1, true) ~= nil, ended.stdout)
    assert(Fs.stat(at) == nil)
  end)
end

--- A program that starts in a served directory asks nothing of it before it runs, also where a volume is within it. One
--- that is not there or a file is refused.
local function test_a_program_starts_there(tmp: string)
  local program = assert(Fake.build(tmp .. "/bin", "internal.build.directory_child_fake"))
  Poll.run(function()
    local asked = 0
    local at = tmp .. "/w"
    local _ <close> = assert(Directory.serve(at, function(path: string): Directory.File?
      asked = asked + 1
      if path == "body" then return { read = function(): string return "text" end } end
      return if path == "" then { names = function(): {string} return { "body" } end } else nil end
    end))
    local volume <close> = assert(Volume.open(tmp .. "/volume.db"))
    assert(volume:mount(at .. "/sub"))
    local _ <close> = assert(volume_server.serve(volume.files))
    local where: Child.Options = { cwd = at, stdout = "capture", timeout_ns = LONG }
    local read = assert(Child.run({ program, "read", "body" }, where))
    assert(read.stdout == "text\n", read.stdout)
    asked = 0
    local ran = assert(Child.run({ program, "upper" }, { ...where, stdin = "null" }))
    assert(ran.ok)
    assert(asked == 1, "the starter alone looks, but there were " .. tostring(asked) .. " questions")
    for _, name in ipairs({ "none", "body" }) do
      local none, _ = Child.run({ program, "upper" }, { ...where, cwd = at .. "/" .. name })
      assert(none == nil, name)
    end
  end)
end
