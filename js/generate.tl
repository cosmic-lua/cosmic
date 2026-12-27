--- Makes the library as JavaScript modules: `bin/cosmic js/generate.tl [--left] [DIR]`, from the root of the tree, lays them out in DIR, or js/out. The cosmic in
--- bin/ is to carry a core for wasm (`bin/zig build boot -Dboot-cores=all`).
---
--- A page imports `DIR/qr.js`. All modules share one cosmic, `cosmic.wasm`, which the first import starts. `--left` prints what the library
--- has and JavaScript does not get, with the reason, and makes nothing.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Codec = require("cosmic.codec")
local Fs = require("cosmic.fs")
local Glue = require("js.glue")
local Hash = require("cosmic.hash")
local Page = require("js.page")
local Proc = require("cosmic.proc")
local Types = require("js.types")

local function read(path: string): string
  return assert(Fs.read(path))
end

local function write(path: string, text: string)
  assert(Fs.mkdirs(Fs.dirname(path)))
  assert(Fs.write(path, text))
end

--- Builds the program that answers in a tree of its own below `at`, and gives its wasm.
local function build(library: Types.Library, at: string): string
  for _, path in ipairs(Glue.TAKES) do
    write(at .. "/" .. path, read(path))
  end
  for path, text in pairs(Glue.files(library)) do
    write(at .. "/" .. path, text)
  end
  local tool = assert(Proc.executable())
  local ran = assert(Child.run({ tool, "build", "--arch", "wasi-wasm32", "-o", "out", "cmd/js" }, { cwd = at, stderr = "inherit", timeout_ns = Clock.minutes(10) }))
  assert(ran.code == 0, "the program was not built: its source is in " .. at)
  return read(at .. "/out/js")
end

local function main(args: {string}): integer
  local dir, left = "js/out", false
  for _, word in ipairs(args) do
    if word == "--left" then left = true else dir = word end
  end
  local library = Types.read(Types.MODULES, Types.TYPES)
  if left then
    for _, one in ipairs(library.left) do
      print(one.name .. ": " .. one.why)
    end
    return 0
  end
  -- Outside of this tree, which would take its files for its own, and always in the same place, so that a build finds what the last one compiled.
  local wasm = build(library, ("%s/%s"):format(assert(Fs.cache_dir("js")), Hash.hex_sha256(assert(Fs.absolute("."))):sub(1, 16)))
  -- A module that is no longer made would go on calling by numbers that now mean something else.
  assert(Fs.mkdirs(dir))
  for _, name in ipairs(assert(Fs.list(dir))) do
    local path = dir .. "/" .. name
    if (name:sub(-3) == ".js" or name:sub(-5) == ".d.ts") and read(path):find("Written by js/generate.tl.", 1, true) ~= nil then
      assert(Fs.remove(path))
    end
  end
  write(dir .. "/cosmic.wasm", wasm)
  for _, name in ipairs({ "host.mjs", "worker_http.mjs" }) do
    write(dir .. "/" .. name, read("core/wasm/" .. name))
  end
  local core, count = read("js/core.js"):gsub("'@INTEGRITY@'", "'sha256-" .. Codec.base64(Hash.sha256(wasm)) .. "'")
  assert(count == 1, "js/core.js has no place for the hash of cosmic.wasm")
  write(dir .. "/core.js", core)
  write(dir .. "/core.d.ts", read("js/core.d.ts"))
  local asked = 0
  for file, one in pairs(Page.write(library)) do
    write(("%s/%s.js"):format(dir, file), one.js)
    write(("%s/%s.d.ts"):format(dir, file), one.types)
  end
  for _, one in ipairs(Glue.asks(library)) do
    if one.calls ~= nil then asked = asked + 1 end
  end
  print(("%d modules, %d functions, methods and values, %d bytes of wasm in %s"):format(#library.modules, asked, #wasm, dir))
  return 0
end

return main
