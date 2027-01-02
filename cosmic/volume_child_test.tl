--- What a program that [`cosmic.child`] starts has of the volumes that its parent mounted and serves.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Fake = require("cosmic.fake")
local Fs = require("cosmic.fs")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")
local Volume = require("cosmic.volume")
local _ = require("internal.build.volume_child_fake")
local volume_calls = require("internal.cosmic.volume_calls")
local volume_files = require("internal.cosmic.volume_files")
local volume_fixture = require("internal.build.volume_fixture")

Test.policy{ loopback = { "127.0.0.1" } }

local LONG <const> = Clock.seconds(30)

--- The child, on the disk.
local function child(tmp: string): string
  return assert(Fake.build(tmp .. "/bin", "internal.build.volume_child_fake"))
end

local function test_a_child_has_the_volumes_and_the_directory_of_its_parent(tmp: string)
  local program = child(tmp)
  local outer <close> = assert(Volume.open(tmp .. "/outer.db"))
  local inner <close> = assert(Volume.open(tmp .. "/inner.db"))
  assert(outer:mount(tmp .. "/v"))
  assert(Fs.mkdirs(tmp .. "/v/d"))
  assert(inner:mount(tmp .. "/v/d/in"))
  volume_fixture.serving({ outer, inner }, function()
    local before = assert(sys.getcwd())
    assert(sys.chdir(tmp .. "/v/d"))
    local ran = assert(Child.run({ program, "in/made" }, { input = "text", stdout = "capture", stderr = "capture", timeout_ns = LONG }))
    assert(ran.stdout == "in " .. assert(sys.getcwd()) .. "\ntext\n", tostring(ran.stdout) .. tostring(ran.stderr))
    assert(Fs.read(tmp .. "/v/d/in/made") == "text")
    -- Another directory asked for, in the volume and out of it.
    local there = assert(Child.run({ program, "here" }, { cwd = "in", input = "a", stdout = "null", stderr = "null", timeout_ns = LONG }))
    assert(there.ok and Fs.read(tmp .. "/v/d/in/here") == "a")
    local out = assert(Child.run({ program, "v/d/again" }, { cwd = tmp, input = "b", stdout = "capture", stderr = "null", timeout_ns = LONG }))
    assert(out.stdout == "in " .. assert(Fs.absolute(tmp)) .. "\nb\n", out.stdout)
    assert(Fs.read("again") == "b")
    assert(sys.chdir(before))
  end)
end

--- One that becomes another program ([`Proc.exec`]) leaves it both too.
local function test_what_a_child_becomes_has_the_volumes_and_the_directory(tmp: string)
  local program = child(tmp)
  local volume <close> = assert(Volume.open(tmp .. "/v.db"))
  local sealed <close> = assert(Volume.open(tmp .. "/sealed.db", { key = ("k"):rep(32) }))
  assert(volume:mount(tmp .. "/v"))
  assert(Fs.mkdirs(tmp .. "/v/d"))
  assert(sealed:mount(tmp .. "/v/d/s"))
  assert(Fs.symlink(program, tmp .. "/v/d/link"))
  volume_fixture.serving({ volume, sealed }, function()
    -- By a link of the volume that leads out of it, as one of the directory.
    for _, path in ipairs({ program, "./link" }) do
      local ran = assert(Child.run({ program, "become", path, "s/made" }, { cwd = tmp .. "/v/d", input = path, stdout = "capture", stderr = "capture", timeout_ns = LONG }))
      assert(ran.ok and Fs.read(tmp .. "/v/d/s/made") == path, tostring(ran.stdout) .. tostring(ran.stderr))
    end
    local refused = assert(Child.run({ program, "become", "./none", "s/made" }, { cwd = tmp .. "/v/d", stdin = "null", stdout = "null", stderr = "capture", timeout_ns = LONG }))
    assert(not refused.ok and refused.stderr!:find("./none: No such file", 1, true) ~= nil, refused.stderr)
  end)
end

