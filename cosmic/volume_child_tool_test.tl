--- How a program starts another of its own core from a [`cosmic.volume`].

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Codec = require("cosmic.codec")
local Env = require("cosmic.env")
local Fake = require("cosmic.fake")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local layout = require("internal.cosmic.artifact_layout")
local Proc = require("cosmic.proc")
local Test = require("cosmic.test")
local Volume = require("cosmic.volume")
local _ = require("internal.build.volume_child_fake")

Test.policy{
  profiles = { "cosmic", "system" },
  grants = { { path = "o/bin", letters = "rx" }, { path = "/bin/sh", letters = "r" } },
  requires = { "path:/bin/sh" },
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
--- ranges. It holds no bytes of a core, which only a launcher reads.
local function portable(program: string, launcher: string, core: Core): string
  local none = Hash.sha256("none")
  local filled = "none" .. string.rep("\0", layout.core_alignment - 4)
  local ranges: mut {string} = {}
  local entries: mut {string} = {}
  local at = layout.shell_length
  local function add(each: Core)
    for _, kind in ipairs({ layout.kind_core, layout.kind_stub }) do
      local named = if kind == layout.kind_core then each else { ...each, length = 4, digest = none } end
      local entry = layout.entry(each.target, each.configuration, kind,
        if kind == layout.kind_core then layout.codec_zstd else layout.codec_raw end, at, "none", none, named.length, named.digest)
      entries[#entries + 1] = entry
      ranges[#ranges + 1] = filled
      at = at + layout.core_alignment
    end
  end
  add(core)
  -- A release core for each system must be named too.
  for target = 1, 4 do
    if core.target ~= target or core.configuration ~= 1 then
      add({ target = target, configuration = 1, length = 4, digest = none })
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
  local volume <close> = assert(Volume.open(tmp .. "/v.db"))
  assert(volume:mount(tmp .. "/v"))
  local env = Env.all()
  env["COSMIC_PORTABLE_TARGET_ID"] = tostring(core.target)
  env["COSMIC_PORTABLE_CONFIGURATION_ID"] = tostring(core.configuration)
  env["COSMIC_PORTABLE_CORE_OFFSET"] = tostring(layout.shell_length)
  env["COSMIC_PORTABLE_CORE_LENGTH"] = tostring(core.length)
  env["COSMIC_PORTABLE_CORE_SHA256"] = Codec.hex(core.digest)
  local words = { assert(Proc.relaunch()).argv[1]!, "--artifact", parent, "starts", tmp .. "/v/run", tmp .. "/v" }
  local function run(): Child.Result
    return assert(Child.run(words, { env = env, input = "text", stdout = "capture", stderr = "capture", timeout_ns = LONG }))
  end
  assert(Fs.write(tmp .. "/v/run", portable(program, fails, core), 0x1ed))
  local ran = run()
  assert(ran.ok and ran.stdout == "started\nin " .. assert(Fs.absolute(tmp)) .. "/v\ntext\n", tostring(ran.stdout) .. tostring(ran.stderr))
  assert(Fs.write(tmp .. "/v/run", portable(program, fails, { ...core, digest = string.rep("x", 32) }), 0x1ed))
  assert(run().code == 1)
  assert(Fs.write(tmp .. "/v/run", portable(program, "#!/bin/sh\necho own launcher\nexit\n", { ...core, digest = string.rep("x", 32) }), 0x1ed))
  local other = run()
  assert(other.ok and other.stdout!:find("own launcher", 1, true) ~= nil, tostring(other.stdout) .. tostring(other.stderr))
end
