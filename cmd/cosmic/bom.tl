--- The `bom` verb: prints the bill of materials ([`internal.build.bom`]) that a binary's database carries: the running
--- one's, or a file's.

local Verb = require("cmd.cosmic.help.bom")
local Clock = require("cosmic.clock")
local Defer = require("cosmic.defer")
local Flags = require("cosmic.flags")
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local Sqlite = require("cosmic.sqlite")
local Store = require("cosmic.store")
local artifact = require("internal.build.artifact")
local bare = require("internal.build.bare")
local bom = require("internal.build.bom")
local build_schema = require("internal.build.schema")
local clock = require("internal.build.clock")
local logger = require("internal.build.logger")
local plural = require("internal.build.plural")
local verb_spec = require("cmd.cosmic.verb_spec")
local log = logger.log

local record verb
  --- The verb's registration: see cmd/cosmic/verb_spec.tl.
  spec: verb_spec.Spec
end

--- The options of a command line.
local record Ask
  --- Where `cyclonedx` writes, standard output where nil or "-".
  out: string?
  --- Whether `list` prints a JSON object a line.
  json: boolean
end

--- Prints (or, for `cyclonedx` with a path at `ask.out`, writes) the bill of
--- materials the database `binary` holds: `command` is `list`, `licenses`
--- or `cyclonedx`, and `version` the binary's (its `boot_hash`), which a
--- CycloneDX document names, with `component`, the binary's name. `started` times it.
local function report(binary: build_schema.Build, command: string, ask: Ask, version: string, component: string,
                      started: integer): integer
  local function passed(detail: string): integer
    local _, _ = logger.summary("bom", detail .. ", " .. clock.took(started))
    return 0
  end
  local function lost(why: string): integer
    log:complain("bom: " .. bare.lost(why))
    return bare.undone
  end
  local rows, trouble = bom.rows(binary)
  if rows == nil then
    log:complain("bom: " .. trouble)
    return 5
  end
  if command == "licenses" then
    local notices, notice_trouble = bom.notices(binary)
    if notices == nil then
      log:complain("bom: " .. notice_trouble)
      return 5
    end
    local said, why = log:say(notices)
    if not said then return lost(why) end
    return passed(plural.count(#rows, "component"))
  end
  if command == "cyclonedx" then
    local document, encode_trouble = bom.cyclonedx(rows, component, version)
    if document == nil then
      log:complain("bom: " .. encode_trouble)
      return 5
    end
    local path = ask.out
    if path == nil or path == "-" then
      local said, why = log:say(document)
      if not said then return lost(why) end
      return passed(plural.count(#rows, "component"))
    end
    local written, write_trouble = Fs.write_output(path, document .. "\n")
    if not written then
      log:complain("bom: " .. path .. ": " .. tostring(write_trouble))
      return 5
    end
    return passed(plural.count(#rows, "component") .. " written to " .. path)
  end
  if ask.json then
    local objects, objects_trouble = bom.objects(rows)
    if objects == nil then
      log:complain("bom: " .. objects_trouble)
      return 5
    end
    for _, object in ipairs(objects) do
      local said, why = log:say(Json.encode(object)!)
      if not said then return lost(why) end
    end
    return passed(plural.count(#rows, "component"))
  end
  local lines, lines_trouble = bom.lines(rows)
  if lines == nil then
    log:complain("bom: " .. lines_trouble)
    return 5
  end
  for _, line in ipairs(lines) do
    local said, why = log:say(line)
    if not said then return lost(why) end
  end
  return passed(plural.count(#rows, "component"))
end

--- The bill of materials of the program in the file `path`, "-" for standard input: `command` and `ask` as
--- `report` takes them. Its database is read from a copy in a directory of its own.
local function of_file(path: string, command: string, ask: Ask, started: integer): integer
  local out = ask.out
  local function fail(why: string): integer
    log:complain("bom: " .. why)
    return 5
  end
  if out ~= nil and out ~= "-" and path ~= "-" then
    local read_from, _ = Fs.stat(path)
    local written, _ = Fs.stat(out)
    if read_from ~= nil and written ~= nil and read_from.dev == written.dev and read_from.ino == written.ino then
      return fail(out .. " is the file it reads, which is never written")
    end
  end
  local bytes, read_trouble = Flags.read(path)
  if bytes == nil then
    return fail(tostring(read_trouble) .. Flags.meant(path, { "list", "licenses", "cyclonedx" }))
  end
  local split, trouble = artifact.split(bytes)
  if split == nil then return fail(path .. ": " .. trouble) end
  local dir, dir_trouble = Fs.mkdtemp("cosmic-bom-")
  if dir == nil then return fail(tostring(dir_trouble)) end
  local _ <close> = Defer.new(function() local _, _ = Fs.remove_tree(dir) end)
  local copy = dir .. "/carried.db"
  local wrote, write_trouble = Fs.write(copy, split.database)
  if not wrote then return fail(tostring(write_trouble)) end
  local db, open_trouble = Sqlite.open(copy)
  if db == nil then return fail(path .. ": " .. open_trouble.message) end
  local _ <close> = Defer.new(function() local _, _ = db:close() end)
  local binary, hold_trouble = Sqlite.hold(db, build_schema.Build)
  if binary == nil then
    return fail(path .. ": its database is not of this cosmic's schema, so its bill of materials is not read (" ..
        tostring(hold_trouble) .. ")")
  end
  local version = ""
  local rows, _ = binary:rows("SELECT value FROM meta WHERE key = 'boot_hash'")
  for _, row in ipairs(rows or {}) do
    version = row:text(1)
  end
  return report(binary, command, ask, version, if path == "-" then "program" else Fs.basename(path) end, started)
end

--- `cosmic bom [list | licenses | cyclonedx [-o <path>]] [file]`: what the running binary's
--- own database, or the file's, says it is made of. Nothing is built or staged here:
--- [`cmd/cosmic/dispatch.tl`] has a tool older than cosmic's own tree rebuild
--- itself first, since [`internal.build.reboot`] requires [`internal.build.bom`] through
--- [`internal.build.writer`].
local function run(argv: {string}): integer
  local started = Clock.monotonic_ns()
  local subcommands = assert(Verb.subcommands, "bom names its subcommands")
  -- A first word that names no subcommand is the file `list` reads: `cosmic bom app`.
  local first = argv[2]
  local named = first ~= nil and subcommands[first] ~= nil
  local command = if named and first ~= nil then first else "list" end
  local described = assert(subcommands[command], "a subcommand named is described")
  local label = if named then command .. ": " else "" end
  local refuser = Flags.refuser(Verb, "cosmic bom", function(line: string)
    log:complain("bom: " .. line)
  end)
  local function refuse(why: string): integer
    return refuser(label .. why, if named then command else "" end)
  end
  local none: {string:boolean | Flags.Option} = {}
  local parsed, parse_trouble = Flags.parse(argv, if named then 3 else 2 end, described.spec or none)
  if parsed == nil then return refuse(parse_trouble) end
  for _, word in ipairs(parsed.words) do
    if word == "" then return refuse("an empty word names no file") end
  end
  if #parsed.words > 1 then return refuse("takes one file, not " .. parsed.words[2] .. " too") end
  local file = parsed.words[1]
  if not named and file ~= nil and subcommands[file] ~= nil then
    return refuse("name the command first, as in `cosmic bom " .. file .. "`")
  end
  local ask: Ask = { out = parsed.values["-o"], json = parsed.set["--json"] == true }
  if ask.out == "" then return refuse("-o: an empty file name") end
  if file ~= nil then return of_file(file, command, ask, started) end
  local databases = Store.databases()
  local carried = databases[#databases]
  if carried == nil then
    log:complain("bom: the running artifact has no database")
    return 5
  end
  local binary, hold_trouble = Sqlite.hold(carried, build_schema.Build)
  if binary == nil then
    log:complain("bom: the running artifact's database is not of this code's schema, so its rows are not read; " ..
        "run bin/zig build boot to build the tool again (" .. tostring(hold_trouble) .. ")")
    return 5
  end
  return report(binary, command, ask, Store.meta("boot_hash") or "", "cosmic", started)
end

--- The `bom` verb as [`cmd/cosmic/verb_list.tl`] lists it. With no file the rows are the
--- running binary's, so in cosmic's own tree a tool older than the tree
--- rebuilds first, as `docs` does.
verb.spec = {
  name = "bom",
  guide = "none: lists the components a binary carries, described by `cosmic help bom`; the quickstart does not cover it",
  tests = { "internal.build.bom_test", "cmd.cosmic.bom_verb_test" },
  run = function(argv: {string}): integer return run(argv) end,
  bare = false,
  takes = "a subcommand, `list` (the default), `licenses` or `cyclonedx [-o <path>]`, and the binary to read, this one unless a file is named",
  fresh = true,
  reads = true,
}

return verb
