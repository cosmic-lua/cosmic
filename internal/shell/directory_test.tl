--- Holds that the shell uses the files that a program serves ([`cosmic.directory`]), and tells what is refused.

local Clock = require("cosmic.clock")
local HeldClock = require("cosmic.clock.testing")
local Directory = require("cosmic.directory")
local Failure = require("cosmic.failure")
local Flow = require("internal.shell.flow")
local Fs = require("cosmic.fs")
local Poll = require("cosmic.poll")
local Session = require("internal.shell.session")
local Test = require("cosmic.test")
local Volume = require("cosmic.volume")
local served_files = require("internal.cosmic.served_files")
local volume_calls = require("internal.cosmic.volume_calls")
local volume_server = require("internal.cosmic.volume_server")

Test.policy{ loopback = { "127.0.0.1" } }

--- What the shell prints for `line` in `dir`, both streams, and its status.
local function sh(dir: string, line: string): string
  local out: mut {string} = {}
  local printed <const> = Flow.output(function(more: string): (true) | (nil, Failure)
    out[#out + 1] = more
    return true
  end)
  local shell = Session.new({
    name = "sh", args = {}, interactive = false, options = {},
    apart = {
      cwd = dir, vars = { PATH = "/bin" },
      fds = { [0] = Flow.reader(Flow.text("")), [1] = Flow.writer(printed), [2] = Flow.writer(printed) },
    },
  })
  local status = shell:finish(function(): integer return shell:source(line) end)
  return table.concat(out) .. tostring(status)
end

--- `ls` and `grep -r` ask for the files of a directory at the same time, as each can be a wait.
local function test_the_files_of_a_directory_are_asked_for_together(tmp: string)
  Poll.run(function()
    local now, most = 0, 0
    local _ <close> = assert(Directory.serve(tmp .. "/w", function(path: string): Directory.File?
      if path == "" then
        return { names = function(): {string} return { "a", "b", "c", "d" } end }
      end
      return {
        read = function(): string return "in " .. path .. "\n" end,
        modified = function(): integer
          now = now + 1
          most = math.max(most, now)
          local _, _ = Clock.sleep(Clock.ms(2))
          now = now - 1
          return 0
        end,
      }
    end))
    -- In this program its functions answer, each in the task that asks.
    assert(sh(tmp, "ls -t w") == "a\nb\nc\nd\n0")
    assert(most == 4, tostring(most))
    most = 0
    assert(sh(tmp, "grep -r in w") == "w/a:in a\nw/b:in b\nw/c:in c\nw/d:in d\n0")
    assert(most == 4, tostring(most))
    most = 0
    assert(sh(tmp, "find w -type f") == "w/a\nw/b\nw/c\nw/d\n0")
    assert(most == 4, tostring(most))
    most = 0
    local used = sh(tmp, "du -a w")
    assert(used == "0\tw/a\n0\tw/b\n0\tw/c\n0\tw/d\n4\tw\n0", used)
    assert(most == 4, tostring(most))
  end)
end

--- Each walk to a file is a wait where its program is far away: to open a file is one, with no look before it.
local function test_a_file_is_opened_with_no_look_before_it(tmp: string)
  Poll.run(function()
    local asked: mut {string: integer} = {}
    local _ <close> = assert(Directory.serve(tmp .. "/w", function(path: string): Directory.File?
      asked[path] = (asked[path] or 0) + 1
      if path == "" or path == "d" then
        return { names = function(): {string}
          return if path == "" then { "d" } else { "a", "b" } end
        end }
      end
      if path ~= "d/a" and path ~= "d/b" then return nil end
      return { read = function(): string return "in " .. path .. "\n" end, write = function(_: string): true
        return true
      end }
    end))
    local function asks(line: string, path: string): integer
      asked = {}
      local said = sh(tmp, line)
      assert(said:sub(-1) == "0", said)
      return asked[path] or 0
    end
    local once = asks("cat < w/d/a", "d/a")
    assert(asks("cat w/d/a", "d/a") == once)
    assert(asks("cd w; cat ./d/a", "d/a") == once)
    assert(asks("echo x > w/d/a", "d/a") == once)
    -- A shell with mounts of its own asks no more.
    assert(asks("mkdir -p v; bind w v; cat v/d/a", "d/a") == once)
    -- What goes to a file of the system cannot be one that is served.
    assert(asks("echo x > own; cat w/d/a >> own", "d/a") == once)
    -- A file is no directory: what is in it is not asked for.
    asked = {}
    assert(sh(tmp, "echo w/d/*/z") == "w/d/*/z\n0")
    assert(asked["d/a/z"] == nil)
    -- A pattern lists the directory, and does not look at it first.
    assert(asks("echo w/d/*", "d") == once, tostring(once))
  end)
end

--- `find` asks for a few files ahead, but not for those after its end, nor for what a command that it runs can change.
local function test_find_asks_ahead_only_where_nothing_changes(tmp: string)
  Poll.run(function()
    local asked: mut {string: integer} = {}
    local gone = false
    local many: mut {string} = {}
    for i = 1, 40 do
      many[#many + 1] = ("f%02d"):format(i)
    end
    local _ <close> = assert(Directory.serve(tmp .. "/w", function(path: string): Directory.File?
      if path == "" then return { names = function(): {string} return many end } end
      if gone and path == "f02" then return nil end
      return {
        read = function(): string return "" end,
        write = function(_: string): true
          gone = true
          return true
        end,
        modified = function(): integer
          asked[path] = (asked[path] or 0) + 1
          return 0
        end,
      }
    end))
    assert(sh(tmp, "find w -name f01 -quit") == "0")
    -- The list of the directory asks for each once.
    assert(asked["f02"] == 2 and asked["f40"] == 1)
    local said = sh(tmp, "find w -name f01 -exec sh -c 'echo x > w/f01' \\; -o -name f02 -print")
    assert(said == "find: w/f02: No such file or directory\n1", said)
  end)
end

local function test_a_shell_uses_the_files(tmp: string)
  Poll.run(function()
    local body = "first\n"
    local _ <close> = assert(Directory.serve(tmp .. "/w", function(path: string): Directory.File?
      if path == "" then
        return { names = function(): {string} return { "body", "ctl", "event", "over" } end }
      elseif path == "body" then
        return {
          read = function(): string return body end,
          write = function(data: string): true
            body = data
            return true
          end,
          append = function(data: string): true
            body = body .. data
            return true
          end,
        }
      elseif path == "ctl" then
        local function refuse(_: string): nil, Failure
          return nil, Failure.new("no such command")
        end
        return { write = refuse, append = refuse }
      elseif path == "mail" then
        return { open = function(_: Directory.How): Directory.Open
          return {
            write = function(_: string): true return true end,
            close = function(_: boolean): nil, Failure
              return nil, Failure.new("nobody wants this")
            end,
          }
        end }
      elseif path == "places" then
        local function refuse(name: string): nil, Failure
          return nil, Failure.new("no " .. name .. " here")
        end
        return {
          names = function(): {string} return { "one" } end,
          make = refuse,
          remove = refuse,
          move = function(from: string, name: string): nil, Failure
            return nil, Failure.new(from .. " is not " .. name)
          end,
        }
      elseif path == "places/one" then
        return { names = function(): {string} return {} end }
      elseif path == "bad" then
        return { names = function(): nil, Failure return nil, Failure.new("no list today") end }
      elseif path == "never" then
        return { open = function(_: Directory.How): Directory.Open
          return { read = function(_: integer, _: integer): (string) | (nil, Failure)
            local slept, why = Clock.sleep(Clock.minutes(10))
            if slept == nil then return nil, why end
            return ""
          end }
        end }
      elseif path == "event" or path == "over" then
        return {
          open = function(_: Directory.How): Directory.Open
            local events: {string} = if path == "event" then { "one\n", "two\n" } else {} end
            local read = 0
            return {
              read = function(_: integer, _: integer): string
                read = read + 1
                return events[read] or ""
              end,
            }
          end,
        }
      end
      return nil
    end))
    local function prints(line: string, wanted: string)
      local got = sh(tmp, line)
      assert(got == wanted, ("%s\n  must print: %q\n  prints:     %q"):format(line, wanted, got))
    end
    prints("ls w; cat w/body; tr a-z A-Z < w/body > w/body; echo more >> w/body; cp w/body copy; cat copy",
      "body\nctl\nevent\nover\nfirst\nFIRST\nmore\n0")
    assert(body == "FIRST\nmore\n", body)
    prints("cd w; sed -i s/FIRST/last/ body; cat body", "last\nmore\n0")
    prints("read line < w/event; echo got $line; cat w/event w/over", "got one\none\ntwo\n0")
    prints("echo x > w/ctl", "sh: no such command\n1")
    prints("echo x | tee w/ctl", "x\ntee: no such command\n1")
    prints("echo x > w/mail || echo refused", "sh: nobody wants this\nrefused\n0")
    prints("cp copy w/mail", "cp: w/mail: nobody wants this\n1")
    prints("cp copy w/ctl", "cp: w/ctl: no such command\n1")
    prints("echo x >> w/ctl; echo $?", "sh: echo: no such command\n1\n0")
    prints("exec 3> w/ctl; echo x >&3; exec 3>&-; echo $?", "sh: no such command\n1\n0")
    prints("exec 3> w/ctl; echo x >&3", "sh: no such command\n1")
    prints("{ exec 3> w/ctl 2>&-; echo x >&3; } & wait; echo survived", "survived\n0")
    prints("(exec 2> w/ctl; echo x >&2); echo $?", "1\n0")
    prints("ls w/bad", "ls: w/bad: no list today\n1")
    prints("mkdir w/places/two", "mkdir: w/places/two: no two here\n1")
    prints("rmdir w/places/one", "rmdir: w/places/one: no one here\n1")
    prints("mv w/places/one w/places/two", "mv: w/places/one to w/places/two: places/one is not two\n1")
    prints("timeout 0.1 cat w/never; echo $?", "124\n0")
    prints("{ echo x; echo y; } > w/ctl || echo refused", "sh: no such command\nrefused\n0")
  end)
end

--- A command hands on what it has read of events before it waits for the next one.
local function test_what_comes_out_of_a_file_of_events_is_there_at_once(tmp: string)
  Poll.run(function()
    local heard, news = false, Poll.notifier()
    local _ <close> = assert(Directory.serve(tmp .. "/w", function(path: string): Directory.File?
      if path == "" then
        return { names = function(): {string} return { "event", "heard" } end }
      elseif path == "heard" then
        return { write = function(_: string): true
          heard = true
          news:notify_all()
          return true
        end }
      elseif path == "event" then
        return { open = function(_: Directory.How): Directory.Open
          local reads = 0
          return { read = function(_: integer, _: integer): string
            reads = reads + 1
            if reads == 1 then return "one\n" end
            while not heard do assert(news:wait()) end
            return if reads == 2 then "two\n" else "" end
          end }
        end }
      end
      return nil
    end))
    local got = sh(tmp, "cat w/event | { read line; echo got $line > w/heard; cat; }")
    assert(got == "two\n0", got)
  end)
end

--- A short file of a served disk is read with one question, and a longer one is opened.
local function test_the_files_of_a_served_disk_are_read(tmp: string)
  local _time <close> = HeldClock.hold({ most_ns = Clock.seconds(10) })
  local function prints(line: string, wanted: string)
    local got = sh(tmp, line)
    assert(got == wanted, ("%s\n  must print: %q\n  prints:     %q"):format(line, wanted, got))
  end
  Poll.run(function()
    local volume <close> = assert(Volume.open(tmp .. "/v.db", { exclusive = true }))
    assert(volume:mount(tmp .. "/v"))
    local _ <close> = assert(volume_server.serve(volume.files))
    assert(volume_calls.mount(served_files.at(volume.files.served!), tmp .. "/w"))
    assert(Fs.mkdirs(tmp .. "/v/d"))
    assert(Fs.write(tmp .. "/v/short", "a\nb\n"))
    assert(Fs.write(tmp .. "/v/empty", ""))
    assert(Fs.symlink("short", tmp .. "/v/link"))
    for _, size in ipairs({ 65535, 65536, 65537, 200000 }) do
      local name = "long" .. tostring(size)
      assert(Fs.write(tmp .. "/v/" .. name, ("x"):rep(size)))
      prints(("cat w/%s | wc -c; wc -c < w/%s; cp w/%s w/copy; cmp w/%s w/copy"):format(name, name, name, name), ("%d\n%d\n0"):format(size, size))
    end
    prints("cat w/short w/empty w/link; grep b w/short w/link; cp w/empty w/copy; cat w/copy", "a\nb\na\nb\nw/short:b\nw/link:b\n0")
    prints("cat w/none", "cat: w/none: No such file or directory\n1")
    prints("cat w/d", "cat: w/d: Is a directory\n1")
    -- What is added later is read too.
    prints([[printf '1\n2\n' > w/q; awk '{ print; if (NR < 4) { print NR + 2 >> "w/q"; fflush("w/q") } }' w/q]], "1\n2\n3\n4\n5\n0")
    prints(": > out; tail -f w/short > out & until grep -q b out; do sleep 0.01; done; echo c >> w/short; until grep c out; do sleep 0.01; done; kill $!", "c\n0")
  end)
end
