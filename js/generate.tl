--- Makes the library as JavaScript modules: `bin/cosmic js/generate.tl [--left] [DIR]`, from the root of the tree, lays them out in DIR, or js/out. The cosmic in
--- bin/ is to carry a core for wasm (`bin/zig build boot -Dboot-cores=all`).
---
--- A page imports `DIR/qr.js`. All modules share one cosmic, `cosmic.wasm`, which the first import starts. `--left` prints what the library
--- has and JavaScript does not get, with the reason, and makes nothing.
---
--- `DIR/cosmic/` is cosmic itself, the tool, as `cosmic pack --page` writes it: a page runs any of its commands from there, on files of its own.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Codec = require("cosmic.codec")
local Defer = require("cosmic.defer")
local Fs = require("cosmic.fs")
local Glue = require("js.glue")
local Hash = require("cosmic.hash")
local HtmlPatch = require("cosmic.html.patch")
local Page = require("js.page")
local Proc = require("cosmic.proc")
local Row = require("internal.ci.artifact_row")
local Stamp = require("internal.build.commit_stamp")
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

--- What a page waits for beside the main module: to say the version, run a chunk or a file, check a file, start a shell, and serve programs as a
--- machine. [`js/check.mjs`] holds the list to those: a module that one of them requires and that is not here comes late.
local FIRST <const>: {string} = {
  "cmd.cosmic.dispatch", "cmd.cosmic.stale", "cmd.cosmic.version", "cmd.cosmic.eval", "lang.chunk_requires", "internal.build.standalone",
  "internal.build.pipeline", "lang.check.entry", "cmd.cosmic.verb_list", "cmd.cosmic.verb_help", "cmd.cosmic.tree_root", "cmd.cosmic.check",
  "cmd.cosmic.help.check", "cmd.cosmic.sh", "cmd.cosmic.help.sh", "internal.build.bare", "internal.build.line_editor", "internal.shell.session",
  "cmd.cosmic.machine", "cmd.cosmic.help.machine", "cmd.cosmic.run_root",
  "internal.cosmic.volume_server", "cosmic.volume.srv",
  "internal.build.program_folder", "internal.build.load_module",
}

--- Writes this cosmic, named as the commit of the tree, in the folder `dir`.
local function tool(dir: string)
  local made = assert(Fs.mkdtemp("js-tool-"))
  local _ <close> = Defer.new(function() local _, _ = Fs.remove_tree(made) end)
  local own = read(assert(Proc.executable()))
  write(made .. "/cosmic", Row.with(own, made .. "/cosmic.db", nil, (assert(Stamp.read(".")))))
  local ran = assert(Child.run({ assert(Proc.executable()), "pack", made .. "/cosmic", "--page", dir, "--first", table.concat(FIRST, ",") },
    { stderr = "inherit", timeout_ns = Clock.minutes(2) }))
  assert(ran.code == 0, "cosmic was not packed for a page")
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
  for _, name in ipairs({ "disk.mjs", "host.mjs", "keys.mjs", "passkey.mjs", "services.mjs", "worker_http.mjs" }) do
    write(dir .. "/" .. name, read("core/wasm/" .. name))
  end
  local core, count = read("js/core.js"):gsub("'@INTEGRITY@'", "'sha256-" .. Codec.base64(Hash.sha256(wasm)) .. "'")
  assert(count == 1, "js/core.js has no place for the hash of cosmic.wasm")
  write(dir .. "/core.js", core)
  write(dir .. "/core.d.ts", read("js/core.d.ts"))
  write(dir .. "/patch.js", HtmlPatch.SCRIPT)
  tool(dir .. "/cosmic")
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
