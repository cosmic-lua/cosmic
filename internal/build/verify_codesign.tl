--- Checks whether Apple's tooling accepts Zig's ad-hoc signature on a raw macOS core.
---
---     cosmic --standalone internal/build/verify_codesign.tl <path-to-macos-binary>
---
--- Only macOS can run codesign, so every other host treats this as a no-op. The same CI step runs unchanged on every
--- target's worker, and only the macOS worker performs the check. [`bin/verify-codesign`] runs this on the bootstrap
--- cosmic, as bin/zig runs internal/build/zig.tl. It requires only `cosmic.*` modules.
local Child = require("cosmic.child")
local Flags = require("cosmic.flags")
local Log = require("cosmic.log")
local Proc = require("cosmic.proc")
local sys = require("cosmic.sys")

local record VerifyCodesign
end

local log = Log.new("verify-codesign")

--- What `bin/verify-codesign --help` says.
local usage = "bin/verify-codesign <path-to-macos-binary>"
local about = "Checks the ad-hoc signature on a raw macOS core with codesign;\n" ..
  "on any other host, says it skipped."
local spec: {string:boolean | Flags.Option} = {
  ["--help"] = { about = "show this help" },
  ["-h"] = { about = "show this help" },
}

--- Verifies `binary` with codesign when `sysname` (uname(2)'s) is
--- "Darwin", and skips on any other host. codesign is found on `path`
--- (PATH when nil), and its output passes straight through. Returns 0
--- when the signature passes or the check is skipped, codesign's own
--- exit status when it fails, and 127 when codesign cannot be found or
--- started.
function VerifyCodesign.verify(sysname: string, binary: string, path?: string): integer
  if sysname ~= "Darwin" then
    log:say("verify-codesign: skipped (" .. binary .. " only verifies on macOS)")
    return 0
  end
  -- Status 127 covers both a missing codesign and one without execute permission. The error message says which.
  local tool, missing = Proc.find("codesign", path)
  if tool == nil then
    log:complain(tostring(missing))
    return 127
  end
  for _, args in ipairs({
      { "--verify", "--strict", "--verbose=2" },
      { "--display", "--verbose=4" },
  }) do
    local argv: mut {string} = { tool }
    for _, word in ipairs(args) do
      argv[#argv + 1] = word
    end
    argv[#argv + 1] = binary
    local result, trouble = Child.run(argv, { timeout_ns = Child.FOREVER })
    -- Use status 127 for any start failure. The error message gives the reason.
    if result == nil then
      log:complain(tool .. ": " .. tostring(trouble))
      return 127
    end
    if not result.ok then
      return Child.shell_status(result)
    end
  end
  log:say("verify-codesign: verified " .. binary)
  return 0
end

function VerifyCodesign.main(argv: {string}): integer
  local parsed, parse_trouble = Flags.parse(argv, 1, spec)
  if parsed == nil then
    log:complain(tostring(parse_trouble) .. "; usage: " .. usage)
    return 2
  end
  if parsed.set["--help"] == true or parsed.set["-h"] == true then
    log:say(Flags.help({ spec = spec, about = about, usage = "<path-to-macos-binary>" }, "bin/verify-codesign"))
    return 0
  end
  local binary = parsed.words[1]
  if #parsed.words ~= 1 or binary == nil then
    log:complain("usage: " .. usage)
    return 2
  end
  local names, trouble = sys.uname()
  if names == nil then
    log:complain("uname: " .. trouble)
    return 1
  end
  return VerifyCodesign.verify(names.sysname, binary)
end

return VerifyCodesign
