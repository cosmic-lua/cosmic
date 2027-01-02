--- Writes the C of each parser of the core that is written in Wuffs (core/*.wuffs), as internal/build/wuffs_parsers.tl
--- says. Run it after an edit of one, or a version bump of vendor/wuffs. It needs Go on PATH.
---
---     bin/wuffs-parsers
---     bin/wuffs-parsers --check [BASE]
---
--- `--check` writes nothing here, and fails where core/*_wuffs.h holds other C. With BASE, a commit, it compiles only
--- where a parser, its C or what makes it changed since.
---
--- [`bin/wuffs-parsers`] runs this on the release internal/ci/cosmic-driver.pin names, not on the tree's tool: that one
--- is rebuilt with the core first, which includes the C a new parser does not have yet. The release takes no file of the
--- checkout as a project's, so this copies the modules that [`internal.build.write_wuffs_parsers`] needs to a project of
--- their own, runs it there, and copies the C back. It requires only `cosmic.*` modules, as it runs standalone.
local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Defer = require("cosmic.defer")
local Diff = require("cosmic.diff")
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local Log = require("cosmic.log")
local Proc = require("cosmic.proc")
local Signal = require("cosmic.signal")
local String = require("cosmic.string")

local record StageWuffsParsers
  --- The modules of internal/build/ that the writer is made of, without `.tl`.
  MODULES: {string}
end

StageWuffsParsers.MODULES = { "write_wuffs_parsers", "wuffs_parsers", "c_tokens", "c/layout" }

local PIN <const> = "vendor/wuffs/PIN"
local usage = "bin/wuffs-parsers [--check [BASE]]"
local log = Log.new("wuffs-parsers")

--- Returns the path of each module in [`StageWuffsParsers.MODULES`], from the tree's root.
local function module_paths(): mut {string}
  local out: mut {string} = {}
  for _, name in ipairs(StageWuffsParsers.MODULES) do
    out[#out + 1] = "internal/build/" .. name .. ".tl"
  end
  return out
end

--- Returns the paths, as git takes them, whose change since a base makes `--check` compile.
function StageWuffsParsers.watched(): {string}
  local out = module_paths()
  for _, path in ipairs({ "core/*.wuffs", "core/*_wuffs.h", PIN, "bin/wuffs-parsers",
      "internal/build/stage_wuffs_parsers.tl", "internal/ci/cosmic-driver.pin" }) do
    out[#out + 1] = path
  end
  return out
end

--- Returns the sorted names of the files in `folder`/core that end in `ending`.
local function in_core(folder: string, ending: string): {string}
  local out: mut {string} = {}
  for _, name in ipairs((assert(Fs.list(folder .. "/core")))) do
    if String.ends_with(name, ending) then out[#out + 1] = name end
  end
  table.sort(out)
  return out
end

local function copy(from: string, to: string, path: string)
  assert(Fs.mkdirs(Fs.dirname(to .. "/" .. path)))
  assert(Fs.write(to .. "/" .. path, (assert(Fs.read(from .. "/" .. path)))))
end

--- Returns whether nothing that `--check` watches changed in the tree at `root` since the commit `base`. Returns false
--- if git cannot tell.
function StageWuffsParsers.unchanged(root: string, base: string): boolean
  local git = Proc.find("git")
  if git == nil then return false end
  local function succeeds(quiet: boolean, ...: string): boolean
    local result, _ = Child.run({ git, "-C", root, ... },
      { stderr = if quiet then "null" else "inherit" end, timeout_ns = Clock.seconds(300) })
    return result ~= nil and result.ok
  end
  -- A shallow checkout may lack the base. Where it cannot be had, the diff fails too, and the parsers are compiled.
  if not succeeds(true, "cat-file", "-e", base .. "^{commit}") then
    local _ = succeeds(false, "fetch", "--quiet", "--no-tags", "--depth=1", "origin", base)
  end
  return succeeds(false, "diff", "--quiet", base, "HEAD", "--", table.unpack(StageWuffsParsers.watched()))
end

--- Writes each header of the tree at `root` in a project below `stage`, and returns the folder of that project, or nil
--- and the exit status of the writer.
local function compile(root: string, stage: string, guard: Signal.Guard): (string) | (nil, integer)
  local tree = stage .. "/tree"
  for _, name in ipairs(in_core(root, ".wuffs")) do
    copy(root, tree, "core/" .. name)
  end
  copy(root, tree, PIN)
  for _, path in ipairs(module_paths()) do
    copy(root, tree, path)
  end
  local env: mut {string: string} = {}
  for name, value in pairs(Env.all()) do
    env[name] = value
  end
  env["COSMIC_STANDALONE"], env["COSMIC_BUILD_HOME"] = "0", stage .. "/build"
  local argv, its_env, fds = Proc.relaunch_command({ "internal/build/write_wuffs_parsers.tl" }, env, nil, false)
  if argv == nil then error(tostring(its_env)) end
  -- [`Child.run`] does not see a signal that came before it.
  if guard:cancelled() ~= 0 then error("interrupted") end
  local result = assert(Child.run(argv, { cwd = tree, env = its_env, fds = fds, timeout_ns = Child.FOREVER }))
  if not result.ok then return nil, Child.shell_status(result) end
  return tree
end

--- Runs for the tree at `root` with the words `argv`, and returns the exit status.
function StageWuffsParsers.run(root: string, argv: {string}): integer
  local checks = argv[1] == "--check"
  if #argv > 2 or (#argv > 0 and not checks) then
    log:complain("usage: " .. usage)
    return 2
  end
  local base = argv[2] or ""
  if base ~= "" and StageWuffsParsers.unchanged(root, base) then
    print("no Wuffs parser changed since " .. base)
    return 0
  end
  -- A signal ends the compiler first. This program ends by it after the stage is gone.
  local guard <close> = assert(Signal.guard())
  local stage = assert(Fs.mkdtemp("wuffs-parsers-"))
  local _ <close> = Defer.new(function() local _, _ = Fs.remove_tree(stage) end)
  local tree, status = compile(root, stage, guard)
  if tree == nil then return status end
  local same = true
  for _, name in ipairs(in_core(tree, "_wuffs.h")) do
    local path = "core/" .. name
    if not checks then
      copy(tree, root, path)
      continue
    end
    local held, _ = Fs.read(root .. "/" .. path)
    local made = assert(Fs.read(tree .. "/" .. path))
    if held ~= made then
      same = false
      print(Diff.unified(Diff.lines(held or "", made), { old_name = path, new_name = path .. " from the compiler" }))
      log:complain(path .. " is not what the compiler makes of its parser: run bin/wuffs-parsers")
    end
  end
  if not same then return 1 end
  if checks then print("each core/*_wuffs.h is what the compiler makes of its parser") end
  return 0
end

function StageWuffsParsers.main(argv: {string}): integer
  local script = assert(Fs.absolute((assert(arg[0], "no script path"))))
  local root = assert(script:match("^(.*)/internal/build/[^/]+%.tl$"),
    script .. ": expected to run as .../internal/build/stage_wuffs_parsers.tl")
  return StageWuffsParsers.run(root, argv)
end

return StageWuffsParsers
