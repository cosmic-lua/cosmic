--- Holds `mount`: the files that a program serves, at a path of one part of a shell.

local Directory = require("cosmic.directory")
local Flow = require("internal.shell.flow")
local Fs = require("cosmic.fs")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Run = require("internal.shell.inferno.run")
local Server = require("cosmic.http.server")
local Session = require("internal.shell.session")
local Test = require("cosmic.test")
local type Failure = require("cosmic.failure")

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

--- Each walk to a file can be a wait, also where only the shell has the mount.
local function test_a_file_of_a_mount_is_opened_with_no_look_before_it(tmp: string)
  Poll.run(function()
    local asked = 0
    local at = tree()
    local _ <close> = assert(Directory.listen(Net.unix(tmp .. "/s"), function(path: string, version: string): Directory.File?
      if path == "notes/car" then asked = asked + 1 end
      return at(path, version)
    end))
    same(sh(tmp, "mount s n; cat n/notes/car"), "first\n0")
    -- The server asks for it at the walk and at the open.
    assert(asked == 2, tostring(asked))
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

local function test_what_mount_refuses(tmp: string)
  Poll.run(function()
    same(sh(tmp, "mount https://example.com/files /n"),
      "mount: https://example.com/files: an address is a URL with ws:// or wss://, or the path of a service's socket\n1")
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
