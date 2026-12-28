--- Installs, as root on Ubuntu 24.04 (x86_64), the AddressSanitizer runtime (which zig does not ship) at the path
--- linked by `bin/zig build sanitized -Daddress-sanitizer=PATH`, and llvm-symbolizer on PATH to name the functions in
--- a report:
---
---     bin/cosmic-bootstrap --standalone internal/ci/address_sanitizer.tl
---
--- fuzz.yml's container takes both from the dated snapshot of the archive its image is made from
--- (internal/ci/images/ubuntu/Dockerfile). The image does not hold them, since every other job would then load them
--- too:
---
---     /usr/lib/llvm-18/lib/clang/18/lib/linux/libclang_rt.asan-x86_64.a
local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local sys = require("cosmic.sys")

local record AddressSanitizer
end

local SOURCES <const> = "/etc/apt/sources.list.d/ubuntu.sources"
local SYMBOLIZER <const> = "/usr/local/bin/llvm-symbolizer"

local function apt(words: {string})
  local env = Env.all()
  env["DEBIAN_FRONTEND"] = "noninteractive"
  local ran = assert(Child.run({ "/usr/bin/apt-get", "-o", "Acquire::Retries=5", table.unpack(words) },
    { env = env, timeout_ns = Clock.minutes(15) }))
  assert(ran.ok, "apt-get " .. words[1]! .. " exited " .. tostring(Child.shell_status(ran)))
end

function AddressSanitizer.main(_argv: {string}): integer
  local sources = "\n" .. assert(Fs.read(SOURCES))
  assert(Fs.write(SOURCES, (sources:gsub("\nComponents: main\n", "\nComponents: main universe\n"):sub(2))))
  apt({ "update" })
  apt({ "install", "-y", "--no-install-recommends", "libclang-rt-18-dev", "llvm-18" })
  local there, _ = sys.lstat(SYMBOLIZER)
  if there ~= nil then assert(Fs.remove(SYMBOLIZER)) end
  assert(Fs.symlink("/usr/lib/llvm-18/bin/llvm-symbolizer", SYMBOLIZER))
  return 0
end

return AddressSanitizer
