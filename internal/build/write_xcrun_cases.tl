--- Records which developer directory, tools and SDK this Mac's own commands choose, as the case NAME of
--- testdata/xcrun/cases.json, which cosmic/sandbox/xcrun_test.tl replays on every host:
---
---     bin/cosmic internal/build/write_xcrun_cases.tl NAME
---
--- A case of the same name is replaced and the others are kept. A case is the Mac as it is: what `xcode-select -s`
--- chose, if anything, and which of Xcode and the Command Line Tools are installed. This changes no setting.
---
--- Before it records, this runs the shims from a shell under the policy that [`Sandbox.xcrun_start`]'s doc says they
--- need, and fails if they do not work there. No test runs them, so run this after a change to the "system" or
--- "programs" profile on macOS.
local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local Sandbox = require("cosmic.sandbox")
local Shape = require("cosmic.shape")
local sys = require("cosmic.sys")

local DATA <const> = "testdata/xcrun/cases.json"

--- The shims a case asks xcrun for.
local TOOLS <const>: {string} = { "git", "python3", "make", "cc" }

--- One Mac's setup and what its commands answered.
local record Case
  --- What [`sys.realpath`] answers for each path the rules may ask for; a path not there is left out.
  real: {string:string}
  --- The real path of what `xcode-select -p` printed.
  developer: string
  --- The real path of what `xcrun --find` printed for each tool.
  tools: {string:string}
  --- The real path of what `xcrun --show-sdk-path` printed.
  sdk: string
end

--- The recorded cases, by name.
local record Cases
  cases: {string:Case}
end

local CASES <const> = Shape.record_of("Cases")

--- The real path of the path that `argv` printed.
local function answered(argv: {string}): string
  local result = assert(Child.run(argv, { env = { PATH = "/usr/bin:/bin" }, stdout = "capture", stderr = "capture",
    stdin = "null", timeout_ns = Clock.seconds(60) }))
  assert(result.ok, table.concat(argv, " ") .. ": " .. tostring(result.stderr))
  local path = assert((result.stdout or ""):match("^([^\n]+)\n$"), "one line")
  return (assert(sys.realpath(path)))
end

--- Runs git, python3, make and the cc that make starts from a shell, under the documented policy of `developer`.
local function works_under_policy(developer: string)
  local work = assert(sys.realpath(assert(Fs.mkdtemp("xcrun-"))))
  assert(Fs.write(work .. "/a.c", "int main(void) { return 0; }\n"))
  assert(Fs.write(work .. "/Makefile", "all:\n\t@cc -o a a.c && ./a && echo built\n"))
  local grants: mut {Sandbox.Grant} = { { profile = "system" }, { profile = "programs" }, { calls = "fork" },
    { path = developer:match("^(.*%.app)/") or developer, letters = "rx" }, { path = work, letters = "rwxc" } }
  local agreed <const> = "/Library/Preferences/com.apple.dt.Xcode.plist"
  local license, _ = sys.stat(agreed)
  if license ~= nil then grants[#grants + 1] = { path = agreed, letters = "r" } end
  local result = assert(Child.run({ "/bin/sh", "-c", "git --version && python3 -c 'print(1)' && make" }, { cwd = work,
    policy = { grants = grants, setup = { set_env = { PATH = "/usr/bin:/bin", HOME = work }, tmp = true } },
    stdout = "capture", stderr = "capture", stdin = "null", timeout_ns = Clock.seconds(120) }))
  assert(Fs.remove_tree(work))
  assert(result.ok and (result.stdout or ""):find("^git version [^\n]*\n1\nbuilt\n$") ~= nil,
    "the shims do not work under the documented policy: " .. tostring(result.stdout) .. tostring(result.stderr))
end

return function(argv: {string}): integer
  local name = argv[1]
  if type(name) ~= "string" then
    error("usage: bin/cosmic internal/build/write_xcrun_cases.tl NAME (on a Mac)")
  end
  if not Sandbox.on_macos() then error("only a Mac has xcrun") end

  local tools: mut {string:string} = {}
  for _, tool in ipairs(TOOLS) do
    tools[tool] = answered({ "/usr/bin/xcrun", "--find", tool })
  end
  local case: Case = { real = {}, developer = answered({ "/usr/bin/xcode-select", "-p" }), tools = tools,
    sdk = answered({ "/usr/bin/xcrun", "--show-sdk-path" }) }
  works_under_policy(case.developer)

  local real: mut {string:string} = {}
  --- Records the real path of `at`, if it is there.
  local function look(at: string): string?
    local found, _ = sys.realpath(at)
    if found ~= nil then real[at] = found end
    return found
  end
  for _, at in ipairs({ "/var/db/xcode_select_link", "/Applications/Xcode.app/Contents/Developer",
      "/Library/Developer/CommandLineTools" }) do
    local developer = look(at)
    local _ = look(at .. "/usr/lib/libxcrun.dylib")
    if developer ~= nil then
      for _, tool in ipairs(TOOLS) do
        local _ = look(developer .. "/usr/bin/" .. tool)
        local _ = look(developer .. "/Toolchains/XcodeDefault.xctoolchain/usr/bin/" .. tool)
      end
      local _ = look(developer .. "/SDKs/MacOSX.sdk")
      local _ = look(developer .. "/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk")
    end
  end

  local cases: mut {string:Case} = {}
  local held, _ = Fs.read(DATA)
  if held ~= nil then
    local before: Cases = assert(Shape.decode_into(held, CASES.spec))
    for other, one in pairs(before.cases) do
      cases[other] = one
    end
  end
  cases[name] = { real = real, developer = case.developer, tools = case.tools, sdk = case.sdk }
  assert(Fs.write(DATA, assert(Json.encode_any({ cases = cases }, { layout = "expanded" })) .. "\n"))
  print("recorded " .. name .. " in " .. DATA)
  return 0
end
