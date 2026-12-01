--- The `bom` verb: prints the bill of materials ([`build.bom`]) that the running binary's own database carries.

local Verb = require("cmd.cosmic.help.bom")
local Clock = require("cosmic.clock")
local Flags = require("cosmic.flags")
local Fs = require("cosmic.fs")
local Sqlite = require("cosmic.sqlite")
local Store = require("cosmic.store")
local bom = require("build.bom")
local build_schema = require("build.schema")
local clock = require("build.clock")
local logger = require("build.logger")
local plural = require("build.plural")
local verb_spec = require("cmd.cosmic.verb_spec")
local log = logger.log

local record verb
  --- The verb's registration: see cmd/cosmic/verb_spec.tl.
  spec: verb_spec.Spec
end

--- `cosmic bom [list | licenses | cyclonedx [-o <path>]]`: what the running binary's
--- own database says it is made of. Nothing is built or staged here:
--- [`cmd/cosmic/dispatch.tl`] has a tool older than cosmic's own tree rebuild
--- itself first, since [`build.reboot`] requires [`build.bom`] through
--- [`build.writer`].
local function run(argv: {string}): integer
  local started = Clock.monotonic_ns()
  -- A failure's complaint says why; only a run that passed is summarized.
  local function passed(detail: string): integer
    local _, _ = logger.summary("bom", detail .. ", " .. clock.took(started))
    return 0
  end
  local subcommands = assert(Verb.subcommands, "bom names its subcommands")
  -- No subcommand, or an option first, is `list`: `cosmic bom` alone prints the components.
  local first = argv[2]
  local named = first ~= nil and first:sub(1, 1) ~= "-"
  local command = if named and first ~= nil then first else "list" end
  local label = if named then command .. ": " else "" end
  local described = subcommands[command]
  local usage = "usage: cosmic bom " .. tostring(Verb.usage)
  if described ~= nil and named then
    usage = Flags.usage(described, "cosmic bom " .. command)
  end
  if described == nil then
    log:complain("bom: no such subcommand: " .. command .. "; " .. usage)
    return 2
  end
  local none: {string:boolean | Flags.Option} = {}
  local parsed, parse_trouble = Flags.parse(argv, if named then 3 else 2 end, described.spec or none)
  if parsed == nil then
    log:complain("bom: " .. label .. parse_trouble .. "; " .. usage)
    return 2
  end
  if #parsed.words > 0 then
    log:complain("bom: " .. label .. "takes no words, not " .. parsed.words[1] .. "; " .. usage)
    return 2
  end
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
  local rows, trouble = bom.rows(binary)
  if rows == nil then
    log:complain("bom: " .. trouble)
    return 1
  end
  if command == "licenses" then
    local notices, notice_trouble = bom.notices(binary)
    if notices == nil then
      log:complain("bom: " .. notice_trouble)
      return 1
    end
    log:say(notices)
    return passed(plural.count(#rows, "component"))
  end
  if command == "cyclonedx" then
    local document, encode_trouble = bom.cyclonedx(rows, "cosmic", Store.meta("boot_hash") or "")
    if document == nil then
      log:complain("bom: " .. encode_trouble)
      return 1
    end
    local path = parsed.values["-o"]
    if path == nil or path == "-" then
      log:say(document)
      return passed(plural.count(#rows, "component"))
    end
    local written, write_trouble = Fs.write_output(path, document .. "\n")
    if not written then
      log:complain("bom: " .. path .. ": " .. tostring(write_trouble))
      return 1
    end
    return passed(plural.count(#rows, "component") .. " written to " .. path)
  end
  local lines, lines_trouble = bom.lines(rows)
  if lines == nil then
    log:complain("bom: " .. lines_trouble)
    return 1
  end
  for _, line in ipairs(lines) do
    log:say(line)
  end
  return passed(plural.count(#rows, "component"))
end

--- The `bom` verb as [`cmd/cosmic/verb_list.tl`] lists it. The rows are the
--- running binary's, so in cosmic's own tree a tool older than the tree
--- rebuilds first, as `docs` does.
verb.spec = {
  name = "bom",
  guide = "none: lists the components a binary carries, described by `cosmic help bom`; the quickstart does not cover it",
  tests = { "build.bom_test", "cmd.cosmic.bom_verb_test" },
  run = function(argv: {string}): integer return run(argv) end,
  bare = false,
  takes = "a subcommand, `list` (the default), `licenses` or `cyclonedx [-o <path>]`",
  fresh = true,
  reads = true,
}

return verb
