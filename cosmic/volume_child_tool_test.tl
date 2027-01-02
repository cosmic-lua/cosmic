--- How a program starts another of its own core from a [`cosmic.volume`].

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Codec = require("cosmic.codec")
local Env = require("cosmic.env")
local Fake = require("cosmic.fake")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local layout = require("internal.cosmic.artifact_layout")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Proc = require("cosmic.proc")
local Test = require("cosmic.test")
local Volume = require("cosmic.volume")
local _ = require("internal.build.volume_child_fake")
local volume_server = require("internal.cosmic.volume_server")

Test.policy{
  profiles = { "cosmic", "system" },
  grants = { { path = "o/bin", letters = "rx" }, { path = "/bin/sh", letters = "r" } },
  requires = { "path:/bin/sh" },
  loopback = { "127.0.0.1" },
}

local LONG <const> = Clock.seconds(30)

--- What a portable program and its start say of a core.
local record Core
  target: integer
  configuration: integer
  length: integer
  digest: string
end

--- The core of the host program `program`.
local function core_of(program: string): Core
  local offset = string.unpack(">I8", program, #program - layout.trailer_length + 17)
  local at = offset + layout.manifest_header_length + 1
  local target, configuration = string.unpack(">I4I4", program, at)
  local length, digest = string.unpack(">I8c32", program, at + 64)
  return { target = target, configuration = configuration, length = length, digest = digest }
end

--- The host program `program` as a portable one that has `launcher` and names `core` as its core, at the start of its
--- ranges, and `more` beside it. It holds no bytes of a core, which only a launcher reads.
local function portable(program: string, launcher: string, core: Core, more?: Core): string
  local none = Hash.sha256("none")
  local filled = "none" .. string.rep("\0", layout.core_alignment - 4)
  local ranges: mut {string} = {}
  local entries: mut {string} = {}
  local at = layout.shell_length
  local function add(each: Core, kind: integer, codec: integer)
    local entry = layout.entry(each.target, each.configuration, kind, codec, at, "none", none, each.length, each.digest)
    entries[#entries + 1] = entry
    ranges[#ranges + 1] = filled
    at = at + layout.core_alignment
  end
  add(core, layout.kind_core, layout.codec_zstd)
  add({ ...core, length = 4, digest = none }, layout.kind_stub, layout.codec_raw)
  if more ~= nil then add(more, layout.kind_core, layout.codec_raw) end
  -- A release core for each system must be named too.
  for target = 1, 4 do
    if core.target ~= target or core.configuration ~= 1 then
      add({ target = target, configuration = 1, length = 4, digest = none }, layout.kind_core, layout.codec_raw)
    end
  end
  local head = at + layout.manifest_length
  local manifest = layout.manifest_magic ..
    string.pack(">I4I4I8I4I4", layout.version, layout.manifest_length, head, #entries, layout.entry_length) ..
    table.concat(entries)
  local _, _, start = string.unpack(">I8I8I8", program, #program - layout.trailer_length + 17)
  local body = launcher .. string.rep("#", layout.shell_length - #launcher) .. table.concat(ranges) .. manifest ..
    string.rep("\0", layout.manifest_length - #manifest) ..
    program:sub(start + 1, -1 - layout.trailer_length - layout.digest_length)
  return layout.closed(layout.trailer_magic, body, head, Hash.sha256)
end

--- A portable program starts another of its core by that core, and not by the launcher, which here only fails. One that
--- names another core has its launcher.
local function test_a_program_of_the_same_core_starts_by_it(tmp: string)
  local built = assert(Fake.build(tmp .. "/bin", "internal.build.volume_child_fake"))
  local program = assert(Fs.read(built))
  assert(Fs.remove(built))
  local core = core_of(program)
  local fails = "#!/bin/sh\nexit 7\n"
  local parent = tmp .. "/bin/parent"
  assert(Fs.write(parent, portable(program, fails, core), 0x1ed))
  local volume <close> = assert(Volume.open(tmp .. "/v.db", { key = ("k"):rep(32) }))
  assert(volume:mount(tmp .. "/v"))
  Poll.run(function()
    -- The sandbox of a test that runs programs of the system has no socket with a path.
    local listener <close> = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
    local _ <close> = assert(volume_server.serve(volume.files, listener))
    local env = Env.all()
    env["COSMIC_PORTABLE_TARGET_ID"] = tostring(core.target)
    env["COSMIC_PORTABLE_CONFIGURATION_ID"] = tostring(core.configuration)
    env["COSMIC_PORTABLE_CORE_OFFSET"] = tostring(layout.shell_length)
    env["COSMIC_PORTABLE_CORE_LENGTH"] = tostring(core.length)
    env["COSMIC_PORTABLE_CORE_SHA256"] = Codec.hex(core.digest)
    local words: mut {string} = { assert(Proc.relaunch()).argv[1]!, "--artifact", parent, "starts", tmp .. "/v/run", tmp .. "/v", "made" }
    local function run(bytes: string, mode?: integer): Child.Result
      local _, _ = Fs.remove(tmp .. "/v/run")
      assert(Fs.write(tmp .. "/v/run", bytes, mode or 0x1ed))
      return assert(Child.run(words, { env = env, input = "text", stdout = "capture", stderr = "capture", timeout_ns = LONG }))
    end
    local ran = run(portable(program, fails, core))
    if core.configuration == 1 then
      assert(ran.stdout == "started\nin " .. assert(Fs.absolute(tmp)) .. "/v\ntext\n", tostring(ran.stdout) .. tostring(ran.stderr))
      assert(ran.ok and Fs.read(tmp .. "/v/made") == "text", tostring(ran.code))
    else
      -- A checked program holds a release core too.
      assert(ran.code == 7, tostring(ran.code) .. tostring(ran.stderr))
    end
    local none = Hash.sha256("none")
    local checked = if core.configuration == 1 then { ...core, configuration = 2, length = 4, digest = none } else nil end
    for _, other in ipairs({ portable(program, fails, { ...core, digest = string.rep("x", 32) }), portable(program, fails, core, checked) }) do
      local launched = run(other)
      assert(launched.code == 7, tostring(launched.code) .. tostring(launched.stderr))
    end
    -- The group and others may run it, and not its owner.
    assert(not run(portable(program, fails, core), 0x1b5).ok)
    -- The core that the parent runs is removed.
    local own = tmp .. "/bin/core"
    assert(Fs.write(own, program:sub(1, core.length), 0x1ed))
    words = { own, "--artifact", parent, "without", own, table.unpack(words, 4) }
    local alone = run(portable(program, fails, core))
    assert(alone.code == 7, tostring(alone.code) .. tostring(alone.stderr))
  end)
end
