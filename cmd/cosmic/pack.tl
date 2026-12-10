--- `cosmic pack`: shows the launcher and cores a binary carries, or writes
--- a copy that carries other parts ([`cmd.cosmic.help.pack`]).
---
--- The layouts are [`build.artifact`]'s: a portable program (launcher,
--- stored cores, manifest, database, trailer) and a host program (one raw
--- core at offset 0, then the database). A host program `pack` writes keeps
--- the portable prefix too, less its own core's stored range
--- ([`artifact.host_of`]), so `--with launcher` can lay the portable
--- program out again ([`artifact.portable_of`]). Choosing cores goes
--- through the same two steps: the cores left out become placeholders
--- ([`artifact.placeholder`]).

local Verb = require("cmd.cosmic.help.pack")
local Clock = require("cosmic.clock")
local Flags = require("cosmic.flags")
local Fs = require("cosmic.fs")
local Proc = require("cosmic.proc")
local Defer = require("cosmic.defer")
local Sqlite = require("cosmic.sqlite")
local artifact = require("build.artifact")
local bom_verb = require("cmd.cosmic.bom")
local build_schema = require("build.schema")
local embed = require("build.embed")
local refresh = require("cmd.cosmic.refresh")
local type raw_store = require("cosmic.internal.store")
local clock = require("build.clock")
local plural = require("build.plural")
local logger = require("build.logger")
local log = logger.log
local verb_spec = require("cmd.cosmic.verb_spec")

local record pack
  --- The verb's registration: see cmd/cosmic/verb_spec.tl.
  mut spec: verb_spec.Spec

  --- What [`pack.repack`] wrote.
  record Written
    --- The new binary.
    bytes: string
    --- A line for a person: what changed.
    said: string
  end
end

local decode, compress = embed.zstd_expand, embed.zstd_frame

