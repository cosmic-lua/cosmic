--- The running tool's shared-cache maintenance, independent of any project.

local Verb = require("cmd.cosmic.help.cache")
local Flags = require("cosmic.flags")
local Json = require("cosmic.json")
local bare = require("internal.build.bare")
local maintenance = require("internal.build.cache_maintenance")
local verb_spec = require("cmd.cosmic.verb_spec")

local record verb
  mut spec: verb_spec.Spec
  record Io is bare.Io end
end

local standard: verb.Io = { out = bare.out, err = bare.err }

--- Runs the command Flags.dispatch read (`read`), reading and writing through `to`, as [`verb.run`] says.
local function run_read(read: verb_spec.Read, to: verb.Io): integer
  local complain = bare.complainer("cache", to.err)
  local refuser = Flags.refuser(Verb, "cosmic cache", complain)
  local function refuse(why: string): integer return refuser(why, table.unpack(read.path)) end
  local family = read.path[2]
  -- Flags.dispatch runs only `trim compiles` and `trim verdicts`.
  assert(read.path[1] == "trim" and family is maintenance.Family, "cache runs trim compiles or trim verdicts")
  local parsed = read.line
  local paths: mut {string} = {}
  for _, path in ipairs(parsed.words) do
    if path:sub(1, 1) ~= "/" or path:find("\0", 1, true) ~= nil then
      return refuse("cache paths must be absolute and contain no NUL")
    end
    paths[#paths + 1] = path
  end
  if #paths == 0 or (family == "compiles" and #paths ~= 1) then
    return refuse(if family == "compiles" then "compiles takes one path" else "verdicts takes one or more paths" end)
  end
  local whole = parsed.set["--whole"] == true
  local since = parsed.integers["--since-ns"]
  if whole == (since ~= nil) then
    return refuse(if family == "verdicts" then "give --since-ns or --whole" else "give --since-ns" end)
  end
  local restored = parsed.values["--restored"]
  if restored ~= nil and (restored:sub(1, 1) ~= "/" or restored:find("\0", 1, true) ~= nil) then
    return refuse("restored is an absolute snapshot path")
  end
  local options: maintenance.Options = {
    family = family, paths = paths, since_ns = since, whole = whole, restored = restored,
  }
  local result = maintenance.run(options)
  local report, complete = result.report, result.complete
  for _, file in ipairs(report.files) do
    if file.state == "failed" then complain(file.path .. ": " .. file.reason) end
  end
  for _, warning in ipairs(report.warnings) do
    complain(warning)
  end
  local output: string
  if parsed.set["--json"] == true then
    Json.array(report.files)
    Json.array(report.warnings)
    for _, file in ipairs(report.files) do
      Json.array(file.unknown_tables)
      Json.array(file.unstamped_tables)
      Json.array(file.removed_set_aside)
    end
    output = assert(Json.encode(report)) .. "\n" -- checked: not_assignable
  else
    local lines: mut {string} = {}
    for _, file in ipairs(report.files) do
      local line = file.path .. ": " .. file.state
      local kept, removed = file.kept, file.removed
      if kept ~= nil and removed ~= nil then
        line = line .. "; kept " .. tostring(kept) .. ", removed " .. tostring(removed)
      end
      if #file.unknown_tables > 0 then
        line = line .. "; unknown tables kept: " .. table.concat(file.unknown_tables, ", ")
      end
      if #file.removed_set_aside > 0 then
        line = line .. "; retired files removed: " .. table.concat(file.removed_set_aside, ", ")
      end
      lines[#lines + 1] = line
    end
    local digest = report.digest
    if digest ~= nil then lines[#lines + 1] = "digest " .. digest end
    local fresh = report.fresh
    if fresh ~= nil then lines[#lines + 1] = "fresh " .. tostring(fresh) end
    output = table.concat(lines, "\n") .. "\n"
  end
  if not bare.delivered(complain, to.out(output)) then return bare.undone end
  return if complete then bare.ok else bare.failed end
end

--- Runs the explicit operation; neither a cache path nor a cutoff is inferred.
function verb.run(argv: {string}, io?: verb.Io): integer
  local to = io or standard
  return verb_spec.run("cache", Verb, argv, function(read: verb_spec.Read): integer
    return run_read(read, to)
  end,
    function(text: string) local _, _ = to.out(text) end, to.err)
end

--- The `cache` verb as [`cmd/cosmic/verb_list.tl`] lists it.
verb.spec = {
  name = "cache", bare = true,
  run = function(argv: {string}): integer return verb.run(argv) end,
  parsed = function(read: verb_spec.Read): integer return run_read(read, standard) end,
  takes = "trim, compiles or verdicts, and explicit absolute cache paths",
  exits = "`cache` prints maintenance results, or one JSON report, and exits 0 when complete, 1 when incomplete, 2 for an invalid command line, and 5 when its output could not be written.",
  passthrough = "its report is data for CI; exit status says whether maintenance completed (cmd/cosmic/cache_test.tl)",
  guide = "none: shared-cache maintenance for CI, independent of a candidate project",
  tests = { "cmd.cosmic.cache_test", "cmd.cosmic.cache_tool_test" },
}

return verb