local function test_a_program_in_a_volume_runs(tmp: string)
  local volume <close> = assert(Volume.open(tmp .. "/v.db"))
  assert(volume:mount(tmp .. "/v"))
  assert(Fs.mkdirs(tmp .. "/v/d"))
  volume_fixture.serving({ volume }, function()
    -- A checked program is 66 MB, and the directory of a test has no room for three: the one outside goes first.
    local built = child(tmp)
    assert(Fs.write(tmp .. "/v/run", assert(Fs.read(built)), 0x1ed))
    assert(Fs.remove(built))
    local before = sys.getenv("TMPDIR")
    assert(Fs.mkdirs(tmp .. "/t"))
    assert(sys.setenv("TMPDIR", tmp .. "/t"))
    local started = assert(Child.start({ "../run", "made" }, { cwd = tmp .. "/v/d", stdin = "null", stdout = "null", stderr = "null", timeout_ns = LONG }))
    -- A volume over the directory of the copies does not hide them from what removes them.
    local over = assert(Volume.memory())
    assert(over:mount(tmp .. "/t"))
    assert(assert(started:wait()).ok and Fs.read(tmp .. "/v/d/made") == "")
    assert(sys.setenv("TMPDIR", before))
    assert(over:close())
    assert(#assert(Fs.list(tmp .. "/t")) == 0)
  end)
end

--- Ways that lead out of a volume to a program, one that starts in a volume of memory, and a file that is no program.
local function test_ways_out_of_a_volume_to_a_program(tmp: string)
  local program = child(tmp)
  local volume <close> = assert(Volume.open(tmp .. "/v.db"))
  assert(volume:mount(tmp .. "/v"))
  assert(Fs.mkdirs(tmp .. "/v/d"))
  volume_fixture.serving({ volume }, function()
    assert(Fs.symlink(program, tmp .. "/v/link"))
    assert(assert(Child.run({ tmp .. "/v/link", "linked" }, { cwd = tmp .. "/v/d", input = "", stdout = "null", timeout_ns = LONG })).ok)
    assert(Fs.symlink(Fs.dirname(program), tmp .. "/v/tools"))
    for _, path in ipairs({ tmp .. "/v/tools/" .. Fs.basename(program), "../../bin/" .. Fs.basename(program) }) do
      assert(assert(Child.run({ path, "led" }, { cwd = tmp .. "/v/d", input = "", stdout = "null", timeout_ns = LONG })).ok, path)
    end
    -- One that starts in a volume of memory does not have it, but runs.
    assert(Fs.mkdirs(tmp .. "/t"))
    local over = assert(Volume.memory())
    assert(over:mount(tmp .. "/t"))
    local outside = assert(Child.run({ program }, { cwd = tmp .. "/t", input = "", stdout = "capture", stderr = "null", timeout_ns = LONG }))
    assert(outside.ok, tostring(outside.stdout))
    assert(Fs.write(tmp .. "/v/plain", "text"))
    -- A temporary directory that a link of the volume leads out to.
    assert(over:close())
    assert(Fs.symlink(tmp .. "/t", tmp .. "/v/t"))
    local before = sys.getenv("TMPDIR")
    assert(sys.setenv("TMPDIR", tmp .. "/v/t"))

    assert(Fs.write(tmp .. "/v/run", assert(Fs.read(program)), 0x1ed))
    assert(Fs.remove(program))
    assert(assert(Child.run({ tmp .. "/v/run" }, { input = "", stdout = "null", stderr = "null", timeout_ns = LONG })).ok)
    assert(sys.setenv("TMPDIR", before))
    local refused, why = Child.run({ tmp .. "/v/plain" }, { stdout = "null", timeout_ns = LONG })
    assert(refused == nil and why.errno == sys.EACCES, tostring(why))
  end)
end

--- Files of a volume as the standard streams of a program, whether or not it knows of volumes.
local function test_a_child_reads_and_writes_files_of_a_volume(tmp: string)
  local program = child(tmp)
  local volume <close> = assert(Volume.memory())
  assert(volume:mount(tmp .. "/v"))
  assert(Fs.write(tmp .. "/v/in", "skipped" .. ("x"):rep(200000)))
  local input = assert(sys.open(tmp .. "/v/in", sys.O_RDONLY))
  assert(sys.lseek(input, 7, sys.SEEK_SET))
  local output = assert(sys.open(tmp .. "/v/out", sys.O_WRONLY | sys.O_CREAT | sys.O_APPEND))
  local ran = assert(Child.run({ program }, { stdin = input, stdout = output, stderr = output, cwd = "/", timeout_ns = LONG }))
  assert(ran.ok and ran.stdout == nil and not ran.truncated)
  local wrote = assert(Fs.read(tmp .. "/v/out"))
  assert(#wrote == #"in /\n" + 200001 + #"and an error\n", tostring(#wrote))
  -- What the child left unread is not known, so its place is where it was.
  assert(sys.lseek(input, 0, sys.SEEK_CUR) == 7)
  assert(sys.close(input))
  assert(sys.close(output))
end

local function test_a_child_cannot_have_another_descriptor_of_a_volume(tmp: string)
  local program = child(tmp)
  local volume <close> = assert(Volume.memory())
  assert(volume:mount(tmp .. "/v"))
  local file = assert(sys.open(tmp .. "/v/f", sys.O_WRONLY | sys.O_CREAT))
  local ran, why = Child.run({ program }, { fds = { [3] = file }, stdin = "null", stdout = "null", timeout_ns = LONG })
  assert(ran == nil and tostring(why):find("fds[3]", 1, true) ~= nil, tostring(why))
  assert(sys.close(file))
end

--- The database of a volume may be a file that another holds, wherever that one is mounted.
local function test_a_child_has_a_volume_that_lies_in_another(tmp: string)
  local program = child(tmp)
  local outer <close> = assert(Volume.open(tmp .. "/outer.db"))
  assert(outer:mount(tmp .. "/a_longer_name"))
  local inner <close> = assert(Volume.open(tmp .. "/a_longer_name/inner.db"))
  assert(inner:mount(tmp .. "/s"))
  volume_fixture.serving({ outer, inner }, function()
    local ran = assert(Child.run({ program, tmp .. "/s/made" }, { input = "text", stdout = "null", stderr = "null", timeout_ns = LONG }))
    assert(ran.ok and Fs.read(tmp .. "/s/made") == "text")
  end)
end

--- A volume in memory is its process's own, and one of the disk mounted within it is still the child's.
local function test_a_child_has_a_volume_within_one_in_memory(tmp: string)
  local program = child(tmp)
  local memory <close> = assert(Volume.memory())
  assert(memory:mount(tmp .. "/m"))
  assert(Fs.mkdirs(tmp .. "/m/a/b"))
  assert(Fs.mkdirs(tmp .. "/m/c"))
  assert(Fs.write(tmp .. "/m/a/secret", "the parent's"))
  local one <close> = assert(Volume.open(tmp .. "/one.db"))
  assert(one:mount(tmp .. "/m/a/b/one"))
  local two <close> = assert(Volume.open(tmp .. "/two.db"))
  assert(two:mount(tmp .. "/m/c/two"))
  -- The way to this one is a link that only the parent has.
  assert(Fs.mkdirs(tmp .. "/real"))
  assert(Fs.symlink(tmp .. "/real", tmp .. "/m/link"))
  local three <close> = assert(Volume.open(tmp .. "/three.db"))
  assert(three:mount(tmp .. "/m/link/three"))
  volume_fixture.serving({ one, two, three }, function()
    local function run(cwd: string, name: string): Child.Result
      return assert(Child.run({ program, name }, { cwd = cwd, input = "text", stdout = "capture", stderr = "capture", timeout_ns = LONG }))
    end
    local root = assert(Fs.absolute(tmp))
    for _, name in ipairs({ "../../../c/two/x", tmp .. "/m/a/b/one/y", root .. "/real/three/z", tmp .. "/m/link/three/w" }) do
      local ran = run(tmp .. "/m/a/b/one", name)
      assert(ran.ok and ran.stdout == "in " .. root .. "/m/a/b/one\ntext\n", name .. ": " .. tostring(ran.stdout) .. tostring(ran.stderr))
    end
    assert(Fs.read(tmp .. "/m/c/two/x") == "text" and Fs.read(tmp .. "/m/a/b/one/y") == "text")
    assert(Fs.read(root .. "/real/three/z") == "text" and Fs.read(root .. "/real/three/w") == "text")
    -- What leads there takes no file, which would be lost.
    local lost = run("/", tmp .. "/m/a/lost")
    assert(not lost.ok and tostring(lost.stderr):find("ead-only", 1, true) ~= nil, tostring(lost.stderr))
  end)
end

--- The outer of two volumes was mounted last, and the disk has another file, or a link, where the parent has a directory.
local function test_a_child_has_volumes_in_the_places_of_its_parent_whatever_the_disk_has(tmp: string)
  local program = child(tmp)
  assert(Fs.mkdirs(tmp .. "/m/b"))
  assert(Fs.symlink("b", tmp .. "/m/link"))
  assert(Fs.write(tmp .. "/m/file", ""))
  local memory <close> = assert(Volume.memory())
  assert(memory:mount(tmp .. "/m"))
  local open: mut {Volume.Open} = {}
  local names = { "/m/a/in", "/m/a", "/m/b/x", "/m/link/x", "/m/file/x" }
  for i, name in ipairs(names) do
    assert(Fs.mkdirs(tmp .. Fs.dirname(name)))
    open[i] = assert(Volume.open(tmp .. "/" .. tostring(i) .. ".db"))
    assert(open[i]!:mount(tmp .. name))
  end
  volume_fixture.serving(open, function()
    for _, name in ipairs(names) do
      local ran = assert(Child.run({ program, tmp .. name .. "/made" }, { cwd = "/", input = name, stdout = "null", stderr = "capture", timeout_ns = LONG }))
      assert(ran.ok and Fs.read(tmp .. name .. "/made") == name, name .. ": " .. tostring(ran.stderr))
    end
  end)
  for _, volume in ipairs(open) do
    assert(volume:close())
  end
end

--- A program can mount a volume at a directory that only leads to one it was given.
local function test_a_volume_takes_the_place_of_a_directory_that_leads_to_one(tmp: string)
  local given <close> = assert(Volume.memory())
  volume_calls.adopt(given.files, tmp .. "/m/in", tmp .. "/m/in")
  volume_calls.lead()
  local _, _, errno = sys.mkdir(tmp .. "/m/new")
  assert(errno == 30, tostring(errno))
  assert(assert(Fs.list(tmp .. "/m"))[1] == "in")
  local own <close> = assert(Volume.memory())
  -- A mount that is refused leaves it there.
  assert(not own:mount((tmp .. "/m"):sub(2)) and Fs.list(tmp .. "/m") ~= nil)
  assert(own:mount(tmp .. "/m"))
  assert(Fs.write(tmp .. "/m/new", "") and Fs.write(tmp .. "/m/in/new", ""))
end

--- A link of the disk gives a directory that leads to a volume two names, and is none itself where the parent had none.
local function test_directories_that_lead_to_a_volume_and_links_of_the_disk(tmp: string)
  assert(Fs.mkdirs(tmp .. "/real/b"))
  assert(Fs.symlink("real", tmp .. "/ln"))
  local real = assert(Fs.absolute(assert(sys.realpath(tmp .. "/real"))))
  assert(Fs.symlink("b", real .. "/link"))
  local given <close> = assert(Volume.memory())
  volume_calls.adopt(given.files, tmp .. "/ln/q/in", real .. "/q/in")
  volume_calls.adopt(given.files, real .. "/link/in", real .. "/link/in")
  volume_calls.lead()
  local own <close> = assert(Volume.memory())
  local before = assert(sys.getcwd())
  assert(sys.chdir(tmp .. "/ln/q"))
  assert(own:mount(tmp .. "/ln/q"))
  assert(sys.getcwd() == real .. "/q")
  assert(Fs.write("here", "") and Fs.read(real .. "/q/here") == "")
  assert(Fs.write(tmp .. "/ln/q/new", "") and Fs.read(real .. "/q/new") == "")
  assert(sys.chdir(real .. "/link"))
  assert(sys.getcwd() == real .. "/link")
  assert(Fs.write("in/relative", "") and Fs.read(real .. "/link/in/relative") == "")
  assert(sys.chdir(before))
  -- One that was given by two names is not lost to a third.
  assert(Fs.mkdirs(real .. "/way"))
  assert(Fs.symlink("way", real .. "/other"))
  volume_calls.adopt(given.files, real .. "/way/v", real .. "/elsewhere/v")
  local refused, why = own:mount(real .. "/other/v")
  assert(not refused and why.errno == volume_files.EBUSY)
end

--- An output that a volume does not take is told.
local function test_an_output_that_does_not_fit_is_told(tmp: string)
  local program = child(tmp)
  local volume <close> = assert(Volume.memory())
  assert(volume:mount(tmp .. "/v"))
  local output = assert(sys.open(tmp .. "/v/out", sys.O_WRONLY | sys.O_CREAT))
  assert(volume.files.db:exec("PRAGMA max_page_count = 30"))
  local ran = assert(Child.run({ program }, { input = ("x"):rep(500000), cwd = "/", stdout = output, stderr = "null", timeout_ns = LONG }))
  assert(ran.truncated)
  assert(sys.close(output))
end
