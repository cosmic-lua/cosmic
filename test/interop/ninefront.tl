--- Boots 9front, a Plan 9 that is still made, in QEMU, and has its own programs use the files that cosmic serves over
--- plain 9P2000: a folder of cosmic's services, and a disk. Exits 1 if one of them says something else than it should.
---
---     bin/cosmic test/interop/ninefront.tl [IMAGE]
---
--- It needs qemu-system-x86_64, xorriso and gzip, and about 1 GB of disk. IMAGE is the image if it is here already, as the
--- .iso.gz; without it, it is downloaded. No virtualization is needed: 9front boots in about 15 seconds without.
---
--- While it runs, each user of this computer can connect to the files, and so run programs as you: they are at a port of the
--- loopback, and nobody signs in.
---
--- The image is pinned by its digest. 9front.org has the newest releases alone, so a 404 means that this file needs a newer
--- one. [`.github/workflows/ninefront.yml`] runs it by hand. A fault that it finds also gets a case in
--- internal/cosmic/ninep_plain_test.tl or volume_server_test.tl, which run for each pull request.
local Channel = require("cosmic.channel")
local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Commands = require("cosmic.child.srv")
local Defer = require("cosmic.defer")
local Directory = require("cosmic.directory")
local Dump = require("cosmic.volume.srv")
local Factotum = require("cosmic.factotum.srv")
local Fs = require("cosmic.fs")
local Host = require("test.interop.host")
local Http = require("cosmic.http")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Proc = require("cosmic.proc")
local Programs = require("cosmic.proc.srv")
local Service = require("cosmic.service")
local type Stream = require("cosmic.stream")
local sys = require("cosmic.sys")
local Volume = require("cosmic.volume")
local volume_server = require("internal.cosmic.volume_server")

local IMAGE <const> = "https://9front.org/iso/9front-11952.amd64.iso.gz"
local DIGEST <const> = "59ba79f1304f02c1aae573b337fa2569fc78027ce8e4c2056c4117e971025b91"

--- How long all of it may take once 9front starts, its start, and one case.
local ALL <const>, START <const>, CASE <const> = Clock.minutes(5), Clock.minutes(2), Clock.seconds(30)

--- What 9front's kernel reads in place of the image's own plan9.ini, which asks for the screen and the mouse.
local SETTINGS <const> = [[
cdboot=yes
console=0
nobootprompt=local!/dev/sdD0/data
user=glenda
service=terminal
nousbrc=1
]]

--- One line for 9front's shell, `rc`.
local record Case
  name: string
  line: string
  --- All that it prints.
  says?: string
  --- Parts of what it prints.
  has?: {string}
  --- Presses DEL once the command that the line starts runs, and then wants it ended.
  interrupted?: boolean
end