--- `n` bytes for a person: 16 KiB, 3.2 MiB.
local function size(n: integer): string
  if n < 1024 * 1024 then return string.format("%d KiB", (n + 1023) // 1024) end
  return string.format("%.1f MiB", n / (1024 * 1024))
end

--- The lines `cosmic pack <file>` prints for `bytes`.
function pack.describe(bytes: string): {string}?, string
  local parts, trouble = artifact.parts(bytes)
  if parts == nil then return nil, trouble end
  local lines: mut {string} = {}
  for _, part in ipairs(parts) do
    lines[#lines + 1] = string.format("%-14s %-12s %s", part.name, part.state, size(part.size))
  end
  return lines, ""
end

--- The words of a comma list.
local function split_list(text?: string): {string}
  local out: mut {string} = {}
  if text == nil then return out end
  for word in text:gmatch("[^,%s]+") do
    out[#out + 1] = word
  end
  return out
end

--- What is wrong with `with`, `without` and `arch` whatever the file is, or "".
local function choice_trouble(with: {string}, without: {string}, arch?: string): string
  local named: mut {string:boolean} = {}
  for _, name in ipairs(with) do
    if name ~= "launcher" then
      return "--with takes launcher alone: a core left out has no bytes to come back from"
    end
    named[name] = true
  end
  for _, name in ipairs(without) do
    if named[name] == true then return name .. " is both in --with and --without" end
  end
  if arch ~= nil and named["launcher"] == true then
    return "--arch names the core a host program runs, and this copy keeps its launcher"
  end
  return ""
end

--- `bytes` with the parts of `with` added and those of `without` left out
--- ([`cmd.cosmic.help.pack`]). A host program written from a portable one
--- runs the core of `arch`, else of `here` (this cosmic's system); one
--- written from a host program runs that program's own core unless `arch`
--- names another.
function pack.repack(bytes: string, with: {string}, without: {string}, here: string?,
                     arch?: string): pack.Written?, string
  local parts, trouble = artifact.parts(bytes)
  if parts == nil then return nil, trouble end
  -- What the file carries now, by name, and what it can carry.
  local known: mut {string:boolean} = {}
  local present: mut {string:boolean} = {}
  local systems: mut {string} = {}
  local portable = false
  local own: string? = nil
  for _, part in ipairs(parts) do
    known[part.name] = true
    if part.name == "launcher" then
      portable = part.state == "runs"
    else
      systems[#systems + 1] = part.name
      if part.state ~= "placeholder" then present[part.name] = true end
      if part.state == "runs" then own = part.name end
    end
  end
  if known["launcher"] ~= true then
    return nil, "it is a host program that keeps no launcher (as `cosmic build --host` writes), so it has no parts to change"
  end
  local choice = choice_trouble(with, without, arch)
  if choice ~= "" then return nil, choice end
  local want: mut {string:boolean} = {}
  for name in pairs(present) do
    want[name] = true
  end
  want["launcher"] = portable
  for _, name in ipairs(with) do
    want[name] = true
  end
  for _, name in ipairs(without) do
    if known[name] ~= true then
      return nil, "no part " .. name .. "; it has launcher, " .. table.concat(systems, ", ")
    end
    want[name] = false
  end
  if arch ~= nil and want["launcher"] == true then
    return nil, "--arch names the core a host program runs, and this copy keeps its launcher"
  end
  local cores: mut {string} = {}
  local same = true
  for _, name in ipairs(systems) do
    if want[name] == true then cores[#cores + 1] = name end
    if (want[name] == true) ~= (present[name] == true) then same = false end
  end
  if #cores == 0 then return nil, "it would carry no core" end
  local system = arch or (if portable then here else own end)
  if not portable and want["launcher"] ~= true and same and system == own then
    return { bytes = bytes, said = "a copy, unchanged" }, ""
  end

  -- The portable program, with the cores chosen.
  local program = bytes
  local identical = false
  if not portable or not same then
    local source = bytes
    if portable then
      -- Through a host program of the first core kept: portable_of chooses cores.
      local host, host_trouble = artifact.host_of(bytes, cores[1], decode)
      if host == nil then return nil, host_trouble end
      source = host
    end
    local made, made_trouble = artifact.portable_of(source, compress, if same then nil else cores end)
    if made == nil then return nil, made_trouble end
    program = made.bytes
    identical = made.identical
  end
  if want["launcher"] == true then
    local said: string
    if portable and same then
      said = "a copy, unchanged"
    elseif portable then
      said = "a portable program with " .. table.concat(cores, ", ")
    elseif identical then
      said = "the portable program it was made from, byte for byte"
    elseif same then
      said = "a portable program of the same cores; this cosmic compressed the host core to other bytes"
    else
      said = "a portable program with " .. table.concat(cores, ", ")
    end
    return { bytes = program, said = said }, ""
  end
  if system == nil then
    return nil, "cannot tell which system this is; name one with --arch"
  end
  if want[system] ~= true then
    return nil, "the host program's core would be " .. system .. ", which it leaves out; name another with --arch"
  end
  local host, host_trouble = artifact.host_of(program, system, decode)
  if host == nil then return nil, host_trouble end
  local more = if #cores > 1 then " and " .. plural.count(#cores - 1, "more core") else "" end
  return { bytes = host, said = "a host program for " .. system .. " that keeps the launcher" .. more }, ""
end

--- The system this cosmic runs on, by its own core's identity, as the
--- launcher of the portable program `bytes` names it; nil for a host
--- program, or where its launcher has no arm for this core.
local function here_in(bytes: string): string?
  local core, _ = artifact.trusted_core()
  if core == nil then return nil end
  return artifact.system_of(bytes, core.target_id, core.configuration_id)
end

--- The bill of materials ([`cmd.cosmic.bom`]'s `report`) of the database
--- `bytes` carries, read from a copy in a directory of its own.
local function bill(bytes: string, component: string, command: string, out: string?, started: integer): integer
  local split, trouble = artifact.split(bytes)
  if split == nil then
    log:complain("pack: " .. trouble)
    return 1
  end
  local dir, dir_trouble = Fs.mkdtemp("cosmic-pack-")
  if dir == nil then
    log:complain("pack: " .. tostring(dir_trouble))
    return 1
  end
  local _ <close> = Defer.new(function() local _, _ = Fs.remove_tree(dir) end)
  local copy = dir .. "/carried.db"
  local wrote, write_trouble = Fs.write(copy, split.database)
  if not wrote then
    log:complain("pack: " .. tostring(write_trouble))
    return 1
  end
  local db, open_trouble = Sqlite.open(copy)
  if db == nil then
    log:complain("pack: " .. tostring(open_trouble))
    return 1
  end
  local _ <close> = Defer.new(function() local _, _ = db:close() end)
  local binary, hold_trouble = Sqlite.hold(db, build_schema.Build)
  if binary == nil then
    log:complain("pack: its database is not of this cosmic's schema, so its bill of materials is not read (" ..
        tostring(hold_trouble) .. ")")
    return 1
  end
  local version = ""
  local rows, _ = binary:rows("SELECT value FROM meta WHERE key = 'boot_hash'")
  for _, row in ipairs(rows or {}) do
    version = row:text(1)
  end
  return bom_verb.report(binary, command, out, version, component, "pack", started)
end

--- The datasets `--refresh` names ("all", or a comma list), and the files
--- the dataset options give, as [`refresh.binary`] takes them; nil and why
--- for a name it has no dataset of.
local record Refreshing
  chosen: {refresh.Dataset}
  sources: {string:string}
  every: boolean
  --- A dataset read from standard input, kept in a file of its own until the run ends.
  spool: Flags.Spool?
end

local function refreshing(values: {string:string}): Refreshing?, string
  local by_name: mut {string:refresh.Dataset} = {}
  for _, dataset in ipairs(refresh.datasets) do
    by_name[dataset.name] = dataset
  end
  local wanted: mut {string:boolean} = {}
  local sources: mut {string:string} = {}
  local named = values["--refresh"]
  local every = named == "all"
  if named ~= nil and not every then
    for _, word in ipairs(split_list(named)) do
      if by_name[word] == nil then return nil, "no such dataset: " .. word end
      wanted[word] = true
    end
  end
  local spool: Flags.Spool? = nil
  for _, dataset in ipairs(refresh.datasets) do
    local given = values["--" .. dataset.name]
    if given == "-" then
      local read, read_why = Flags.read("-")
      if read == nil then return nil, "--" .. dataset.name .. ": " .. read_why end
      local spooled, spool_why = Flags.spool(read, dataset.name)
      if spooled == nil then return nil, "--" .. dataset.name .. ": " .. spool_why end
      spool = spooled
      given = spooled.path
    end
    if given ~= nil then
      local path, trouble = Fs.absolute(given)
      if path == nil then return nil, tostring(trouble) end
      sources[dataset.name] = path
      wanted[dataset.name] = true
    end
  end
  if named == nil and next(wanted) == nil then return nil, "" end
  local chosen: mut {refresh.Dataset} = {}
  for _, dataset in ipairs(refresh.datasets) do
    if every or wanted[dataset.name] == true then chosen[#chosen + 1] = dataset end
  end
  return { chosen = chosen, sources = sources, every = every, spool = spool }, ""
end

--- Runs the line `parsed` that [`Flags.dispatch`] read, or that the verb's `run` parsed.
local function run_parsed(parsed: Flags.Parsed): integer
  local started = Clock.monotonic_ns()
  local refuse = Flags.refuser(Verb, "cosmic pack", function(line: string)
    log:complain("pack: " .. line)
  end)
  local function fail(why: string): integer
    log:complain("pack: " .. why)
    return 1
  end
  if #parsed.words > 1 then return refuse("it takes one file") end
  local out = parsed.values["-o"]
  local with = split_list(parsed.values["--with"])
  local without = split_list(parsed.values["--without"])
  local arch = parsed.values["--arch"]
  local rebase = parsed.set["--rebase"] == true
  local bom_command = parsed.values["--bom"]
  local one_read = Flags.one_stdin(parsed.values, { "--cacert", "--onecrl", "--tzdata" })
  if one_read ~= "" then return refuse(one_read) end
  if parsed.words[1] == "-" then
    for _, name in ipairs({ "--cacert", "--onecrl", "--tzdata" }) do
      if parsed.values[name] == "-" then
        return refuse("the file and " .. name .. " cannot both be standard input")
      end
    end
  end
  local choice = choice_trouble(with, without, arch)
  if choice ~= "" then return refuse(choice) end
  local refreshes = parsed.values["--refresh"] ~= nil
  for _, dataset in ipairs(refresh.datasets) do
    if parsed.values["--" .. dataset.name] ~= nil then refreshes = true end
  end
  local changes = #with > 0 or #without > 0 or arch ~= nil or rebase or refreshes
  if bom_command ~= nil then
    if bom_command ~= "list" and bom_command ~= "licenses" and bom_command ~= "cyclonedx" then
      return refuse("--bom takes list, licenses or cyclonedx, not " .. bom_command)
    end
    if changes then return refuse("--bom shows a binary; it changes nothing") end
    if out ~= nil and bom_command ~= "cyclonedx" then
      return refuse("-o with --bom writes a CycloneDX document")
    end
  elseif out == nil and changes then
    return refuse("--with, --without, --arch, --rebase and --refresh change a copy, which -o names")
  end
  -- Read after every flag is checked: a dataset may come from standard input.
  local wants, wants_trouble = refreshing(parsed.values)
  local _ <close> = Defer.new(function()
    local spool = if wants ~= nil then wants.spool else nil end
    if spool ~= nil then spool:close() end
  end)
  if wants == nil and wants_trouble ~= "" then return refuse(wants_trouble) end
  -- The running binary is the file startup retained a descriptor on, where one is.
  local path = parsed.words[1]
  local bytes: string
  local held: raw_store.ArtifactFile? = nil
  if path == nil then
    local running, trouble = Proc.executable()
    if running == nil then return fail(tostring(trouble)) end
    path = running
    local file, _ = artifact.trusted_file(true)
    held = file
  end
  local file = held
  if file ~= nil then
    bytes = file.bytes
  else
    local read, read_trouble = Flags.read(path)
    if read == nil then return fail(read_trouble) end
    bytes = read
  end
  if out ~= nil and out ~= "-" and path ~= "-" and refresh.same_file(path, out) then
    return fail(out .. " is the file it reads, which is never written")
  end
  if bom_command ~= nil then
    local component = if path == "-" then "program" else (path:match("([^/]+)$") or path) end
    return bill(bytes, component, bom_command, out, started)
  end
  if out == nil then
    local lines, trouble = pack.describe(bytes)
    if lines == nil then return fail(path .. ": " .. trouble) end
    for _, line in ipairs(lines) do
      log:say(line)
    end
    local _, _ = logger.summary("pack", plural.count(#lines, "part") .. " of " .. path .. ", " .. clock.took(started))
    return 0
  end
  local said: mut {string} = {}
  -- Newer data first: refresh.binary reads a path and writes one, so a
  -- binary from standard input, or one going to standard output, goes
  -- through a directory of its own.
  local refreshed_with = wants
  if refreshed_with ~= nil then
    local dir, dir_trouble = Fs.mkdtemp("cosmic-pack-")
    if dir == nil then return fail(tostring(dir_trouble)) end
    local _ <close> = Defer.new(function() local _, _ = Fs.remove_tree(dir) end)
    local source = path
    if path == "-" then
      source = dir .. "/in"
      local wrote, write_trouble = Fs.write(source, bytes, 0x1ed)
      if not wrote then return fail(tostring(write_trouble)) end
    end
    local target = dir .. "/out"
    local lines, trouble = refresh.binary(source, target, refreshed_with.chosen, refreshed_with.sources,
      refreshed_with.every, held)
    if lines == nil then return fail(trouble) end
    -- Standard output holds the binary where -o is "-".
    for _, line in ipairs(lines) do
      if out == "-" then
        local _, _ = Fs.put(Fs.stderr, line .. "\n")
      else
        log:say(line)
      end
    end
    local read, read_trouble = Fs.read(target)
    if read == nil then return fail(tostring(read_trouble)) end
    bytes = read
    said[#said + 1] = "newer data"
  end
  -- This cosmic's launcher and cores, with the file's database.
  if rebase then
    local split, split_trouble = artifact.split(bytes)
    if split == nil then return fail(path .. ": " .. split_trouble) end
    local found, found_trouble = embed.portable.prefix()
    local prefix, _ = embed.portable_prefix(found, found_trouble)
    local leaves_launcher = false
    for _, name in ipairs(without) do
      if name == "launcher" then leaves_launcher = true end
    end
    if found ~= nil and prefix == nil then
      -- Booted for its host alone: a host program of it runs that core,
      -- and keeps the rest (placeholders) as any host program pack writes.
      if not leaves_launcher then
        return fail("this cosmic was booted for its host alone, so a portable copy would run nowhere else; " ..
            "add --without launcher, or run bin/zig build boot -Dboot-cores=all, which carries every core")
      end
      prefix = found
    end
    if prefix ~= nil then
      local program, program_trouble = artifact.program(prefix, split.database)
      if program == nil then return fail(program_trouble) end
      bytes = program
    else
      -- A host program that keeps no prefix has its own core alone to give.
      local core, core_trouble = artifact.trusted_core()
      if core == nil then return fail(core_trouble) end
      if arch ~= nil or #with > 0 or #without ~= 1 or without[1] ~= "launcher" then
        return fail("this cosmic carries its own core alone, so --rebase makes only a host program of it " ..
            "(--without launcher)")
      end
      local program, program_trouble = artifact.host_program(core, split.database)
      if program == nil then return fail(program_trouble) end
      bytes = program
      with, without = {}, {}
    end
    said[#said + 1] = "this cosmic's launcher and cores"
  end
  if #with > 0 or #without > 0 or arch ~= nil then
    local written, trouble = pack.repack(bytes, with, without, here_in(bytes), arch)
    if written == nil then return fail(path .. ": " .. trouble) end
    bytes = written.bytes
    said[#said + 1] = written.said
  end
  local ok, write_trouble = Flags.write(out, bytes, 0x1ed)
  if not ok then return fail(write_trouble) end
  if out ~= "-" then log:say(out) end
  local _, _ = logger.summary("pack", "wrote " .. (if #said > 0 then table.concat(said, "; ") else "a copy" end) ..
      ", " .. clock.took(started))
  return 0
end

--- `cosmic pack`'s command line `argv`, `pack` at slot 1: parses it, then runs it as [`run_parsed`] does.
local function run(argv: {string}): integer
  local parsed, trouble = Flags.parse(argv, 2, assert(Verb.spec))
  if parsed == nil then
    return Flags.refuser(Verb, "cosmic pack", function(line: string)
      log:complain("pack: " .. line)
    end)(trouble)
  end
  return run_parsed(parsed)
end

pack.spec = {
  name = "pack",
  guide = "none: changes the form of a built binary, which `cosmic help pack` describes",
  tests = { "cmd.cosmic.pack_test" },
  run = function(argv: {string}): integer return run(argv) end,
  parsed = function(line: Flags.Parsed): integer return run_parsed(line) end,
  bare = false,
  takes = "a file",
}

return pack
