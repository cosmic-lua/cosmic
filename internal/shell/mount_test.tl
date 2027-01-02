--- Holds `mount`: the files that a program serves, at a path of one part of a shell.

local Clock = require("cosmic.clock")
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

local function test_served_files_in_a_union(tmp: string)
  Poll.run(function()
    local _ <close> = assert(Directory.listen(Net.unix(tmp .. "/s"), tree()))
    assert(Fs.mkdirs(tmp .. "/own"))
    assert(Fs.write(tmp .. "/own/plan", "mine\n"))
    same(sh(tmp, "mount s n; bind -a own n; ls n; cat n/plan n/notes/car"), "notes\nplan\nmine\nfirst\n0")
    same(sh(tmp, "mount s n; bind -bc own n; ls n; cat n/plan n/notes/car; echo new > n/more; ls own; rm n/more"),
      "notes\nplan\nmine\nfirst\nmore\nplan\n0")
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

--- With `-l`, what serves the files can start later. Until then a use fails, and not the mount.
local function test_a_mount_before_the_server_runs(tmp: string)
  Poll.run(function()
    assert(Fs.mkdirs(tmp .. "/e"))
    same(sh(tmp, "mount -l s e; echo $?; cat e/car 2> /dev/null"), "0\n1")
    same(sh(tmp, "mount -l tcp://h n"), "mount: tcp://h: a tcp:// address ends with a port, as tcp://HOST:564 does\n1")
    Poll.spawn(function()
      while Fs.stat(tmp .. "/go") == nil do assert(Clock.sleep(Clock.ms(5))) end
      local server <close> = assert(Directory.listen(Net.unix(tmp .. "/s"), tree()))
      while Fs.stat(tmp .. "/go") ~= nil do assert(Clock.sleep(Clock.ms(5))) end
      server:close()
    end)
    same(sh(tmp, "mount -l s e notes; cat e/car 2> /dev/null || echo not yet; echo > go; until cat e/car 2> /dev/null; do sleep 0.01; done; rm go"),
      "not yet\nfirst\n0")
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
    -- A mount of nothing leaves what is there.
    local unanswered = "mount: s: Connection refused\n"
    same(sh(tmp, "mkdir e; echo in > e/f; mount s e; echo $?; cat e/f; mount unix:s e || cat e/f"),
      unanswered .. "1\nin\nmount: unix:s: Connection refused\nin\n0")
    local server <close> = assert(Directory.listen(Net.unix(tmp .. "/s"), tree()))
    same(sh(tmp, "mount unix:s n; cat n/notes/car; mount unix:" .. tmp .. "/s n notes; cat n/car; mount s n none"),
      "first\nfirst\nmount: s: No such file or directory\n1")
    assert(Fs.write(tmp .. "/f", ""))
    same(sh(tmp, "mount s f/n"), "mount: s at f/n: Not a directory\n1")
    same(sh(tmp, "mkdir d; cd d; mount ../s .; echo $?; pwd; bind " .. tmp .. " /t; pwd; unmount .; pwd"), "0\n" .. tmp .. "/d\n" .. tmp .. "/d\n" .. tmp .. "/d\n0")
    server:close()
  end)
end

--- A program that served a directory and has ended does not keep `ls` of the directory above from naming it and the others.
local function test_ls_names_a_mount_whose_program_has_ended(tmp: string)
  Poll.run(function()
    local gone = assert(Directory.listen(Net.unix(tmp .. "/s"), tree()))
    local ends = Poll.spawn(function()
      while Fs.stat(tmp .. "/ready") == nil do
        assert(Clock.sleep(Clock.ms(1)))
      end
      gone:close()
      assert(Fs.remove(tmp .. "/ready"))
    end)
    same(sh(tmp, "mkdir n n/a n/b; mount s n/a; echo > ready; while test -e ready; do sleep 0.01; done; ls n; ls -F n; ls -a n; ls -l n > l || echo failed"),
      "a\nb\na/\nb/\n.\n..\na\nb\nls: n/a: the program that serves these files has ended\nfailed\n0")
    assert(ends:join())
  end)
end

--- A file that is mounted alone is listed as a file, and a program that does not know that it is one goes on past it.
local function test_ls_shows_a_file_that_is_mounted_alone(tmp: string)
  Poll.run(function()
    local _ <close> = assert(Directory.listen(Net.unix(tmp .. "/s"), tree()))
    same(sh(tmp, "mkdir n n/b; mount s n/a notes/car; ls -F n; ls -R n"), "a\nb/\nn:\na\nb\n\nn/b:\n0")
  end)
end
