--- The `build` verb: parses its command line once and runs the build. It calls [`internal.build.embed`], which boot,
--- the store and the tests share.

local Clock = require("cosmic.clock")
local Flags = require("cosmic.flags")
local Fs = require("cosmic.fs")
local artifact = require("internal.build.artifact")
local commit_stamp = require("internal.build.commit_stamp")
local build_paths = require("internal.build.paths")
local clock = require("internal.build.clock")
local embed = require("internal.build.embed")
local exit_status = require("internal.build.exit_status")
local type importer = require("internal.build.importer")
local logger = require("internal.build.logger")
local log = logger.log
local narrow = require("internal.build.narrow")
local plural = require("internal.build.plural")
local tree = require("internal.build.tree")
local verb_spec = require("cmd.cosmic.verb_spec")

local record verb
  --- The verb's registration: see cmd/cosmic/verb_spec.tl.
  spec: verb_spec.Spec
  --- Runs the `cosmic build` line read and returns its exit status.
  run: function(read: verb_spec.Read, at?: string, carried?: string): integer
  --- What a build is of.
  record Asked
    --- The command line, re-run if the tool needs a boot with every core.
    argv: {string}
    --- The tree's root, as an absolute path.
    root: string
    --- What [`embed.tree`] takes by these names: `under` are paths as the line gave them.
    host: boolean
    under: {string}
    roots?: string
    carried?: string
    out?: string
    arch?: string
    stamp?: string
  end
  --- What a build came to.
  record Made
    --- The programs written, by name; nil where it failed whole.
    names?: {string}
    --- 0, or the failure exit code already reported on standard error.
    code: integer
    --- How many programs it held back.
    unbuilt: integer
  end
  --- Builds the programs of a tree other than cosmic's own, and reports failures on standard error.
  make: function(asked: verb.Asked): verb.Made
end

--- Returns the directory `-o` names as an absolute path, resolved under `root` if relative. Returns nil and a reason
--- if the path is a file or lies below a file and cannot be created. The build creates the directory only when it
--- writes the first executable, so a build that writes none leaves no empty directory.
local function out_directory(root: string, given: string): string?, string
  local path = if given:sub(1, 1) == "/" then given else root .. "/" .. given end
  path = path:gsub("/+$", "")
  if path == "" then path = "/" end
  -- The nearest part of the path that exists decides: a directory, it can hold the rest; anything else cannot.
  local near = path
  while true do
    local there_status, there_trouble = Fs.status(near)
    if there_status == nil then return nil, "-o " .. given .. ": " .. tostring(there_trouble) end
    local there = there_status.exists
    if there then break end
    local parent = near:match("^(.*)/[^/]+$")
    if parent == nil or parent == "" then near = "/" else near = parent end
    if near == "/" then break end
  end
  local directory_status, _ = Fs.status(near)
  local directory = directory_status ~= nil and directory_status.is_dir
  if directory ~= true then
    if near == path then
      return nil, "-o " .. given .. " is not a directory; -o takes a directory for the executables"
    end
    return nil, "-o " .. given .. " cannot be created: " .. near .. " is not a directory"
  end
  return path, ""
end

--- Runs `cosmic build [-o dir]` in cosmic's own tree, where the only program is the tool itself. A stale tool
--- rebuilds itself and re-runs the command ([`reboot.stale_exit`]). Once up to date, it prints the tool's path. It
--- refuses `--host`, `--roots` and paths because a boot chose which cores the tool carries, and those options choose
--- among a project's programs and how each is made.
local function run_own(argv: {string}, root: string, parsed: Flags.Parsed, out: string?, started: integer): integer
  if parsed.set["--host"] == true or parsed.values["--arch"] ~= nil or parsed.values["--roots"] ~= nil or
      parsed.set["--stamp"] == true or #parsed.words > 0 then
    log:complain("build: this is cosmic's own tree (built by bin/zig build boot); " ..
        "it accepts only -o")
    return 2
  end
  local code = require("internal.build.reboot").stale_exit(argv, false, root)
  if code ~= nil then return code end
  local tool, trouble = embed.tree_tool(root, out)
  if tool == nil then
    log:complain("build: " .. trouble)
    return 5
  end
  log:say(tool)
  -- What the running tool carries is what the file holds: the file is the tool that runs.
  local prefix, _ = artifact.trusted_prefix()
  local cores = if prefix ~= nil and artifact.host_only(prefix) then
    " (this host's core only; run bin/zig build boot -Dboot-cores=all to build all cores)" else "" end
  local _, _ = logger.summary("build", tool .. cores .. (if out ~= nil then " and " .. out .. "/cosmic" else "" end) ..
      ", " .. clock.took(started))
  return 0
end

