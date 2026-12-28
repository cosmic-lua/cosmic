--- The `check` verb: reports what [`cmd.cosmic.fix`] would find or change on the same paths without writing anything
--- ([`internal.build.fix`]'s `check`). Also checks standalone files without building a tree.

local Env = require("cosmic.env")
local ErrorRender = require("internal.build.error_render")
local Flags = require("cosmic.flags")
local Fs = require("cosmic.fs")
local clock = require("internal.build.clock")
local Clock = require("cosmic.clock")
local docs = require("internal.build.docs")
local docs_verb = require("cmd.cosmic.docs")
local fix = require("internal.build.fix")
local identity = require("internal.build.identity")
local String = require("cosmic.string")
local log = require("internal.build.logger").log
local narrow = require("internal.build.narrow")
local plural = require("internal.build.plural")
local project_root = require("internal.build.project_root")
local standalone = require("internal.build.standalone")
local tree = require("internal.build.tree")
local trusted = require("internal.build.trusted")
local verb_spec = require("cmd.cosmic.verb_spec")
local voice = require("internal.build.fix_voice")

local record verb
  --- The verb's registration: see cmd/cosmic/verb_spec.tl.
  spec: verb_spec.Spec
end

--- Returns true when `files` can be checked standalone without an option asking for it. This holds when the working
--- directory is neither an established build tree nor cosmic's own tree, `COSMIC_TREE` names no tree, and each entry
--- is a Teal file that runs alone ([`standalone.runs_alone`]). Links are not checked, since a link names what a tree
--- holds. Any other command builds the working directory's tree.
local function stand_alone(files: {string}): boolean
  if #files == 0 or (Env.get("COSMIC_TREE") or "") ~= "" then return false end
  local here, _ = Fs.absolute(".")
  if here == nil or project_root.established(here) then return false end
  for _, file in ipairs(files) do
    if file:sub(-3) ~= ".tl" or file:sub(-5) == ".d.tl" then return false end
    local path, _ = Fs.absolute(file)
    local status, _ = Fs.status(file)
    if path == nil or status == nil or not status.exists or status.is_dir then return false end
    -- A static asset is no source of the project, and `cosmic fix` writes none.
    if String.starts_with(path, here .. "/") and identity.is_static(path:sub(#here + 2)) then
      return false
    end
    local source, _ = Fs.read(file)
    if source == nil or not standalone.runs_alone(path, source) then return false end
  end
  local standing, _ = tree.standing(here)
  return standing ~= nil and not standing.own
end

--- Checks each file in `files` against this binary's standard library alone, and checks its layout when `layout` is
--- true. Builds and writes nothing except the compiled-file cache ([`standalone.code`]). Returns the exit code.
local function check_alone(files: {string}, layout: boolean): integer
  local started = Clock.monotonic_ns()
  voice.verb = "check"
  local function read(named: string): string?
    local text, _ = Fs.read(named)
    return text
  end
  local refused, unlaid = 0, 0
  local unread = false
  local errors, mended = 0, 0
  local mending: mut {string} = {}
  local counted: mut {string: boolean} = {}
  for _, file in ipairs(files) do
    local source, trouble = Fs.read(file)
    local why = ""
    if source == nil then
      why = tostring(trouble)
      unread = true
    else
      local refusal = standalone.refusal(file, source)
      why = refusal.why
      -- A file named twice is refused twice, and its errors are counted once.
      errors = errors + (if counted[file] == true then 0 else refusal.errors end)
      local mends = refusal.mended
      if refusal.syntax > 0 and fix.mends_syntax(file, source) then
        mends = mends + refusal.syntax
      end
      if mends > 0 and counted[file] ~= true then
        mending[#mending + 1] = if file:find("[^%w_./-]") == nil then file else "'" .. file:gsub("'", "'\\''") .. "'" end
        mended = mended + mends
      end
      counted[file] = true
    end
    if why ~= "" then
      refused = refused + 1
      voice.say("FAIL  " .. ErrorRender.annotated(why, read))
    end
    if source ~= nil and layout then
      local laid = fix.format_text(source, file)
      local text = laid.text
      if text == nil and why == "" then
        refused = refused + 1
        voice.say("FAIL  " .. laid.why)
      elseif text ~= nil and text ~= source then
        unlaid = unlaid + 1
        voice.say("FAIL  " .. (if why ~= "" then fix.unlaid_and_refused(file) else
          "not laid out  " .. file .. "\n" .. fix.layout_diff(file, source, text) end))
      end
    end
  end
  local said: mut {string} = {}
  if refused > 0 then
    said[#said + 1] = tostring(refused) .. " of " .. plural.count(#files, "file") .. " refused"
  end
  if mended > 0 then
    said[#said + 1] = "`cosmic fix " .. table.concat(mending, " ") .. "` mends " ..
      (if mended < errors then tostring(mended) .. " of these " .. plural.count(errors, "error")
        elseif errors == 1 then "this error" else "these " .. tostring(errors) .. " errors" end)
  end
  if unlaid > 0 then
    said[#said + 1] = plural.count(unlaid, "Teal file") .. (if unlaid == 1 then " is" else " are" end) ..
      " not laid out (`cosmic fix <paths>` lays them out)"
  end
  if #said == 0 then
    said[1] = plural.count(#files, "Teal file") .. " checked alone (" ..
      (if layout then "types and layout, no links" else "types only" end) .. "), 0 to fix"
  end
  voice.summary(table.concat(said, ", ") .. ", " .. clock.took(started))
  -- A file that could not be read leaves no verdict.
  return if unread then Flags.UNDONE elseif refused + unlaid > 0 then Flags.FAILED else 0 end
end

--- `cosmic check --trusted <path>...`: what the checker takes on trust in `files` and all they require
--- ([`internal.build.trusted`]), a line each on stdout, then a summary. Returns the exit code.
local function list_trusted(argv: {string}, files: {string}): integer
  local exit = require("internal.build.reboot").stale_exit(argv, true)
  if exit ~= nil then return exit end
  local built, build_trouble = require("internal.build.rebuild").here_built("check")
  local started = Clock.monotonic_ns()
  local databases = docs.databases()
  if #databases.opened == 0 then
    voice.complain("--trusted reads the build of the tree, and there is none" .. (if build_trouble == "" then "" else ": " .. build_trouble end))
    return Flags.UNDONE
  end
  local stale = docs_verb.stale_note("check", built, build_trouble, databases)
  local root, root_trouble = Fs.absolute(".")
  if root == nil then
    voice.complain(tostring(root_trouble))
    return Flags.UNDONE
  end
  local standing, standing_trouble = tree.standing(root)
  if standing == nil then
    voice.complain(standing_trouble)
    return Flags.UNDONE
  end
  local sources: mut {trusted.Source} = {}
  for i, handle in ipairs(databases.handles) do
    sources[i] = { handle = handle, marked = standing.own or databases.public[i] == true }
  end
  local reach, trouble = trusted.reach(sources, narrow.paths(root, files))
  if reach == nil then
    voice.complain(trouble .. (if stale == "" then "" else ", " .. stale end))
    return Flags.UNDONE
  end
  local bindings: mut {string: boolean} = {}
  local binding_count, whole = 0, 0
  for _, one in ipairs(reach.declared) do
    if bindings[one.module] ~= true then
      bindings[one.module] = true
      binding_count = binding_count + 1
    end
    if one.symbol == "" then whole = whole + 1 end
    local at = if one.file == "" then "" else one.file .. (if one.line == 0 then "" else ":" .. tostring(one.line) end) .. ": " end
    local used = if one.symbol == "" then " (the module, required by " .. one.first .. ")"
      else " " .. one.symbol .. " (" .. plural.count(one.uses, "line") .. ", first " .. one.first .. ")" end
    log:say(at .. one.module .. used)
  end
  local held, casts = 0, 0
  for _, one in ipairs(reach.held) do
    held = held + one.count
    if one.code == "cast_refused" then casts = casts + one.count end
    log:say(one.file .. ":" .. tostring(one.line) .. ": marker " .. one.stage .. " " .. one.code ..
        (if one.count == 1 then "" else "*" .. tostring(one.count) end))
  end
  voice.summary(plural.count(reach.modules, "module") .. " read: " .. plural.count(#reach.declared - whole, "declaration") ..
      " of " .. plural.count(binding_count, "C module") .. " (" .. tostring(whole) .. " in whole)" .. ", " .. plural.count(held, "marked finding") .. " (" ..
      plural.count(casts, "cast") .. ") and the declarations of Lua's library" ..
      (if stale == "" then "" else ", " .. stale end) .. ", " .. clock.took(started))
  return 0
end

--- Runs the `cosmic check` line read.
local function run(read: verb_spec.Read): integer
  voice.verb = "check"
  local parsed = read.line
  local files = parsed.words
  for _, file in ipairs(files) do
    if file == "" then
      voice.complain("an empty file name")
      return 2
    end
  end
  if parsed.set["--trusted"] == true then
    if #files == 0 or parsed.set["--changed"] == true or parsed.set["--standalone"] == true then
      voice.complain("--trusted takes the files to read, `cosmic check --trusted <file.tl>...`, and no other option")
      return Flags.REFUSED
    end
    return list_trusted(read.argv, files)
  end
  if parsed.set["--standalone"] == true then
    if #files == 0 or parsed.set["--changed"] == true then
      voice.complain("--standalone takes the files to check, `cosmic check --standalone <file.tl>...`, and no --changed")
      return 2
    end
    return check_alone(files, false)
  end
  if parsed.set["--changed"] ~= true and stand_alone(files) then return check_alone(files, true) end
  return fix.check({ argv = read.argv, paths = files, changed = parsed.set["--changed"] == true })
end

--- The `check` verb as [`cmd/cosmic/verb_list.tl`] lists it.
verb.spec = {
  name = "check",
  summarizes_failure = true,
  guide = "none: a tree-maintenance verb, described by `cosmic help check`; the quickstart does not cover checking a tree",
  tests = { "cmd.cosmic.check_tool_test", "internal.build.fix.fix_test" },
  parsed = run,
  bare = false,
}

return verb
