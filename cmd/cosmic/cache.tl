--- `cosmic cache`: the places cosmic keeps what it can make again ([`internal.build.cache_places`]), listed or
--- removed; and `trim`, which CI runs over the cache files it names. It stages and builds nothing.

local Verb = require("cmd.cosmic.help.cache")
local Env = require("cosmic.env")
local Flags = require("cosmic.flags")
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local String = require("cosmic.string")
local bare = require("internal.build.bare")
local cache_places = require("internal.build.cache_places")
local maintenance = require("internal.build.cache_maintenance")
local project_root = require("internal.build.project_root")
local verb_spec = require("cmd.cosmic.verb_spec")

local record verb
  mut spec: verb_spec.Spec
  record Io is bare.Io end
end

local standard: verb.Io = { out = bare.out, err = bare.err }

--- `n` bytes for a person: 16 KiB, 3.2 MiB.
local function shown(n: integer): string
  if n < 1024 * 1024 then return ("%d KiB"):format((n + 1023) // 1024) end
  if n < 1024 * 1024 * 1024 then return ("%.1f MiB"):format(n / (1024 * 1024)) end
  return ("%.1f GiB"):format(n / (1024 * 1024 * 1024))
end

--- The root of the project the working directory is in, as a tree verb finds it; nil and why where it cannot be told.
local function project(complain: function(string)): string?, string
  local from, trouble = Fs.absolute(".")
  if from == nil then return nil, tostring(trouble) end
  local found = project_root.of(from, Env.read("HOME"), Env.read("COSMIC_TREE"))
  if found.refused ~= "" then return nil, found.refused end
  if found.note ~= "" then complain(found.note) end
  return found.root or from, ""
end

--- `cosmic cache`: a line for each place, its size, name and path, and one for each database of the project's.
local function list(root: string, as_json: boolean, to: verb.Io, complain: function(string)): integer
  local lines: mut {string} = {}
  local function line(name: string, path: string, size: integer)
    local text = if as_json
      then Json.encode({ name = name, path = String.as_utf8(path), bytes = size })! .. "\n"
      else ("%10s  %-15s  %s\n"):format(shown(size), name, bare.escape(path)) end
    lines[#lines + 1] = text
  end
  local found = cache_places.list(root)
  for _, place in ipairs(found.places) do
    line(place.name, place.path, cache_places.size(place, root))
    for _, file in ipairs(place.files) do
      local st, _ = Fs.stat(file)
      line(place.name .. "/" .. Fs.basename(file), file, if st ~= nil then st.size else 0 end)
    end
  end
  if found.trouble ~= "" then complain(found.trouble) end
  if not bare.delivered(complain, to.out(table.concat(lines))) then return bare.undone end
  return if found.trouble == "" then bare.ok else bare.undone end
end

--- `cosmic cache clean [name...]`: removes the places `names` name, or with none each that goes by default.
local function clean(root: string, names: {string}, to: verb.Io, complain: function(string)): integer
  local wanted: mut {string:boolean} = {}
  for _, name in ipairs(names) do
    wanted[name] = true
  end
  local found = cache_places.list(root)
  local places = found.places
  if found.trouble ~= "" then
    complain(found.trouble .. "; nothing was removed")
    return bare.undone
  end
  local busy = cache_places.busy()
  if #busy > 0 then
    for _, why in ipairs(busy) do
      complain(why)
    end
    complain("nothing was removed")
    return bare.undone
  end
  local lines: mut {string} = {}
  local going: mut {cache_places.Place} = {}
  -- The project's own directory, the first listed, goes last: this program may be the tool in it.
  for slot = #places, 1, -1 do
    local place = assert(places[slot])
    if wanted[place.name] == true or (#names == 0 and place.rule == "removed") then
      going[#going + 1] = place
    elseif #names == 0 then
      local text = "kept " .. bare.escape(place.path) .. ": " .. place.why .. "\n"
      lines[#lines + 1] = text
    end
  end
  local did = cache_places.clean(going, root)
  for _, path in ipairs(did.removed) do
    local text = "removed " .. bare.escape(path) .. "\n"
    lines[#lines + 1] = text
  end
  for _, why in ipairs(did.troubles) do
    complain(why)
  end
  local code = if #did.troubles == 0 then bare.ok else bare.undone end
  if #lines == 0 and code == bare.ok then lines[1] = "nothing to remove\n" end
  if not bare.delivered(complain, to.out(table.concat(lines))) then return bare.undone end
  return code
end

--- Runs the command Flags.dispatch read (`read`), reading and writing through `to`, as [`verb.run`] says.
local function run_read(read: verb_spec.Read, to: verb.Io): integer
  local complain = bare.complainer("cache", to.err)
  local refuser = Flags.refuser(Verb, "cosmic cache", complain)
  local function refuse(why: string): integer return refuser(why, table.unpack(read.path)) end
  local command = read.path[1]
  if command == "list" or command == "clean" then
    local words = read.line.words
    local known = if command == "list" then { "clean" } else cache_places.names() end
    for _, word in ipairs(words) do
      if word == "" then
        if command == "list" then return refuser("no such command: an empty word names none") end
        return refuse("no such cache: an empty word names none; it takes " .. table.concat(known, ", "))
      end
      if command == "list" then
        if word == "clean" then
          return refuser("name the command first, as in `cosmic cache clean`")
        end
        return refuser("no such command: " .. word .. Flags.meant(word, known))
      end
      if word == "agent" then
        return refuse("`cosmic agent policy clear-home` empties the agent's home")
      end
      if word == "temp-cores" then
        return refuse("temp-cores is in a directory for temporary files; remove the path that `cosmic cache` lists yourself")
      end
      local found = false
      for _, name in ipairs(known) do
        found = found or name == word
      end
      if not found then
        return refuse("no such cache: " .. word .. Flags.meant(word, known) .. "; it takes " .. table.concat(known, ", "))
      end
    end
    local root, trouble = project(complain)
    if root == nil then
      complain(trouble)
      return bare.refused
    end
    if command == "list" then return list(root, read.line.set["--json"] == true, to, complain) end
    return clean(root, words, to, complain)
  end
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
  return if complete then bare.ok else bare.undone end
end

--- Runs the line `argv`. `trim` infers neither a cache path nor a cutoff.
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
  takes = "nothing, or `clean` and the caches to remove",
  exits = "`cache` prints the caches, or what `clean` removed, and nothing after; it exits 0 when it did, 2 when it " ..
    "refuses its command line, and 5 when something that was to go stayed, or its output could not be written.",
  passthrough = "its list is data for a pipe; exit status says whether all that was to go went (cmd/cosmic/cache_test.tl)",
  guide = "none: lists and removes cosmic's own caches, described by `cosmic help cache`",
  tests = { "internal.build.cache_places_test", "cmd.cosmic.cache_test", "cmd.cosmic.cache_tool_test" },
}

return verb
