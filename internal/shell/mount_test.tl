--- Holds `mount`: the files that a program serves, at a path of one part of a shell.

local Directory = require("cosmic.directory")
local Flow = require("internal.shell.flow")
local Fs = require("cosmic.fs")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Run = require("internal.shell.inferno.run")
local Server = require("cosmic.http.server")
local Session = require("internal.shell.session")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")
local Failure = require("cosmic.failure")

Test.policy{ loopback = { "127.0.0.1" } }

--- Returns what the shell prints for `line` in `dir`, both streams, and its status.
local function sh(dir: string, line: string, inferno?: boolean): string
  local out: mut {string} = {}
  local printed <const> = Flow.output(function(more: string): (true) | (nil, Failure)
    out[#out + 1] = more
    return true
  end)
  local shell = Session.new({
    name = "sh", args = {}, interactive = false, options = {}, builtins = if inferno == true then Run.builtins() else nil end,
    apart = {
      cwd = dir, vars = { PATH = "/bin" },
      fds = { [0] = Flow.reader(Flow.text("")), [1] = Flow.writer(printed), [2] = Flow.writer(printed) },
    },
  })
  local status = shell:finish(function(): integer
    if inferno == true then
      return Run.start(shell, { text = line, args = {}, ends = false, prints = false, prompts = false })
    end
    return shell:source(line)
  end)
  return table.concat(out) .. tostring(status)
end

local function same(got: string, wants: string)
  assert(got == wants, got)
end

--- Serves the directory `notes`, which has one file that can be written.
local function tree(): Directory.At
  local text = "first\n"
  return function(path: string): Directory.File?
    if path == "" then return { names = function(): {string} return { "notes" } end } end
    if path == "notes" then return { names = function(): {string} return { "car" } end } end
    if path ~= "notes/car" then return nil end
    return {
      read = function(): string return text end,
      write = function(data: string): true
        text = data
        return true
      end,
    }
  end
end

local function test_a_socket_is_mounted_for_a_part_of_the_shell(tmp: string)
  Poll.run(function()
    local _ <close> = assert(Directory.listen(Net.unix(tmp .. "/s"), tree()))
    same(sh(tmp, "(mount s n/glance; ls n n/glance; cat n/glance/notes/car; echo two > n/glance/notes/car; cat n/glance/notes/car); ls n"),
      "n:\nglance\n\nn/glance:\nnotes\nfirst\ntwo\nls: n: No such file or directory\n1")
    same(sh(tmp, "mount s n notes; cat n/car; mount s n; ls n; cd n/notes; cat car | tr t T; unmount ../../n; ls ../n; pwd"),
      "two\nnotes\nTwo\nls: ../n: No such file or directory\n/\n0")
    same(sh(tmp, "mount s n | cat; ls n; mkdir d; echo in > d/f; bind d n; mount s n/in; mount s n; ls n; unmount n; ls n"),
      "ls: n: No such file or directory\nnotes\nls: n: No such file or directory\n1")
    same(sh(tmp, "bind . r/t; bind r /; mount /t/s /g; cat /g/notes/car; mount /t/s /; ls /"), "two\nnotes\n0")
    same(sh(tmp, "@{pctl forkns; mount s n; cat n/notes/car}; mount s m; ls m", true), "two\nnotes\n0")
  end)
end

--- Any name in `notes` has a status, so that a new note can be written, and a read of a note that is not there says ENOENT. For `slow` and
--- its marks it is the read that says so, and not the open.
local function test_cp_and_mv_leave_marks_that_are_not_there(tmp: string)
  local notes: mut {string: string} = { car = "first\n", slow = "late\n" }
  local function at(path: string): Directory.File?
    if path == "" then return { names = function(): {string} return { "notes" } end } end
    if path == "notes" then
      return {
        names = function(): {string} return { "car" } end,
        move = function(from: string, name: string): (true) | (nil, Failure)
          local old = from:match("[^/]*$") or ""
          local text = notes[old]
          if text == nil then return nil, Failure.system(sys.ENOENT, from) end
          notes[name], notes[old] = text, nil
          return true
        end,
      }
    end
    local name = path:match("^notes/(.+)$")
    if name == nil then return nil end
    local function read(): (string) | (nil, Failure)
      local text = notes[name]
      if text == nil then return nil, Failure.system(sys.ENOENT, path) end
      return text
    end
    if name:find("^slow") ~= nil then
      return {
        open = function(): Directory.Open
          return {
            read = function(from: integer, count: integer): (string) | (nil, Failure)
              local text, why = read()
              if text == nil then return nil, why end
              return text:sub(from + 1, from + count)
            end,
          }
        end,
      }
    end
    return {
      read = read,
      write = function(data: string): true
        notes[name] = data
        return true
      end,
    }
  end
  Poll.run(function()
    local _ <close> = assert(Directory.listen(Net.unix(tmp .. "/s"), at))
    same(sh(tmp, "mount s n; cd n/notes; cp -v car bike; echo $?; cat bike; cat bike.marks.svg"),
      "'car' -> 'bike'\n0\nfirst\ncat: bike.marks.svg: No such file or directory\n1")
    same(sh(tmp, "mount s n; cd n/notes; echo m > car.marks.svg; cp -v car boat; cat boat.marks.svg"),
      "'car' -> 'boat'\n'car.marks.svg' -> 'boat.marks.svg'\nm\n0")
    same(sh(tmp, "mount s n; cd n/notes; cp -v slow late; echo $?; mv -v bike bus; echo $?; mv -v car cab; cat cab.marks.svg"),
      "'slow' -> 'late'\n0\n'bike' -> 'bus'\n0\n'car' -> 'cab'\n'car.marks.svg' -> 'cab.marks.svg'\nm\n0")
  end)
end

local function test_a_websocket_is_mounted(tmp: string)
  local troubles = assert(Server.serving({
    handle = function(request: Server.Request): Server.Reply
      return Directory.accept(request, tree())
    end,
  }, function(address: Net.Address)
    local url = "ws://127.0.0.1:" .. tostring(address.port) .. "/files"
    same(sh(tmp, "mount " .. url .. " n/glance; cat n/glance/notes/car; echo b | tee n/glance/notes/car; cat < n/glance/notes/car"), "first\nb\nb\n0")
  end))
  assert(#troubles == 0, table.concat(troubles, "\n"))
end

--- A name is looked up at each connection, and a server that starts again is found again.
local function test_a_tcp_address_with_a_name_is_mounted(tmp: string)
  Poll.run(function()
    local first = assert(Directory.listen(Net.tcp("127.0.0.1", 0), tree()))
    local address = first.server!.listener.address
    local url = "tcp://localhost:" .. tostring(address.port)
    same(sh(tmp, "mount " .. url .. " n; cat n/notes/car; mount TCP://127.0.0.1:" .. tostring(address.port) .. " m notes; echo b > m/car; cat n/notes/car"), "first\nb\n0")
    local mount <close> = assert(Directory.mount(tmp .. "/w", url))
    assert(Fs.read(tmp .. "/w/notes/car") == "b\n")
    first:close()
    local lost, why = Fs.read(tmp .. "/w/notes/car")
    assert(lost == nil and why.message:find("localhost:" .. tostring(address.port), 1, true) ~= nil, tostring(why))
    local _ <close> = assert(Directory.listen(Net.tcp("127.0.0.1", address.port!), tree()))
    assert(Fs.read(tmp .. "/w/notes/car") == "first\n")
    assert(not mount.closed)
  end)
end

local function test_what_mount_refuses(tmp: string)
  Poll.run(function()
    same(sh(tmp, "mount https://example.com/files /n"),
      "mount: https://example.com/files: the address is not a URL with tcp://, ws:// or wss://\n1")
    same(sh(tmp, "mount tcp://h n; mount tcp://h:564/x n"), "mount: tcp://h: a tcp:// address ends with a port, as tcp://HOST:564 does\n" ..
        "mount: tcp://h:564/x: a tcp:// address has a host and a port only, as tcp://HOST:564 does\n1")
    same(sh(tmp, "mount s n ''; mount s n a/../b"), "mount: the part is empty\nmount: a/../b: `..` cannot be a name in a part\n1")
    same(sh(tmp, "mount s 2> /dev/null"), "2")
    assert(Fs.write(tmp .. "/f", ""))
    same(sh(tmp, "mount s f/n"), "mount: s at f/n: Not a directory\n1")
    same(sh(tmp, "mkdir d; cd d; mount ../s .; echo $?; pwd; bind " .. tmp .. " /t; pwd; unmount .; pwd"), "0\n" .. tmp .. "/d\n" .. tmp .. "/d\n" .. tmp .. "/d\n0")
    -- Nobody is asked until a file is used.
    same(sh(tmp, "mount s n/s; ls n"), "ls: n/s: the program that serves these files has ended\n1")
    same(sh(tmp, "mount s n && ls n; cat n/car; stat n/car"), "ls: n: the program that serves these files has ended\ncat: n/car: Connection refused\n" ..
        "stat: n/car: the program that serves these files has ended\n1")
  end)
end
