--- `cosmic pack`: shows the launcher and cores a binary carries, or writes
--- a copy that carries other parts ([`cmd.cosmic.help.pack`]).
---
--- The layouts are [`internal.build.artifact`]'s: a portable program (launcher,
--- stored cores, manifest, database, digest, trailer) and a host program (one raw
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
local Hash = require("cosmic.hash")
local Html = require("cosmic.html")
local Json = require("cosmic.json")
local Proc = require("cosmic.proc")
local Defer = require("cosmic.defer")
local artifact = require("internal.build.artifact")
local embed = require("internal.build.embed")
local PageParts = require("internal.build.page_parts")
local refresh = require("cmd.cosmic.refresh")
local type raw_store = require("internal.cosmic.store")
local clock = require("internal.build.clock")
local Array = require("cosmic.array")
local Store = require("cosmic.store")
local String = require("cosmic.string")
local plural = require("lang.plural")
local logger = require("internal.build.logger")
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

--- Returns the lines `cosmic pack <file>` prints for `bytes`.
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

--- Returns what is wrong with `with`, `without` and `arch` regardless of the file, or "".
local function choice_trouble(with: {string}, without: {string}, arch?: string): string
  local named: mut {string:boolean} = {}
  for _, name in ipairs(with) do
    if name ~= "launcher" then
      return "--with takes only launcher: a removed core has no bytes to restore"
    end
    named[name] = true
  end
  for _, name in ipairs(without) do
    if named[name] == true then return name .. " is in both --with and --without" end
  end
  if arch ~= nil and named["launcher"] == true then
    return "--arch names the core a host program runs, and this copy keeps its launcher"
  end
  return ""
end

--- Returns `bytes` with the parts of `with` added and those of `without` left out ([`cmd.cosmic.help.pack`]). A host
--- program written from a portable program runs the core of `arch`, or of `here` (this cosmic's system) if `arch` is
--- nil. A host program written from a host program runs that program's own core unless `arch` names another.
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
  local wasm = arch == artifact.wasm_system
  if wasm and want[artifact.wasm_system] ~= true then
    return nil, "it carries no core for wasm; add --rebase to take this cosmic's"
  end
  if #cores == 0 or (#cores == 1 and cores[1] == artifact.wasm_system and not wasm) then
    return nil, "it would carry no core that a system runs"
  end
  -- A wasm program keeps no other core, so leaving one out changes nothing.
  if wasm then same = true end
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
      -- Convert through a host program of the first kept core because portable_of chooses the cores.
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
  if wasm then
    return { bytes = host, said = "a wasm program, which keeps no launcher and no other core" }, ""
  end
  local more = if #cores > 1 then " and " .. plural.count(#cores - 1, "more core") else "" end
  return { bytes = host, said = "a host program for " .. system .. " that keeps the launcher" .. more }, ""
end

--- The scripts this cosmic carries to run a wasm program in a page.
local SCRIPTS <const>: {string} = { "host.mjs", "keys.mjs", "passkey.mjs", "worker_http.mjs" }

--- Returns the file `path` that this cosmic carries for a page, or nil and an error.
local function carried(path: string): string?, string
  local databases = Store.databases()
  local rows, why = Array.at(databases, #databases):rows("SELECT data FROM payload WHERE program = 'cosmic' AND path = ?1",
    { { text = path } })
  if rows == nil then return nil, tostring(why) end
  local row = rows[1]
  if row == nil then return nil, "this cosmic carries no " .. path end
  return row:bytes(1), ""
end

--- The files of an app's folder that its list leaves out.
local UNLISTED <const>: {string:boolean} = {
  ["files.json"] = true, ["offline.js"] = true, ["launcher.bin"] = true,
  ["_headers"] = true, ["_redirects"] = true, ["_routes.json"] = true, ["_worker.js"] = true,
}

--- Adds to `dir`, which holds a page, what makes it an app named `name` that starts without a network
--- (core/wasm/app/offline.js): the files it starts from where it has none, the service worker, and the list of all
--- files there except those of `online`, files and folders of `dir`. Returns how many files the list has, or nil and an
--- error.
local function make_app(dir: string, name: string, online: {string}): integer?, string
  local files: mut {string:string} = {}
  local starters: mut {string} = { "index.html", "worker.js" }
  -- A manifest of the site's own names its own icons.
  if not Fs.status(dir .. "/app.webmanifest")!.exists then
    starters[#starters + 1] = "icon.svg"
    files["app.webmanifest"] = Json.encode({ name = name, id = "./", start_url = "./", scope = "./", display = "standalone",
      icons = { { src = "icon.svg", sizes = "any", type = "image/svg+xml" } } })! .. "\n"
  end
  for _, starter in ipairs(starters) do
    local data, why = carried("page/" .. starter)
    if data == nil then return nil, why end
    files[starter] = data
  end
  local titled = (files["index.html"] or ""):gsub("@NAME@", { ["@NAME@"] = Html.raw(Html.escape(name)) })
  files["index.html"] = titled
  for path, data in pairs(files) do
    if not Fs.status(dir .. "/" .. path)!.exists then
      local wrote, why = Fs.write(dir .. "/" .. path, data)
      if wrote == nil then return nil, tostring(why) end
    end
  end
  local offline, none = carried("page/offline.js")
  if offline == nil then return nil, none end
  local wrote, unwritten = Fs.write(dir .. "/offline.js", offline)
  if wrote == nil then return nil, tostring(unwritten) end
  local left_out: mut {string:boolean} = {}
  for _, path in ipairs(online) do
    left_out[path] = false
  end
  -- Web hosts serve no hidden file, and take the others for their settings.
  local there, unlisted = Fs.walk(dir, { follow = true, skip = function(path: string, base: string): boolean
    local named = left_out[path] ~= nil
    if named then left_out[path] = true end
    return named or base:sub(1, 1) == "." or UNLISTED[path] == true
  end })
  if there == nil then return nil, tostring(unlisted) end
  -- A name with a mistake would have every visitor keep what it was to leave out.
  for _, path in ipairs(online) do
    local covered = left_out[path] == true
    -- The walk does not enter a folder that is left out.
    for _, other in ipairs(online) do
      if other ~= path and Fs.within(path, other) then covered = true end
    end
    if not covered then
      return nil, "--online: " .. dir .. " has no " .. path .. " to leave out; name a file or folder as files.json does, such as docs/a.html"
    end
  end
  local digests: mut {string:string} = {}
  for _, path in ipairs(there) do
    local data, unread = Fs.read(dir .. "/" .. path)
    if data == nil then return nil, tostring(unread) end
    digests[path] = Hash.hex_sha256(data)
  end
  local listed, why = Fs.write(dir .. "/files.json", Json.encode(digests)! .. "\n")
  if listed == nil then return nil, tostring(why) end
  return #there, ""
end

--- Writes to `dir` what a web page needs to run `bytes`, loading the modules `first` alongside its main module at
--- startup ([`internal.build.page_parts`]). With `app`, a name, the page is an app that starts without a network, except for
--- its files and folders `online`. Returns a summary line for a person, or nil and an error.
function pack.page(bytes: string, dir: string, first: {string}, app?: string, online?: {string}): string?, string
  local split, split_trouble = artifact.split(bytes)
  if split == nil then return nil, split_trouble end
  if split.host then
    return nil, "a page requires a portable program, not a host program: use `cosmic pack FILE -o OUT --with launcher` if the file keeps its launcher, or `cosmic build` without --host"
  end
  local core, coreless = artifact.core_of(split.head, artifact.wasm_system, decode)
  if core == nil then return nil, coreless end
  local laid, unlaid = PageParts.lay(split.database, first)
  if laid == nil then return nil, unlaid end
  local files: mut {string: string} = { ["core.wasm"] = core.bytes, ["launcher.bin"] = split.head }
  for name, data in pairs(laid.files) do
    files["program/" .. name] = data
  end
  for _, name in ipairs(SCRIPTS) do
    local data, why = carried("worker/" .. name)
    if data == nil then return nil, why end
    files[name] = data
  end
  local made, unmade = Fs.mkdirs(dir .. "/program")
  if made == nil then return nil, tostring(unmade) end
  for name, data in pairs(files) do
    local wrote, why = Fs.write(dir .. "/" .. name, data)
    if wrote == nil then return nil, tostring(why) end
  end
  -- Remove stale parts left by an earlier, longer program.
  local there, unlisted = Fs.list(dir .. "/program")
  if there == nil then return nil, tostring(unlisted) end
  for _, name in ipairs(there) do
    local number = math.tointeger(tonumber(name:match("^(%d+)%.wasm$") or ""))
    if number ~= nil and number >= laid.parts then
      local gone, kept = Fs.remove(dir .. "/program/" .. name)
      if gone == nil then return nil, tostring(kept) end
    end
  end
  local said = ("the program in %s, of which a start waits for %d"):format(plural.count(laid.parts, "part"), laid.start)
  if app == nil then return said, "" end
  local count, unmade_app = make_app(dir, app, online or {})
  if count == nil then return nil, unmade_app end
  return ("%s, and an app that keeps %s"):format(said, plural.count(count, "file")), ""
end

--- Returns the system this cosmic runs on, as named by the launcher of the portable program `bytes` for this cosmic's
--- core identity. Returns nil for a host program or when the launcher has no arm for this core.
local function here_in(bytes: string): string?
  local core, _ = artifact.trusted_core()
  if core == nil then return nil end
  return artifact.system_of(bytes, core.target_id, core.configuration_id)
end

--- The datasets `--refresh` lists ("all" or a comma-separated list) and the files from the dataset options, as
--- [`refresh.binary`] takes them. Returns nil and an error for an unknown dataset name.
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
      if by_name[word] == nil then
        return nil, "no such dataset: " .. word .. "; --refresh takes all, or a list of cacert, onecrl and tzdata"
      end
      wanted[word] = true
    end
  end
  local spool: Flags.Spool? = nil
  for _, dataset in ipairs(refresh.datasets) do
    local given = values["--" .. dataset.name]
    if given == "-" then
      local read, read_why = Flags.read("-")
      if read == nil then return nil, "--" .. dataset.name .. ": " .. tostring(read_why) end
      local spooled, spool_why = Flags.spool(read, dataset.name)
      if spooled == nil then return nil, "--" .. dataset.name .. ": " .. tostring(spool_why) end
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
    return 5
  end
  if #parsed.words > 1 then return refuse("it takes one file") end
  if parsed.words[1] == "" then return refuse("an empty file name") end
  for _, option in ipairs({ "-o", "--page", "--cacert", "--onecrl", "--tzdata" }) do
    if parsed.values[option] == "" then return refuse(option .. ": an empty file name") end
  end
  local out = parsed.values["-o"]
  local with = split_list(parsed.values["--with"])
  local without = split_list(parsed.values["--without"])
  local arch = parsed.values["--arch"]
  local rebase = parsed.set["--rebase"] == true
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
  local page = parsed.values["--page"]
  if page ~= nil and (out ~= nil or changes) then
    return refuse("--page writes a folder and changes nothing: pack the change with -o first")
  end
  if page == nil and parsed.values["--first"] ~= nil then
    return refuse("--first names what a page waits for, and goes with --page")
  end
  local app = parsed.set["--app"] == true
  if app and page == nil then
    return refuse("--app makes an app of the page, and goes with --page")
  end
  local online: mut {string} = {}
  -- A file's name may have spaces.
  for _, name in ipairs(String.split(parsed.values["--online"] or "", ",")) do
    local path = String.trim(name):gsub("/+$", "")
    if path ~= "" then online[#online + 1] = path end
  end
  if not app and parsed.values["--online"] ~= nil then
    return refuse("--online names what an app does not keep, and goes with --app")
  end
  if parsed.values["--online"] ~= nil and #online == 0 then
    return refuse("--online: no file or folder")
  end
  if out == nil and changes then
    return refuse("--with, --without, --arch, --rebase and --refresh change a copy, which -o names")
  end
  -- Read after every flag is checked: a dataset may come from standard input.
  local wants, wants_trouble = refreshing(parsed.values)
  local _ <close> = Defer.new(function()
    local spool = if wants ~= nil then wants.spool else nil end
    if spool ~= nil then spool:close() end
  end)
  if wants == nil and wants_trouble ~= "" then return refuse(wants_trouble) end
  -- The running binary uses the file descriptor retained at startup, when available.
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
    bytes = file.bytes!
  else
    local read, read_trouble = Flags.read(path)
    if read == nil then return fail(tostring(read_trouble)) end
    bytes = read
  end
  if out ~= nil and out ~= "-" and path ~= "-" and refresh.same_file(path, out) then
    return fail(out .. " is the file it reads, which is never written")
  end
  -- Startup checks only the core it runs, so copying could spread damage in the rest of the file.
  local whole, damage = artifact.intact(bytes)
  if whole == nil then return fail(path .. ": " .. damage) end
  if page ~= nil then
    local said, trouble = pack.page(bytes, page, split_list(parsed.values["--first"]),
      if app then (if path == "-" then "app" else Fs.basename(path) end) else nil end,
      online)
    if said == nil then return fail(path .. ": " .. trouble) end
    log:say(page)
    local _, _ = logger.summary("pack", said .. ", " .. clock.took(started))
    return 0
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
  -- Refresh data first. Because refresh.binary reads and writes paths, a binary from standard input or going to
  -- standard output uses a temporary directory.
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
    -- Standard output holds the binary when -o is "-".
    for _, line in ipairs(lines) do
      if out == "-" then
        local _, _ = Fs.stderr:write(line .. "\n")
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
    -- The launcher is covered only by the whole-file digest, so damage to it would be copied under a new digest.
    local own, _ = artifact.trusted_file(true)
    if own ~= nil then
      local sound, own_damage = artifact.intact(own.bytes!)
      if sound == nil then return fail("this cosmic: " .. own_damage) end
    end
    local split, split_trouble = artifact.split(bytes)
    if split == nil then return fail(path .. ": " .. split_trouble) end
    local found, found_trouble = embed.portable.prefix()
    local prefix, _ = embed.portable_prefix(found, found_trouble)
    local leaves_launcher = false
    for _, name in ipairs(without) do
      if name == "launcher" then leaves_launcher = true end
    end
    if found ~= nil and prefix == nil then
      -- Booted for its host alone: a host program built from it runs that core and keeps the rest as placeholders,
      -- like any host program pack writes.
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
  if not ok then return fail(tostring(write_trouble)) end
  if out ~= "-" then log:say(out) end
  local _, _ = logger.summary("pack", "wrote " .. (if #said > 0 then table.concat(said, "; ") else "a copy" end) ..
      ", " .. clock.took(started))
  return 0
end

--- What `--refresh` copies is a binary, but its code is the tree's: in cosmic's own tree a stale tool rebuilds first.
pack.spec = {
  name = "pack",
  guide = "none: changes the form of a built binary, which `cosmic help pack` describes",
  tests = { "cmd.cosmic.pack_test", "cmd.cosmic.refresh_test", "cmd.cosmic.refresh_tool_test",
    "cmd.cosmic.refresh_store_test" },
  parsed = function(read: verb_spec.Read): integer return run_parsed(read.line) end,
  bare = false,
  fresh = true,
}

return pack