--- The cases, in order: each has what those before it left. `$dir` is this program's directory, and `$own` its number. 10.0.2.2
--- is this computer, seen from QEMU's guest.
local CASES <const>: {Case} = {
  { name = "the network is there", line = "ip/ipconfig", says = "" },
  { name = "srv and mount, which asks for a sign-in first", line = "srv -n tcp!10.0.2.2!$parts parts >[2]/dev/null; mount /srv/parts /n/parts",
    says = "" },
  { name = "ls", line = "ls /n/parts", says = "/n/parts/big\n/n/parts/cmd\n/n/parts/dump\n/n/parts/factotum\n/n/parts/log\n/n/parts/prog\n/n/parts/user\n" },
  { name = "the name of the user", line = "cat /n/parts/user", says = "glenda" },
  { name = "a long file, whole and by several readers", line = "for(i in 1 2 3 4 5 6 7 8) cmp /n/parts/big /n/parts/big & wait; wc -c /n/parts/big",
    says = " 320000 /n/parts/big\n" },
  { name = "a file that only grows", line = "echo one > /n/parts/log; echo two >> /n/parts/log; cat /n/parts/log", says = "one\ntwo\n" },
  { name = "a file that is not there", line = "cat /n/parts/none", has = { "file does not exist" } },
  { name = "a part as a root of its own", line = "mount /srv/parts /n/sub cmd; ls /n/sub", says = "/n/sub/README\n/n/sub/clone\n" },

  { name = "a mount through a command, as with ssh", says = "glenda",
    line = "srv -n -e 'aux/trampoline tcp!10.0.2.2!$parts' through /n/through >[2]/dev/null; cat /n/through/user" },

  { name = "/cmd: a command", line = "<>/n/parts/cmd/clone { id=`{read}; echo exec echo from cosmic >[1=0]; cat /n/parts/cmd/$id/data /n/parts/cmd/$id/wait }",
    has = { "from cosmic\n", '"code":0' } },
  { name = "/cmd: its input", line = "<>/n/parts/cmd/clone { id=`{read}; echo exec sort >[1=0]; {echo b; echo a} > /n/parts/cmd/$id/data; cat /n/parts/cmd/$id/data }",
    says = "a\nb\n" },
  { name = "/cmd: a program that is not there", line = "<>/n/parts/cmd/clone { id=`{read}; echo exec /no/such >[1=0] }", has = { "No such file or directory" } },
  { name = "/cmd: twenty at a time", line = "for(i in `{seq 1 20}) { { <>/n/parts/cmd/clone { id=`{read}; echo exec echo p >[1=0]; cat /n/parts/cmd/$id/data } } & }; wait",
    says = ("p\n"):rep(20) },
  { name = "/cmd: DEL ends a read that waits, and the command", interrupted = true,
    line = [[<>/n/parts/cmd/clone { id=`{read}; echo 'exec ["sh","-c","echo $$ > $dir/pid; exec sleep 1000"]' >[1=0]; cat /n/parts/cmd/$id/wait }]] },

  { name = "/prog", line = "cat /n/parts/prog/$own/status", has = { '"pid":$own,', '"state":"running"' } },
  { name = "/mnt/factotum: a key is added, and its secret is not shown",
    line = [[echo 'key {"proto":"header","host":"api.a.test","!key":"sk-secret"}' > /n/parts/factotum/ctl; cat /n/parts/factotum/ctl]],
    says = 'key {"proto":"header","host":"api.a.test","!key":null}\n' },

  { name = "a disk", line = "srv -nc tcp!10.0.2.2!$disk disk /n/disk >[2]/dev/null; cat /n/disk/d/a; ls /n/disk/d", says = "from cosmic\n/n/disk/d/a\n" },
  { name = "a write at the end, and a shorter text", line = "echo more >> /n/disk/d/a; cat /n/disk/d/a; echo short > /n/disk/d/a; cat /n/disk/d/a",
    says = "from cosmic\nmore\nshort\n" },
  { name = "a new file", line = "echo new > /n/disk/d/new; cat /n/disk/d/new; cp /n/parts/big /n/disk/d/big; cmp /n/parts/big /n/disk/d/big", says = "new\n" },
  { name = "touch makes a file, and sets a time", line = "touch /n/disk/d/empty; touch -t 1000000000 /n/disk/d/new; wc -c /n/disk/d/empty; mtime /n/disk/d/new",
    has = { " 0 /n/disk/d/empty", "1000000000" } },
  { name = "chmod", line = "chmod 600 /n/disk/d/new; ls -l /n/disk/d/new", has = { "--rw-------" } },
  { name = "mkdir, mv and rm", line = "mkdir /n/disk/d/sub; mv /n/disk/d/new /n/disk/d/b; rm /n/disk/d/big /n/disk/d/empty; ls /n/disk/d; rm -r /n/disk/d/sub; ls /n/disk/d",
    says = "/n/disk/d/a\n/n/disk/d/b\n/n/disk/d/sub\n/n/disk/d/a\n/n/disk/d/b\n" },
  { name = "tar out and in", line = "cd /n/disk; tar c d >[2]/dev/null | {mkdir -p /n/disk/out; cd /n/disk/out; tar x}; cmp /n/disk/d/a /n/disk/out/d/a; cat /n/disk/out/d/a; cd /",
    says = "short\n" },
  { name = "/n/dump: a snapshot keeps a text that changes", line = "<>/n/parts/dump/new { echo $dir/v/d/a >[1=0]; kept=`{read} }; echo later > /n/disk/d/a; cat /n/disk/d/a; cat /n/parts/dump/$kept",
    says = "later\nshort\n" },
}

--- The files at the top of the folder that are no service.
local function own_files(): {string: Service.At}
  local log = ""
  return {
    log = Service.file({
      read = function(): string return log end,
      append = function(data: string): true
        log = log .. data
        return true
      end,
    }),
    big = Service.file({ read = function(): string return ("0123456789abcde\n"):rep(20000) end }),
    user = function(path: string, user: string): Directory.File?
      return if path == "" then { read = function(): string return user end } else nil end
    end,
  }
end

--- 9front on its serial line.
local class Guest
  input: Stream.Writer
  --- What it says, as it comes.
  output: Channel.Queue<string>
  --- What it said that no wait took yet.
  mut said: string

  --- Waits until it has said `mark`, a plain text, and returns what came before. Returns nil if it does not in `most`, or ends.
  function takes(self, mark: string, most: integer): string?
    local last = Clock.monotonic_ns() + most
    while true do
      local from, to = self.said:find(mark, 1, true)
      if from ~= nil and to ~= nil then
        local before = self.said:sub(1, from - 1)
        self.said = self.said:sub(to + 1)
        return before
      end
      local data, _ = self.output:receive(math.max(last - Clock.monotonic_ns(), 0))
      if data == nil or data == false then return nil end
      self.said = self.said .. data:gsub("\r", "")
    end
  end

  --- Runs `line`, and returns what it printed; nil if it does not end.
  function runs(self, line: string): string?
    -- After a redirection that fails, rc leaves out the rest of the line, or of the block if it is in one.
    local sent, _ = self.input:write("@{" .. line .. "}; echo DO^NE\n")
    if sent == nil then return nil end
    -- The terminal shows the line first.
    if self:takes("echo DO^NE\n", CASE) == nil then return nil end
    local printed = self:takes("DONE\n", CASE)
    return if printed ~= nil and self:takes("term% ", CASE) ~= nil then printed else nil end
  end
end

--- Waits until `check` is true, for as long as a case may take.
local function becomes(check: function(): boolean): boolean
  local last = Clock.monotonic_ns() + CASE
  while not check() do
    if Clock.monotonic_ns() >= last then return false end
    Clock.sleep(Clock.ms(50))!
  end
  return true
end

--- Runs the case `one`, whose names with `$` are `names`. Returns why it fails, or nil if it does not, and whether 9front can
--- take another one.
local function judged(guest: Guest, one: Case, names: {string: string}, dir: string): string?, boolean
  local function filled(text: string): string
    return (text:gsub("%$(%l+)", names))
  end
  if one.interrupted == true then
    local sent, _ = guest.input:write(filled(one.line) .. "\n")
    local pid: integer? = nil
    local started = sent ~= nil and becomes(function(): boolean
      local text, _ = Fs.read(dir .. "/pid")
      pid = if text ~= nil then math.tointeger(tonumber(text)) else nil end
      return pid ~= nil
    end)
    if not started then return "the command did not start", false end
    local pressed, _ = guest.input:write("\x7f")
    if pressed == nil or guest:takes("term% ", CASE) == nil then
      return "DEL does not end the read", false
    end
    local ended = becomes(function(): boolean
      local there, _ = sys.kill(pid!, 0)
      return not there
    end)
    return if ended then nil else "the command still runs" end, true
  end
  local said = guest:runs(filled(one.line))
  -- What the line left running would take the next ones as its input.
  if said == nil then return "it does not end, or 9front ended. After it: " .. guest.said, false end
  if one.says ~= nil and said ~= filled(one.says) then return "it says: " .. said, true end
  for _, part in ipairs(one.has or {}) do
    if said:find(filled(part), 1, true) == nil then
      return ("no %q in: %s"):format(filled(part), said), true
    end
  end
  return nil, true
end

--- Puts 9front's kernel and its image in `dir`.
local function fetches(dir: string, image: string?)
  local packed = image or (dir .. "/image.iso.gz")
  if image == nil then
    -- 9front.org has no post-quantum key exchange. The image is public, and the digest holds its bytes.
    Http.download(IMAGE, packed, { classical = true, digests = { sha256 = DIGEST }, timeout_ns = Clock.minutes(10) })!
  end
  local _ = Host.run({ "sh", "-c", 'gzip -dc "$1" > "$2"', "sh", packed, dir .. "/image.iso" })
  local _ = Host.run({ "xorriso", "-report_about", "SORRY", "-osirrox", "on", "-indev", dir .. "/image.iso", "-extract", "/amd64/9pc64", dir .. "/kernel" })
  Fs.write(dir .. "/plan9.ini", SETTINGS)!
end

--- Serves the files, boots 9front and runs the cases. Returns whether all passed.
local function runs_all(dir: string): boolean
  local volume <close> = Volume.open(dir .. "/v.db", { exclusive = true })!
  volume:mount(dir .. "/v")!
  Fs.mkdirs(dir .. "/v/d")!
  Fs.write(dir .. "/v/d/a", "from cosmic\n")!
  local dump = Dump.open(dir .. "/v")!
  local _ <close> = Defer.new(dump.close)
  local keys = Factotum.open(dir .. "/keys.db", {})!
  local _ <close> = Defer.new(function() local _, _ = keys:close() end)
  local entries: mut {string: Service.At} = { cmd = Commands.open(), prog = Programs.open(), dump = dump.at, factotum = keys.at }
  for name, at in pairs(own_files()) do
    entries[name] = at
  end
  local parts <close> = Directory.listen(Net.tcp("127.0.0.1", 0), Service.folder(entries))!
  local listener = Net.listen(Net.tcp("127.0.0.1", 0))!
  local _ <close> = volume_server.serve(volume.files, listener)!

  local machine <close> = Child.start({
    assert(Proc.find("qemu-system-x86_64"), "qemu-system-x86_64 is not here"), "-accel", "tcg", "-cpu", "max", "-m", "1024",
    "-smp", "2", "-nographic", "-monitor", "none", "-serial", "stdio", "-no-reboot", "-kernel", dir .. "/kernel", "-initrd",
    dir .. "/plan9.ini", "-drive", "file=" .. dir .. "/image.iso,media=cdrom,index=2,readonly=on", "-nic",
    "user,model=virtio-net-pci",
  }, { stdin = "stream", stdout = "stream", timeout_ns = ALL })!
  local output = machine.stdout_stream!
  local guest: Guest = { input = machine.stdin_stream!, output = Channel.new({ capacity = 64 }), said = "" }
  local reader = Poll.spawn(function()
    while true do
      local data, _ = output:read()
      if data == nil or data == false then break end
      local sent, _ = guest.output:send(data)
      if sent ~= true then break end
    end
    guest.output:close()
  end)
  local _ <close> = Defer.new(function() reader:cancel() end)
  local began = Clock.monotonic_ns()
  if guest:takes("term% ", START) == nil then
    print("9front did not start. It said:\n" .. guest.said)
    return false
  end
  print(("9front started in %d s"):format((Clock.monotonic_ns() - began) // Clock.seconds(1)))
  local names = {
    parts = tostring(parts.server!.listener.address.port), disk = tostring(listener.address.port), dir = dir, own = tostring(sys.getpid()),
  }
  local passed, ran = 0, 0
  for _, one in ipairs(CASES) do
    local why, goes_on = judged(guest, one, names, dir)
    ran = ran + 1
    if why == nil then passed = passed + 1 end
    print((if why == nil then "ok      " else "FAILED  " end) .. one.name .. (if why == nil then "" else "\n        " .. why end))
    if not goes_on then break end
  end
  print(("%d of %d cases passed, %d did not run"):format(passed, #CASES, #CASES - ran))
  return passed == #CASES
end

local function main(args: {string}): integer
  local scratch <close> = Fs.scratch(Fs.temp_dir())!
  local dir = scratch.path
  fetches(dir, args[1])
  local passed = false
  Poll.run(function() passed = runs_all(dir) end)
  return if passed then 0 else 1 end
end

Proc.exit(main(arg))
