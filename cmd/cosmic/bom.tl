--- The `bom` verb: prints the bill of materials ([`internal.build.bom`]) that the running binary's own database carries.

local Verb = require("cmd.cosmic.help.bom")
local Clock = require("cosmic.clock")
local Flags = require("cosmic.flags")
local Fs = require("cosmic.fs")
local Sqlite = require("cosmic.sqlite")
local Store = require("cosmic.store")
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
  report: function(binary: build_schema.Build, command: string, out: string?, version: string, component: string,
    name: string,
    started: integer): integer
end

--- Prints (or, for `cyclonedx` with a path at `out`, writes) the bill of
--- materials the database `binary` holds: `command` is `list`, `licenses`
--- or `cyclonedx`, and `version` the binary's (its `boot_hash`), which a
--- CycloneDX document names, with `component`, the binary's name. `name` heads its complaints and summary ("bom", or
--- "pack" for [`cmd.cosmic.pack`]'s `--bom`), and `started` times it.
function verb.report(binary: build_schema.Build, command: string, out: string?, version: string, component: string,
                     name: string,
                     started: integer): integer
  local function passed(detail: string): integer
    local _, _ = logger.summary(name, detail .. ", " .. clock.took(started))
    return 0
  end
  local rows, trouble = bom.rows(binary)
  if rows == nil then
    log:complain(name .. ": " .. trouble)
    return 1
  end
  if command == "licenses" then
    local notices, notice_trouble = bom.notices(binary)
    if notices == nil then
      log:complain(name .. ": " .. notice_trouble)
      return 1
    end
    log:say(notices)
    return passed(plural.count(#rows, "component"))
  end
  if command == "cyclonedx" then
    local document, encode_trouble = bom.cyclonedx(rows, component, version)
    if document == nil then
      log:complain(name .. ": " .. encode_trouble)
      return 1
    end
    local path = out
    if path == nil or path == "-" then
      log:say(document)
      return passed(plural.count(#rows, "component"))
    end
    local written, write_trouble = Fs.write_output(path, document .. "\n")
    if not written then
      log:complain(name .. ": " .. path .. ": " .. tostring(write_trouble))
      return 1
    end
    return passed(plural.count(#rows, "component") .. " written to " .. path)
  end
  local lines, lines_trouble = bom.lines(rows)
  if lines == nil then
    log:complain(name .. ": " .. lines_trouble)
    return 1
  end
  for _, line in ipairs(lines) do
    log:say(line)
  end
  return passed(plural.count(#rows, "component"))
end

--- `cosmic bom [list | licenses | cyclonedx [-o <path>]]`: what the running binary's
--- own database says it is made of. Nothing is built or staged here:
--- [`cmd/cosmic/dispatch.tl`] has a tool older than cosmic's own tree rebuild
--- itself first, since [`internal.build.reboot`] requires [`internal.build.bom`] through
--- [`internal.build.writer`].
local function run(argv: {string}): integer
  local started = Clock.monotonic_ns()
  local subcommands = assert(Verb.subcommands, "bom names its subcommands")
  -- No subcommand, or an option first, is `list`: `cosmic bom` alone prints the components.
  local first = argv[2]
  local named = first ~= nil and first:sub(1, 1) ~= "-"
  local command = if named and first ~= nil then first else "list" end
  local label = if named then command .. ": " else "" end
  local described = subcommands[command]
  local refuser = Flags.refuser(Verb, "cosmic bom", function(line: string)
    log:complain("bom: " .. line)
  end)
  local function refuse(why: string): integer
    return refuser(why, if named then command else "" end)
  end
  if described == nil then return refuse("no such subcommand: " .. command) end
  local none: {string:boolean | Flags.Option} = {}
  local parsed, parse_trouble = Flags.parse(argv, if named then 3 else 2 end, described.spec or none)
  if parsed == nil then return refuse(label .. parse_trouble) end
  if #parsed.words > 0 then return refuse(label .. "takes no words, not " .. parsed.words[1]) end
  local databases = Store.databases()
  local carried = databases[#databases]
  if carried == nil then
    log:complain("bom: the running artifact has no database")
    return 1
  end
  local binary, hold_trouble = Sqlite.hold(carried, build_schema.Build)
  if binary == nil then
    log:complain("bom: the running artifact's database is not of this code's schema, so its rows are not read; " ..
        "run bin/zig build boot to build the tool again (" .. tostring(hold_trouble) .. ")")
    return 1
  end
  return verb.report(binary, command, parsed.values["-o"], Store.meta("boot_hash") or "", "cosmic", "bom", started)
end

--- The `bom` verb as [`cmd/cosmic/verb_list.tl`] lists it. The rows are the
--- running binary's, so in cosmic's own tree a tool older than the tree
--- rebuilds first, as `docs` does.
verb.spec = {
  name = "bom",
  guide = "none: lists the components a binary carries, described by `cosmic help bom`; the quickstart does not cover it",
  tests = { "internal.build.bom_test", "cmd.cosmic.bom_verb_test" },
  run = function(argv: {string}): integer return run(argv) end,
  bare = false,
  takes = "a subcommand, `list` (the default), `licenses` or `cyclonedx [-o <path>]`",
  fresh = true,
  reads = true,
}

return verb