function verb.make(asked: verb.Asked): verb.Made
  local outcome: importer.Outcome = { refused = false }
  local report: embed.Report = { unbuilt = {}, removed = {}, refusal = "" }
  local names, trouble = embed.tree(asked.root, asked.host, narrow.paths(asked.root, asked.under), asked.roots,
    asked.carried, outcome, asked.out, report, asked.arch, asked.stamp)
  -- Refusals are always reported. A failure to read, stage or write exits 5 and outranks them.
  -- [`exit_status.uncompiled`] is only for a run that failed because a file did not compile.
  local refused = report.refusal ~= ""
  if names == nil and report.host_only == true then
    -- Nothing is held here: the build has let go of the tree's lock and its database, and what it compiled is kept
    -- for the run the boot enters.
    local booted = embed.portable.every_core(asked.argv)
    if booted ~= nil then
      log:complain(booted)
      return { code = 3, unbuilt = 0 }
    end
  end
  if names == nil then
    log:complain("build: " .. trouble)
    if refused then log:complain(report.refusal) end
    for _, line in ipairs(report.unbuilt) do
      log:complain(line)
    end
    for _, line in ipairs(report.removed) do
      log:complain(line)
    end
    return { code = if outcome.refused and not refused then exit_status.uncompiled else 5 end, unbuilt = #report.unbuilt }
  end
  if refused then log:complain(report.refusal) end
  for _, line in ipairs(report.unbuilt) do
    log:complain(line)
  end
  for _, line in ipairs(report.removed) do
    log:complain(line)
  end
  return { names = names, code = if refused then exit_status.uncompiled else 0 end, unbuilt = #report.unbuilt }
end

--- Runs `cosmic build [--host] [--roots minimal|mozilla] [-o dir] [--stamp] [path...]` on the tree in the working
--- directory. Writes executables to the build directory's `bin/` (and to `dir` if given). When paths are given,
--- builds only programs whose `main.tl` is under one of them. Prints each written executable on stdout, one path per
--- line, for a caller to run. The summary on stderr lists them again, or explains why nothing was written. A file the
--- checker refuses, including a test, does not block programs that do not depend on it. Those programs are still
--- written, the refusals and unbuilt programs are listed, any earlier executable for an unbuilt program is removed
--- (it would run old code), and the exit status is [`exit_status.uncompiled`]. In cosmic's own tree, prints the tool
--- ([`run_own`]). `asked` is the command line from Flags.dispatch, `at` is the tree's root (defaulting to the working
--- directory), and `carried` is the tool's `built_from` for [`tree.standing`].
local function run(asked: verb_spec.Read, at?: string, carried?: string): integer
  local started = Clock.monotonic_ns()
  local parsed, argv = asked.line, asked.argv
  local arch = parsed.values["--arch"]
  local host = parsed.set["--host"] == true or arch ~= nil
  local unknown = if arch ~= nil then embed.unknown_arch(arch) else nil end
  if unknown ~= nil then
    log:complain("build: " .. unknown)
    return 2
  end
  -- Flags.parse held --roots to its choices.
  local roots = parsed.values["--roots"]
  local root, root_trouble = Fs.absolute(at or ".")
  if root == nil then
    log:complain("build: " .. tostring(root_trouble))
    return 5
  end
  local out: string? = nil
  local given = parsed.values["-o"]
  if given == "" then
    log:complain("build: -o: an empty directory name")
    return 2
  end
  if given ~= nil then
    local directory, directory_trouble = out_directory(root, given)
    if directory == nil then
      log:complain("build: " .. directory_trouble)
      return 2
    end
    out = directory
  end
  local standing, standing_trouble = tree.standing(root, carried)
  if standing == nil then
    log:complain("build: " .. standing_trouble)
    return 5
  end
  if standing.own then return run_own(argv, root, parsed, out, started) end
  -- Read before the build, once for every program: a commit made while it compiles is not the one built.
  local stamp: string? = nil
  if parsed.set["--stamp"] == true then
    local read, stamp_trouble = commit_stamp.read(root, out)
    if read == nil then
      log:complain("build: " .. stamp_trouble)
      return 5
    end
    stamp = read
  end
  local made = verb.make({ argv = argv, root = root, host = host, under = parsed.words, roots = roots, carried = carried,
    out = out, arch = arch, stamp = stamp })
  local names = made.names
  if names == nil then return made.code end
  local outputs: mut {string} = {}
  local bin = build_paths.resolve(root).bin
  for _, name in ipairs(names) do
    log:say(bin .. "/" .. name)
    outputs[#outputs + 1] = bin .. "/" .. name .. (if arch ~= nil then " (" .. arch .. ")" elseif host then " (host)" else "" end) ..
      (if out ~= nil then " and " .. out .. "/" .. name else "" end)
  end
  if made.code ~= 0 then
    -- A failed run has no `build: ` summary ([`cmd/cosmic/verb_spec.tl`]'s `Spec`'s `summarizes_failure`); it says what it wrote.
    log:complain("build: not every file compiled: wrote " .. (if #outputs > 0 then table.concat(outputs, ", ") else "no executable" end) ..
        (if made.unbuilt > 0 then ", and held out " .. plural.count(made.unbuilt, "program") else "" end) ..
        ", " .. clock.took(started))
    return made.code
  end
  local wrote = if #outputs > 0 then table.concat(outputs, ", ") else
    "no executable: no cmd/<name>/main.tl in the tree" end
  local _, _ = logger.summary("build", wrote .. ", " .. clock.took(started))
  return 0
end

verb.run = run

--- The `build` verb as [`cmd/cosmic/verb_list.tl`] lists it.
verb.spec = {
  name = "build",
  guide = "none: builds a program for shipping, which doc/guides/internal/portable-runtime.md covers; the quickstart does not",
  tests = { "internal.build.embed_test", "cmd.cosmic.embed_tool_test", "cmd.cosmic.embed_portable_tool_test" },
  parsed = function(read: verb_spec.Read): integer return run(read) end,
  bare = false,
}

return verb
